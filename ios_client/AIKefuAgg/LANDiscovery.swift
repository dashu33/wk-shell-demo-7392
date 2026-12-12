import Foundation
import Darwin

struct DiscoveredHost: Identifiable, Hashable {
    let id: String
    let ip: String
    let port: Int
    let platform: String
    let hostname: String
    let url: String
    let authOK: Bool
    let hasQN: Bool
    let hasPDD: Bool

    var displayTitle: String {
        switch platform {
        case "agg":
            return "聚合客户端 (\(hostname))"
        case "qn":
            return "千牛工作台 (\(hostname))"
        case "pdd":
            return "拼多多工作台 (\(hostname))"
        default:
            return "\(platform) (\(hostname))"
        }
    }
}

@MainActor
final class LANDiscovery: ObservableObject {
    @Published var isScanning = false
    @Published var hosts: [DiscoveredHost] = []
    @Published var statusText = ""

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.35
        cfg.timeoutIntervalForResource = 0.45
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }()

    func scan(token: String) async {
        guard !isScanning else { return }
        isScanning = true
        hosts = []
        defer { isScanning = false }

        guard !Task.isCancelled else { return }

        guard let localIP = Self.wifiIPv4Address() else {
            statusText = "未检测到 Wi-Fi 局域网 IP，请先连接与电脑相同的 Wi-Fi"
            return
        }
        let parts = localIP.split(separator: ".")
        guard parts.count == 4 else {
            statusText = "无效本机 IP：\(localIP)"
            return
        }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        statusText = "正在快速扫描 \(prefix).1 ~ 254 ..."

        let ports = [8780, 8790, 8760]
        var targets: [(String, Int)] = []
        targets.reserveCapacity(254 * ports.count)
        for p in ports {
            for hostIdx in 1...254 {
                targets.append(("\(prefix).\(hostIdx)", p))
            }
        }

        let found = await withTaskGroup(of: DiscoveredHost?.self, returning: [DiscoveredHost].self) { group in
            var results: [DiscoveredHost] = []
            var iterator = targets.makeIterator()
            let maxConcurrency = 128

            for _ in 0..<maxConcurrency {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return results
                }
                if let next = iterator.next() {
                    group.addTask { [session] in
                        await Self.probe(session: session, ip: next.0, port: next.1, token: token)
                    }
                }
            }

            while let hit = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let h = hit {
                    results.append(h)
                }
                if let next = iterator.next() {
                    group.addTask { [session] in
                        await Self.probe(session: session, ip: next.0, port: next.1, token: token)
                    }
                }
            }
            return results
        }

        if Task.isCancelled {
            statusText = "局域网扫描已取消"
            return
        }

        let sorted = found.sorted { a, b in
            let rankA = (a.platform == "agg" ? 0 : (a.platform == "qn" ? 1 : 2))
            let rankB = (b.platform == "agg" ? 0 : (b.platform == "qn" ? 1 : 2))
            if rankA != rankB { return rankA < rankB }
            return a.ip < b.ip
        }
        self.hosts = sorted
        if sorted.isEmpty {
            statusText = "未扫描到运行中的聚合端 (:8780) 或值守主机 (:8790/:8760)"
        } else {
            statusText = "发现 \(sorted.count) 个可用服务，点击即可一键填入"
        }
    }

    private static func probe(session: URLSession, ip: String, port: Int, token: String) async -> DiscoveredHost? {
        guard !Task.isCancelled else { return nil }
        let encTok = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        guard let url = URL(string: "http://\(ip):\(port)/api/node_info?t=\(encTok)") else { return nil }
        do {
            var req = URLRequest(url: url)
            if !token.isEmpty {
                req.setValue(token, forHTTPHeaderField: "X-Token")
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true,
                  let plat = obj["platform"] as? String else {
                return nil
            }
            let host = (obj["hostname"] as? String) ?? ip
            let authOK = (obj["auth_ok"] as? Bool) ?? true
            let hasQN = (obj["has_qn"] as? Bool) ?? (plat == "qn")
            let hasPDD = (obj["has_pdd"] as? Bool) ?? (plat == "pdd")
            return DiscoveredHost(
                id: "\(plat)_\(ip)_\(port)",
                ip: ip,
                port: port,
                platform: plat,
                hostname: host,
                url: "http://\(ip):\(port)",
                authOK: authOK,
                hasQN: hasQN,
                hasPDD: hasPDD
            )
        } catch {
            return nil
        }
    }

    private static func isPrivateLANIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    static func wifiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let iface = current.pointee
            if let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                let isLANInterface = (name == "en0") || name.hasPrefix("en") || name.hasPrefix("bridge")
                if isLANInterface {
                    var addr = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &addr, socklen_t(addr.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: addr)
                        if isPrivateLANIPv4(ip) {
                            if name == "en0" {
                                return ip
                            }
                            if fallback == nil {
                                fallback = ip
                            }
                        }
                    }
                }
            }
            ptr = iface.ifa_next
        }
        return fallback
    }
}
