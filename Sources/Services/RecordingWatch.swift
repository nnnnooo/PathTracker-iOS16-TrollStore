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
    static var delay: TimeInterval { debugDelay ?? 15 * 60 }
    static var beat: TimeInterval { debugDelay.map { $0 / 4 } ?? 5 * 60 }

    private static var debugDelay: TimeInterval? {
        #if DEBUG
        let seconds = UserDefaults.standard.double(forKey: "watchDelay")
        return seconds > 0 ? seconds : nil
        #else
        return nil
        #endif
    }

    /// An open-ended pause triggers a one-time reminder after 2 hours.
    static let pauseReminder: TimeInterval = 2 * 3600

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

    /// Schedules or clears the 2-hour open-ended pause reminder.
    static func remindOfPause(_ paused: Bool) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [stillPausedID])
        guard paused, isOn else {
            center.removeDeliveredNotifications(withIdentifiers: [stillPausedID])
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "记录还在暂停中"
        content.body = "漫迹16 已经暂停超过两小时了，打开即可继续记录。"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: stillPausedID,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: pauseReminder, repeats: false)
        )
        center.add(request)
    }
}
