import Foundation
import CryptoKit
import WebKit

struct HotUpdateManifest: Codable {
    let ok: Bool?
    let platform: String?
    let version: String
    let bundleHash: String
    let sha256: String?
    let bundleURL: String
    let entry: String?
    let minNativeVersion: String?
    let sizeBytes: Int?
    let changelog: String?
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case ok, platform, version, sha256, entry, changelog
        case bundleHash = "bundle_hash"
        case bundleURL = "bundle_url"
        case minNativeVersion = "min_native_version"
        case sizeBytes = "size_bytes"
        case updatedAt = "updated_at"
    }
}

enum HotUpdateStatus: Equatable {
    case idle
    case checking
    case upToDate(version: String)
    case available(version: String, changelog: String)
    case downloading
    case applied(version: String)
    case failed(message: String)
}

@MainActor
final class HotUpdateManager: ObservableObject {
    static let shared = HotUpdateManager()

    @Published var status: HotUpdateStatus = .idle
    @Published var latestManifest: HotUpdateManifest?
    @Published var lastCheckedAt: Date?
    @Published var bannerMessage: String?

    private let fm = FileManager.default
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 25
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    private var bundlesRootDir: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("HotBundles", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static func isValidBundleHash(_ hash: String) -> Bool {
        guard hash.count >= 6 && hash.count <= 64 else { return false }
        return hash.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }
    }

    private static func isValidSha256Hex(_ hex: String) -> Bool {
        guard hex.count == 64 else { return false }
        return hex.allSatisfy { ch in
            ch.isASCII && (ch.isNumber || ("a"..."f").contains(ch) || ("A"..."F").contains(ch))
        }
    }

    private static func isNativeVersionCompatible(minRequired: String?) -> Bool {
        guard let rawReq = minRequired?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawReq.isEmpty else {
            return true
        }
        let curRaw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reqParts = rawReq.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let curParts = curRaw.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let count = max(reqParts.count, curParts.count)
        for i in 0..<count {
            let c = i < curParts.count ? curParts[i] : 0
            let r = i < reqParts.count ? reqParts[i] : 0
            if c > r { return true }
            if c < r { return false }
        }
        return true
    }

    func localBundleHTMLURL(for hash: String) -> URL? {
        guard Self.isValidBundleHash(hash) else { return nil }
        let rootPath = bundlesRootDir.standardizedFileURL.path
        let file = bundlesRootDir
            .appendingPathComponent(hash, isDirectory: true)
            .appendingPathComponent("index.html")
            .standardizedFileURL
        guard file.path.hasPrefix(rootPath + "/") else { return nil }
        return fm.fileExists(atPath: file.path) ? file : nil
    }

    func activeLocalHTMLContent(config: AppConfig) -> String? {
        guard let url = localBundleHTMLURL(for: config.activeBundleHash) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func hasRollbackTarget(config: AppConfig) -> Bool {
        localBundleHTMLURL(for: config.previousBundleHash) != nil
    }

    func checkForUpdate(config: AppConfig, autoApply: Bool = false) async -> Bool {
        guard let manifestURL = config.effectiveManifestURL else {
            status = .failed(message: "尚未配置聚合服务端地址")
            return false
        }
        status = .checking
        do {
            var req = URLRequest(url: manifestURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            if !config.token.isEmpty {
                req.setValue(config.token, forHTTPHeaderField: "X-Token")
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                status = .failed(message: "无效服务端响应")
                return false
            }
            if http.statusCode == 401 {
                status = .failed(message: "Token 鉴权失败 (401)，请核对访问令牌")
                return false
            }
            guard (200...299).contains(http.statusCode) else {
                status = .failed(message: "检查更新失败 (HTTP \(http.statusCode))")
                return false
            }
            let manifest = try JSONDecoder().decode(HotUpdateManifest.self, from: data)
            guard Self.isValidBundleHash(manifest.bundleHash) else {
                status = .failed(message: "热更清单 bundle_hash 非法，已拒绝加载")
                return false
            }
            guard Self.isNativeVersionCompatible(minRequired: manifest.minNativeVersion) else {
                let reqVer = manifest.minNativeVersion ?? "未知"
                status = .failed(message: "当前原生壳版本过低，请先更新 IPA 至 v\(reqVer)+")
                return false
            }
            self.latestManifest = manifest
            self.lastCheckedAt = Date()

            let currentHash = (config.loadMode == .localHotBundle)
                ? config.activeBundleHash
                : config.remoteKnownHash

            let needsUpdate: Bool
            if config.loadMode == .localHotBundle {
                needsUpdate = (manifest.bundleHash != currentHash) || (localBundleHTMLURL(for: manifest.bundleHash) == nil)
            } else {
                needsUpdate = !currentHash.isEmpty && (manifest.bundleHash != currentHash)
            }

            if config.loadMode == .remoteServer && currentHash.isEmpty {
                config.remoteKnownHash = manifest.bundleHash
                config.remoteKnownVersion = manifest.version
                status = .upToDate(version: manifest.version)
                return false
            }

            if needsUpdate {
                status = .available(version: manifest.version, changelog: manifest.changelog ?? "")
                if autoApply {
                    return await applyUpdate(manifest: manifest, config: config)
                }
                return true
            } else {
                status = .upToDate(version: manifest.version)
                return false
            }
        } catch {
            status = .failed(message: "连接更新源失败：\(error.localizedDescription)")
            return false
        }
    }

    func applyUpdate(manifest: HotUpdateManifest, config: AppConfig) async -> Bool {
        guard Self.isValidBundleHash(manifest.bundleHash) else {
            status = .failed(message: "热更包哈希标识非法，已中止更新")
            return false
        }
        guard Self.isNativeVersionCompatible(minRequired: manifest.minNativeVersion) else {
            let reqVer = manifest.minNativeVersion ?? "未知"
            status = .failed(message: "当前原生壳版本过低，需升级至 v\(reqVer)+")
            return false
        }
        if config.loadMode == .remoteServer {
            await clearWebCache()
            config.remoteKnownHash = manifest.bundleHash
            config.remoteKnownVersion = manifest.version
            status = .applied(version: manifest.version)
            showBanner("已热更新至 \(manifest.version)")
            return true
        }

        // 本地离线包模式：下载 -> SHA-256 校验 -> 原子写入 -> 保留上一版支持回滚
        status = .downloading
        guard let downloadURL = resolveBundleURL(manifest.bundleURL, config: config) else {
            status = .failed(message: "更新包下载地址无效")
            return false
        }

        do {
            var req = URLRequest(url: downloadURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            if !config.token.isEmpty {
                req.setValue(config.token, forHTTPHeaderField: "X-Token")
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                status = .failed(message: "下载热更包失败")
                return false
            }
            guard data.count > 256,
                  let htmlText = String(data: data, encoding: .utf8),
                  htmlText.lowercased().contains("<html") else {
                status = .failed(message: "热更包内容异常，已拒绝覆盖")
                return false
            }

            guard let rawExpectedSha = manifest.sha256?.trimmingCharacters(in: .whitespacesAndNewlines),
                  Self.isValidSha256Hex(rawExpectedSha) else {
                status = .failed(message: "热更清单缺少有效 SHA-256 校验值，已中止更新")
                return false
            }
            let actualSha = sha256Hex(data)
            if actualSha.lowercased() != rawExpectedSha.lowercased() {
                status = .failed(message: "SHA-256 完整性校验失败，已中止更新")
                return false
            }

            let targetDir = bundlesRootDir.appendingPathComponent(manifest.bundleHash, isDirectory: true)
            let tmpDir = bundlesRootDir.appendingPathComponent("tmp_\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let tmpFile = tmpDir.appendingPathComponent("index.html")
            try data.write(to: tmpFile, options: .atomic)

            if fm.fileExists(atPath: targetDir.path) {
                try? fm.removeItem(at: targetDir)
            }
            try fm.moveItem(at: tmpDir, to: targetDir)

            // 记录上一版本以便失败自动回滚或用户手动一键回滚
            if !config.activeBundleHash.isEmpty && config.activeBundleHash != manifest.bundleHash {
                config.previousBundleHash = config.activeBundleHash
                config.previousBundleVersion = config.activeBundleVersion
            }
            config.activeBundleHash = manifest.bundleHash
            config.activeBundleVersion = manifest.version
            config.remoteKnownHash = manifest.bundleHash
            config.remoteKnownVersion = manifest.version

            pruneOldBundles(keep: Set([config.activeBundleHash, config.previousBundleHash]))
            await clearWebCache()
            status = .applied(version: manifest.version)
            showBanner("热更新成功：\(manifest.version)")
            return true
        } catch {
            status = .failed(message: "安装热更包失败：\(error.localizedDescription)")
            return false
        }
    }

    func rollbackToPrevious(config: AppConfig) -> Bool {
        guard !config.previousBundleHash.isEmpty,
              localBundleHTMLURL(for: config.previousBundleHash) != nil else {
            return false
        }
        let prevHash = config.previousBundleHash
        let prevVer = config.previousBundleVersion
        config.previousBundleHash = config.activeBundleHash
        config.previousBundleVersion = config.activeBundleVersion
        config.activeBundleHash = prevHash
        config.activeBundleVersion = prevVer
        status = .applied(version: prevVer.isEmpty ? prevHash : prevVer)
        showBanner("已回滚到上一版本 \(prevVer)")
        return true
    }

    func clearWebCache() async {
        let store = WKWebsiteDataStore.default()
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeOfflineWebApplicationCache
        ]
        await withCheckedContinuation { cont in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                cont.resume()
            }
        }
    }

    private func resolveBundleURL(_ raw: String, config: AppConfig) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var full: String
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            full = trimmed
        } else {
            let base = config.normalizedServerBaseURL
            guard !base.isEmpty else { return nil }
            let path = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
            full = base + path
        }
        guard var comps = URLComponents(string: full) else { return nil }
        var q = comps.queryItems ?? []
        if !config.token.isEmpty && !q.contains(where: { $0.name == "t" }) {
            q.append(URLQueryItem(name: "t", value: config.token))
        }
        comps.queryItems = q
        return comps.url
    }

    private func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func pruneOldBundles(keep: Set<String>) {
        guard let items = try? fm.contentsOfDirectory(at: bundlesRootDir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent
            if !keep.contains(name) {
                try? fm.removeItem(at: item)
            }
        }
    }

    private func showBanner(_ msg: String) {
        bannerMessage = msg
        Task {
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            if self.bannerMessage == msg {
                self.bannerMessage = nil
            }
        }
    }
}
