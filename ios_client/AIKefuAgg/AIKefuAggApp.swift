import SwiftUI
import UIKit
import AVFoundation
import UserNotifications

extension Notification.Name {
    static let aiKefuOpenChat = Notification.Name("AIKefuOpenChatFromNotification")
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let pendingLock = NSLock()
    private static var pendingChatPayload: [String: String]?

    static func storePendingOpenChat(_ payload: [String: String]) {
        pendingLock.lock()
        pendingChatPayload = payload
        pendingLock.unlock()
    }

    static func consumePendingOpenChat() -> [String: String]? {
        pendingLock.lock()
        let val = pendingChatPayload
        pendingChatPayload = nil
        pendingLock.unlock()
        return val
    }

    static func configurePlaybackAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // Ignore audio session configuration errors on unsupported devices
        }
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.configurePlaybackAudioSession()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Self.configurePlaybackAudioSession()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let decide = {
            if UIApplication.shared.applicationState == .active {
                // 前台活跃态已由 WebView 播放原版 WAV 提示音，横幅不叠系统 .sound 以消除双音混响
                completionHandler([.banner, .list, .badge])
            } else {
                completionHandler([.banner, .list, .sound, .badge])
            }
        }
        if Thread.isMainThread {
            decide()
        } else {
            DispatchQueue.main.async(execute: decide)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let platform = (info["platform"] as? String) ?? ""
        let store = (info["store"] as? String) ?? ""
        let uid = (info["uid"] as? String) ?? ""
        if !platform.isEmpty {
            let payload: [String: String] = [
                "platform": platform,
                "store": store,
                "uid": uid
            ]
            Self.storePendingOpenChat(payload)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .aiKefuOpenChat, object: nil, userInfo: payload)
            }
        }
        completionHandler()
    }
}

@main
struct AIKefuAggApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
