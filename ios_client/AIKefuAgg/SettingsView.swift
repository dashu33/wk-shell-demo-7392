import SwiftUI

struct SettingsView: View {
    @ObservedObject var config: AppConfig
    @ObservedObject var updater: HotUpdateManager
    @StateObject private var scanner = LANDiscovery()

    let onApplyAndReload: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var draftURL: String = ""
    @State private var draftToken: String = ""
    @State private var draftManifestURL: String = ""
    @State private var toastMsg: String?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("聚合服务端连接"), footer: Text("填写电脑端「聚合客户端」的局域网或公网地址（如 http://192.168.1.10:8780），也可以直接粘贴带 ?t= 的完整手机访问链接。")) {
                    TextField("服务端地址 (如 192.168.1.10:8780)", text: $draftURL)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    TextField("访问 Token (默认 888888)", text: $draftToken)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    Button {
                        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                            config.applyPastedAddress(pasted)
                            draftURL = config.serverURL
                            draftToken = config.token
                            showToast("已从剪贴板解析地址与 Token")
                        } else {
                            showToast("剪贴板为空")
                        }
                    } label: {
                        Label("从剪贴板粘贴手机访问链接", systemImage: "doc.on.clipboard")
                    }

                    Button {
                        Task {
                            await scanner.scan(token: draftToken.isEmpty ? "888888" : draftToken)
                        }
                    } label: {
                        HStack {
                            Label(scanner.isScanning ? "正在扫描局域网..." : "自动扫描局域网聚合服务端", systemImage: "dot.radiowaves.left.and.right")
                            Spacer()
                            if scanner.isScanning {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(scanner.isScanning)

                    if !scanner.statusText.isEmpty {
                        Text(scanner.statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    ForEach(scanner.hosts) { host in
                        Button {
                            draftURL = host.url
                            showToast("已填入 \(host.url)")
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.displayTitle)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.primary)
                                    Text(host.url)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Text(host.platform == "agg" ? "推荐" : host.platform.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(host.platform == "agg" ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15))
                                    .foregroundColor(host.platform == "agg" ? .blue : .secondary)
                                    .cornerRadius(4)
                            }
                        }
                    }
                }

                Section(header: Text("热更新模式与版本中心"), footer: Text("无需重新签名安装 IPA：服务端更新前端代码后，本客户端可一键热更新并即时生效。")) {
                    Picker("加载模式", selection: $config.loadMode) {
                        ForEach(ShellLoadMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Text(config.loadMode.subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Toggle("启动 / 切回前台自动检查热更新", isOn: $config.autoCheckUpdate)
                    Toggle("显示悬浮壳设置按钮（亦支持页面顶部 📱 按钮）", isOn: $config.showFloatingButton)

                    HStack {
                        Text("原生壳版本")
                        Spacer()
                        Text(config.nativeVersion)
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("当前热更包")
                        Spacer()
                        let curVer = config.loadMode == .localHotBundle ? config.activeBundleVersion : config.remoteKnownVersion
                        let curHash = config.loadMode == .localHotBundle ? config.activeBundleHash : config.remoteKnownHash
                        Text(curVer.isEmpty ? "跟随服务端" : "\(curVer) (\(curHash.prefix(6)))")
                            .foregroundColor(.secondary)
                            .font(.footnote)
                    }

                    statusRow

                    Button {
                        saveDrafts()
                        Task {
                            let updated = await updater.checkForUpdate(config: config, autoApply: true)
                            if updated {
                                onApplyAndReload()
                                showToast("热更新已生效")
                            }
                        }
                    } label: {
                        HStack {
                            Label("立即检查并热更新", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                            Spacer()
                            if updater.status == .checking || updater.status == .downloading {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(updater.status == .checking || updater.status == .downloading)

                    if config.loadMode == .localHotBundle && updater.hasRollbackTarget(config: config) {
                        Button(role: .destructive) {
                            if updater.rollbackToPrevious(config: config) {
                                onApplyAndReload()
                                showToast("已回滚至上一版本")
                            }
                        } label: {
                            Label("回滚上一热更版本 (\(config.previousBundleVersion))", systemImage: "arrow.uturn.backward.circle")
                        }
                    }

                    Button {
                        Task {
                            await updater.clearWebCache()
                            onApplyAndReload()
                            showToast("已清除 WebView 缓存并重新加载")
                        }
                    } label: {
                        Label("清除缓存并强制重载", systemImage: "trash")
                    }
                }

                Section(header: Text("高级：自定义热更新源（可选）"), footer: Text("留空默认自动请求 <聚合服务端>/api/ios/manifest；也可填写公网 NAS / CDN / GitHub Raw 的 manifest.json 地址实现独立分发。")) {
                    TextField("自定义 Manifest JSON URL（留空默认服务端）", text: $draftManifestURL)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
            }
            .navigationTitle("iOS 壳设置与热更新")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并连接") {
                        saveDrafts()
                        onApplyAndReload()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                }
            }
            .overlay(alignment: .bottom) {
                if let msg = toastMsg {
                    Text(msg)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.82))
                        .cornerRadius(18)
                        .padding(.bottom, 18)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            draftURL = config.serverURL
            draftToken = config.token
            draftManifestURL = config.customManifestURL
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch updater.status {
        case .idle:
            EmptyView()
        case .checking:
            Text("正在检查远程热更版本...")
                .font(.caption)
                .foregroundColor(.blue)
        case .downloading:
            Text("正在下载并校验 SHA-256 热更包...")
                .font(.caption)
                .foregroundColor(.blue)
        case .upToDate(let ver):
            Text("当前已是最新版本：\(ver)")
                .font(.caption)
                .foregroundColor(.green)
        case .available(let ver, let log):
            VStack(alignment: .leading, spacing: 2) {
                Text("发现新版本：\(ver)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)
                if !log.isEmpty {
                    Text(log).font(.caption2).foregroundColor(.secondary)
                }
            }
        case .applied(let ver):
            Text("热更新已应用：\(ver)")
                .font(.caption)
                .foregroundColor(.green)
        case .failed(let msg):
            Text(msg)
                .font(.caption)
                .foregroundColor(.red)
        }
    }

    private func saveDrafts() {
        let trimmedURL = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.contains("?t=") || trimmedURL.contains("&t=") {
            config.applyPastedAddress(trimmedURL)
            draftURL = config.serverURL
            draftToken = config.token
        } else {
            config.serverURL = trimmedURL
            config.token = draftToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        config.customManifestURL = draftManifestURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func showToast(_ msg: String) {
        toastMsg = msg
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toastMsg == msg {
                toastMsg = nil
            }
        }
    }
}
