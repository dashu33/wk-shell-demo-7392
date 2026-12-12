import SwiftUI

struct ContentView: View {
    @ObservedObject var config = AppConfig.shared
    @ObservedObject var updater = HotUpdateManager.shared
    @StateObject private var webController = WebViewBridgeController()
    @StateObject private var quickScanner = LANDiscovery()

    @State private var showSettings = false
    @State private var reloadToken = UUID()
    @State private var quickURL = ""
    @State private var quickToken = "888888"

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color(red: 0.094, green: 0.114, blue: 0.149)
                .ignoresSafeArea()

            if config.isConfigured {
                WebViewContainer(
                    config: config,
                    updater: updater,
                    controller: webController,
                    reloadToken: reloadToken
                )
                .ignoresSafeArea(.container, edges: [.top, .bottom])

                if webController.isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        Text("正在连接聚合客服端...")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.9))
                    }
                    .padding(18)
                    .background(Color.black.opacity(0.68))
                    .cornerRadius(12)
                }

                if let err = webController.loadError {
                    errorOverlay(err)
                }

                if config.showFloatingButton {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button {
                                showSettings = true
                            } label: {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color(red: 0.086, green: 0.467, blue: 1.0).opacity(0.88))
                                    .clipShape(Circle())
                                    .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
                            }
                            .padding(.trailing, 14)
                            .padding(.bottom, 76)
                        }
                    }
                }
            } else {
                onboardingView
            }

            if let banner = updater.bannerMessage {
                VStack {
                    Text("✨ \(banner)")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(red: 0.086, green: 0.467, blue: 1.0).opacity(0.95))
                        .cornerRadius(20)
                        .shadow(radius: 6)
                        .padding(.top, 54)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            SettingsView(config: config, updater: updater) {
                webController.temporaryRemoteFallback = false
                triggerReload()
            }
        }
        .onAppear {
            quickURL = config.serverURL
            quickToken = config.token
            webController.onOpenSettings = { showSettings = true }
            webController.onCheckUpdate = { runHotUpdateCheck(autoApply: true) }
            webController.onLocalBundleLoadFailed = {
                // 崩溃/加载失败保护：本地热更包加载失败优先回滚上一版；无可用回滚包时仅本次会话临时回退直连模式，不篡改持久化的 loadMode
                if updater.rollbackToPrevious(config: config) {
                    webController.temporaryRemoteFallback = false
                    triggerReload()
                } else if !webController.temporaryRemoteFallback {
                    webController.temporaryRemoteFallback = true
                    triggerReload()
                }
            }
            if config.isConfigured && config.autoCheckUpdate {
                runHotUpdateCheck(autoApply: true)
            }
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active && config.isConfigured {
                webController.notifyForeground()
                if config.autoCheckUpdate {
                    runHotUpdateCheck(autoApply: true)
                }
            }
        }
    }

    private var onboardingView: some View {
        ScrollView {
            VStack(spacing: 18) {
                Spacer(minLength: 36)
                ZStack {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(LinearGradient(colors: [Color.blue, Color.red], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 72, height: 72)
                    Text("聚")
                        .font(.system(size: 36, weight: .heavy))
                        .foregroundColor(.white)
                }
                Text("AI 客服全平台聚合客户端")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.white)
                Text("支持千牛 + 拼多多跨店统一接待，内置免重装热更新")
                    .font(.footnote)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)

                VStack(spacing: 12) {
                    TextField("输入电脑聚合端地址 (如 192.168.1.10:8780)", text: $quickURL)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    TextField("访问 Token (默认 888888)", text: $quickToken)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    Button {
                        if quickURL.contains("?t=") || quickURL.contains("&t=") {
                            config.applyPastedAddress(quickURL)
                        } else {
                            config.serverURL = quickURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            config.token = quickToken.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        triggerReload()
                        if config.autoCheckUpdate {
                            runHotUpdateCheck(autoApply: true)
                        }
                    } label: {
                        Text("连接聚合服务端")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .disabled(quickURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    HStack(spacing: 10) {
                        Button {
                            if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                                config.applyPastedAddress(pasted)
                                quickURL = config.serverURL
                                quickToken = config.token
                            }
                        } label: {
                            Label("粘贴链接", systemImage: "doc.on.clipboard")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.12))
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }

                        Button {
                            Task {
                                await quickScanner.scan(token: quickToken.isEmpty ? "888888" : quickToken)
                            }
                        } label: {
                            Label(quickScanner.isScanning ? "扫描中..." : "局域网扫描", systemImage: "dot.radiowaves.left.and.right")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.12))
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }
                        .disabled(quickScanner.isScanning)
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.06))
                .cornerRadius(14)

                if !quickScanner.statusText.isEmpty {
                    Text(quickScanner.statusText)
                        .font(.caption)
                        .foregroundColor(.gray)
                }

                ForEach(quickScanner.hosts) { host in
                    Button {
                        quickURL = host.url
                        config.serverURL = host.url
                        config.token = quickToken.trimmingCharacters(in: .whitespacesAndNewlines)
                        triggerReload()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.displayTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.white)
                                Text(host.url)
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundColor(.gray)
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.08))
                        .cornerRadius(10)
                    }
                }
                Spacer(minLength: 24)
            }
            .padding(.horizontal, 20)
        }
    }

    private func errorOverlay(_ err: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 38))
                .foregroundColor(.orange)
            Text("无法连接到聚合服务端")
                .font(.headline)
                .foregroundColor(.white)
            Text(err)
                .font(.caption)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            HStack(spacing: 12) {
                Button("重试加载") {
                    triggerReload()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Color.blue)
                .foregroundColor(.white)
                .cornerRadius(8)

                Button("检查设置") {
                    showSettings = true
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Color.white.opacity(0.14))
                .foregroundColor(.white)
                .cornerRadius(8)
            }
        }
        .padding(24)
        .background(Color(red: 0.11, green: 0.14, blue: 0.18).opacity(0.96))
        .cornerRadius(16)
        .padding(.horizontal, 24)
    }

    private func triggerReload() {
        reloadToken = UUID()
    }

    private func runHotUpdateCheck(autoApply: Bool) {
        Task {
            let applied = await updater.checkForUpdate(config: config, autoApply: autoApply)
            if applied {
                webController.temporaryRemoteFallback = false
                triggerReload()
            }
        }
    }
}
