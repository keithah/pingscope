import Foundation

/// Process-local monotonic ordering for host-upload queue captures and remote
/// acceptances. Wall-clock `modifiedAt` remains the persisted LWW timestamp,
/// but this ordering value is used by the in-flight supersede guards so an
/// NTP step backwards cannot make a later local edit look older than an
/// already-accepted remote version. Queued uploads do not survive relaunch,
/// so the token does not need to be persisted.
public enum CloudSyncUploadOrder {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: UInt64 = 0

    public static func next() -> UInt64 {
        lock.withLock {
            value &+= 1
            return value
        }
    }
}
