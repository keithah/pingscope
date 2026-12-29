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
        func readOrCreateSeed() -> String {
            if let existing = defaults.string(forKey: seedKey), !existing.isEmpty {
                return existing
            }
            let generated = UUID().uuidString
            defaults.set(generated, forKey: seedKey)
            defaults.synchronize()
            return generated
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
                    return readOrCreateSeed()
                }
            }
            hostStoreLogger.error("Default host seed lock failed; using uncoordinated seed fallback")
        } else {
            hostStoreLogger.error("App group container unavailable for default host seed lock")
        }
        return readOrCreateSeed()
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
    /// For intent/extension processes that must not write another suite or
    /// enqueue a Start request containing an unsaved fallback identity.
    public func loadHostsReadOnly(includingDefaultsOnFreshInstall: Bool = false) -> [HostConfig] {
        let loaded = sharedStore.load()
        if loaded.source == .missing, let legacyState = currentLegacyState() {
            return legacyState.hosts
        }
        if let recovered = recoverableLegacyBackupState() {
            return recovered.state.hosts
        }
        if let state = loaded.state {
            let hosts = HostConfig.sanitizedHosts(state.hosts)
            return hosts.isEmpty ? persistedFallbackHosts() ?? [] : hosts
        }
        guard loaded.source == .missing else { return persistedFallbackHosts() ?? [] }
        guard migratesFromStandard else { return recordedLegacySeedState()?.hosts ?? [] }
        let legacy = UserDefaultsSharedHostStore(defaults: legacyDefaults, legacyPlatform: .iOS).load()
        if let state = legacy.state {
            let hosts = HostConfig.sanitizedHosts(state.hosts)
            return hosts.isEmpty ? persistedFallbackHosts() ?? [] : hosts
        }
        if legacy.source == .unreadable { return persistedFallbackHosts() ?? [] }
        if let seed = recordedLegacySeedState() { return seed.hosts }
        // Only the app can verify both suites are absent. Default IDs on
        // iOS are derived from the same per-install seed the app will use.
        return includingDefaultsOnFreshInstall && legacy.source == .missing ? defaultHosts : []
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

    /// Adopt the merged list before another selection or gateway save can
    /// interpret a newly received host's absence as a local deletion.
    @discardableResult
    public func save(
        reconciling hosts: inout [HostConfig],
        selectedHostID: UUID,
        hostScope: PingScopeIOSHostScope
    ) -> PingScopeIOSHostState {
        let saved = save(hosts: hosts, selectedHostID: selectedHostID, hostScope: hostScope)
        hosts = saved.hosts
        return saved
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
        do {
            try sharedStore.save(resolved)
            defaults.set(hostScope.rawValue, forKey: hostScopeKey)
            retirePendingRecoveryIfHostsChanged(resolved.hosts)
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
        retirePendingRecoveryIfHostsChanged(accepted.hosts)
    }

    private var pendingLegacyBaseline: SharedHostStoreState? {
        guard defaults.bool(forKey: legacyRecoveryPendingKey) else { return nil }
        // Older fallbacks recorded the baseline separately. New fallbacks
        // use the seed already saved with the backup.
        if let data = defaults.data(forKey: legacyRecoveryBaselineKey) {
            return try? SharedHostStoreCodec.decode(data)
        }
        return recordedLegacySeedState()
    }

    private func retirePendingRecoveryIfHostsChanged(_ hosts: [HostConfig]) {
        guard let baseline = pendingLegacyBaseline, hosts != baseline.hosts else { return }
        defaults.removeObject(forKey: legacyRecoveryPendingKey)
        defaults.removeObject(forKey: legacyRecoveryBaselineKey)
    }

    private func loadHostScope() -> PingScopeIOSHostScope {
        defaults.string(forKey: hostScopeKey).flatMap(PingScopeIOSHostScope.init(rawValue:)) ?? .focused
    }

    private static let legacyBackupCurrentKey = "PingScope.iOS.hostStore.legacyBackup.current"
    private static let legacyBackupHostsKey = "PingScope.iOS.hostStore.legacyBackup.hosts"
    private static let legacyBackupSelectedKey = "PingScope.iOS.hostStore.legacyBackup.selectedHostID"
    private static let legacyBackupSeedKey = "PingScope.iOS.hostStore.legacyBackup.seed"
    private static let fallbackHostsKey = "PingScope.iOS.hostStore.fallbackHosts"

    /// Keep temporary fallback identities stable without occupying the shared
    /// host key or replacing unreadable user data. Intent reads never seed it.
    private func fallbackHosts(persistIfMissing: Bool = false) -> [HostConfig] {
        if let hosts = persistedFallbackHosts() { return hosts }
        if persistIfMissing {
            do {
                let data = try SharedHostStoreCodec.encode(SharedHostStoreState(hosts: defaultHosts))
                defaults.set(data, forKey: Self.fallbackHostsKey)
            } catch {
                hostStoreLogger.error(
                    "Host persistence failed operation=saveFallback error=\(error.localizedDescription, privacy: .private)"
                )
            }
        }
        return defaultHosts
    }

    private func persistedFallbackHosts() -> [HostConfig]? {
        if let data = defaults.data(forKey: Self.fallbackHostsKey),
           let state = try? SharedHostStoreCodec.decode(data) {
            let hosts = HostConfig.sanitizedHosts(state.hosts)
            if !hosts.isEmpty { return hosts }
        }
        return nil
    }

    private func recordedLegacySeedState() -> SharedHostStoreState? {
        guard let data = defaults.data(forKey: Self.legacyBackupSeedKey),
              let seed = try? SharedHostStoreCodec.decode(data),
              !HostConfig.sanitizedHosts(seed.hosts).isEmpty else { return nil }
        return Self.sanitizedSharedState(seed)
    }

    private func loadHosts() -> (hosts: [HostConfig], primaryHostID: UUID?, selectedHostID: UUID?) {
        var loaded = sharedStore.load()
        if loaded.source == .missing, let legacyState = currentLegacyState() {
            // The original suite may have newer usable data than an earlier
            // recovery backup. Retire the backup only after readback succeeds.
            let migrated = persistMigratedState(legacyState, ifUnchangedSince: loaded)
            if migrated {
                clearLegacyBackup()
            } else {
                loaded = sharedStore.load()
            }
            // A failed write can still leave the shared suite empty. Keep
            // those legacy hosts usable temporarily, but a concurrent shared
            // edit owns both the returned hosts and the existing scope.
            if migrated || loaded.source == .missing {
                if defaults.string(forKey: hostScopeKey) == nil,
                   let legacyScope = legacyDefaults.string(forKey: hostScopeKey) {
                    defaults.set(legacyScope, forKey: hostScopeKey)
                }
                return (legacyState.hosts, legacyState.primaryHostID, legacyState.selectedHostID)
            }
        } else if let recovered = recoverLegacyBackupIfDecodable() {
            return recovered
        }
        // A concurrent shared edit can make recovery ineligible. Return that
        // current state instead of the seed observed before the attempt.
        loaded = sharedStore.load()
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
            // An unreadable legacy blob must NOT be stranded by seeding
            // defaults into the shared host key: keep stable fallback IDs in a
            // separate cache and leave the legacy blob intact for recovery
            // (mirrors the shared .unreadable handling).
            if migratesFromStandard,
               UserDefaultsSharedHostStore(defaults: legacyDefaults, legacyPlatform: .iOS).load().source == .unreadable {
                let hosts = fallbackHosts(persistIfMissing: true)
                stashUnreadableLegacyBlob(seedHosts: hosts)
                if defaults.string(forKey: hostScopeKey) == nil,
                   let legacyScope = legacyDefaults.string(forKey: hostScopeKey) {
                    defaults.set(legacyScope, forKey: hostScopeKey)
                }
                return (hosts, nil, nil)
            }
            // The original legacy keys may disappear before the stashed
            // backup becomes readable. Keep the same saved identity that
            // read-only intent resolution exposes during this recovery.
            let seed = recordedLegacySeedState()
                ?? SharedHostStoreState(hosts: defaultHosts, selectedHostID: defaultHosts.first?.id)
            do {
                if try sharedStore.save(seed, ifUnchangedSince: loaded) {
                    return (seed.hosts, seed.primaryHostID, seed.selectedHostID)
                }
            } catch {
                hostStoreLogger.error(
                    "Host persistence failed operation=saveDefaults error=\(error.localizedDescription, privacy: .private)"
                )
            }
            loaded = sharedStore.load()
            if loaded.source == .missing {
                return (seed.hosts, seed.primaryHostID, seed.selectedHostID)
            }
        }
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
        let hosts = fallbackHosts(persistIfMissing: true)
        return (hosts, nil, nil)
    }

    private func currentLegacyState() -> SharedHostStoreState? {
        guard migratesFromStandard,
              let state = UserDefaultsSharedHostStore(defaults: legacyDefaults, legacyPlatform: .iOS).load().state else {
            return nil
        }
        let hosts = HostConfig.sanitizedHosts(state.hosts)
        guard !hosts.isEmpty else { return nil }
        return SharedHostStoreState(hosts: hosts, primaryHostID: state.primaryHostID, selectedHostID: state.selectedHostID)
    }


    private func stashUnreadableLegacyBlob(seedHosts: [HostConfig]) {
        // Retain the original fallback selection as well as its hosts. A
        // later launch must not mistake a selection-only edit for this seed.
        if defaults.object(forKey: Self.legacyBackupSeedKey) == nil {
            do {
                let seed = SharedHostStoreState(hosts: seedHosts, selectedHostID: seedHosts.first?.id)
                defaults.set(try SharedHostStoreCodec.encode(seed), forKey: Self.legacyBackupSeedKey)
                defaults.set(true, forKey: legacyRecoveryPendingKey)
            } catch {
                hostStoreLogger.error(
                    "Host persistence failed operation=saveRecoverySeed error=\(error.localizedDescription, privacy: .private)"
                )
            }
        }
        // A failed recovery can return here while its only usable copy is
        // still stashed. Keep that copy and its companion selection together.
        if let data = defaults.data(forKey: Self.legacyBackupCurrentKey),
           let state = try? SharedHostStoreCodec.decode(data),
           !HostConfig.sanitizedHosts(state.hosts).isEmpty { return }
        if let data = defaults.data(forKey: Self.legacyBackupHostsKey),
           let hosts = try? JSONDecoder().decode([HostConfig].self, from: data),
           !HostConfig.sanitizedHosts(hosts).isEmpty { return }
        if let data = legacyDefaults.data(forKey: SharedHostStoreKeys.current) {
            defaults.set(data, forKey: Self.legacyBackupCurrentKey)
        }
        if let data = legacyDefaults.data(forKey: SharedHostStoreKeys.iOSHosts) {
            defaults.set(data, forKey: Self.legacyBackupHostsKey)
        }
        if let selected = legacyDefaults.string(forKey: SharedHostStoreKeys.iOSSelectedHostID) {
            defaults.set(selected, forKey: Self.legacyBackupSelectedKey)
        }
    }

    /// Re-reads a stashed legacy blob on every launch. A newer app version
    /// whose codec can decode the preserved bytes recovers the hosts even if
    /// this launch already seeded defaults into the shared suite.
    private func recoverLegacyBackupIfDecodable() -> (hosts: [HostConfig], primaryHostID: UUID?, selectedHostID: UUID?)? {
        guard let recovered = recoverableLegacyBackupState(),
              persistMigratedState(recovered.state, ifUnchangedSince: recovered.observed) else { return nil }
        clearLegacyBackup()
        return (recovered.state.hosts, recovered.state.primaryHostID, recovered.state.selectedHostID)
    }

    /// The app and read-only intent lookup must resolve the same host IDs.
    /// Decoding alone never seeds defaults, rewrites hosts, or removes backups.
    private func recoverableLegacyBackupState() -> (state: SharedHostStoreState, observed: SharedHostStoreLoadResult)? {
        let shared = sharedStore.load()
        if shared.source == .unreadable { return nil }
        // While the original suite is unreadable, selection/scope-only saves
        // may persist our temporary host list. Retry that original source
        // against the recorded baseline, with a conditional save on commit.
        // A stashed backup alone still requires a completely untouched seed.
        if let existing = shared.state,
           let baseline = pendingLegacyBaseline,
           existing.hosts == baseline.hosts,
           existing.primaryHostID == baseline.primaryHostID,
           let current = currentLegacyState() {
            return (current, shared)
        }
        if let existing = shared.state, !isUntouchedDefaultSeed(existing) {
            return nil
        }
        let backup: SharedHostStoreState
        if let data = defaults.data(forKey: Self.legacyBackupCurrentKey),
           let state = try? SharedHostStoreCodec.decode(data) {
            let hosts = HostConfig.sanitizedHosts(state.hosts)
            guard !hosts.isEmpty else { return nil }
            backup = SharedHostStoreState(
                hosts: hosts,
                primaryHostID: state.primaryHostID,
                selectedHostID: state.selectedHostID
            )
        } else if let data = defaults.data(forKey: Self.legacyBackupHostsKey),
                  let decoded = try? JSONDecoder().decode([HostConfig].self, from: data) {
            let hosts = HostConfig.sanitizedHosts(decoded)
            guard !hosts.isEmpty else { return nil }
            let selected = defaults.string(forKey: Self.legacyBackupSelectedKey)
                .flatMap(UUID.init(uuidString:))
            backup = SharedHostStoreState(hosts: hosts, selectedHostID: selected)
        } else {
            return nil
        }
        // An eligible backup authorizes recovery, but the original suite may
        // have advanced since it was stashed. Keep the shared observation from
        // before either legacy read so a concurrent edit rejects the save.
        return (currentLegacyState() ?? backup, shared)
    }

    private func persistMigratedState(
        _ state: SharedHostStoreState,
        ifUnchangedSince observation: SharedHostStoreLoadResult
    ) -> Bool {
        do {
            guard try sharedStore.save(state, ifUnchangedSince: observation) else { return false }
            guard let saved = sharedStore.load().state,
                  Self.sanitizedSharedState(saved) == Self.sanitizedSharedState(state) else {
                hostStoreLogger.error("Host persistence failed operation=migrate error=readbackMismatch")
                return false
            }
            return true
        } catch {
            hostStoreLogger.error(
                "Host persistence failed operation=migrate error=\(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }

    private func isUntouchedDefaultSeed(_ state: SharedHostStoreState) -> Bool {
        if let data = defaults.data(forKey: Self.legacyBackupSeedKey) {
            guard let seed = try? SharedHostStoreCodec.decode(data) else { return false }
            return state == seed
        }
        // Older backups predate the recorded seed. Their generated host IDs
        // differ across launches, but an untouched seed always used the first
        // host and had no primary-host override.
        guard state.primaryHostID == nil,
              state.selectedHostID == nil || state.selectedHostID == state.hosts.first?.id else {
            return false
        }
        let hosts = state.hosts
        let expected = defaultHosts
        guard hosts.count == expected.count else { return false }
        return zip(hosts, expected).allSatisfy { stored, template in
            var normalized = stored
            normalized.id = template.id
            return normalized == template
        }
    }

    private func clearLegacyBackup() {
        defaults.removeObject(forKey: legacyRecoveryPendingKey)
        defaults.removeObject(forKey: legacyRecoveryBaselineKey)
        defaults.removeObject(forKey: Self.legacyBackupCurrentKey)
        defaults.removeObject(forKey: Self.legacyBackupHostsKey)
        defaults.removeObject(forKey: Self.legacyBackupSelectedKey)
        defaults.removeObject(forKey: Self.legacyBackupSeedKey)
    }

    private static func sanitizedSharedState(_ state: SharedHostStoreState) -> SharedHostStoreState {
        state.sanitized()
    }
}
