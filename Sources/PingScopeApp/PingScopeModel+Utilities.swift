import CoreLocation
import CoreWLAN
import Darwin
import Foundation
@preconcurrency import Network
import PingScopeCore
import Security

extension PingScopeModel {
    nonisolated static func networkStatus(from path: NWPath) -> NetworkConnectivityStatus {
        NetworkConnectivityStatus(path: path)
    }

    nonisolated static func networkPathSignature(from path: NWPath) -> String {
        let interfaces = path.availableInterfaces
            .map { "\($0.type)-\($0.name)" }
            .sorted()
            .joined(separator: ",")
        return "\(path.status)|\(path.isExpensive)|\(path.isConstrained)|\(interfaces)"
    }

    nonisolated static func networkInterface(from path: NWPath) -> String {
        guard path.status == .satisfied else { return "other" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        return "other"
    }

    nonisolated static func activeNetworkInterfaceNames() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }

        var names: [String] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = current {
            let flags = Int32(interface.pointee.ifa_flags)
            if flags & IFF_UP != 0, let name = interface.pointee.ifa_name {
                names.append(String(cString: name))
            }
            current = interface.pointee.ifa_next
        }
        return names
    }

    @MainActor
    private final class WiFiLocationAuthorizationDelegate: NSObject, CLLocationManagerDelegate {
        var onAuthorizationChange: (@Sendable () -> Void)?

        nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            Task { @MainActor [weak self] in
                self?.onAuthorizationChange?()
            }
        }
    }

    enum WiFiNameAccessStatus {
        case unavailable
        case notDetermined
        case authorized
        case denied
    }

    private static let wifiLocationDelegate = WiFiLocationAuthorizationDelegate()
    private static let wifiLocationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = wifiLocationDelegate
        return manager
    }()

    static func installWiFiAuthorizationHandler(_ handler: @escaping @Sendable () -> Void) {
        wifiLocationDelegate.onAuthorizationChange = handler
    }

    static func wifiNameAccessStatus() -> WiFiNameAccessStatus {
        guard hasWiFiInfoEntitlement else { return .unavailable }
        guard CLLocationManager.locationServicesEnabled() else { return .denied }
        switch wifiLocationManager.authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .authorizedAlways:
            // macOS has no WhenInUse status: a granted request reports as
            // authorizedAlways here.
            return .authorized
        default:
            return .denied
        }
    }

    /// Called only by the explicit Settings action: network-path refreshes
    /// read an already-granted SSID and never raise a location prompt.
    static func requestWiFiLocationAuthorization() {
        guard wifiNameAccessStatus() == .notDetermined else { return }
        wifiLocationManager.requestWhenInUseAuthorization()
    }

    static func currentWiFiName() -> String? {
        guard wifiNameAccessStatus() == .authorized else { return nil }
        return CWWiFiClient.shared().interface()?.ssid()
    }

    private static var hasWiFiInfoEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(kCFAllocatorDefault),
              let value = SecTaskCopyValueForEntitlement(
                  task,
                  "com.apple.developer.networking.wifi-info" as CFString,
                  nil
              ) else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue((value as! CFBoolean))
    }

    static func safeFilename(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let cleaned = value.components(separatedBy: invalid).joined(separator: "-")
        return cleaned.isEmpty ? "PingScope-History" : cleaned
    }
}
