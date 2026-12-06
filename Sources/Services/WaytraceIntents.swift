import Foundation
import AppIntents

/// 快捷指令动作：锁定当前停留点（不结束当前停留，彻底关闭所有后台定位监听，实现真正 0 耗电）
@available(iOS 16.0, *)
struct LockStayIntent: AppIntent {
    static var title: LocalizedStringResource = "锁定当前停留点"
    static var description = IntentDescription("暂停漫迹16所有后台定位，零耗电维持当前停留状态，恢复后无缝合并停留时长。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let runtime = WaytraceRuntime.shared
        runtime.engine.lockCurrentStayByShortcut()
        runtime.liveActivity.sync()
        let place = runtime.engine.openStay?.displayName ?? "当前停留点"
        return .result(dialog: "已锁定「\(place)」，后台定位已完全关闭（零耗电）。")
    }
}

/// 快捷指令动作：恢复定位记录（解除停留锁定，按当前模式恢复监听）
@available(iOS 16.0, *)
struct ResumeTrackingIntent: AppIntent {
    static var title: LocalizedStringResource = "恢复定位记录"
    static var description = IntentDescription("解除停留锁定，恢复漫迹16的正常定位记录。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let runtime = WaytraceRuntime.shared
        runtime.engine.resumeFromShortcutLock()
        runtime.liveActivity.sync()
        return .result(dialog: "已解除停留锁定，漫迹16恢复「\(runtime.engine.precision.title)」模式记录。")
    }
}

@available(iOS 16.0, *)
struct WaytraceAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: LockStayIntent(),
            phrases: [
                "锁定 \(.applicationName) 当前停留点",
                "\(.applicationName) 夜间锁定定位"
            ],
            shortTitle: "锁定当前停留点",
            systemImageName: "lock.fill"
        )
        AppShortcut(
            intent: ResumeTrackingIntent(),
            phrases: [
                "恢复 \(.applicationName) 定位记录",
                "\(.applicationName) 解除停留锁定"
            ],
            shortTitle: "恢复定位记录",
            systemImageName: "lock.open.fill"
        )
    }
}
