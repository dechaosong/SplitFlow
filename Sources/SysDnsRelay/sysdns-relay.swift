import Darwin
import Dispatch
import Foundation
import SystemConfiguration

struct UpstreamServer: Hashable {
    let host: String
    let port: UInt16
}

final class UpstreamResolverCache {
    private let lock = NSLock()
    private var cached: [UpstreamServer] = []
    private var lastRefresh: TimeInterval = 0
    private let ttl: TimeInterval = 3.0
    private let listenPort: UInt16

    init(listenPort: UInt16) {
        self.listenPort = listenPort
    }

    func upstreams() -> [UpstreamServer] {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        if now - lastRefresh < ttl && !cached.isEmpty {
            let result = cached
            lock.unlock()
            return result
        }
        lock.unlock()

        let fresh = fetchFromSystemConfiguration()
        lock.lock()
        cached = fresh
        lastRefresh = now
        lock.unlock()
        return fresh
    }

    private func isValidIP(_ ip: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 { return true }
        let base = ip.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ip
        var v6 = in6_addr()
        return inet_pton(AF_INET6, base, &v6) == 1
    }

    private func fetchFromSystemConfiguration() -> [UpstreamServer] {
        var ordered: [UpstreamServer] = []
        var seen = Set<UpstreamServer>()

        func appendUnique(_ rawHost: String, port: UInt16 = 53, interfaceScope: String? = nil) {
            var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { return }
            if host.lowercased().hasPrefix("fe80:") && !host.contains("%"), let iface = interfaceScope, !iface.isEmpty {
                host = "\(host)%\(iface)"
            }
            guard isValidIP(host) else { return }
            if (host == "127.0.0.1" || host == "::1") && port == listenPort { return }
            let item = UpstreamServer(host: host, port: port)
            guard !seen.contains(item) else { return }
            seen.insert(item)
            ordered.append(item)
        }

        if let store = SCDynamicStoreCreate(nil, "sysdns-relay" as CFString, nil, nil) {
            let primaryIface = (SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any])?["PrimaryInterface"] as? String
            let primaryService = (SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any])?["PrimaryService"] as? String

            // 1. Highest priority: Global DNS (e.g., local VPN DNS proxy on 127.0.0.1:53)
            if let globalDNS = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
               let addrs = globalDNS["ServerAddresses"] as? [String] {
                let portVal = (globalDNS["ServerPort"] as? Int).map { UInt16(clamping: $0) } ?? 53
                let port: UInt16 = portVal == 0 ? 53 : portVal
                for a in addrs { appendUnique(a, port: port, interfaceScope: primaryIface) }
            }

            // 2. Primary network service DNS (IPv4 first, then IPv6)
            if let svc = primaryService,
               let primaryDNS = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(svc)/DNS" as CFString) as? [String: Any],
               let addrs = primaryDNS["ServerAddresses"] as? [String] {
                for a in addrs where a != "127.0.0.1" && !a.contains(":") { appendUnique(a, port: 53) }
                for a in addrs where a != "::1" && a.contains(":") { appendUnique(a, port: 53, interfaceScope: primaryIface) }
            }

            // 3. Other active service DNS entries
            if let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/DNS" as CFString) as? [String] {
                for key in keys {
                    if let dnsDict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                       let addrs = dnsDict["ServerAddresses"] as? [String] {
                        for a in addrs where a != "127.0.0.1" && a != "::1" {
                            appendUnique(a, port: 53, interfaceScope: primaryIface)
                        }
                    }
                }
            }
        }

        // 4. Safe public fallback if system store temporarily has no DNS
        if ordered.isEmpty {
            appendUnique("223.5.5.5", port: 53)
            appendUnique("119.29.29.29", port: 53)
        }
        return ordered
    }
}

func queryUDPUpstream(server: UpstreamServer, query: [UInt8], timeoutMs: Int32) -> [UInt8]? {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_DGRAM
    hints.ai_flags = AI_NUMERICHOST

    var resList: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(server.host, "\(server.port)", &hints, &resList) == 0, let ai = resList else {
        return nil
    }
    defer { freeaddrinfo(resList) }

    let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { return nil }

    let sent = query.withUnsafeBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return send(fd, base, query.count, 0)
    }
    guard sent == query.count else { return nil }

    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    let pollRes = poll(&pfd, 1, timeoutMs)
    guard pollRes > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return nil }

    var buf = [UInt8](repeating: 0, count: 4096)
    let received = recv(fd, &buf, buf.count, 0)
    guard received >= 12 else { return nil }
    guard buf[0] == query[0] && buf[1] == query[1] else { return nil }
    return Array(buf.prefix(received))
}

func runRelay(listenPort: UInt16) -> Never {
    let listenFD = socket(AF_INET, SOCK_DGRAM, 0)
    guard listenFD >= 0 else {
        fputs("sysdns-relay: failed to create socket\n", stderr)
        exit(1)
    }

    var reuse: Int32 = 1
    setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var bindAddr = sockaddr_in()
    bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    bindAddr.sin_family = sa_family_t(AF_INET)
    bindAddr.sin_port = listenPort.bigEndian
    inet_pton(AF_INET, "127.0.0.1", &bindAddr.sin_addr)

    let bindRes = withUnsafePointer(to: &bindAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindRes == 0 else {
        fputs("sysdns-relay: failed to bind 127.0.0.1:\(listenPort): \(String(cString: strerror(errno)))\n", stderr)
        exit(1)
    }

    let cache = UpstreamResolverCache(listenPort: listenPort)
    let workerQueue = DispatchQueue(label: "local.sing-box.sysdns-relay", attributes: .concurrent)
    var recvBuf = [UInt8](repeating: 0, count: 4096)

    while true {
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &clientAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(listenFD, &recvBuf, recvBuf.count, 0, $0, &clientLen)
            }
        }
        guard n >= 12 else { continue }
        let query = Array(recvBuf.prefix(n))
        let targetAddr = clientAddr

        workerQueue.async {
            let upstreams = cache.upstreams()
            var response: [UInt8]? = nil
            for (idx, server) in upstreams.enumerated() {
                let isLoopback = (server.host == "127.0.0.1" || server.host == "::1")
                let timeout: Int32 = (isLoopback && upstreams.count > 1) ? 400 : (idx == 0 ? 1500 : 2000)
                if let resp = queryUDPUpstream(server: server, query: query, timeoutMs: timeout) {
                    response = resp
                    break
                }
            }
            guard let reply = response else { return }
            var dst = targetAddr
            reply.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(listenFD, base, reply.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }
}

let portArg = CommandLine.arguments.count > 1 ? UInt16(CommandLine.arguments[1]) : nil
runRelay(listenPort: portArg ?? 17853)
