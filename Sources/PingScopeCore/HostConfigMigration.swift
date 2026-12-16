import Foundation

public struct HostConfigMigrator: Sendable {
    public init() {}

    public func migrate(_ host: HostConfig) -> HostConfig {
        guard host.isLegacyDefaultInternetTCPHost else { return host }
        var migrated = host
        migrated.apply(method: .https)
        return migrated
    }

    public func migrate(_ hosts: [HostConfig]) -> [HostConfig] {
        hosts.map(migrate)
    }

    public func requiresMigration(_ hosts: [HostConfig]) -> Bool {
        hosts.contains { $0.isLegacyDefaultInternetTCPHost }
    }
}

extension HostConfig {
    var isLegacyDefaultInternetTCPHost: Bool {
        // A foreign method coerces to `.tcp` only for measurement; it is not
        // a legacy TCP host and must not be migrated (apply(method:) would
        // clear the preserved foreign value and overwrite it on save/sync).
        displayName == "Cloudflare DNS"
            && address == "1.1.1.1"
            && method == .tcp
            && port == 443
            && !hasForeignMethod
    }
}
