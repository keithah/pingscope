import Foundation
import PingScopeCore

/// Thread-safe cache of the last path status actually delivered by an
/// `NWPathMonitor`. `NWPathMonitor.currentPath` reports an unsatisfied
/// placeholder before the first callback, which must not be published as
/// "not connected". Defaults to `.connected` until a path arrives.
public final class PingScopeIOSWidgetNetworkStatusCache: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: NetworkConnectivityStatus?

    public init() {}

    @discardableResult
    public func record(_ status: NetworkConnectivityStatus) -> Bool {
        lock.withLock {
            let changed = latest != status
            latest = status
            return changed
        }
    }

    public func current() -> NetworkConnectivityStatus {
        lock.withLock { latest ?? .connected }
    }
}
