import CtrlxNetworking
import Darwin
import Foundation

/// How Host A dials outbound connections requested by an authorized egress peer.
public enum EgressUpstreamMode: String, Codable, CaseIterable, Sendable, Equatable, Identifiable {
    case automatic
    case direct
    case explicitProxy

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic (Follow System Proxy / Direct)"
        case .direct: "Direct (Bypass System Proxy)"
        case .explicitProxy: "Explicit Upstream Proxy"
        }
    }
}

/// Normalized upstream proxy endpoint on Host A (e.g. Host A's Surge HTTP/SOCKS5 listener).
public struct EgressUpstreamEndpoint: Codable, Sendable, Equatable, Hashable {
    public enum Scheme: String, Codable, CaseIterable, Sendable {
        case http
        case socks5
    }

    public let scheme: Scheme
    public let host: String
    public let port: UInt16

    public init(scheme: Scheme, host: String, port: UInt16) {
        self.scheme = scheme
        self.host = host.lowercased()
        self.port = port
    }

    /// Stable trust identifier bound to scheme, host, and port.
    /// Changing the upstream proxy alters this fingerprint and invalidates prior trust.
    public var fingerprint: String {
        "\(scheme.rawValue)://\(host):\(port)"
    }

    public static func parse(_ raw: String) -> Self? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            return nil
        }
        // Reject embedded credentials, queries, fragments, or non-root paths so
        // unused secrets are never accepted or persisted in plain preferences.
        guard
            components.user == nil,
            components.password == nil,
            components.query == nil,
            components.fragment == nil,
            components.path.isEmpty || components.path == "/"
        else {
            return nil
        }
        guard let rawScheme = components.scheme?.lowercased(), let host = components.host, !host.isEmpty else {
            return nil
        }
        let scheme: Scheme
        switch rawScheme {
        case "http":
            scheme = .http
        case "socks5",
             "socks5h",
             "socks":
            scheme = .socks5
        default:
            return nil
        }
        guard let portInt = components.port, portInt >= 1, portInt <= Int(UInt16.max) else {
            return nil
        }
        return Self(scheme: scheme, host: host, port: UInt16(portInt))
    }
}

/// Persisted Host A egress gateway configuration.
public struct EgressGatewayPolicy: Codable, Sendable, Equatable {
    public var customAllowedDomains: [String]
    public var allowAllPublicDomains: Bool
    public var upstreamMode: EgressUpstreamMode
    public var explicitUpstreamProxyURL: String
    /// Explicit user confirmation trusting a specific upstream proxy fingerprint
    /// (`scheme://host:port`) to enforce private-network boundaries when
    /// `allowAllPublicDomains` is enabled. Changing the upstream invalidates this trust.
    public var trustedUpstreamFingerprint: String?

    public init(
        customAllowedDomains: [String] = [],
        allowAllPublicDomains: Bool = false,
        upstreamMode: EgressUpstreamMode = .automatic,
        explicitUpstreamProxyURL: String = "",
        trustedUpstreamFingerprint: String? = nil
    ) {
        self.customAllowedDomains = customAllowedDomains
        self.allowAllPublicDomains = allowAllPublicDomains
        self.upstreamMode = upstreamMode
        self.explicitUpstreamProxyURL = explicitUpstreamProxyURL
        self.trustedUpstreamFingerprint = trustedUpstreamFingerprint
    }

    public var parsedExplicitUpstream: EgressUpstreamEndpoint? {
        EgressUpstreamEndpoint.parse(explicitUpstreamProxyURL)
    }
}

/// Validates target hostnames and enforces domain allowlists + SSRF/loop rules.
public enum EgressDomainValidator {
    /// Default LLM subscription & HTTPS 204 health-check domain allowlist.
    public static let presetDomainRules: [String] = [
        "chatgpt.com",
        "*.openai.com",
        "*.googleapis.com",
        "accounts.google.com",
        "oauth2.googleapis.com",
        "*.anthropic.com",
        "claude.ai",
        "www.gstatic.com",
    ]

    private static let disallowedLocalSuffixes: [String] = [
        ".local",
        ".localhost",
        ".internal",
        ".lan",
        ".home.arpa",
        ".localdomain",
    ]

    /// Normalizes and syntax-validates a DNS hostname (no ports, no brackets, no control chars).
    public static func normalizeHost(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasSuffix(".") {
            value.removeLast()
        }
        guard !value.isEmpty, value.utf8.count <= 253 else { return nil }
        guard !value.contains(":"), !value.contains("/"), !value.contains("@"), !value.contains(" ") else {
            return nil
        }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= 63 else { return nil }
            guard label.first != "-", label.last != "-" else { return nil }
            for byte in label.utf8 {
                let valid = (byte >= 0x61 && byte <= 0x7A) // a-z
                    || (byte >= 0x30 && byte <= 0x39) // 0-9
                    || byte == 0x2D // -
                guard valid else { return nil }
            }
        }
        return value
    }

    /// Normalizes a user-configured allowlist rule (`example.com` or `*.example.com`).
    public static func normalizeDomainRule(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("*.") {
            guard let suffix = normalizeHost(String(trimmed.dropFirst(2))), suffix.contains(".") else {
                return nil
            }
            return "*.\(suffix)"
        }
        guard let normalized = normalizeHost(trimmed), normalized.contains(".") else {
            return nil
        }
        return normalized
    }

    /// Returns true if `host` is an IPv4/IPv6 literal (including decimal/hex/octal IPv4 encodings).
    public static func isIPAddressLiteral(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let stripped = if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            String(trimmed.dropFirst().dropLast())
        } else {
            trimmed
        }
        var ipv4 = in_addr()
        if stripped.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return true
        }
        var ipv6 = in6_addr()
        if stripped.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return true
        }
        // Catch legacy numeric/octal/hex IPv4 forms (`0x7f000001`, `2130706433`, `127.1`).
        var atonAddr = in_addr()
        if stripped.withCString({ inet_aton($0, &atonAddr) }) != 0 {
            return true
        }
        return false
    }

    public static func isDisallowedLocalHostname(_ normalizedHost: String) -> Bool {
        if normalizedHost == "localhost" || !normalizedHost.contains(".") {
            return true
        }
        return disallowedLocalSuffixes.contains { normalizedHost.hasSuffix($0) }
    }

    public static func matchesRule(_ normalizedHost: String, rule: String) -> Bool {
        guard let cleanRule = normalizeDomainRule(rule) else { return false }
        if cleanRule.hasPrefix("*.") {
            let suffix = String(cleanRule.dropFirst(2))
            return normalizedHost == suffix || normalizedHost.hasSuffix(".\(suffix)")
        }
        return normalizedHost == cleanRule
    }

    public static func matchesAllowlist(_ normalizedHost: String, customDomains: [String]) -> Bool {
        if presetDomainRules.contains(where: { matchesRule(normalizedHost, rule: $0) }) {
            return true
        }
        return customDomains.contains(where: { matchesRule(normalizedHost, rule: $0) })
    }

    /// Validates target host/port against universal safety rules (port 443, no raw IP,
    /// no local/single-label hostnames, no Relay self-loop) and Host A's domain policy.
    ///
    /// Returns `(normalizedHost, matchedExplicitAllowlist)` so the caller knows whether
    /// an upstream proxy requires explicit trust confirmation under `allowAllPublicDomains`.
    public static func validateTarget(
        host: String,
        port: UInt16,
        policy: EgressGatewayPolicy,
        selfRelayHosts: Set<String>
    ) -> Result<(host: String, matchedAllowlist: Bool), EgressRejectReason> {
        guard port == EgressLimits.allowedPort else {
            return .failure(.portNotAllowed)
        }
        if isIPAddressLiteral(host) {
            return .failure(.ssrfBlocked)
        }
        guard let normalized = normalizeHost(host) else {
            return .failure(.domainNotAllowed)
        }
        if isIPAddressLiteral(normalized) || isDisallowedLocalHostname(normalized) {
            return .failure(.ssrfBlocked)
        }
        let normalizedRelays = Set(selfRelayHosts.compactMap(normalizeHost))
        if normalizedRelays.contains(normalized) {
            return .failure(.loopBlocked)
        }
        let inAllowlist = matchesAllowlist(normalized, customDomains: policy.customAllowedDomains)
        if !inAllowlist, !policy.allowAllPublicDomains {
            return .failure(.domainNotAllowed)
        }
        return .success((host: normalized, matchedAllowlist: inAllowlist))
    }

    /// Host B local anti-loop & basic safety check before sending `open` over Relay.
    public static func validateClientRequest(
        host: String,
        port: UInt16,
        selfRelayHosts: Set<String>
    ) -> Result<String, EgressRejectReason> {
        guard port == EgressLimits.allowedPort else {
            return .failure(.portNotAllowed)
        }
        if isIPAddressLiteral(host) {
            return .failure(.ssrfBlocked)
        }
        guard let normalized = normalizeHost(host) else {
            return .failure(.domainNotAllowed)
        }
        if isIPAddressLiteral(normalized) || isDisallowedLocalHostname(normalized) {
            return .failure(.ssrfBlocked)
        }
        let normalizedRelays = Set(selfRelayHosts.compactMap(normalizeHost))
        if normalizedRelays.contains(normalized) {
            return .failure(.loopBlocked)
        }
        return .success(normalized)
    }

    /// Extracts normalized hostname from a Relay server URL (e.g. `wss://relay.example.com/api/ws`).
    public static func hostFromURLString(_ rawURL: String) -> String? {
        guard let host = URLComponents(string: rawURL)?.host else { return nil }
        return normalizeHost(host)
    }
}

/// Validates resolved IP addresses for direct connections (blocks private, loopback,
/// link-local, CGNAT, ULA, NAT64, multicast, reserved, and Surge/Clash Fake-IP `198.18.0.0/15`).
public enum EgressIPValidator {
    public static func isPublicRoutableIPString(_ ip: String) -> Bool {
        var v4 = in_addr()
        if ip.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            return isPublicRoutableIPv4(value)
        }
        var v6 = in6_addr()
        if ip.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: &v6) { Array($0) }
            return isPublicRoutableIPv6(bytes)
        }
        return false
    }

    public static func isPublicRoutableIPv4(_ address: UInt32) -> Bool {
        let a = (address >> 24) & 0xFF
        let b = (address >> 16) & 0xFF
        let c = (address >> 8) & 0xFF

        if a == 0 {
            return false
        } // 0.0.0.0/8
        if a == 10 {
            return false
        } // 10.0.0.0/8 RFC1918
        if a == 100, b >= 64, b <= 127 {
            return false
        } // 100.64.0.0/10 CGNAT
        if a == 127 {
            return false
        } // 127.0.0.0/8 loopback
        if a == 169, b == 254 {
            return false
        } // 169.254.0.0/16 link-local
        if a == 172, b >= 16, b <= 31 {
            return false
        } // 172.16.0.0/12 RFC1918
        if a == 192, b == 0, c == 0 {
            return false
        } // 192.0.0.0/24 IETF protocol
        if a == 192, b == 0, c == 2 {
            return false
        } // 192.0.2.0/24 TEST-NET-1
        if a == 192, b == 88, c == 99 {
            return false
        } // 192.88.99.0/24 deprecated 6to4
        if a == 192, b == 168 {
            return false
        } // 192.168.0.0/16 RFC1918
        if a == 198, b == 18 || b == 19 {
            return false
        } // 198.18.0.0/15 Benchmarking / Surge Fake-IP
        if a == 198, b == 51, c == 100 {
            return false
        } // 198.51.100.0/24 TEST-NET-2
        if a == 203, b == 0, c == 113 {
            return false
        } // 203.0.113.0/24 TEST-NET-3
        if a >= 224 {
            return false
        } // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved/broadcast
        return true
    }

    public static func isPublicRoutableIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // Unwrap IPv4-mapped IPv6 (`::ffff:a.b.c.d`)
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            let v4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicRoutableIPv4(v4)
        }
        // Unwrap NAT64 well-known prefix (`64:ff9b::/96`)
        let isNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isNAT64 {
            let v4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicRoutableIPv4(v4)
        }
        // Only allow global unicast (`2000::/3`), excluding documentation (`2001:db8::/32`),
        // ORCHID (`2001:10::/28`, `2001:20::/28`), benchmarking (`2001:2::/48`), and 6to4 (`2002::/16`).
        guard (bytes[0] & 0xE0) == 0x20 else { return false }
        if bytes[0] == 0x20, bytes[1] == 0x01 {
            if bytes[2] == 0x0D, bytes[3] == 0xB8 {
                return false
            } // 2001:db8::/32
            if bytes[2] == 0x00, bytes[3] == 0x02, bytes[4] == 0x00, bytes[5] == 0x00 {
                return false
            } // 2001:2::/48
            if bytes[2] == 0x00, (bytes[3] & 0xF0) == 0x10 || (bytes[3] & 0xF0) == 0x20 {
                return false
            }
        }
        if bytes[0] == 0x20, bytes[1] == 0x02 {
            return false
        } // 2002::/16 6to4 can embed private IPv4
        return true
    }

    public static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "localhost" || lower == "::1" || lower == "[::1]" {
            return true
        }
        var v4 = in_addr()
        if lower.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            return ((UInt32(bigEndian: v4.s_addr) >> 24) & 0xFF) == 127
        }
        return false
    }
}
