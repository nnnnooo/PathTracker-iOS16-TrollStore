import UIKit

/// iOS 16 安全弹窗与退场协调调度器：
/// 1. 统一替代脆弱的固定 80ms / 120ms `Task.sleep` 弹窗接力，等待 UIKit 呈现栈真正空闲后再弹下一个弹窗或执行写库刷新。
/// 2. 在 `dismiss()` 后调用 `afterDismiss`，先让出 1 帧让 UIKit 挂载 `transitionCoordinator`，再等待退场彻底完成，避免写库广播 `@Published` 与 Sheet 退场动画同帧死锁导致全屏无响应。
/// 3. DEBUG 模式下提供一键抓取当前所有 `UIWindow` / `presentedViewController` 链 / `transitionCoordinator` / `UITransitionView` / `UIDimmingView` 现场快照。
@MainActor
enum PresentationScheduler {
    /// 单个 VC 自身是否正在转场（弹出 / 退场 / push / pop）。
    private static func isTransitioning(_ vc: UIViewController) -> Bool {
        if vc.isBeingDismissed || vc.isBeingPresented { return true }
        if vc.transitionCoordinator != nil { return true }
        // ⚠️ push/pop 的转场挂在 UINavigationController 上，子 VC 的 transitionCoordinator
        // 可能已为 nil。只查模态链会漏掉「日历点某天 → push 详情」这类导航转场。
        if let nav = vc as? UINavigationController, nav.transitionCoordinator != nil { return true }
        return false
    }

    /// 检查前台活跃场景中所有窗口的呈现链是否均已处于静止态（无正在弹出/退场/转场中的 VC）
    static func isPresentationStackIdle() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let windows = activeScene?.windows, !windows.isEmpty else { return true }

        for window in windows where !window.isHidden {
            var stack: [UIViewController] = []
            var current: UIViewController? = window.rootViewController
            while let vc = current {
                stack.append(vc)
                current = vc.presentedViewController
            }
            // ⚠️ 必须递归进 children：SwiftUI 的 NavigationStack / TabView 宿主都在 children 里，
            // 只沿 presentedViewController 走会完全看不到 push/pop 转场，
            // 于是「sheet 刚退场 + 导航 push 动画进行中」会被误判为空闲，
            // 紧接着再 present 带 `.presentationDetents` 的 sheet 就会从上方掉落。
            // 用 visited 去重：UINavigationController.viewControllers 里的 VC 同样出现在 children 中，
            // 不去重会让遍历量翻倍；万一 UIKit 出现自引用容器，没有 visited 会一直涨到 OOM。
            var visited = Set<ObjectIdentifier>()
            while let vc = stack.popLast() {
                guard visited.insert(ObjectIdentifier(vc)).inserted else { continue }
                if vc is UIDocumentPickerViewController { return false }
                if isTransitioning(vc) { return false }
                stack.append(contentsOf: vc.children)
            }
        }
        return true
    }

    /// 挂起直到 UIKit 呈现栈稳定空闲（带超时兜底，绝不死等）。
    /// 返回是否真的等到空闲：超时返回 `false`，调用方必须据此决定还要不要执行动作。
    @discardableResult
    static func waitUntilIdle(timeout: TimeInterval = 1.5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isPresentationStackIdle() {
                // 额外让出 1~2 帧给 SwiftUI 同步 @State 与 UIKit 视图层级
                try? await Task.sleep(nanoseconds: 35_000_000)
                if isPresentationStackIdle() {
                    return true
                }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return false
    }

    /// 等待当前 UIKit 呈现/退场过渡彻底空闲后再执行回调。
    /// 返回 Task 句柄：调用方必须在视图消失 / 状态已不需要时 `cancel()`，否则回调会在用户
    /// 已经离开页面之后才执行（典型表现：连点日历后关闭弹窗，未到期的回调又把弹窗重新弹出来）。
    /// 超时后不再无条件执行：`waitUntilIdle` 返回 false 时直接放弃，避免在转场还没结束时就 present。
    @discardableResult
    static func whenReady(timeout: TimeInterval = 1.5, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            guard await waitUntilIdle(timeout: timeout) else { return }
            action()
        }
    }

    /// 配合 `dismiss()` 使用：先让出 1 帧确保 UIKit 启动退场并挂载 `transitionCoordinator`，
    /// 再等待退场彻底完成后执行写库/刷新/二次关闭，防止同帧并发锁死触摸响应。
    /// ⚠️ 与 `whenReady` 不同，这里超时后**仍然执行**：调用方多为删除 / 写库等用户已确认的操作，
    /// 超时丢动作等于静默吞掉用户操作。
    @discardableResult
    static func afterDismiss(timeout: TimeInterval = 1.5, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        return Task { @MainActor in
            try? await Task.sleep(nanoseconds: 25_000_000)
            await waitUntilIdle(timeout: timeout)
            action()
        }
    }

    #if DEBUG
    /// 抓取当前 App 完整窗口层级与弹窗呈现栈快照，专门用于诊断 iOS 16 退场后全屏点不动（幽灵过渡层 / 卡死 transitionCoordinator / KeyWindow 丢失）
    static func dumpUIHierarchyReport() -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        var lines: [String] = []
        lines.append("=== 漫迹16 UI 卡死现场快照 ===")
        lines.append("抓取时间: \(df.string(from: Date()))")
        lines.append("方向锁 Mask: \(orientationMaskLabel(WaytraceAppDelegate.orientationMask))")
        lines.append("呈现栈空闲: \(isPresentationStackIdle() ? "是" : "否 (存在活跃转场/退场)")")

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        lines.append("WindowScene 数: \(scenes.count)")

        for (sIdx, scene) in scenes.enumerated() {
            lines.append("")
            lines.append("[Scene #\(sIdx)] state=\(sceneStateLabel(scene.activationState)) · orientation=\(interfaceOrientationLabel(scene.interfaceOrientation)) · windows=\(scene.windows.count)")
            for (wIdx, win) in scene.windows.enumerated() {
                let cls = String(describing: type(of: win))
                let frameStr = String(format: "(%.0f,%.0f,%.0fx%.0f)", win.frame.origin.x, win.frame.origin.y, win.frame.size.width, win.frame.size.height)
                lines.append("  [Window #\(wIdx)] \(cls) | key=\(win.isKeyWindow) | level=\(Int(win.windowLevel.rawValue)) | hidden=\(win.isHidden) | alpha=\(String(format: "%.2f", win.alpha)) | userInteract=\(win.isUserInteractionEnabled) | frame=\(frameStr)")

                // 遍历 presentedViewController 链
                var depth = 0
                var cur: UIViewController? = win.rootViewController
                var activeModalCount = 0
                while let vc = cur {
                    let vcName = String(describing: type(of: vc))
                    let tc = vc.transitionCoordinator
                    let tcDesc: String
                    if let tc {
                        tcDesc = "ACTIVE(anim=\(tc.isAnimated),inter=\(tc.isInteractive),cancel=\(tc.isCancelled))"
                    } else {
                        tcDesc = "nil"
                    }
                    let flags = "dismissing=\(vc.isBeingDismissed), presenting=\(vc.isBeingPresented), tc=\(tcDesc)"
                    let prefix = depth == 0 ? "    RootVC" : "    Modal#\(depth)"
                    lines.append("\(prefix): \(vcName) [\(flags)]")
                    if depth > 0 { activeModalCount += 1 }
                    depth += 1
                    cur = vc.presentedViewController
                    if depth > 12 {
                        lines.append("    ... (链深度 > 12，已截断)")
                        break
                    }
                }

                // 扫描顶级过渡层 / 遮罩层（UITransitionView / UIDimmingView / DropShadowView）
                var transitionCount = 0
                var overlayLines: [String] = []
                for (subIdx, sub) in win.subviews.enumerated() {
                    let subCls = String(describing: type(of: sub))
                    let isTransition = subCls.contains("UITransitionView")
                    let isDimming = subCls.contains("DimmingView") || subCls.contains("DropShadow")
                    if isTransition { transitionCount += 1 }
                    if isTransition || isDimming {
                        let sf = String(format: "(%.0f,%.0f,%.0fx%.0f)", sub.frame.origin.x, sub.frame.origin.y, sub.frame.size.width, sub.frame.size.height)
                        overlayLines.append("    Subview#\(subIdx): \(subCls) | hidden=\(sub.isHidden) | alpha=\(String(format: "%.2f", sub.alpha)) | userInteract=\(sub.isUserInteractionEnabled) | children=\(sub.subviews.count) | frame=\(sf)")
                        // 进一步检查其直接子视图中的 UIDimmingView
                        for child in sub.subviews {
                            let cCls = String(describing: type(of: child))
                            if cCls.contains("DimmingView") || cCls.contains("TransitionView") {
                                overlayLines.append("      └ \(cCls) | hidden=\(child.isHidden) | alpha=\(String(format: "%.2f", child.alpha)) | userInteract=\(child.isUserInteractionEnabled)")
                            }
                        }
                    }
                }
                let ghostWarning = transitionCount > activeModalCount + 1 ? " ⚠️ 疑似残留幽灵过渡层!" : ""
                lines.append("    过渡层统计: Modals=\(activeModalCount) / UITransitionView=\(transitionCount)\(ghostWarning)")
                lines.append(contentsOf: overlayLines)
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func sceneStateLabel(_ state: UIScene.ActivationState) -> String {
        switch state {
        case .foregroundActive: return "foregroundActive"
        case .foregroundInactive: return "foregroundInactive"
        case .background: return "background"
        case .unattached: return "unattached"
        @unknown default: return "unknown"
        }
    }

    private static func interfaceOrientationLabel(_ o: UIInterfaceOrientation) -> String {
        switch o {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        default: return "unknown"
        }
    }

    private static func orientationMaskLabel(_ mask: UIInterfaceOrientationMask) -> String {
        switch mask {
        case .portrait: return "portrait"
        case .allButUpsideDown: return "allButUpsideDown"
        case .all: return "all"
        case .landscape: return "landscape"
        default: return "raw(\(mask.rawValue))"
        }
    }
    #endif
}
