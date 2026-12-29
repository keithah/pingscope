import Foundation
import Network

/// A configured host has a bare socket name and a URL host. Only URL hosts
/// enclose IPv6 literals in brackets. Keep the saved address unchanged.
public struct HostAddress: Sendable {
    let networkHost: String
    private let ipv6: IPv6Address?

    public init(_ address: String) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let bracketed = trimmed.hasPrefix("[") && trimmed.hasSuffix("]")
        let bare = bracketed ? String(trimmed.dropFirst().dropLast()) : trimmed
        ipv6 = bare.contains(":") ? IPv6Address(bare) : nil
        networkHost = ipv6 == nil ? trimmed : bare
    }

    var urlHost: String {
        ipv6 == nil ? networkHost : "[\(networkHost)]"
    }

    public var httpURL: URL? {
        guard !networkHost.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = urlHost
        return components.url
    }

    var requiresLocalNetworkPermission: Bool {
        if let ipv6 {
            if ipv6.isIPv4Mapped, let mapped = ipv6.asIPv4 {
                return Self.isLocal(mapped)
            }
            // Unique-local prefixes only apply to IPv6 literals; a DNS name such
            // as fd.api.example.com never contains a colon.
            return ipv6.isLoopback || ipv6.isLinkLocal || (ipv6.rawValue[0] & 0xfe) == 0xfc
        }
        if let ipv4 = IPv4Address(networkHost) {
            return Self.isLocal(ipv4)
        }
        let name = networkHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local")
    }

    private static func isLocal(_ address: IPv4Address) -> Bool {
        let octets = address.rawValue
        return switch (octets[0], octets[1]) {
        case (10, _), (127, _), (169, 254), (172, 16...31), (192, 168): true
        default: false
        }
    }
}
