import Foundation
import PingScopeCore
import os
#if os(iOS)
import CryptoKit
import Darwin
#endif

private let hostStoreLogger = Logger(
    subsystem: "com.hadm.PingScope",
    category: "HostStore"
)

public enum PingScopeIOSHostScope: String, Codable, Sendable {
    case focused
    case allHosts
}

public struct PingScopeIOSHostState: Equatable, Sendable {
    public var hosts: [HostConfig]
    public var selectedHost: HostConfig
    public var hostScope: PingScopeIOSHostScope

    public init(hosts: [HostConfig], selectedHost: HostConfig, hostScope: PingScopeIOSHostScope = .focused) {
        self.hosts = hosts
        self.selectedHost = selectedHost
        self.hostScope = hostScope
    }
}

public enum PingScopeIOSHostOrdering {
    public static func reordered(hosts: [HostConfig], fromOffsets offsets: IndexSet, toOffset destination: Int) -> [HostConfig] {
        let sortedOffsets = offsets.sorted()
        guard !sortedOffsets.isEmpty else { return hosts }
        var result = hosts
        let movingHosts = sortedOffsets.compactMap { index in
            hosts.indices.contains(index) ? hosts[index] : nil
        }
        for index in sortedOffsets.reversed() where result.indices.contains(index) {
            result.remove(at: index)
        }
        let removedBeforeDestination = sortedOffsets.filter { $0 < destination }.count
        let insertionIndex = min(max(destination - removedBeforeDestination, 0), result.count)
        result.insert(contentsOf: movingHosts, at: insertionIndex)
        return result
    }
}

public final class PingScopeIOSHostStore: @unchecked Sendable {
    /// Default hosts use deterministic IDs derived from a per-device seed so
    /// the app and App Intents/shortcut queries agree on the same fresh-install
    /// UUIDs without sharing IDs across different devices (which would collide
    /// in CloudKit sync and history) and without seeding shared host storage
    /// (which would block legacy host migration).
    public static let defaultHosts: [HostConfig] = {
        var hosts = HostConfig.defaultHosts()
        #if os(iOS)
        if let seed = iosDefaultHostSeed() {
            for index in hosts.indices {
                hosts[index].id = stableDefaultHostID(seed: seed, index: index)
            }
        }
        #endif
        return BuildFlavor.appStore.normalizedHosts(hosts)
    }()

    #if os(iOS)
    private static func iosDefaultHostSeed() -> String? {
        // Always use one persisted app-group seed rather than mixing
        // identifierForVendor (which can be nil before first unlock, e.g. in
        // early background launches) with a stored seed: the app and intent
        // query must derive the same IDs on every launch. A cross-process
        // file lock makes create-if-absent atomic when app and extension both
        // evaluate defaultHosts on a fresh install. This separate seed key
        // does not seed shared host storage, so legacy migration still runs
        // when the shared host blob is missing.
        let suiteName = WidgetSnapshotStore.defaultSuiteName
        let seedKey = "PingScope.iOS.defaultHostSeed"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            hostStoreLogger.error("Default host seed suite unavailable; default host IDs will be non-deterministic across processes")
            return nil
        }
        if let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: suiteName
        ) {
            let lockURL = containerURL.appendingPathComponent(".PingScopeIOSDefaultHostSeed.lock")
            let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
            if fd >= 0 {
                defer {
                    _ = flock(fd, LOCK_UN)
                    close(fd)
                }
                if flock(fd, LOCK_EX) == 0 {
                    if let existing = defaults.string(forKey: seedKey), !existing.isEmpty {
                        return existing
                    }
                    let generated = UUID().uuidString
                    defaults.set(generated, forKey: seedKey)
                    defaults.synchronize()
                    return generated
                }
            }
            hostStoreLogger.error("Default host seed lock failed; using uncoordinated seed fallback")
        } else {
            hostStoreLogger.error("App group container unavailable for default host seed lock")
        }
        if let existing = defaults.string(forKey: seedKey), !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString
        defaults.set(generated, forKey: seedKey)
        defaults.synchronize()
        return generated
    }

    private static func stableDefaultHostID(seed: String, index: Int) -> UUID {
        let digest = SHA256.hash(data: Data("\(seed):default-host:\(index)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
    #endif

    private let defaults: UserDefaults
    private let defaultHosts: [HostConfig]
    private let sharedStore: UserDefaultsSharedHostStore
    private let migratesFromStandard: Bool
    private let legacyDefaults: UserDefaults
    private let hostScopeKey = "PingScope.iOS.hostScope"
    private let legacyRecoveryPendingKey = "PingScope.iOS.legacyHostRecoveryPending"
    private let legacyRecoveryBaselineKey = "PingScope.iOS.legacyHostRecoveryBaseline"
    private var lastObservedSharedState: SharedHostStoreState?

    public init(
        defaults: UserDefaults = .standard,
        defaultHosts: [HostConfig] = PingScopeIOSHostStore.defaultHosts,
        migratesFromStandard: Bool = false,
        legacyDefaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.migratesFromStandard = migratesFromStandard
        self.legacyDefaults = legacyDefaults
        sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .iOS)
        let sanitizedDefaults = HostConfig.sanitizedHosts(defaultHosts)
        self.defaultHosts = sanitizedDefaults.isEmpty ? BuildFlavor.appStore.normalizedHosts(HostConfig.defaultHosts()) : sanitizedDefaults
    }

    /// Hosts as stored, without any load side effects (no default seeding).
    /// For intent/extension processes that must not write another suite.
    public func loadHostsReadOnly() -> [HostConfig] {
        guard let state = sharedStore.load().state else { return [] }
        return HostConfig.sanitizedHosts(state.hosts)
    }

    public func load() -> PingScopeIOSHostState {
        let loaded = loadHosts()
        let hosts = loaded.hosts
        let selectedID = loaded.selectedHostID
        let selectedHost = selectedID.flatMap { id in
            hosts.first { $0.id == id }
        } ?? hosts[0]
        lastObservedSharedState = SharedHostStoreState(
            hosts: hosts,
            primaryHostID: loaded.primaryHostID,
            selectedHostID: selectedHost.id
        )
        return PingScopeIOSHostState(hosts: hosts, selectedHost: selectedHost, hostScope: loadHostScope())
    }

    @discardableResult
    public func save(hosts: [HostConfig], selectedHostID: UUID) -> PingScopeIOSHostState {
        save(hosts: hosts, selectedHostID: selectedHostID, hostScope: loadHostScope())
    }

    @discardableResult
    public func save(
        hosts: [HostConfig],
        selectedHostID: UUID,
        hostScope: PingScopeIOSHostScope
    ) -> PingScopeIOSHostState {
        let sanitizedHosts = HostConfig.sanitizedHosts(hosts.isEmpty ? defaultHosts : hosts)
        let normalizedHosts = sanitizedHosts.isEmpty ? defaultHosts : sanitizedHosts
        let selectedID = normalizedHosts.contains { $0.id == selectedHostID } ? selectedHostID : normalizedHosts[0].id
        let latest = sharedStore.load().state.map(Self.sanitizedSharedState)
        let desired = SharedHostStoreState(
            hosts: normalizedHosts,
            primaryHostID: latest?.primaryHostID ?? lastObservedSharedState?.primaryHostID,
            selectedHostID: selectedID
        )
        let baseline = lastObservedSharedState ?? latest ?? desired
        let resolved = latest.map {
            SharedHostStoreReconciliation.mergingLocalChanges(
                from: baseline,
                desired: desired,
                into: $0
            )
        } ?? desired
        // Only a readable prior host list can confirm a host-list change;
        // an unreadable/missing shared blob is not evidence of an edit.
        let hostListChanged = latest.map { $0.hosts != resolved.hosts } ?? false
        do {
            try sharedStore.save(resolved)
            defaults.set(hostScope.rawValue, forKey: hostScopeKey)
            if hostListChanged {
                // A real host-list edit supersedes any pending legacy
                // recovery; selection/scope-only saves keep waiting for the
                // still-recoverable legacy blob.
                defaults.removeObject(forKey: legacyRecoveryPendingKey)
                defaults.removeObject(forKey: legacyRecoveryBaselineKey)
            }
            lastObservedSharedState = resolved
        } catch {
            hostStoreLogger.error(
                "Host persistence failed operation=save error=\(error.localizedDescription, privacy: .private)"
            )
            return load()
        }
        guard !resolved.hosts.isEmpty else { return load() }
        let selectedHost = resolved.selectedHostID.flatMap { id in
            resolved.hosts.first { $0.id == id }
        } ?? resolved.hosts[0]
        return PingScopeIOSHostState(hosts: resolved.hosts, selectedHost: selectedHost, hostScope: hostScope)
    }

    /// Resolves a queued CloudKit notification at the point it will mutate the
    /// app model. A concurrent local save may have advanced the shared state
    /// after the callback captured its argument.
    public func resolveAcceptedHostState(_ captured: SharedHostStoreState) -> SharedHostStoreState {
        sharedStore.load().state.map(Self.sanitizedSharedState)
            ?? Self.sanitizedSharedState(captured)
    }

    /// Advances the local merge baseline only after the resolved state has
    /// survived app/session reconciliation. Merely resolving must not make a
    /// concurrent local save treat uncommitted remote fields as local edits.
    public func commitAcceptedHostState(_ state: SharedHostStoreState) {
        let accepted = Self.sanitizedSharedState(state)
        lastObservedSharedState = accepted
        if defaults.bool(forKey: legacyRecoveryPendingKey) {
            let baselineHosts = defaults.data(forKey: legacyRecoveryBaselineKey)
                .flatMap { try? SharedHostStoreCodec.decode($0) }
                .map(\.hosts)
            if baselineHosts != accepted.hosts {
                defaults.removeObject(forKey: legacyRecoveryPendingKey)
                defaults.removeObject(forKey: legacyRecoveryBaselineKey)
            }
        }
    }

    private func loadHostScope() -> PingScopeIOSHostScope {
        defaults.string(forKey: hostScopeKey).flatMap(PingScopeIOSHostScope.init(rawValue:)) ?? .focused
    }

    private func loadHosts() -> (hosts: [HostConfig], primaryHostID: UUID?, selectedHostID: UUID?) {
        if migratesFromStandard, defaults.bool(forKey: legacyRecoveryPendingKey) {
            let baseline = defaults.data(forKey: legacyRecoveryBaselineKey)
                .flatMap { try? SharedHostStoreCodec.decode($0) }
            let currentShared = sharedStore.load()
            let currentSharedHosts = currentShared.state.map {
                Self.sanitizedSharedState($0).hosts
            }
            // A transient shared-store read failure is not evidence that the
            // host list changed: keep the recovery marker armed for the next
            // readable load instead of discarding the legacy snapshot.
            if currentShared.source == .unreadable {
                // Fall through to the normal load path below.
            } else if let baseline, currentSharedHosts == baseline.hosts {
                let legacyResult = UserDefaultsSharedHostStore(defaults: legacyDefaults, legacyPlatform: .iOS).load()
                if let legacyState = legacyResult.state {
                    let legacyHosts = HostConfig.sanitizedHosts(legacyState.hosts)
                    if legacyHosts.isEmpty {
                        defaults.removeObject(forKey: legacyRecoveryPendingKey)
                        defaults.removeObject(forKey: legacyRecoveryBaselineKey)
                    } else {
                        let migrated = SharedHostStoreState(
                            hosts: legacyHosts,
                            primaryHostID: legacyState.primaryHostID,
                            selectedHostID: legacyState.selectedHostID
                        )
                        do {
                            // Serialized conditional save: if a CloudKit host
                            // write changed the shared host list after the
                            // baseline check, do not overwrite it or clear
                            // the recovery markers.
                            let recovered = try sharedStore.save(
                                migrated,
                                ifHostListMatches: baseline.hosts
                            )
                            if recovered {
                                if defaults.string(forKey: hostScopeKey) == nil,
                                   let legacyScope = legacyDefaults.string(forKey: hostScopeKey) {
                                    defaults.set(legacyScope, forKey: hostScopeKey)
                                }
                                defaults.removeObject(forKey: legacyRecoveryPendingKey)
                                defaults.removeObject(forKey: legacyRecoveryBaselineKey)
                                return (legacyHosts, migrated.primaryHostID, migrated.selectedHostID)
                            }
                        } catch {
                            hostStoreLogger.error(
                                "Host recovery failed operation=saveMigrated error=\(error.localizedDescription, privacy: .private)"
                            )
                        }
                    }
                } else if legacyResult.source != .unreadable {
                    defaults.removeObject(forKey: legacyRecoveryPendingKey)
                    defaults.removeObject(forKey: legacyRecoveryBaselineKey)
                }
            } else {
                defaults.removeObject(forKey: legacyRecoveryPendingKey)
                defaults.removeObject(forKey: legacyRecoveryBaselineKey)
            }
        }
        let loaded = sharedStore.load()
        if let state = loaded.state {
            // Mirror save(): duplicate IDs and invalid hosts must not flow into
            // UI/coordinator keying. This does not rewrite stored bytes.
            let hosts = HostConfig.sanitizedHosts(state.hosts)
            if !hosts.isEmpty {
                return (hosts, state.primaryHostID, state.selectedHostID)
            }
            NSLog("PingScope iOS host decode produced no hosts")
        } else if loaded.source == .unreadable {
            NSLog("PingScope iOS host decode failed")
        }
        // First launch: persist the generated defaults immediately so their IDs
        // are stable across launches. History rows are keyed by host ID, so
        // handing out unsaved defaults would mint fresh IDs on every relaunch
        // and orphan all previously recorded samples. Only when nothing is
        // stored, though: a blob that merely fails to decode (written by a
        // newer app version, or transiently corrupt) must be left intact, or
        // the user's saved hosts would be destroyed on the first failed read.
        if loaded.source == .missing {
            // One-time migration from the legacy .standard suite (hosts used
            // to live there, unreachable from intent/extension processes).
            // Only read that other suite when migration is enabled. If the
            // legacy blob is unreadable, persist fallback defaults for stable
            // IDs and arm the recovery marker/baseline above so a later load
            // can migrate the still-intact legacy blob only if shared state
            // has not changed in the meantime.
            if migratesFromStandard {
                let legacyResult = UserDefaultsSharedHostStore(defaults: legacyDefaults, legacyPlatform: .iOS).load()
                if legacyResult.source == .unreadable {
                    // Persist defaults now so their IDs stay stable and
                    // history is not orphaned across relaunches. The pending
                    // marker + baseline make later loads retry the intact
                    // unreadable legacy blob only if the shared state has not
                    // changed since this fallback was written.
                    let fallbackState = SharedHostStoreState(
                        hosts: defaultHosts,
                        selectedHostID: defaultHosts.first?.id
                    )
                    // Persist the recovery marker and baseline BEFORE writing
                    // the fallback list: a crash between the two writes then
                    // still leaves the pending marker for the next launch.
                    if let baselineData = try? SharedHostStoreCodec.encode(fallbackState) {
                        defaults.set(baselineData, forKey: legacyRecoveryBaselineKey)
                        defaults.set(true, forKey: legacyRecoveryPendingKey)
                    }
                    do {
                        try sharedStore.save(fallbackState)
                        if defaults.string(forKey: hostScopeKey) == nil,
                           let legacyScope = legacyDefaults.string(forKey: hostScopeKey) {
                            defaults.set(legacyScope, forKey: hostScopeKey)
                        }
                    } catch {
                        hostStoreLogger.error(
                            "Host fallback save failed operation=saveDefaults error=\(error.localizedDescription, privacy: .private)"
                        )
                    }
                    return (defaultHosts, nil, nil)
                }
                if let legacyState = legacyResult.state {
                    let legacyHosts = HostConfig.sanitizedHosts(legacyState.hosts)
                    if !legacyHosts.isEmpty {
                        let migrated = SharedHostStoreState(
                            hosts: legacyHosts,
                            primaryHostID: legacyState.primaryHostID,
                            selectedHostID: legacyState.selectedHostID
                        )
                        do {
                            try sharedStore.save(migrated)
                            if defaults.string(forKey: hostScopeKey) == nil,
                               let legacyScope = legacyDefaults.string(forKey: hostScopeKey) {
                                defaults.set(legacyScope, forKey: hostScopeKey)
                            }
                            // Keep the legacy `.standard` host blobs intact
                            // for at least this release: the migrated suite is
                            // authoritative once non-empty (loads/read-only
                            // intent reads check it first), while keeping the
                            // old copy reversible lets a downgrade/rollback
                            // find the user's hosts instead of seeding defaults.
                        } catch {
                            hostStoreLogger.error(
                                "Host migration failed operation=saveMigrated error=\(error.localizedDescription, privacy: .private)"
                            )
                        }
                        return (legacyHosts, migrated.primaryHostID, migrated.selectedHostID)
                    }
                }
            }
            do {
                try sharedStore.save(
                    SharedHostStoreState(hosts: defaultHosts, selectedHostID: defaultHosts.first?.id)
                )
            } catch {
                hostStoreLogger.error(
                    "Host persistence failed operation=saveDefaults error=\(error.localizedDescription, privacy: .private)"
                )
            }
        }
        return (defaultHosts, nil, nil)
    }

    private static func sanitizedSharedState(_ state: SharedHostStoreState) -> SharedHostStoreState {
        state.sanitized()
    }
}
