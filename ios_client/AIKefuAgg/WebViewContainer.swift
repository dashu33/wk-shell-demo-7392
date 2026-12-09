import SwiftUI
import UIKit
import WebKit
import UserNotifications

@MainActor
final class WebViewBridgeController: ObservableObject {
    @Published var isLoading = false
    @Published var loadError: String?
    @Published var canGoBack = false

    weak var webView: WKWebView?
    var onOpenSettings: (() -> Void)?
    var onCheckUpdate: (() -> Void)?
    var onLocalBundleLoadFailed: (() -> Void)?

    func loadConfiguredTarget(config: AppConfig, updater: HotUpdateManager) {
        guard let webView = webView else { return }
        loadError = nil

        if config.loadMode == .localHotBundle,
           let html = updater.activeLocalHTMLContent(config: config),
           let baseURL = URL(string: config.normalizedServerBaseURL + "/") {
            webView.loadHTMLString(html, baseURL: baseURL)
            return
        }

        let cacheTag = config.remoteKnownHash.isEmpty ? String(Int(Date().timeIntervalSince1970)) : config.remoteKnownHash
        guard let url = config.remoteEntryURL(cacheVersion: cacheTag) else {
            loadError = "聚合服务端地址无效，请点击右上角或设置检查地址"
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        if !config.token.isEmpty {
            req.setValue(config.token, forHTTPHeaderField: "X-Token")
        }
        webView.load(req)
    }

    func reload() {
        loadError = nil
        webView?.reloadFromOrigin()
    }

    func notifyForeground() {
        webView?.evaluateJavaScript("window.__IOS_ON_FOREGROUND__ && window.__IOS_ON_FOREGROUND__();", completionHandler: nil)
    }
}

/// 防止 WKUserContentController 强引用 Coordinator 导致内存泄漏
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

struct WebViewContainer: UIViewRepresentable {
    @ObservedObject var config: AppConfig
    @ObservedObject var updater: HotUpdateManager
    @ObservedObject var controller: WebViewBridgeController
    let reloadToken: UUID

    func makeCoordinator() -> Coordinator {
        Coordinator(config: config, updater: updater, controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let wkConfig = WKWebViewConfiguration()
        wkConfig.allowsInlineMediaPlayback = true
        wkConfig.mediaTypesRequiringUserActionForPlayback = []
        wkConfig.defaultWebpagePreferences.allowsContentJavaScript = true

        let ucc = WKUserContentController()
        let weakProxy = WeakScriptMessageHandler(delegate: context.coordinator)
        ucc.add(weakProxy, name: "aiKefuNative")
        context.coordinator.installInjectionScripts(into: ucc)
        wkConfig.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: wkConfig)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.094, green: 0.114, blue: 0.149, alpha: 1.0)
        webView.scrollView.backgroundColor = UIColor(red: 0.094, green: 0.114, blue: 0.149, alpha: 1.0)
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        #endif

        // 原生左边缘右滑返回手势（穿透跨源 iframe，聊天页左边缘右滑即可退出返回客户列表）
        context.coordinator.attachEdgeBackGesture(to: webView)

        controller.webView = webView
        context.coordinator.lastReloadToken = reloadToken
        if config.isConfigured {
            controller.loadConfiguredTarget(config: config, updater: updater)
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.config = config
        context.coordinator.updater = updater
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.installInjectionScripts(into: webView.configuration.userContentController)
            if config.isConfigured {
                controller.loadConfiguredTarget(config: config, updater: updater)
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
        var config: AppConfig
        var updater: HotUpdateManager
        let controller: WebViewBridgeController
        var lastReloadToken: UUID?

        private weak var attachedWebView: WKWebView?
        private var edgeIndicatorView: UIView?
        private var edgeIndicatorLabel: UILabel?
        private var edgeFeedbackArmed = false
        private let swipeTriggerDistance: CGFloat = 62
        private let swipeTriggerVelocity: CGFloat = 420

        init(config: AppConfig, updater: HotUpdateManager, controller: WebViewBridgeController) {
            self.config = config
            self.updater = updater
            self.controller = controller
        }

        func attachEdgeBackGesture(to webView: WKWebView) {
            self.attachedWebView = webView
            let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleLeftEdgePan(_:)))
            edgePan.edges = .left
            edgePan.delegate = self
            webView.addGestureRecognizer(edgePan)

            let pill = UIView(frame: CGRect(x: -76, y: 0, width: 68, height: 36))
            pill.backgroundColor = UIColor(red: 0.094, green: 0.114, blue: 0.149, alpha: 0.86)
            pill.layer.cornerRadius = 18
            pill.layer.shadowColor = UIColor.black.cgColor
            pill.layer.shadowOpacity = 0.25
            pill.layer.shadowRadius = 8
            pill.layer.shadowOffset = CGSize(width: 0, height: 2)
            pill.isUserInteractionEnabled = false
            pill.alpha = 0

            let lbl = UILabel(frame: pill.bounds)
            lbl.text = "‹ 返回"
            lbl.textColor = .white
            lbl.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
            lbl.textAlignment = .center
            pill.addSubview(lbl)

            webView.addSubview(pill)
            self.edgeIndicatorView = pill
            self.edgeIndicatorLabel = lbl
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIScreenEdgePanGestureRecognizer,
                  let view = pan.view else {
                return true
            }
            let vel = pan.velocity(in: view)
            if vel.x <= 0 { return false }
            return abs(vel.x) >= abs(vel.y) * 0.75
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            return true
        }

        @objc private func handleLeftEdgePan(_ pan: UIScreenEdgePanGestureRecognizer) {
            guard let webView = attachedWebView else { return }
            let translation = pan.translation(in: webView)
            let velocity = pan.velocity(in: webView)
            let dx = max(0, translation.x)
            let touchY = max(90, min(webView.bounds.height - 90, pan.location(in: webView).y))

            switch pan.state {
            case .began:
                edgeFeedbackArmed = false
                if let pill = edgeIndicatorView {
                    pill.center = CGPoint(x: -24, y: touchY)
                    pill.alpha = 0
                }
            case .changed:
                let progress = min(1.0, dx / swipeTriggerDistance)
                let ready = dx >= swipeTriggerDistance
                if ready && !edgeFeedbackArmed {
                    edgeFeedbackArmed = true
                    let gen = UIImpactFeedbackGenerator(style: .light)
                    gen.prepare()
                    gen.impactOccurred()
                } else if !ready && edgeFeedbackArmed {
                    edgeFeedbackArmed = false
                }
                if let pill = edgeIndicatorView {
                    let targetX = -24 + progress * 66
                    pill.center = CGPoint(x: targetX, y: touchY)
                    pill.alpha = min(1.0, progress * 1.2)
                    pill.backgroundColor = ready
                        ? UIColor(red: 0.086, green: 0.467, blue: 1.0, alpha: 0.94)
                        : UIColor(red: 0.094, green: 0.114, blue: 0.149, alpha: 0.86)
                }
            case .ended:
                let shouldTrigger = (dx >= swipeTriggerDistance) || (dx >= 28 && velocity.x >= swipeTriggerVelocity)
                hideEdgeIndicator()
                if shouldTrigger {
                    if !edgeFeedbackArmed {
                        let gen = UIImpactFeedbackGenerator(style: .light)
                        gen.prepare()
                        gen.impactOccurred()
                    }
                    triggerWebSwipeBack(in: webView)
                }
                edgeFeedbackArmed = false
            case .cancelled, .failed:
                hideEdgeIndicator()
                edgeFeedbackArmed = false
            default:
                break
            }
        }

        private func hideEdgeIndicator() {
            guard let pill = edgeIndicatorView else { return }
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
                pill.alpha = 0
                pill.center.x = -34
            }
        }

        private func triggerWebSwipeBack(in webView: WKWebView) {
            let js = "(function(){ if (typeof window.__IOS_ON_SWIPE_BACK__ === 'function') { return Boolean(window.__IOS_ON_SWIPE_BACK__()); } return false; })()"
            webView.evaluateJavaScript(js) { result, _ in
                let handled = (result as? Bool) ?? false
                if !handled && webView.canGoBack {
                    webView.goBack()
                }
            }
        }

        func installInjectionScripts(into ucc: WKUserContentController) {
            ucc.removeAllUserScripts()
            let cfgDict: [String: Any] = [
                "apiBase": config.normalizedServerBaseURL,
                "token": config.token,
                "mode": config.loadMode.rawValue,
                "nativeVersion": config.nativeVersion,
                "bundleVersion": config.loadMode == .localHotBundle ? config.activeBundleVersion : config.remoteKnownVersion,
                "bundleHash": config.loadMode == .localHotBundle ? config.activeBundleHash : config.remoteKnownHash
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: cfgDict, options: [])) ?? Data("{}".utf8)
            let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
            let js = """
            window.__IOS_SHELL__ = true;
            window.__IOS_SHELL_CONFIG__ = \(jsonStr);
            """
            let script = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            ucc.addUserScript(script)
        }

        // MARK: - WKNavigationDelegate
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.controller.isLoading = true
                self.controller.loadError = nil
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.controller.isLoading = false
                self.controller.loadError = nil
                self.controller.canGoBack = webView.canGoBack
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleLoadError(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleLoadError(error)
        }

        private func handleLoadError(_ error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                return
            }
            DispatchQueue.main.async {
                self.controller.isLoading = false
                self.controller.loadError = "页面加载失败：\(error.localizedDescription)"
                if self.config.loadMode == .localHotBundle {
                    self.controller.onLocalBundleLoadFailed?()
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        // MARK: - WKUIDelegate (alert / confirm / prompt / new window)
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            return nil
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let presenter = Self.topViewController() else {
                completionHandler()
                return
            }
            let ac = UIAlertController(title: "提示", message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler() })
            presenter.present(ac, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let presenter = Self.topViewController() else {
                completionHandler(false)
                return
            }
            let ac = UIAlertController(title: "确认操作", message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            presenter.present(ac, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            guard let presenter = Self.topViewController() else {
                completionHandler(nil)
                return
            }
            let ac = UIAlertController(title: prompt, message: nil, preferredStyle: .alert)
            ac.addTextField { tf in
                tf.text = defaultText
            }
            ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completionHandler(ac.textFields?.first?.text)
            })
            presenter.present(ac, animated: true)
        }

        // MARK: - WKScriptMessageHandler (JS -> iOS Native Bridge)
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "aiKefuNative",
                  let body = message.body as? [String: Any],
                  let action = body["action"] as? String else {
                return
            }
            DispatchQueue.main.async {
                switch action {
                case "openSettings":
                    self.controller.onOpenSettings?()
                case "checkUpdate":
                    self.controller.onCheckUpdate?()
                case "haptic":
                    let styleStr = (body["style"] as? String) ?? "light"
                    let style: UIImpactFeedbackGenerator.FeedbackStyle = (styleStr == "heavy" ? .heavy : (styleStr == "medium" ? .medium : .light))
                    let gen = UIImpactFeedbackGenerator(style: style)
                    gen.prepare()
                    gen.impactOccurred()
                case "badge":
                    let count = max(0, (body["count"] as? Int) ?? 0)
                    Self.updateAppBadge(count)
                case "notify":
                    let title = (body["title"] as? String) ?? "聚合客服新消息"
                    let msgBody = (body["body"] as? String) ?? "您有新的待回复客户消息"
                    let count = max(0, (body["count"] as? Int) ?? 0)
                    Self.updateAppBadge(count)
                    Self.scheduleLocalNotification(title: title, body: msgBody)
                case "copyText":
                    if let txt = body["text"] as? String, !txt.isEmpty {
                        UIPasteboard.general.string = txt
                    }
                case "openExternal":
                    if let urlStr = body["url"] as? String, let url = URL(string: urlStr) {
                        UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    }
                default:
                    break
                }
            }
        }

        private static func updateAppBadge(_ count: Int) {
            if #available(iOS 16.0, *) {
                UNUserNotificationCenter.current().setBadgeCount(count, withCompletionHandler: nil)
            } else {
                UIApplication.shared.applicationIconBadgeNumber = count
            }
        }

        private static func scheduleLocalNotification(title: String, body: String) {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let req = UNNotificationRequest(identifier: "aikf_\(UUID().uuidString)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        }

        private static func topViewController() -> UIViewController? {
            guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
                  let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
                return nil
            }
            var top = root
            while let presented = top.presentedViewController {
                top = presented
            }
            return top
        }
    }
}
