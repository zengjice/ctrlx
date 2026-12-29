import CFNetwork
import CtrlxNetworking
import Darwin
import Foundation

/// Outcome of resolving how Host A should reach a validated target domain.
public enum EgressResolvedRoute: Sendable, Equatable {
    case direct
    case upstreamProxy(EgressUpstreamEndpoint)
    case rejected(EgressRejectReason)
}

/// Resolves macOS system proxy policy per target URL (`CFNetworkCopyProxiesForURL`)
/// and performs validated direct DNS resolution rejecting private IPs and Surge Fake-IPs.
public enum EgressSystemProxyResolver {
    /// Resolves the outbound route for `(host, port)` given Host A's configured upstream mode
    /// and local egress listening ports (to prevent recursive self-proxy loops).
    public static func resolveRoute(
        host: String,
        port: UInt16,
        policy: EgressGatewayPolicy,
        localEgressPorts: Set<UInt16>
    ) -> EgressResolvedRoute {
        switch policy.upstreamMode {
        case .direct:
            return .direct

        case .explicitProxy:
            guard let endpoint = policy.parsedExplicitUpstream else {
                return .rejected(.dialFailed)
            }
            if isSelfEgressLoop(endpoint: endpoint, localEgressPorts: localEgressPorts) {
                return .rejected(.loopBlocked)
            }
            return .upstreamProxy(endpoint)

        case .automatic:
            guard let url = URL(string: "https://\(host):\(port)") else {
                return .rejected(.domainNotAllowed)
            }
            guard let rawSettings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
                return .rejected(.dialFailed)
            }
            let rawProxies = CFNetworkCopyProxiesForURL(url as CFURL, rawSettings).takeRetainedValue()
            guard let entries = rawProxies as? [[String: Any]] else {
                return .rejected(.dialFailed)
            }
            return resolveProxyEntries(entries, localEgressPorts: localEgressPorts)
        }
    }

    /// Pure parser over `CFNetworkCopyProxiesForURL` proxy dictionaries (directly unit-testable).
    /// Respects proxy priority order strictly and fails closed on PAC or unparseable policies
    /// instead of silently falling through to `.direct`.
    public static func resolveProxyEntries(
        _ entries: [[String: Any]],
        localEgressPorts: Set<UInt16>
    ) -> EgressResolvedRoute {
        guard !entries.isEmpty else { return .rejected(.dialFailed) }

        for entry in entries {
            guard let proxyType = entry[kCFProxyTypeKey as String] as? String else {
                return .rejected(.dialFailed)
            }
            if proxyType == (kCFProxyTypeNone as String) {
                return .direct
            }
            if
                proxyType == (kCFProxyTypeAutoConfigurationURL as String)
                || proxyType == (kCFProxyTypeAutoConfigurationJavaScript as String) {
                // Fail closed immediately on prioritized PAC rather than falling through
                // to any trailing kCFProxyTypeNone fallback entry.
                return .rejected(.pacUnsupported)
            }
            let scheme: EgressUpstreamEndpoint.Scheme?
            if proxyType == (kCFProxyTypeHTTPS as String) || proxyType == (kCFProxyTypeHTTP as String) {
                scheme = .http
            } else if proxyType == (kCFProxyTypeSOCKS as String) {
                scheme = .socks5
            } else {
                scheme = nil
            }
            guard
                let scheme,
                let rawHost = entry[kCFProxyHostNameKey as String] as? String,
                !rawHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let portNumber = entry[kCFProxyPortNumberKey as String] as? NSNumber,
                portNumber.intValue >= 1,
                portNumber.intValue <= Int(UInt16.max)
            else {
                return .rejected(.dialFailed)
            }
            let endpoint = EgressUpstreamEndpoint(
                scheme: scheme,
                host: rawHost.trimmingCharacters(in: .whitespacesAndNewlines),
                port: UInt16(portNumber.intValue)
            )
            if isSelfEgressLoop(endpoint: endpoint, localEgressPorts: localEgressPorts) {
                return .rejected(.loopBlocked)
            }
            return .upstreamProxy(endpoint)
        }

        return .rejected(.dialFailed)
    }

    /// Returns the currently detected system proxy fingerprint for a sample public HTTPS URL,
    /// used by Host A Settings UI to show what automatic upstream will be trusted.
    public static func detectAutomaticUpstream(localEgressPorts: Set<UInt16>) -> EgressResolvedRoute {
        resolveRoute(
            host: "www.googleapis.com",
            port: EgressLimits.allowedPort,
            policy: EgressGatewayPolicy(upstreamMode: .automatic),
            localEgressPorts: localEgressPorts
        )
    }

    public static func isSelfEgressLoop(
        endpoint: EgressUpstreamEndpoint,
        localEgressPorts: Set<UInt16>
    ) -> Bool {
        EgressIPValidator.isLoopbackHost(endpoint.host) && localEgressPorts.contains(endpoint.port)
    }

    /// Resolves `host` via `getaddrinfo` and verifies EVERY returned IP is globally routable
    /// (rejecting private, loopback, link-local, CGNAT, ULA, and Surge Fake-IP `198.18.0.0/15`).
    public static func resolveValidatedPublicIPs(
        host: String,
        port: UInt16
    ) -> Result<[String], EgressRejectReason> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var resultPointer: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, "\(port)", &hints, &resultPointer)
        guard status == 0, let first = resultPointer else {
            return .failure(.dialFailed)
        }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let sa = current.pointee.ai_addr {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let rc = getnameinfo(
                    sa,
                    current.pointee.ai_addrlen,
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if rc == 0 {
                    let length = hostBuffer.firstIndex(of: 0) ?? hostBuffer.count
                    let ip = String(decoding: hostBuffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !addresses.contains(ip) {
                        addresses.append(ip)
                    }
                }
            }
            cursor = current.pointee.ai_next
        }

        guard !addresses.isEmpty else {
            return .failure(.dialFailed)
        }
        // Fail closed if ANY resolved record is non-public or a Fake-IP.
        guard addresses.allSatisfy(EgressIPValidator.isPublicRoutableIPString) else {
            return .failure(.ssrfBlocked)
        }
        return .success(addresses)
    }
}
