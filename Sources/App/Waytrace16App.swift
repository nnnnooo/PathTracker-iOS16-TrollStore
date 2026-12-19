import SwiftUI
import Combine
import Photos
import UserNotifications
import UIKit

final class WaytraceAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        CrashBlackbox.shared.install()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let resumeAction = UNNotificationAction(
            identifier: LocationEngine.lockReminderResumeActionID,
            title: "立即恢复定位",
            options: []
        )
        let lockCategory = UNNotificationCategory(
            identifier: LocationEngine.lockReminderCategoryID,
            actions: [resumeAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([lockCategory])
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let isResume = response.actionIdentifier == LocationEngine.lockReminderResumeActionID
            || (userInfo["action"] as? String) == "resume_tracking"
        if isResume {
            Task { @MainActor in
                let runtime = WaytraceRuntime.shared
                runtime.engine.resumeFromShortcutLock()
                runtime.liveActivity.sync()
                completionHandler()
            }
            return
        }
        completionHandler()
    }
}

@MainActor
enum AppOrientationLock {
    private static var activeLandscapeTokens: Set<UUID> = []

    static func allowLandscape(token: UUID) {
        let wasEmpty = activeLandscapeTokens.isEmpty
        activeLandscapeTokens.insert(token)
        guard wasEmpty else { return }
        WaytraceAppDelegate.orientationMask = .allButUpsideDown
        notifyOrientationUpdate(forcePortrait: false)
    }

    static func restorePortrait(token: UUID) {
        let removed = activeLandscapeTokens.remove(token) != nil
        guard removed, activeLandscapeTokens.isEmpty else { return }
        WaytraceAppDelegate.orientationMask = .portrait
        notifyOrientationUpdate(forcePortrait: true)
    }

    static func toggleOrientation() {
        let performToggle: @MainActor () -> Void = {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
            let target: UIInterfaceOrientationMask = scene.interfaceOrientation.isLandscape ? .portrait : .landscapeRight
            if WaytraceAppDelegate.orientationMask == .portrait {
                WaytraceAppDelegate.orientationMask = .allButUpsideDown
            }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                var presented = window.rootViewController?.presentedViewController
                while let vc = presented {
                    vc.setNeedsUpdateOfSupportedInterfaceOrientations()
                    presented = vc.presentedViewController
                }
            }
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: target)
            scene.requestGeometryUpdate(prefs) { _ in }
        }

        if PresentationScheduler.isPresentationStackIdle() {
            performToggle()
        } else {
            PresentationScheduler.whenReady {
                performToggle()
            }
        }
    }

    private static func applyOrientationUpdate(in scene: UIWindowScene, forcePortrait: Bool) {
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            var presented = window.rootViewController?.presentedViewController
            while let vc = presented {
                vc.setNeedsUpdateOfSupportedInterfaceOrientations()
                presented = vc.presentedViewController
            }
        }
        if forcePortrait, activeLandscapeTokens.isEmpty, scene.interfaceOrientation.isLandscape {
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .portrait)
            scene.requestGeometryUpdate(prefs) { _ in }
        }
    }

    private static func notifyOrientationUpdate(forcePortrait: Bool) {
        let applyAll: @MainActor () -> Void = {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            for scene in scenes {
                applyOrientationUpdate(in: scene, forcePortrait: forcePortrait)
            }
        }

        if forcePortrait {
            // 退场期间不打断 UIKit transitionCoordinator，先让出 1 帧并等待呈现栈彻底空闲后再恢复竖屏
            PresentationScheduler.afterDismiss {
                guard activeLandscapeTokens.isEmpty else { return }
                applyAll()
            }
        } else if PresentationScheduler.isPresentationStackIdle() {
            applyAll()
        } else {
            PresentationScheduler.whenReady {
                guard !activeLandscapeTokens.isEmpty else { return }
                applyAll()
            }
        }
    }
}

private struct AllowLandscapeModifier: ViewModifier {
    let enabled: Bool
    @State private var token = UUID()
    @State private var isHolding = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                if enabled && !isHolding {
                    isHolding = true
                    AppOrientationLock.allowLandscape(token: token)
                }
            }
            .onChange(of: enabled) { newValue in
                if newValue && !isHolding {
                    isHolding = true
                    AppOrientationLock.allowLandscape(token: token)
                } else if !newValue && isHolding {
                    isHolding = false
                    AppOrientationLock.restorePortrait(token: token)
                }
            }
            .onDisappear {
                if isHolding {
                    isHolding = false
                    AppOrientationLock.restorePortrait(token: token)
                }
            }
    }
}

extension View {
    func allowLandscapeOrientation(_ enabled: Bool = true) -> some View {
        modifier(AllowLandscapeModifier(enabled: enabled))
    }
}

/// 统一运行时单例：确保前台 SwiftUI 与后台 AppIntents 冷启动共享同一份 DataStore / LocationEngine，
/// 避免快捷指令在进程被杀后冷启动时因 LocationEngine.shared == nil 导致假锁定或假恢复。
@MainActor
final class WaytraceRuntime {
    static let shared = WaytraceRuntime()

    let store: DataStore
    let tagger: PlaceTagger
    let engine: LocationEngine
    let liveActivity: LiveActivityManager

    private init() {
        let store = DataStore()
        let tagger = PlaceTagger(store: store)
        let engine = LocationEngine(store: store, tagger: tagger)
        let liveActivity = LiveActivityManager()
        // 必须在 init 中直接绑定，确保后台被地理围栏/CLVisit/AppIntents 冷启动唤醒时也能实时刷新锁屏实时活动
        liveActivity.bind(engine: engine, store: store)
        self.store = store
        self.tagger = tagger
        self.engine = engine
        self.liveActivity = liveActivity
    }
}

@main
struct Waytrace16App: App {
    @UIApplicationDelegateAdaptor(WaytraceAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var store: DataStore
    @StateObject private var tagger: PlaceTagger
    @StateObject private var engine: LocationEngine
    @StateObject private var liveActivity: LiveActivityManager
    @StateObject private var chinaStore = ChinaRegionsStore.shared

    init() {
        let runtime = WaytraceRuntime.shared
        _store = StateObject(wrappedValue: runtime.store)
        _tagger = StateObject(wrappedValue: runtime.tagger)
        _engine = StateObject(wrappedValue: runtime.engine)
        _liveActivity = StateObject(wrappedValue: runtime.liveActivity)
        let engineRef = runtime.engine
        // 车机蓝牙：连上指定设备就暂停手机记录，断开再恢复
        CarBluetoothWatcher.shared.onChange = { [weak engineRef] connected in
            engineRef?.setCarBluetoothConnected(connected)
        }
        CarBluetoothWatcher.shared.start()
        // Wi-Fi 锁定：连上指定名字的 Wi-Fi 就锁定当前位置（关 GPS，仅留基站级唤醒），断开自动恢复。
        // 断开检测靠三个时机：NWPathMonitor 路径变化（App 未被挂起时）/ 显著位置变化唤醒 / 回到前台。
        WiFiLockWatcher.shared.onChange = { [weak engineRef] connected in
            engineRef?.setWiFiLockConnected(connected)
        }
        WiFiLockWatcher.shared.start()
        #if DEBUG
        DebugPerfMonitor.shared.engineStateProvider = { [weak engineRef] in
            guard let engine = engineRef else { return "—" }
            if engine.debugJoystickActive { return "摇杆(\(engine.debugJoystickMoving ? "移动" : "静止"))" }
            if engine.isLockedByShortcut { return "已锁定(0耗电)" }
            if engine.isLockedByWiFi { return "Wi-Fi锁定" }
            if engine.isPaused { return "已暂停" }
            if !engine.isEnabled && engine.activeTripID == nil { return "未开启" }
            if engine.isShortRangePatrol { return "短距巡检" }
            if engine.isSettled { return "围栏休眠" }
            if engine.precision == .stayOnly && engine.activeTripID == nil { return "仅停留" }
            return "\(engine.precision.title)·\(engine.isUpdatingGPS ? "GPS开" : "待机")"
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(store)
                .environmentObject(tagger)
                .environmentObject(engine)
                .environmentObject(liveActivity)
                .environmentObject(chinaStore)
                #if DEBUG
                .overlay {
                    DebugPerfHUDOverlay()
                }
                #endif
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    ChinaGeoLoader.releaseMemoryCaches()
                    TripsMemoryCleaner.releaseMemoryCaches()
                    // 里程碑页的 3D 奖牌场景（SCNScene + 4 张 384px PBR 纹理 + GPU 副本）与
                    // 48MB 的徽章位图缓存原先完全不受内存告警管理，是「滑动中闪退」的主要来源。
                    Task { @MainActor in
                        Medal3DViewPool.shared.purge()
                        WayMilestoneBadgeImageCache.shared.purge()
                    }
                    Task { await StintPhotoFetcher.shared.invalidateCaches() }
                }
                .onAppear {
                    CrashBlackbox.shared.setAppForegroundActive(scenePhase == .active)
                    liveActivity.setScenePhaseActive(scenePhase == .active)
                    tagger.enqueue()
                    Task {
                        await requestInitialPermissionsIfNeeded()
                        // 相册授权拿到之后再注册变化监听：未授权时注册不会回调，
                        // 授权弹窗回来后才真正开始生效。
                        await MainActor.run { registerPhotoLibraryChangeObserverIfNeeded() }
                        await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger)
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        await MainActor.run {
                            store.performDailyColdStartBackupIfNeeded()
                        }
                    }
                }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                CrashBlackbox.shared.setAppForegroundActive(true)
                // 必须先告知 scenePhase 已 active：此刻 applicationState 仍可能是 .inactive，
                // 不先标记会让 push 里的前台续期/重建整段被跳过
                liveActivity.setScenePhaseActive(true)
                engine.refreshState()
                liveActivity.refreshSupport()
                liveActivity.sync()
                Task { @MainActor in
                    // 补一次延迟重试，覆盖 applicationState 滞后与后台遗留的 pending 重建
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard scenePhase == .active else { return }
                    liveActivity.sync()
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard scenePhase == .active else { return }
                    tagger.enqueue()
                    await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger)
                }
            case .background:
                CrashBlackbox.shared.setAppForegroundActive(false)
                liveActivity.setScenePhaseActive(false)
                engine.persistNow()
                ChinaGeoLoader.releaseMemoryCaches()
                TripsMemoryCleaner.releaseMemoryCaches()
                Task { await StintPhotoFetcher.shared.invalidateCaches() }
            default:
                CrashBlackbox.shared.setAppForegroundActive(false)
                liveActivity.setScenePhaseActive(false)
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        let action = (url.host ?? "").lowercased()
        switch action {
        case "locate":
            Haptics.medium()
            liveActivity.flashCheckingState()
            engine.checkOutOfFenceNow()
        case "lock", "lock-stay":
            Haptics.medium()
            engine.lockCurrentStayByShortcut()
        case "resume", "resume-tracking", "unlock":
            Haptics.medium()
            engine.resumeFromShortcutLock()
        case "charging-unlock":
            Haptics.medium()
            engine.setChargingLockSuppressed(true)
            liveActivity.sync()
        default:
            break
        }
    }

    @MainActor
    private func requestInitialPermissionsIfNeeded() async {
        let key = "wt16.didRequestStartupPermissions"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        // 稍微延迟等待首屏稳定，避免与系统的运动与健身弹窗抢焦点
        try? await Task.sleep(nanoseconds: 600_000_000)

        // 1. 申请通知权限
        let center = UNUserNotificationCenter.current()
        let notifSettings = await center.notificationSettings()
        if notifSettings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }

        // 2. 申请照片权限
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    }
}
