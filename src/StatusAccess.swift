import Foundation
import Network

/// Who may read the call fields of `/status` (`museAudio`, `callWindow`, `call`, `sinceVoice`).
///
/// The control port listens on every network interface, so anything that can reach this Mac can
/// ask it for `/status`. The call fields say when a voice call is on and how recently a voice was
/// heard. That stays on this Mac. They are added to the reply only when all three hold:
///
///   1. the request comes from this Mac itself (a loopback address);
///   2. its Host header names this Mac (a web page that reached the port by DNS rebinding sends
///      its own site's name);
///   3. it has no Origin header (a web page fetching across sites always sends one).
///
/// Every other caller gets the reply without them, the same reply as before the fields existed.
/// Anything unclear (no Host, two Hosts, an address given as a name) counts as "not this Mac".
///
/// Kept free of sockets so it can be tested (`tests/main.swift`, run with `./test.sh`).
enum StatusAccess {
    /// `request` is the request as received: request line, headers, blank line.
    static func mayReadCallFields(remoteIsLoopback: Bool, request: String) -> Bool {
        guard remoteIsLoopback else { return false }
        let head = request.components(separatedBy: "\r\n\r\n").first ?? ""
        var hosts: [String] = []
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "origin" { return false }
            if name == "host" { hosts.append(value) }
        }
        return hosts.count == 1 && hostIsLocal(hosts[0])
    }

    /// Does a Host header value name this Mac? `127.0.0.1`, `localhost` or `[::1]`, with or without a port.
    static func hostIsLocal(_ hostHeader: String) -> Bool {
        let h = hostHeader.lowercased()
        let name: Substring
        let rest: Substring
        if h.hasPrefix("[") {
            guard let close = h.firstIndex(of: "]") else { return false }
            name = h[...close]
            rest = h[h.index(after: close)...]
        } else if let colon = h.lastIndex(of: ":") {
            name = h[..<colon]
            rest = h[colon...]
        } else {
            name = h[...]
            rest = h[h.endIndex...]
        }
        if !rest.isEmpty {
            let port = rest.dropFirst()
            guard rest.hasPrefix(":"), !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        }
        return name == "127.0.0.1" || name == "localhost" || name == "[::1]"
    }

    /// Is the other end of a connection this Mac? Only a numeric loopback address counts.
    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return isLoopback(addressBytes: Array(address.rawValue))
        case .ipv6(let address): return isLoopback(addressBytes: Array(address.rawValue))
        default: return false
        }
    }

    /// 4 bytes: 127.x.x.x. 16 bytes: ::1, or an IPv4 loopback address written as IPv6 (::ffff:127.x.x.x).
    static func isLoopback(addressBytes b: [UInt8]) -> Bool {
        if b.count == 4 { return b[0] == 127 }
        guard b.count == 16 else { return false }
        if b[0..<15].allSatisfy({ $0 == 0 }) { return b[15] == 1 }
        return b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff && b[12] == 127
    }
}
