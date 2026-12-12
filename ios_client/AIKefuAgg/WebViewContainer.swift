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
    var temporaryRemoteFallback = false
    private weak var lastConfig: AppConfig?
    private weak var lastUpdater: HotUpdateManager?
    private var openChatObserver: NSObjectProtocol?
    var onOpenSettings: (() -> Void)?
    var onCheckUpdate: (() -> Void)?
    var onLocalBundleLoadFailed: (() -> Void)?

    init() {
        openChatObserver = NotificationCenter.default.addObserver(
            forName: .aiKefuOpenChat,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let plat = (info?["platform"] as? String) ?? ""
            let store = (info?["store"] as? String) ?? ""
            let uid = (info?["uid"] as? String) ?? ""
            let fb: [String: String]? = plat.isEmpty ? nil : ["platform": plat, "store": store, "uid": uid]
            Task { @MainActor [weak self] in
                self?.deliverPendingOpenChat(fallback: fb)
            }
        }
    }

    deinit {
        if let obs = openChatObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func deliverPendingOpenChat(fallback: [String: String]? = nil) {
        guard let webView = webView, !isLoading else {
            if let fb = fallback, !(fb["platform"] ?? "").isEmpty {
                AppDelegate.storePendingOpenChat(fb)
            }
            return
        }
        guard let payload = AppDelegate.consumePendingOpenChat() ?? fallback,
              let plat = payload["platform"], !plat.isEmpty else {
            return
        }
        let dict: [String: String] = [
            "platform": plat,
            "store": payload["store"] ?? "",
            "uid": payload["uid"] ?? ""
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let jsonStr = String(data: data, encoding: .utf8) else {
            return
        }
        let js = """
        (function(){
          try {
            var p = \(jsonStr);
            if (typeof window.__IOS_OPEN_CHAT__ === 'function') {
              window.__IOS_OPEN_CHAT__(p.platform || '', p.store || '', p.uid || '');
            }
          } catch (e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func loadConfiguredTarget(config: AppConfig, updater: HotUpdateManager) {
        lastConfig = config
        lastUpdater = updater
        guard let webView = webView else { return }
        loadError = nil

        if config.loadMode == .localHotBundle && !temporaryRemoteFallback,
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
        guard let webView = webView else { return }
        let isLocalBundle = (lastConfig?.loadMode == .localHotBundle) && !temporaryRemoteFallback
        if !isLoading && !isLocalBundle && (webView.url == nil || webView.url?.absoluteString == "about:blank") {
            if let cfg = lastConfig, let upd = lastUpdater, cfg.isConfigured {
                loadConfiguredTarget(config: cfg, updater: upd)
            }
            return
        }
        let probeJS = """
        (function(){
          try {
            if (window.__IOS_ON_FOREGROUND__) { window.__IOS_ON_FOREGROUND__(); }
            var hasBody = Boolean(document.body && document.body.children && document.body.children.length > 0);
            return hasBody ? 'ok' : 'empty';
          } catch (e) {
            return 'err';
          }
        })();
        """
        webView.evaluateJavaScript(probeJS) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isLoading else { return }
                let status = result as? String
                let currentURL = self.webView?.url
                let urlMissing = !isLocalBundle && (currentURL == nil || currentURL?.absoluteString == "about:blank")
                if error != nil || status != "ok" || urlMissing {
                    if let cfg = self.lastConfig, let upd = self.lastUpdater, cfg.isConfigured {
                        self.loadConfiguredTarget(config: cfg, updater: upd)
                    } else {
                        self.webView?.reload()
                    }
                }
            }
        }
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
            context.coordinator.resetTerminateRetries()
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
        private weak var leftEdgePanGesture: UIScreenEdgePanGestureRecognizer?
        private weak var cardPanGesture: UIPanGestureRecognizer?
        private weak var activePanGesture: UIGestureRecognizer?
        private var panStartPoint: CGPoint = .zero
        private var currentWebViewState: String = "list" // "stores" | "list" | "chat"
        private var isWebModalOpen: Bool = false
        private var dragDirection: String = "right"      // "right" | "left"
        private var lastSentDx: CGFloat = -9999
        private var dragActive = false
        private var feedbackArmed = false
        private var terminateRetryTimestamps: [TimeInterval] = []
        private let commitProgressThreshold: CGFloat = 0.16
        private let commitVelocityThreshold: CGFloat = 160

        func resetTerminateRetries() {
            terminateRetryTimestamps.removeAll()
        }

        init(config: AppConfig, updater: HotUpdateManager, controller: WebViewBridgeController) {
            self.config = config
            self.updater = updater
            self.controller = controller
        }

        func attachEdgeBackGesture(to webView: WKWebView) {
            self.attachedWebView = webView

            // 1. 专用左边缘滑动手势（系统级高优先级，无视 iframe / 气泡 / 横向工具条，左边缘右滑返回 100% 稳定触发）
            let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleCardPan(_:)))
            edgePan.edges = .left
            edgePan.maximumNumberOfTouches = 1
            edgePan.cancelsTouchesInView = true
            edgePan.delaysTouchesBegan = false
            edgePan.delegate = self
            webView.addGestureRecognizer(edgePan)
            self.leftEdgePanGesture = edgePan

            // 2. 全屏任意位置卡片滑动手势（聊天页全屏右滑返回 / 客户页全屏右滑进店铺 / 店铺页全屏左滑回客户列表）
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCardPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delegate = self
            pan.require(toFail: edgePan)
            webView.addGestureRecognizer(pan)
            self.cardPanGesture = pan
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if let view = attachedWebView {
                panStartPoint = touch.location(in: view)
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let view = gestureRecognizer.view else { return true }

            // 左边缘专享手势：只要不在最左页（stores），几乎任何向右/斜向右拉动都立即响应
            if gestureRecognizer === leftEdgePanGesture, let edgePan = gestureRecognizer as? UIScreenEdgePanGestureRecognizer {
                guard isWebModalOpen || currentWebViewState != "stores" else { return false }
                let tr = edgePan.translation(in: view)
                let vel = edgePan.velocity(in: view)
                let dx = abs(tr.x) >= 1 ? tr.x : vel.x
                let dy = abs(tr.y) >= 1 ? tr.y : vel.y
                // 仅在明显向左或极陡纯竖滑时拒绝，单手拇指弧线（斜 60° 以内）全部放行
                if dx < -4 { return false }
                if abs(dy) > 8 && abs(dy) > abs(dx) * 2.2 { return false }
                dragDirection = "right"
                return true
            }

            guard gestureRecognizer === cardPanGesture,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return true
            }

            let tr = pan.translation(in: view)
            let vel = pan.velocity(in: view)
            let dx = abs(tr.x) >= 1 ? tr.x : vel.x
            let dy = abs(tr.y) >= 1 ? tr.y : vel.y

            // 兼容单手拇指自然斜向滑动弧度：靠近左边缘更宽松，纯上下滑立刻让权给消息/列表滚动
            let nearLeftEdge = panStartPoint.x <= 64
            let ratio: CGFloat = nearLeftEdge ? 0.55 : 0.85
            let minDx: CGFloat = nearLeftEdge ? 2.0 : 3.0
            guard abs(dx) > minDx, abs(dx) >= abs(dy) * ratio else {
                return false
            }

            if isWebModalOpen {
                if dx > 0 && panStartPoint.x <= 140 {
                    dragDirection = "right"
                    return true
                }
                return false
            }

            switch currentWebViewState {
            case "chat":
                // 聊天页：仅左侧 44pt 边缘热区触发右滑返回客户列表，避免抢占子 iframe 快捷短语栏/表格等横向滚动与文本选择
                if dx > 0 && panStartPoint.x <= 44 {
                    dragDirection = "right"
                    return true
                }
                return false
            case "stores":
                // 店铺选择页：全屏任意位置左滑均可把客户列表卡片滑回
                if dx < 0 {
                    dragDirection = "left"
                    return true
                }
                return false
            default:
                // 客户选择页：全屏任意位置右滑均可滑开卡片进入店铺选择页
                if dx > 0 {
                    dragDirection = "right"
                    return true
                }
                return false
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // 卡片手势优先于 WKWebView / WKChildScrollView / iframe 内部的所有 UIScrollView 拖动手势；
            // 竖滑时 gestureRecognizerShouldBegin 立刻返回 false 让出滚动权，不影响上下滚列表和聊天记录
            if gestureRecognizer === leftEdgePanGesture {
                return otherGestureRecognizer is UIPanGestureRecognizer
            }
            if gestureRecognizer === cardPanGesture {
                if otherGestureRecognizer === leftEdgePanGesture { return false }
                return otherGestureRecognizer is UIPanGestureRecognizer
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // 关键：WKWebView 内部（尤其是含 touchstart 监听的千牛/拼多多聊天 iframe）在手指刚按下时就会让
            // UIWebTouchEventsGestureRecognizer 进入 .began。如果这里返回 false，它会直接掐死我们的滑动手势！
            // 因此只禁止与其他 UIPanGestureRecognizer（滚动视图）同时生效，允许与非 Pan 的 Web 触摸识别器共存。
            if gestureRecognizer === leftEdgePanGesture || gestureRecognizer === cardPanGesture {
                if otherGestureRecognizer === leftEdgePanGesture || otherGestureRecognizer === cardPanGesture {
                    return false
                }
                return !(otherGestureRecognizer is UIPanGestureRecognizer)
            }
            return false
        }

        @objc private func handleCardPan(_ pan: UIPanGestureRecognizer) {
            guard let webView = attachedWebView else { return }
            let width = max(1, webView.bounds.width)
            let translation = pan.translation(in: webView)
            let velocity = pan.velocity(in: webView)

            let rawDx: CGFloat
            let absDist: CGFloat
            let dirVel: CGFloat
            if dragDirection == "left" {
                rawDx = min(0, max(-width, translation.x))
                absDist = abs(rawDx)
                dirVel = -velocity.x
            } else {
                rawDx = max(0, min(width, translation.x))
                absDist = rawDx
                dirVel = velocity.x
            }
            let progress = max(0, min(1, absDist / width))

            switch pan.state {
            case .began:
                if let active = activePanGesture, active !== pan { return }
                activePanGesture = pan
                dragActive = true
                feedbackArmed = false
                lastSentDx = -9999
                if currentWebViewState == "chat" {
                    webView.endEditing(true)
                }
                var js = "window.__IOS_SWIPE_START__ && window.__IOS_SWIPE_START__('\(dragDirection)');"
                if absDist >= 1.0 {
                    lastSentDx = rawDx
                    js += String(format: "window.__IOS_SWIPE_MOVE__ && window.__IOS_SWIPE_MOVE__(%.1f, %.4f);", rawDx, progress)
                }
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .changed:
                guard dragActive, activePanGesture === pan else { return }
                let ready = progress >= commitProgressThreshold
                if ready && !feedbackArmed {
                    feedbackArmed = true
                    let gen = UIImpactFeedbackGenerator(style: .light)
                    gen.prepare()
                    gen.impactOccurred()
                } else if !ready && feedbackArmed {
                    feedbackArmed = false
                }
                if abs(rawDx - lastSentDx) >= 1.5 {
                    lastSentDx = rawDx
                    let js = String(format: "window.__IOS_SWIPE_MOVE__ && window.__IOS_SWIPE_MOVE__(%.1f, %.4f);", rawDx, progress)
                    webView.evaluateJavaScript(js, completionHandler: nil)
                }
            case .ended, .cancelled, .failed:
                guard dragActive, activePanGesture === pan else { return }
                dragActive = false
                activePanGesture = nil
                let isEdge = (pan === leftEdgePanGesture)
                let minDist: CGFloat = isEdge ? 12 : 16
                let minVel: CGFloat = isEdge ? 120 : commitVelocityThreshold
                let commit = (pan.state == .ended) && (progress >= commitProgressThreshold || (absDist >= minDist && dirVel >= minVel))
                if commit && !feedbackArmed {
                    let gen = UIImpactFeedbackGenerator(style: .light)
                    gen.prepare()
                    gen.impactOccurred()
                }
                feedbackArmed = false
                let js = "window.__IOS_SWIPE_END__ && window.__IOS_SWIPE_END__(\(commit ? "true" : "false"), '\(dragDirection)');"
                webView.evaluateJavaScript(js, completionHandler: nil)
            default:
                break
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
            let startJS = """
            (function(){
              var cfg = \(jsonStr);
              var allow = false;
              try {
                var proto = String(window.location.protocol || '');
                if (proto === 'about:' || proto === 'file:') {
                  allow = true;
                } else if (cfg && cfg.apiBase) {
                  allow = (window.location.origin === new URL(cfg.apiBase).origin);
                }
              } catch (e) {}
              if (allow) {
                window.__IOS_SHELL__ = true;
                window.__IOS_SHELL_CONFIG__ = cfg;
              }
            })();
            """
            ucc.addUserScript(WKUserScript(source: startJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))

            // 兼容旧版服务端：若服务端页面尚未更新卡片滑动栈，由原生壳自动注入三层卡片滑动 CSS 与控制器
            let cardDeckPolyfillJS = #"""
            (function(){
              if (window.__AIKF_IOS_DECK_INSTALLED__) return;
              window.__AIKF_IOS_DECK_INSTALLED__ = true;
              function postNative(action, payload) {
                try {
                  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.aiKefuNative) {
                    window.webkit.messageHandlers.aiKefuNative.postMessage(Object.assign({ action: action }, payload || {}));
                  }
                } catch (e) {}
              }
              function curView() {
                if (document.body.classList.contains('m-view-chat')) return 'chat';
                if (document.body.classList.contains('m-view-stores')) return 'stores';
                return 'list';
              }
              function syncState() {
                postNative('viewState', {
                  view: curView(),
                  modalOpen: Boolean(document.querySelector('.mask.show'))
                });
              }
              if (!window.__IOS_QUERY_STATE__) {
                window.__IOS_QUERY_STATE__ = function() {
                  return { view: curView(), modalOpen: Boolean(document.querySelector('.mask.show')) };
                };
              }
              try {
                var bodyObs = new MutationObserver(syncState);
                bodyObs.observe(document.body, { attributes: true, attributeFilter: ['class'] });
                document.querySelectorAll('.mask').forEach(function(el) {
                  bodyObs.observe(el, { attributes: true, attributeFilter: ['class'] });
                });
              } catch (e) {}
              setTimeout(syncState, 100);

              if (window.__AIKF_CARD_DECK_V2__) return;

              var style = document.createElement('style');
              style.textContent = '@media (max-width: 820px){'
                + '.layout{position:relative!important;overflow:hidden!important;background:#12161E!important;}'
                + 'html body .col-stores,html body .col-buyers,html body .col-chat{position:absolute!important;inset:0!important;width:100%!important;height:100%!important;min-height:0!important;zoom:1!important;display:flex!important;border-right:0!important;will-change:transform;touch-action:pan-y;transition:transform .3s cubic-bezier(.22,1,.36,1),filter .3s cubic-bezier(.22,1,.36,1),border-radius .22s ease;}'
                + '.tier-scroll,.store-scroll{touch-action:pan-y!important;}'
                + '.col-stores{z-index:1!important;}.col-stores .brand-bar{display:none!important;}'
                + '.col-buyers{z-index:2!important;box-shadow:-10px 0 28px rgba(0,0,0,.24)!important;}'
                + '.col-chat{z-index:3!important;box-shadow:-10px 0 28px rgba(0,0,0,.26)!important;}'
                + 'body:not(.m-view-stores):not(.m-view-chat) .col-stores{transform:translate3d(-26%,0,0);filter:brightness(.82);pointer-events:none;}'
                + 'body:not(.m-view-stores):not(.m-view-chat) .col-buyers{transform:translate3d(0,0,0);filter:none;pointer-events:auto;}'
                + 'body:not(.m-view-stores):not(.m-view-chat) .col-chat{transform:translate3d(100%,0,0);pointer-events:none;}'
                + 'body.m-view-stores .col-stores{transform:translate3d(0,0,0);filter:none;pointer-events:auto;}'
                + 'body.m-view-stores .col-buyers,body.m-view-stores .col-chat{transform:translate3d(100%,0,0);pointer-events:none;}'
                + 'body.m-view-chat .col-stores{transform:translate3d(-26%,0,0);filter:brightness(.82);pointer-events:none;}'
                + 'body.m-view-chat .col-buyers{transform:translate3d(-26%,0,0);filter:brightness(.86);pointer-events:none;}'
                + 'body.m-view-chat .col-chat{transform:translate3d(0,0,0);pointer-events:auto;}'
                + 'html body.card-dragging .col-stores,html body.card-dragging .col-buyers,html body.card-dragging .col-chat{transition:none!important;}'
                + '}';
              document.head.appendChild(style);

              var drag = { active: false, mode: '', width: 375 };
              function cols() {
                return {
                  stores: document.querySelector('.col-stores'),
                  buyers: document.querySelector('.col-buyers'),
                  chat: document.querySelector('.col-chat')
                };
              }
              function clearInline() {
                var c = cols();
                [c.stores, c.buyers, c.chat].forEach(function(el) {
                  if (!el) return;
                  el.style.transform = '';
                  el.style.filter = '';
                  el.style.borderRadius = '';
                  el.style.overflow = '';
                });
                document.body.classList.remove('card-dragging');
              }
              function closeDrawers() {
                ['frame-qn', 'frame-pdd'].forEach(function(id) {
                  var fr = document.getElementById(id);
                  if (fr && fr.contentWindow) {
                    try { fr.contentWindow.postMessage({ type: 'agg_close_rp' }, '*'); } catch (e) {}
                  }
                });
              }
              window.__IOS_SWIPE_START__ = function(dir) {
                if (document.querySelector('.mask.show')) return false;
                var v = curView();
                var d = dir || 'right';
                var mode = '';
                if (d === 'right') {
                  if (v === 'chat') mode = 'chat_to_list';
                  else if (v === 'list') mode = 'list_to_stores';
                } else if (d === 'left' && v === 'stores') {
                  mode = 'stores_to_list';
                  if (typeof _prepareAllActiveScope === 'function') {
                    try { _prepareAllActiveScope(); } catch (e) {}
                  }
                }
                if (!mode) return false;
                drag.active = true;
                drag.mode = mode;
                drag.width = Math.max(1, window.innerWidth || 375);
                document.body.classList.add('card-dragging');
                var c = cols();
                var topCard = (mode === 'chat_to_list') ? c.chat : c.buyers;
                if (topCard) { topCard.style.borderRadius = '16px 0 0 16px'; topCard.style.overflow = 'hidden'; }
                return true;
              };
              window.__IOS_SWIPE_MOVE__ = function(dx, progress) {
                if (!drag.active) return;
                if (!document.body.classList.contains('card-dragging')) document.body.classList.add('card-dragging');
                var w = drag.width || Math.max(1, window.innerWidth || 375);
                var p = Math.max(0, Math.min(1, progress != null ? progress : (Math.abs(dx) / w)));
                var c = cols();
                if (drag.mode === 'chat_to_list') {
                  var px = Math.max(0, Math.min(w, dx));
                  if (c.chat) c.chat.style.transform = 'translate3d(' + px.toFixed(1) + 'px,0,0)';
                  if (c.buyers) {
                    c.buyers.style.transform = 'translate3d(' + (-26 * (1 - p)).toFixed(2) + '%,0,0)';
                    c.buyers.style.filter = 'brightness(' + (0.86 + 0.14 * p).toFixed(3) + ')';
                  }
                } else if (drag.mode === 'list_to_stores') {
                  var px2 = Math.max(0, Math.min(w, dx));
                  if (c.buyers) c.buyers.style.transform = 'translate3d(' + px2.toFixed(1) + 'px,0,0)';
                  if (c.stores) {
                    c.stores.style.transform = 'translate3d(' + (-26 * (1 - p)).toFixed(2) + '%,0,0)';
                    c.stores.style.filter = 'brightness(' + (0.82 + 0.18 * p).toFixed(3) + ')';
                  }
                } else if (drag.mode === 'stores_to_list') {
                  var lp = Math.max(0, Math.min(1, Math.abs(dx) / w));
                  var bx = Math.max(0, w * (1 - lp));
                  if (c.buyers) c.buyers.style.transform = 'translate3d(' + bx.toFixed(1) + 'px,0,0)';
                  if (c.stores) {
                    c.stores.style.transform = 'translate3d(' + (-26 * lp).toFixed(2) + '%,0,0)';
                    c.stores.style.filter = 'brightness(' + (1 - 0.18 * lp).toFixed(3) + ')';
                  }
                }
              };
              window.__IOS_SWIPE_END__ = function(commit, dir) {
                var mode = drag.active ? drag.mode : '';
                if (!mode && commit) {
                  var om = document.querySelector('.mask.show');
                  if (om) {
                    if (om.id === 'pddAddLoginModal' && typeof closePddAddLoginModal === 'function') closePddAddLoginModal();
                    else om.classList.remove('show');
                    syncState();
                    return;
                  }
                  var v = curView();
                  var d = dir || 'right';
                  if (d === 'right' && v === 'chat') mode = 'chat_to_list';
                  else if (d === 'right' && v === 'list') mode = 'list_to_stores';
                  else if (d === 'left' && v === 'stores') mode = 'stores_to_list';
                }
                drag.active = false;
                drag.mode = '';
                clearInline();
                if (commit && mode) {
                  if (mode === 'chat_to_list') {
                    closeDrawers();
                    if (typeof mobileGoBack === 'function') mobileGoBack();
                    else document.body.classList.remove('m-view-chat', 'm-view-stores');
                  } else if (mode === 'list_to_stores') {
                    if (typeof mobileShowStores === 'function') mobileShowStores();
                    else { document.body.classList.remove('m-view-chat'); document.body.classList.add('m-view-stores'); }
                  } else if (mode === 'stores_to_list') {
                    if (typeof mobileEnterAllActive === 'function') mobileEnterAllActive();
                    else {
                      if (typeof setFilter === 'function') setFilter('active');
                      if (typeof selectScope === 'function') selectScope('all', '');
                      else if (typeof mobileShowList === 'function') mobileShowList();
                      else document.body.classList.remove('m-view-stores', 'm-view-chat');
                    }
                  }
                }
                syncState();
              };
            })();
            """#
            ucc.addUserScript(WKUserScript(source: cardDeckPolyfillJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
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
                self.controller.deliverPendingOpenChat()
            }
            webView.evaluateJavaScript("window.__IOS_QUERY_STATE__ ? window.__IOS_QUERY_STATE__() : null") { [weak self] res, _ in
                guard let self = self, let dict = res as? [String: Any] else { return }
                DispatchQueue.main.async {
                    if let v = dict["view"] as? String { self.currentWebViewState = v }
                    if let m = dict["modalOpen"] as? Bool { self.isWebModalOpen = m }
                }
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
                if self.config.loadMode == .localHotBundle && !self.controller.temporaryRemoteFallback {
                    self.controller.onLocalBundleLoadFailed?()
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DispatchQueue.main.async {
                let now = Date().timeIntervalSince1970
                self.terminateRetryTimestamps = self.terminateRetryTimestamps.filter { now - $0 <= 10.0 }
                if self.terminateRetryTimestamps.count < 2 {
                    self.terminateRetryTimestamps.append(now)
                    if self.config.isConfigured {
                        self.controller.loadConfiguredTarget(config: self.config, updater: self.updater)
                    } else {
                        webView.reload()
                    }
                } else {
                    self.controller.isLoading = false
                    self.controller.loadError = "页面渲染进程多次被系统回收，请点击重试加载或检查设置"
                }
            }
        }

        private static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
            let schemeA = (a.scheme ?? "").lowercased()
            let schemeB = (b.scheme ?? "").lowercased()
            let hostA = (a.host ?? "").lowercased()
            let hostB = (b.host ?? "").lowercased()
            let portA = a.port ?? (schemeA == "https" ? 443 : (schemeA == "http" ? 80 : -1))
            let portB = b.port ?? (schemeB == "https" ? 443 : (schemeB == "http" ? 80 : -1))
            return schemeA == schemeB && !hostA.isEmpty && hostA == hostB && portA == portB
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame?.isMainFrame == true,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https"),
               let expectedURL = URL(string: config.normalizedServerBaseURL),
               !Self.isSameOrigin(url, expectedURL) {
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
                case "viewState":
                    if let v = body["view"] as? String {
                        self.currentWebViewState = v
                    }
                    if let m = body["modalOpen"] as? Bool {
                        self.isWebModalOpen = m
                    }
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
                    let platform = (body["platform"] as? String) ?? ""
                    let store = (body["store"] as? String) ?? ""
                    let uid = (body["uid"] as? String) ?? ""
                    Self.updateAppBadge(count)
                    Self.scheduleLocalNotification(title: title, body: msgBody, platform: platform, store: store, uid: uid)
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

        private static func scheduleLocalNotification(title: String, body: String, platform: String = "", store: String = "", uid: String = "") {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            if !platform.isEmpty {
                content.userInfo = [
                    "platform": platform,
                    "store": store,
                    "uid": uid
                ]
            }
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
