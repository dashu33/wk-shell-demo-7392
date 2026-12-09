import Foundation
import Combine

enum ShellLoadMode: String, CaseIterable, Identifiable {
    case remoteServer = "remote"
    case localHotBundle = "local_bundle"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remoteServer:
            return "直连实时热更（推荐）"
        case .localHotBundle:
            return "本地离线包热更"
        }
    }

    var subtitle: String {
        switch self {
        case .remoteServer:
            return "直连聚合服务端，检测到服务端代码更新自动清缓存热重载"
        case .localHotBundle:
            return "下载并校验热更包到本地沙盒，启动秒开且支持一键回滚"
        }
    }
}

final class AppConfig: ObservableObject {
    static let shared = AppConfig()

    private enum Keys {
        static let serverURL = "aikf_server_url"
        static let token = "aikf_token"
        static let loadMode = "aikf_load_mode"
        static let customManifestURL = "aikf_custom_manifest_url"
        static let autoCheckUpdate = "aikf_auto_check_update"
        static let activeBundleHash = "aikf_active_bundle_hash"
        static let activeBundleVersion = "aikf_active_bundle_version"
        static let previousBundleHash = "aikf_previous_bundle_hash"
        static let previousBundleVersion = "aikf_previous_bundle_version"
        static let remoteKnownHash = "aikf_remote_known_hash"
        static let remoteKnownVersion = "aikf_remote_known_version"
        static let showFloatingButton = "aikf_show_floating_btn"
    }

    private let defaults = UserDefaults.standard

    @Published var serverURL: String {
        didSet { defaults.set(serverURL, forKey: Keys.serverURL) }
    }

    @Published var token: String {
        didSet { defaults.set(token, forKey: Keys.token) }
    }

    @Published var loadMode: ShellLoadMode {
        didSet { defaults.set(loadMode.rawValue, forKey: Keys.loadMode) }
    }

    @Published var customManifestURL: String {
        didSet { defaults.set(customManifestURL, forKey: Keys.customManifestURL) }
    }

    @Published var autoCheckUpdate: Bool {
        didSet { defaults.set(autoCheckUpdate, forKey: Keys.autoCheckUpdate) }
    }

    @Published var activeBundleHash: String {
        didSet { defaults.set(activeBundleHash, forKey: Keys.activeBundleHash) }
    }

    @Published var activeBundleVersion: String {
        didSet { defaults.set(activeBundleVersion, forKey: Keys.activeBundleVersion) }
    }

    @Published var previousBundleHash: String {
        didSet { defaults.set(previousBundleHash, forKey: Keys.previousBundleHash) }
    }

    @Published var previousBundleVersion: String {
        didSet { defaults.set(previousBundleVersion, forKey: Keys.previousBundleVersion) }
    }

    @Published var remoteKnownHash: String {
        didSet { defaults.set(remoteKnownHash, forKey: Keys.remoteKnownHash) }
    }

    @Published var remoteKnownVersion: String {
        didSet { defaults.set(remoteKnownVersion, forKey: Keys.remoteKnownVersion) }
    }

    @Published var showFloatingButton: Bool {
        didSet { defaults.set(showFloatingButton, forKey: Keys.showFloatingButton) }
    }

    var nativeVersion: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(ver) (\(build))"
    }

    var normalizedServerBaseURL: String {
        var raw = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if !raw.contains("://") {
            raw = "http://" + raw
        }
        guard var comps = URLComponents(string: raw) else {
            return raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        comps.query = nil
        comps.fragment = nil
        comps.path = ""
        if comps.port == nil && comps.scheme?.lowercased() == "http" {
            comps.port = 8780
        }
        return (comps.string ?? raw).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    var isConfigured: Bool {
        !normalizedServerBaseURL.isEmpty
    }

    var effectiveManifestURL: URL? {
        let custom = customManifestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return URL(string: custom)
        }
        let base = normalizedServerBaseURL
        guard !base.isEmpty else { return nil }
        let encodedTok = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        return URL(string: "\(base)/api/ios/manifest?t=\(encodedTok)")
    }

    func remoteEntryURL(cacheVersion: String = "") -> URL? {
        let base = normalizedServerBaseURL
        guard !base.isEmpty else { return nil }
        var comps = URLComponents(string: base)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "ios_shell", value: "1")
        ]
        let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tok.isEmpty {
            items.insert(URLQueryItem(name: "t", value: tok), at: 0)
        }
        if !cacheVersion.isEmpty {
            items.append(URLQueryItem(name: "_v", value: cacheVersion))
        }
        comps?.path = "/"
        comps?.queryItems = items
        return comps?.url
    }

    /// 支持粘贴类似 `http://192.168.1.10:8780/?t=888888` 的完整地址并自动拆出 URL 与 Token
    func applyPastedAddress(_ rawInput: String) {
        var raw = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if !raw.contains("://") {
            raw = "http://" + raw
        }
        if let comps = URLComponents(string: raw) {
            if let t = comps.queryItems?.first(where: { $0.name == "t" })?.value, !t.isEmpty {
                self.token = t
            }
            var baseComps = comps
            baseComps.query = nil
            baseComps.fragment = nil
            baseComps.path = ""
            if baseComps.port == nil && baseComps.scheme?.lowercased() == "http" {
                baseComps.port = 8780
            }
            self.serverURL = (baseComps.string ?? raw).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            self.serverURL = raw
        }
    }

    private init() {
        self.serverURL = defaults.string(forKey: Keys.serverURL) ?? ""
        self.token = defaults.string(forKey: Keys.token) ?? "888888"
        let modeRaw = defaults.string(forKey: Keys.loadMode) ?? ShellLoadMode.remoteServer.rawValue
        self.loadMode = ShellLoadMode(rawValue: modeRaw) ?? .remoteServer
        self.customManifestURL = defaults.string(forKey: Keys.customManifestURL) ?? ""
        self.autoCheckUpdate = defaults.object(forKey: Keys.autoCheckUpdate) == nil
            ? true
            : defaults.bool(forKey: Keys.autoCheckUpdate)
        self.activeBundleHash = defaults.string(forKey: Keys.activeBundleHash) ?? ""
        self.activeBundleVersion = defaults.string(forKey: Keys.activeBundleVersion) ?? ""
        self.previousBundleHash = defaults.string(forKey: Keys.previousBundleHash) ?? ""
        self.previousBundleVersion = defaults.string(forKey: Keys.previousBundleVersion) ?? ""
        self.remoteKnownHash = defaults.string(forKey: Keys.remoteKnownHash) ?? ""
        self.remoteKnownVersion = defaults.string(forKey: Keys.remoteKnownVersion) ?? ""
        self.showFloatingButton = defaults.object(forKey: Keys.showFloatingButton) == nil
            ? false
            : defaults.bool(forKey: Keys.showFloatingButton)
    }
}
