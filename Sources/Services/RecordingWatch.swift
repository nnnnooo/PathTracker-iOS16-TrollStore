import Foundation
import UserNotifications

/// Tells the user when background GPS recording stops unexpectedly or stays paused too long.
/// While continuous GPS is running, the engine keeps pushing a pending local notification
/// 15 minutes into the future; if iOS kills or freezes the app, the notification fires.
enum RecordingWatch {
    static let settingKey = "wt16.notify.interruptions"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: settingKey) }

    /// How long recording may be silent before notifying, and how often the timer is pushed ahead.
    /// 用计算属性而非 static let：DEBUG 下改动 watchDelay 后必须立即生效，static let 只会缓存首次求值结果。
    ///
    /// ⚠️ 原来是 15 分钟：App 被系统挂起（后台不杀）时没有定位来续期，15 分钟后就会误报「记录中断了」，
    /// 一天能报好几条。改成 3 小时 —— 只有真的被系统冻结/杀掉才会触发，日常休眠不会骚扰。
    static var delay: TimeInterval { debugDelay ?? 3 * 3600 }
    static var beat: TimeInterval { debugDelay.map { $0 / 4 } ?? 45 * 60 }

    private static var debugDelay: TimeInterval? {
        #if DEBUG
        let seconds = UserDefaults.standard.double(forKey: "watchDelay")
        return seconds > 0 ? seconds : nil
        #else
        return nil
        #endif
    }

    private static let interruptedID = "wt16.recording.interrupted"
    private static let stillPausedID = "wt16.pause.stillPaused"

    /// Recording is alive: push the pending notification `delay` seconds into the future.
    static func arm(after delay: TimeInterval = delay) {
        let content = UNMutableNotificationContent()
        content.title = "记录中断了"
        content.body = "漫迹16 有一阵没在记录了，可能被系统关掉了。点一下打开，接着记录。"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: interruptedID,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false)
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// 应用即将被终止时同步排期中断提醒（非隔离，可在 willTerminate 通知回调里直接调用）。
    /// `isActive` 由 LocationEngine 的录制状态镜像提供，避免把排期整体包进 Task 后被系统提前杀掉。
    static func armOnTerminateIfNeeded(isActive: Bool) {
        guard isOn, isActive else { return }
        arm(after: 3)
    }

    static func clearDelivered() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [interruptedID])
    }

    /// Recording stopped intentionally (paused, turned off, settled at a place).
    static func disarm() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [interruptedID])
        clearDelivered()
    }

    /// 「暂停太久」提醒：已按用户要求关闭，只负责清掉历史遗留的待发/已发通知。
    /// 现在只在记录真正中断（应用被终止）时提醒。
    static func remindOfPause(_ paused: Bool) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [stillPausedID])
        center.removeDeliveredNotifications(withIdentifiers: [stillPausedID])
    }
}
