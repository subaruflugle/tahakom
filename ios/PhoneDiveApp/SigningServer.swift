import Darwin
import Foundation

/// Where this network sends Apple's signing server. A DNS filter often answers with an address that is not
/// on the internet, and then the connection is refused at once. The address itself is never kept.
enum SigningServer {
    enum Lookup: String, Sendable {
        case dnsPublic = "dns-public", dnsPrivate = "dns-private", dnsFailed = "dns-failed", dnsSlow = "dns-slow"
    }

    static let host = "gs.apple.com"

    /// The error message waits for this, so a silent DNS server must not hold it.
    static func lookup() async -> Lookup {
        let (answers, reply) = AsyncStream.makeStream(of: Lookup.self)
        Thread.detachNewThread { reply.yield(classify(addresses())) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { reply.yield(.dnsSlow) }
        for await answer in answers { return answer }
        return .dnsSlow
    }

    static func classify(_ addresses: [[UInt8]]) -> Lookup {
        guard !addresses.isEmpty else { return .dnsFailed }
        return addresses.contains(where: isPublic) ? .dnsPublic : .dnsPrivate
    }

    static func isPublic(_ address: [UInt8]) -> Bool {
        if address.count == 16 {
            if address.prefix(10).allSatisfy({ $0 == 0 }), address[10] == 0xff, address[11] == 0xff {
                return isPublic(Array(address.suffix(4)))
            }
            // `::`, `::1`, unique local and link-local.
            if address.prefix(15).allSatisfy({ $0 == 0 }) { return false }
            return address[0] & 0xfe != 0xfc && !(address[0] == 0xfe && address[1] & 0xc0 == 0x80)
        }
        guard address.count == 4 else { return false }
        switch (address[0], address[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168): return false
        case (172, 16...31), (100, 64...127): return false
        // A VPN app that answers DNS itself uses 198.18.0.0/15.
        case (198, 18...19): return false
        default: return address[0] < 224
        }
    }

    private static func addresses() -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var first: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &first) == 0, let first else { return [] }
        defer { freeaddrinfo(first) }
        return sequence(first: first, next: { $0.pointee.ai_next }).compactMap { item in
            guard let address = item.pointee.ai_addr else { return nil }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                var ip = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self).sin_addr
                return withUnsafeBytes(of: &ip) { Array($0) }
            case AF_INET6:
                var ip = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in6.self).sin6_addr
                return withUnsafeBytes(of: &ip) { Array($0) }
            default: return nil
            }
        }
    }
}
