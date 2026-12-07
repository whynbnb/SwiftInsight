import AppKit
import UserNotifications

/// 启动入口：不依赖 WindowGroup，避免「先显示再隐藏」闪屏
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        if MainWindowCoordinator.preferredMainWindowVisible {
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
        Task { @MainActor in
            AppSession.shared.bootstrapIfNeeded()
            MainWindowCoordinator.applyLaunchState()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        let captureID = UUID(uuidString: request.identifier)
        let watchID = request.content.userInfo[ResourceWatchStore.notificationTargetKey] as? String
        guard captureID != nil || watchID != nil else { return }
        await MainActor.run {
            let session = AppSession.shared
            session.bootstrapIfNeeded()
            session.menuBar.closePopover()
            if let captureID {
                MainWindowCoordinator.showAnomaly(captureID)
            } else if let watchID {
                session.monitor.requestedWatch = watchID
                MainWindowCoordinator.showMainWindow()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowCoordinator.showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainWindowCoordinator.persistLaunchStateBeforeTerminate()
        let monitor = AppSession.shared.monitor
        monitor.stop()
        monitor.anomalies.flush()
    }
}
