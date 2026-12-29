import Foundation
import PingScopeCore

struct PersistedHostState: Equatable {
    var hosts: [HostConfig]
    var primaryHostID: UUID?
    var primaryIsExplicit = false
}

struct LoadedHostConfiguration {
    var hosts: [HostConfig]
    var primaryHostID: UUID?
    var primaryIsExplicit: Bool?

    func makeHostStore() -> HostStore {
        HostStore(defaultHosts: hosts, primaryHostID: primaryHostID, primaryIsExplicit: primaryIsExplicit)
    }
}

enum StoredHostConfigs {
    case missing
    case decoded([HostConfig])
    case decodeFailed(Error)
}

final class HostConfigPersistence {
    private let defaults: UserDefaults
    private let sharedStore: UserDefaultsSharedHostStore
    private var lastPersistedHostState: PersistedHostState?
    private var lastObservedSharedState: SharedHostStoreState?
    private var preservedSelectedHostID: UUID?
    private var preservesUndecodableData = false
    private var pendingMigratedPrimaryID: UUID?
    private let seededDefaultsKey = "didSeedDefaultHosts"
    // Selection intent belongs to this Mac and must match the persisted host.
    private let explicitPrimaryKey = "PingScope.ExplicitPrimaryHostID"
    static let cloudflareMigrationKey = "didMigrateCloudflareTCPToHTTPS"
    static let undecodableBackupKey = "hostConfigsUndecodableBackup"
    static let movedPrimaryOffGatewayKey = "didMovePrimaryOffDefaultGateway"

    init(defaults: UserDefaults = UITestingEnvironment.defaults) {
        self.defaults = defaults
        sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
    }

    func loadInitialConfiguration(logger: (String) -> Void) -> LoadedHostConfiguration {
        let savedHosts: [HostConfig]
        let primaryHostID: UUID?
        let loaded = sharedStore.load()
        switch loaded.source {
        case .shared, .legacy:
            guard let state = loaded.state else {
                return LoadedHostConfiguration(hosts: [], primaryHostID: nil)
            }
            preservedSelectedHostID = state.selectedHostID
            primaryHostID = state.primaryHostID
            let hosts = state.hosts
            savedHosts = hosts.isEmpty ? seedDefaultsIfNeeded(logger: logger) : migrateExistingHosts(hosts, logger: logger)
        case .missing:
            savedHosts = seedDefaultsIfNeeded(logger: logger)
            primaryHostID = defaults.primaryHostID
        case .unreadable:
            logger("host config decode failed; preserving stored data")
            preservesUndecodableData = true
            // The preservation flag is cleared by the first user host mutation
            // (allowUserManagedPersistence), after which persist() overwrites the
            // stored blob. Keep a copy under a backup key so the user's prior
            // host list stays recoverable even after they add or reset hosts.
            if let undecodableData = defaults.data(forKey: SharedHostStoreKeys.current)
                ?? defaults.data(forKey: SharedHostStoreKeys.macHosts) {
                defaults.set(undecodableData, forKey: Self.undecodableBackupKey)
                logger("host config backup written key=\(Self.undecodableBackupKey)")
            }
            savedHosts = []
            primaryHostID = nil
        }

        let sanitizedHosts = HostConfig.sanitizedHosts(BuildFlavor.current.normalizedHosts(savedHosts))
        if !savedHosts.isEmpty, sanitizedHosts.count != savedHosts.count {
            logger("host config sanitized dropped=\(savedHosts.count - sanitizedHosts.count)")
        }
        let hosts = sanitizedHosts
        lastObservedSharedState = sharedStore.load().state.map(Self.sanitizedSharedState)
        let resolvedPrimaryID = movePrimaryOffDefaultGatewayIfNeeded(primaryHostID, hosts: hosts, logger: logger)
        return LoadedHostConfiguration(
            hosts: hosts,
            primaryHostID: resolvedPrimaryID,
            primaryIsExplicit: defaults.string(forKey: explicitPrimaryKey).map { $0 == resolvedPrimaryID?.uuidString }
        )
    }

    /// Earlier builds could leave the router as the primary host (adding the
    /// gateway selected it, and several fallbacks picked it), so the menu bar
    /// showed only LAN latency. Move such a primary to an internet host once;
    /// a later explicit choice of the router is kept.
    private func movePrimaryOffDefaultGatewayIfNeeded(
        _ primaryHostID: UUID?,
        hosts: [HostConfig],
        logger: (String) -> Void
    ) -> UUID? {
        guard !hosts.isEmpty, !defaults.bool(forKey: Self.movedPrimaryOffGatewayKey) else {
            return primaryHostID
        }
        guard let primary = hosts.first(where: { $0.id == primaryHostID }),
              primary.isManagedDefaultGateway,
              let replacement = HostConfig.preferredPrimary(in: hosts),
              !replacement.measuresOnlyLocalNetwork else {
            defaults.set(true, forKey: Self.movedPrimaryOffGatewayKey)
            return primaryHostID
        }
        // Recorded by persist() once the moved primary is saved, so a failed
        // save retries the move on the next launch.
        pendingMigratedPrimaryID = replacement.id
        logger("primary host moved off default gateway to \(replacement.displayName)")
        return replacement.id
    }

    @discardableResult
    func persist(_ snapshot: RuntimeSnapshot, logger: (String) -> Void) -> SharedHostStoreState? {
        guard !preservesUndecodableData else { return nil }
        let hosts = HostConfig.sanitizedHosts(snapshot.hosts)
        let primaryHostID = hosts.contains { $0.id == snapshot.primaryHostID } ? snapshot.primaryHostID : HostConfig.preferredPrimary(in: hosts)?.id
        let hostState = PersistedHostState(
            hosts: hosts, primaryHostID: primaryHostID,
            primaryIsExplicit: snapshot.primaryIsExplicit && snapshot.primaryHostID == primaryHostID
        )
        let latest = sharedStore.load().state.map(Self.sanitizedSharedState)
        let desired = SharedHostStoreState(
            hosts: hosts,
            primaryHostID: primaryHostID,
            selectedHostID: preservedSelectedHostID
        )
        guard hostState != lastPersistedHostState else {
            return latest ?? lastObservedSharedState ?? desired
        }
        let baseline = lastObservedSharedState ?? latest ?? desired
        let resolved = Self.sanitizedSharedState(latest.map {
            SharedHostStoreReconciliation.mergingLocalChanges(
                from: baseline,
                desired: desired,
                into: $0
            )
        } ?? desired)
        do {
            try sharedStore.save(resolved)
        } catch {
            logger("host config encode failed; leaving previous persisted state error=\(error.localizedDescription)")
            return nil
        }
        // Return the latest stored values to callers and the migration checks.
        // The runtime can still be showing an older state until its queued
        // CloudKit callback runs.
        let persisted = sharedStore.load().state.map(Self.sanitizedSharedState) ?? resolved
        lastPersistedHostState = hostState
        if hostState.primaryIsExplicit, let primaryHostID, persisted.primaryHostID == primaryHostID {
            defaults.set(primaryHostID.uuidString, forKey: explicitPrimaryKey)
        } else {
            // Absence means pre-migration data. Store automatic intent too.
            defaults.set("", forKey: explicitPrimaryKey)
        }
        // One-time migration gate: the first successful save with no
        // legacy-shape host latches it (a host synced from another device
        // was already migrated there; a legacy host deliberately re-added
        // later must stay as configured). A save that still carries a legacy
        // host leaves the gate open, so the next launch's migration run
        // rewrites it to HTTPS; the gate latches only once none remain.
        if !defaults.bool(forKey: Self.cloudflareMigrationKey),
           !HostConfigMigrator().requiresMigration(persisted.hosts) {
            defaults.set(true, forKey: Self.cloudflareMigrationKey)
        }
        // Only a save that still carries the moved primary completes the
        // migration; a reconcile that restored the router leaves it to retry.
        if let migratedID = pendingMigratedPrimaryID, persisted.primaryHostID == migratedID {
            defaults.set(true, forKey: Self.movedPrimaryOffGatewayKey)
            pendingMigratedPrimaryID = nil
        }
        // Diff the next runtime snapshot against what the runtime actually
        // saw. A remote addition or rename merged into the store is not a
        // local deletion or undo while its acceptance callback is queued.
        // Selection is owned by the shared store, not the Mac runtime.
        lastObservedSharedState = SharedHostStoreState(
            hosts: desired.hosts, primaryHostID: desired.primaryHostID, selectedHostID: resolved.selectedHostID
        )
        preservedSelectedHostID = resolved.selectedHostID
        return persisted
    }

    func resolveAcceptedHostState(_ captured: SharedHostStoreState) -> SharedHostStoreState {
        sharedStore.load().state.map(Self.sanitizedSharedState)
            ?? Self.sanitizedSharedState(captured)
    }

    func commitAcceptedHostState(_ state: SharedHostStoreState, primaryIsExplicit: Bool) {
        let accepted = Self.sanitizedSharedState(state)
        lastObservedSharedState = accepted
        preservedSelectedHostID = accepted.selectedHostID
        let explicitID = primaryIsExplicit ? accepted.primaryHostID : nil
        defaults.set(explicitID?.uuidString ?? "", forKey: explicitPrimaryKey)
        lastPersistedHostState = PersistedHostState(
            hosts: accepted.hosts,
            primaryHostID: accepted.primaryHostID,
            primaryIsExplicit: explicitID != nil
        )
    }

    func allowUserManagedPersistence() {
        preservesUndecodableData = false
        lastPersistedHostState = nil
    }

    private nonisolated static func sanitizedSharedState(_ state: SharedHostStoreState) -> SharedHostStoreState {
        state.sanitized()
    }

    private func migrateExistingHosts(_ hosts: [HostConfig], logger: (String) -> Void) -> [HostConfig] {
        let migrator = HostConfigMigrator()
        var migratedHosts = hosts
        if !defaults.bool(forKey: Self.cloudflareMigrationKey) {
            // Runs only until the first successful save latches the gate.
            migratedHosts = migrator.migrate(hosts)
        }
        var legacyWriteSucceeded = true
        if shouldAddGoogleDNSLegacyDefault(to: migratedHosts) {
            let googleDNS = HostConfig.sanitizedHosts(
                BuildFlavor.current.normalizedHosts([.defaultGoogleDNS])
            )
            if let googleDNS = googleDNS.first {
                migratedHosts.insert(googleDNS, at: min(1, migratedHosts.count))
                do {
                    try defaults.setHostConfigs(migratedHosts)
                    logger("added Google DNS to legacy default host set")
                } catch {
                    legacyWriteSucceeded = false
                    logger("legacy Google DNS default encode failed; using in-memory host error=\(error.localizedDescription)")
                }
            }
        }
        if legacyWriteSucceeded {
            defaults.set(true, forKey: seededDefaultsKey)
        }
        return migratedHosts
    }

    private func shouldAddGoogleDNSLegacyDefault(to hosts: [HostConfig]) -> Bool {
        guard !defaults.bool(forKey: seededDefaultsKey),
              !hosts.contains(where: isGoogleDNSDefault),
              (1...2).contains(hosts.count),
              hosts.contains(where: isCloudflareDefault)
        else {
            return false
        }
        let nonCloudflareHosts = hosts.filter { !isCloudflareDefault($0) }
        return nonCloudflareHosts.allSatisfy(isGatewayDefault)
    }

    private func isCloudflareDefault(_ host: HostConfig) -> Bool {
        host.displayName == HostConfig.defaultInternet.displayName && host.address == HostConfig.defaultInternet.address
    }

    private func isGoogleDNSDefault(_ host: HostConfig) -> Bool {
        host.displayName == HostConfig.defaultGoogleDNS.displayName || host.address == HostConfig.defaultGoogleDNS.address
    }

    private func isGatewayDefault(_ host: HostConfig) -> Bool {
        host.displayName == HostConfig.defaultGateway.displayName && NetworkTierClassifier().tier(for: host) == .localGateway
    }

    private func seedDefaultsIfNeeded(logger: (String) -> Void) -> [HostConfig] {
        guard !defaults.bool(forKey: seededDefaultsKey) else { return [] }
        let hosts = HostConfig.sanitizedHosts(
            BuildFlavor.current.normalizedHosts(
                HostConfig.defaultHosts()
            )
        )
        guard !hosts.isEmpty else { return [] }
        do {
            try sharedStore.save(
                SharedHostStoreState(
                    hosts: hosts,
                    primaryHostID: HostConfig.preferredPrimary(in: hosts)?.id,
                    selectedHostID: preservedSelectedHostID
                )
            )
            defaults.set(true, forKey: seededDefaultsKey)
        } catch {
            logger("default host seed encode failed; using in-memory defaults error=\(error.localizedDescription)")
        }
        return hosts
    }
}
