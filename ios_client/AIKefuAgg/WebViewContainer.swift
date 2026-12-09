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
        private weak var cardPanGesture: UIPanGestureRecognizer?
        private var panStartPoint: CGPoint = .zero
        private var currentWebViewState: String = "list" // "stores" | "list" | "chat"
        private var isWebModalOpen: Bool = false
        private var dragDirection: String = "right"      // "right" | "left"
        private var lastSentDx: CGFloat = -9999
        private var dragActive = false
        private var feedbackArmed = false
        private let commitProgressThreshold: CGFloat = 0.25
        private let commitVelocityThreshold: CGFloat = 320

        init(config: AppConfig, updater: HotUpdateManager, controller: WebViewBridgeController) {
            self.config = config
            self.updater = updater
            self.controller = controller
        }

        func attachEdgeBackGesture(to webView: WKWebView) {
            self.attachedWebView = webView
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCardPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delegate = self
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
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view else {
                return true
            }
            let tr = pan.translation(in: view)
            let vel = pan.velocity(in: view)
            let dx = abs(tr.x) >= 1.5 ? tr.x : vel.x
            let dy = abs(tr.y) >= 1.5 ? tr.y : vel.y
            // 必须是明显的水平滑动，竖滑立即放行给列表/聊天滚动
            guard abs(dx) > 4, abs(dx) > abs(dy) * 1.15 else {
                return false
            }
            let width = max(1, view.bounds.width)

            if isWebModalOpen {
                if dx > 0 && panStartPoint.x <= 120 {
                    dragDirection = "right"
                    return true
                }
                return false
            }

            switch currentWebViewState {
            case "chat":
                // 聊天页：全屏（避开最右 16pt 边缘）任意位置右滑即可跟手滑出卡片返回客户列表
                if dx > 0 && panStartPoint.x <= width - 16 {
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
            // 让水平卡片手势优先于 WKWebView / WKChildScrollView / iframe 内部的 UIPanGestureRecognizer 判断；
            // 竖滑时 gestureRecognizerShouldBegin 会立刻返回 false 让出滚动权，不影响正常上下滑动
            if gestureRecognizer === cardPanGesture, otherGestureRecognizer is UIPanGestureRecognizer {
                return true
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // 水平卡片滑动一旦生效，禁止与内部 UIScrollView 同时滚动，保证 60fps 丝滑锁轴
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
                dragActive = true
                feedbackArmed = false
                lastSentDx = -9999
                var js = "window.__IOS_SWIPE_START__ && window.__IOS_SWIPE_START__('\(dragDirection)');"
                if absDist >= 1.5 {
                    lastSentDx = rawDx
                    js += String(format: "window.__IOS_SWIPE_MOVE__ && window.__IOS_SWIPE_MOVE__(%.1f, %.4f);", rawDx, progress)
                }
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .changed:
                guard dragActive else { return }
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
                guard dragActive else { return }
                dragActive = false
                let commit = (pan.state == .ended) && (progress >= commitProgressThreshold || (absDist >= 22 && dirVel >= commitVelocityThreshold))
                if commit && !feedbackArmed {
                    let gen = UIImpactFeedbackGenerator(style: .light)
                    gen.prepare()
                    gen.impactOccurred()
                }
                feedbackArmed = false
                let js = "window.__IOS_SWIPE_END__ && window.__IOS_SWIPE_END__(\(commit ? "true" : "false"));"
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
            window.__IOS_SHELL__ = true;
            window.__IOS_SHELL_CONFIG__ = \(jsonStr);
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
              window.__IOS_SWIPE_END__ = function(commit) {
                if (!drag.active) {
                  if (commit) {
                    var om = document.querySelector('.mask.show');
                    if (om) om.classList.remove('show');
                  }
                  syncState();
                  return;
                }
                var mode = drag.mode;
                drag.active = false;
                drag.mode = '';
                clearInline();
                if (commit) {
                  if (mode === 'chat_to_list') {
                    closeDrawers();
                    if (typeof mobileGoBack === 'function') mobileGoBack();
                    else document.body.classList.remove('m-view-chat', 'm-view-stores');
                  } else if (mode === 'list_to_stores') {
                    if (typeof mobileShowStores === 'function') mobileShowStores();
                    else { document.body.classList.remove('m-view-chat'); document.body.classList.add('m-view-stores'); }
                  } else if (mode === 'stores_to_list') {
                    if (typeof mobileShowList === 'function') mobileShowList();
                    else document.body.classList.remove('m-view-stores', 'm-view-chat');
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
