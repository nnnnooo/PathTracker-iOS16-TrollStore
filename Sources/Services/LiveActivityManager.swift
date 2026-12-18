import Foundation
import Combine
import SwiftUI
import UIKit

#if canImport(ActivityKit)
import ActivityKit
#endif

/// 锁屏实时活动管理器：仅在停留状态或记录模式切换时更新卡片，不开启定时器，不增加额外耗电
@MainActor
final class LiveActivityManager: ObservableObject {
    static let enabledKey = "wt16.liveActivity.enabled"
    private static let startedAtKey = "wt16.liveActivity.startedAt"
    /// iOS 16 单条 Live Activity 最多存活 8 小时；前台检测到已运行满 5 小时即无缝轮换续期，重置 8 小时倒计时
    private static let foregroundRenewInterval: TimeInterval = 5 * 3600

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            sync()
        }
    }

    @Published private(set) var isSupported: Bool = false
    @Published private(set) var isActive: Bool = false
    @Published private(set) var lastError: String?

    private weak var engine: LocationEngine?
    private weak var store: DataStore?
    private var cancellables: Set<AnyCancellable> = []
    private var pendingSyncTask: Task<Void, Never>?
    private var currentActivityStartedAt: Date?

    /// 由 App 的 scenePhase 驱动。scenePhase 刚变 .active 时 applicationState 仍可能短暂为 .inactive，
    /// 若只认 applicationState，会把「前台续期 / 旧卡片 .ended 后重建」整段跳过。
    private var scenePhaseIsActive: Bool = false

    /// 后台发现无活跃卡片（iOS 16 后台不允许新建 Live Activity）时置位，回前台后强制重建
    private var needsForegroundRebuild: Bool = false

    #if canImport(ActivityKit)
    private var lastPushedState: Any?
    /// 递增的推送序号：只有最后一次 update 完成后才允许写 lastPushedState，避免乱序覆盖
    private var pushGeneration: UInt64 = 0
    #endif

    init() {
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
        }
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        let savedTS = UserDefaults.standard.double(forKey: Self.startedAtKey)
        if savedTS > 0 {
            self.currentActivityStartedAt = Date(timeIntervalSince1970: savedTS)
        }
        refreshSupport()
    }

    private func recordActivityStarted(_ date: Date?) {
        currentActivityStartedAt = date
        if let date {
            UserDefaults.standard.set(date.timeIntervalSince1970, forKey: Self.startedAtKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.startedAtKey)
        }
    }

    func bind(engine: LocationEngine, store: DataStore) {
        self.engine = engine
        self.store = store
        cancellables.removeAll()
        pendingSyncTask?.cancel()
        pendingSyncTask = nil

        let triggers: [AnyPublisher<Void, Never>] = [
            engine.$openStay.map { _ in () }.eraseToAnyPublisher(),
            engine.$activity.map { _ in () }.eraseToAnyPublisher(),
            engine.$precision.map { _ in () }.eraseToAnyPublisher(),
            engine.$isSettled.map { _ in () }.eraseToAnyPublisher(),
            engine.$isEnabled.map { _ in () }.eraseToAnyPublisher(),
            engine.$pausedUntil.map { _ in () }.eraseToAnyPublisher(),
            engine.$isLockedByShortcut.map { _ in () }.eraseToAnyPublisher(),
            engine.$isLockedByWiFi.map { _ in () }.eraseToAnyPublisher(),
            engine.$isCharging.map { _ in () }.eraseToAnyPublisher(),
            engine.$chargingLockSuppressed.map { _ in () }.eraseToAnyPublisher(),
            engine.$antiDriftConfig.map { _ in () }.eraseToAnyPublisher(),
            engine.$activeTripID.map { _ in () }.eraseToAnyPublisher(),
            engine.$isUpdatingGPS.map { _ in () }.eraseToAnyPublisher(),
            store.$stays
                .compactMap { stays -> String? in
                    guard let openID = engine.openStay?.id,
                          let match = stays.first(where: { $0.id == openID }) else { return nil }
                    return "\(match.id)|\(match.displayName)|\(match.categoryRaw ?? "")|\(match.arrival.timeIntervalSince1970)"
                }
                .removeDuplicates()
                .map { _ in () }
                .eraseToAnyPublisher()
        ]

        Publishers.MergeMany(triggers)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.scheduleSync()
            }
            .store(in: &cancellables)

        sync()
    }

    /// App 侧 scenePhase 变化时调用，早于 sync()，用于兜住 applicationState 的滞后
    func setScenePhaseActive(_ active: Bool) {
        scenePhaseIsActive = active
    }

    /// 前台判定：applicationState 为准，scenePhase 已 .active 时视为前台（applicationState 可能滞后）
    private var isAppForeground: Bool {
        if scenePhaseIsActive { return true }
        return UIApplication.shared.applicationState == .active
    }

    private func scheduleSync() {
        // 后台唤醒窗口极短，跳过防抖直接同步推送；前台保留 300ms 防抖合并连续状态变更
        if !isAppForeground {
            pendingSyncTask?.cancel()
            pendingSyncTask = nil
            sync()
            return
        }
        pendingSyncTask?.cancel()
        pendingSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.sync()
        }
    }

    func refreshSupport() {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            isSupported = ActivityAuthorizationInfo().areActivitiesEnabled
            isActive = Activity<TrackingActivityAttributes>.activities.contains { $0.activityState == .active }
            return
        }
        #endif
        isSupported = false
        isActive = false
    }

    /// 点击锁屏检测按钮拉起 App 时，先给出即时反馈，待定位回调后自动更新为最新地点
    func flashCheckingState() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *), isEnabled else { return }
        guard var state = buildContentState() else { return }
        state.subtitle = "检测位置中…"
        state.isStay = false
        state.updatedAt = Date()
        push(state: state, force: true)
        #endif
    }

    func sync() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else {
            isSupported = false
            isActive = false
            return
        }
        let info = ActivityAuthorizationInfo()
        isSupported = info.areActivitiesEnabled

        let shouldShowActivity = engine.map { $0.isRecording || ($0.isEnabled && $0.isLocationLocked) } ?? false
        guard isEnabled, shouldShowActivity, info.areActivitiesEnabled else {
            endAll()
            return
        }
        guard let state = buildContentState() else {
            endAll()
            return
        }
        // 后台曾发现无活跃卡片（无法新建）时，回前台必须强制重建，不能被去重拦截
        let force = needsForegroundRebuild
        push(state: state, force: force)
        #endif
    }

    #if canImport(ActivityKit)
    @available(iOS 16.1, *)
    private func currentURLScheme() -> String {
        if let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]],
           let schemes = types.first?["CFBundleURLSchemes"] as? [String],
           let first = schemes.first, !first.isEmpty {
            return first
        }
        return "waytrace16"
    }

    @available(iOS 16.1, *)
    private func buildContentState() -> TrackingActivityAttributes.ContentState? {
        guard let engine, engine.isRecording || (engine.isEnabled && engine.isLocationLocked) else { return nil }
        if engine.isLocationLocked && engine.activeTripID == nil {
            let stay = engine.openStay.flatMap { raw in store?.stays.first(where: { $0.id == raw.id }) ?? raw }
            // Wi-Fi 锁定不是零耗电：必须留基站级唤醒源才能发现「已断开」，卡片上不能写「零耗电」误导用户
            let lockedSubtitle = engine.isLockedByShortcut ? "零耗电 · 已锁定" : "已连 Wi-Fi · 已锁定"
            return TrackingActivityAttributes.ContentState(
                categoryTitle: "已锁定",
                statusTitle: stay?.displayName ?? "当前停留点",
                subtitle: lockedSubtitle,
                modeLabel: "已锁定",
                symbolName: "lock.fill",
                accentKey: "indigo",
                isSleeping: true,
                isStay: stay != nil,
                isLocked: true,
                sinceDate: stay?.arrival ?? Date(),
                updatedAt: Date()
            )
        }
        let modeLabel = engine.activeTripID != nil ? "手动" : (engine.isChargingLockedNow ? "充电锁定" : engine.precision.title)
        let sleeping = engine.isSleeping

        if let rawStay = engine.openStay {
            let stay = store?.stays.first(where: { $0.id == rawStay.id }) ?? rawStay
            let cat = stay.category
            let catTitle = stay.categoryDisplayTitle
            let placeTitle = stay.displayName
            let symbol = stay.categoryDisplaySymbol
            let stateDesc = sleeping ? (engine.precision == .stayOnly ? "仅停留待机" : "围栏休眠") : "停留中"
            let colorKey: String
            if let custom = stay.categoryRaw.flatMap(PlaceCategoryPreferences.resolvedCustom(for:)) {
                colorKey = custom.colorRaw
            } else if let ov = stay.categoryRaw.flatMap(PlaceCategoryPreferences.resolvedOverride(for:))?.colorRaw {
                colorKey = ov
            } else {
                colorKey = PlaceCategoryPreferences.colorOption(for: cat).rawValue
            }
            return TrackingActivityAttributes.ContentState(
                categoryTitle: catTitle,
                statusTitle: placeTitle,
                subtitle: stateDesc,
                modeLabel: modeLabel,
                symbolName: symbol,
                accentKey: colorKey,
                isSleeping: sleeping,
                isStay: true,
                sinceDate: stay.arrival,
                updatedAt: Date(),
                isChargingLocked: engine.isChargingLockedNow
            )
        }

        if let trip = engine.activeTrip {
            return TrackingActivityAttributes.ContentState(
                categoryTitle: "手动记录",
                statusTitle: trip.title,
                subtitle: "高精度记录中",
                modeLabel: "手动",
                symbolName: "record.circle",
                accentKey: "orange",
                isSleeping: false,
                isStay: false,
                sinceDate: trip.startDate,
                updatedAt: Date()
            )
        }

        let isMoving = engine.activity == .moving
        let isStationary = engine.activity == .stationary
        let catTitle: String
        let statusTitle: String
        let symbolName: String
        let accentKey: String
        if isMoving {
            catTitle = "移动中"
            statusTitle = engine.isUpdatingGPS ? "轨迹记录中" : "行程记录中"
            symbolName = "figure.walk"
            accentKey = "green"
        } else if sleeping {
            catTitle = "待机"
            statusTitle = "低功耗围栏监听"
            symbolName = "moon.zzz.fill"
            accentKey = "blue"
        } else if isStationary {
            catTitle = "已静止"
            statusTitle = "等待确认停留"
            symbolName = "figure.stand"
            accentKey = "indigo"
        } else {
            catTitle = "定位中"
            statusTitle = "正在获取当前位置"
            symbolName = "location.fill"
            accentKey = "blue"
        }
        let since = engine.pendingPoints.first?.timestamp ?? Date()
        return TrackingActivityAttributes.ContentState(
            categoryTitle: catTitle,
            statusTitle: statusTitle,
            subtitle: modeLabel + "模式",
            modeLabel: modeLabel,
            symbolName: symbolName,
            accentKey: accentKey,
            isSleeping: sleeping,
            isStay: false,
            sinceDate: since,
            updatedAt: Date()
        )
    }

    /// 比较两个状态在锁屏上「看起来是否一样」（忽略 updatedAt，它每次都不同）
    @available(iOS 16.1, *)
    private static func isVisuallySame(
        _ a: TrackingActivityAttributes.ContentState,
        _ b: TrackingActivityAttributes.ContentState
    ) -> Bool {
        a.categoryTitle == b.categoryTitle
            && a.statusTitle == b.statusTitle
            && a.subtitle == b.subtitle
            && a.modeLabel == b.modeLabel
            && a.symbolName == b.symbolName
            && a.accentKey == b.accentKey
            && a.isSleeping == b.isSleeping
            && a.isStay == b.isStay
            && a.isLocked == b.isLocked
            && abs(a.sinceDate.timeIntervalSince(b.sinceDate)) < 2
    }

    @available(iOS 16.1, *)
    private func push(state: TrackingActivityAttributes.ContentState, force: Bool) {
        let allActivities = Activity<TrackingActivityAttributes>.activities
        let activeActivities = allActivities.filter { $0.activityState == .active }
        let inactiveActivities = allActivities.filter { $0.activityState != .active }
        let isForeground = isAppForeground

        // 前台检测到当前活跃卡片已运行满 5 小时（或无启动记录）时，无缝轮换续期重置 8 小时倒计时
        let needsForegroundRenewal: Bool = {
            guard isForeground, !activeActivities.isEmpty else { return false }
            guard let startedAt = currentActivityStartedAt else { return true }
            return Date().timeIntervalSince(startedAt) >= Self.foregroundRenewInterval
        }()

        // 去重必须同时满足两个条件才算「已同步」：
        //   1) 我们自己记录的上次推送状态与本次一致（避免重复 IPC）
        //   2) 系统里活跃卡片的真实 contentState 也与本次一致
        // 只看 lastPushedState 会在「后台 update 被系统挂起/丢弃」后误判为已同步，导致回前台也不补推。
        if !force,
           !activeActivities.isEmpty,
           !needsForegroundRenewal,
           let prev = lastPushedState as? TrackingActivityAttributes.ContentState,
           Self.isVisuallySame(prev, state),
           let live = activeActivities.first?.contentState,
           Self.isVisuallySame(live, state) {
            isActive = true
            return
        }

        // 1) 前台无缝续期：先创建新卡片，成功后再立即结束旧卡片，避免锁屏闪烁或重建失败丢卡
        if needsForegroundRenewal {
            let attrs = TrackingActivityAttributes(urlScheme: currentURLScheme())
            do {
                _ = try Activity<TrackingActivityAttributes>.request(
                    attributes: attrs,
                    contentState: state,
                    pushType: nil
                )
                recordActivityStarted(Date())
                lastPushedState = state
                needsForegroundRebuild = false
                isActive = true
                lastError = nil
                let toEnd = activeActivities + inactiveActivities
                Task {
                    for old in toEnd {
                        await old.end(using: state, dismissalPolicy: .immediate)
                    }
                }
                return
            } catch {
                // 续期新建失败则降级为更新现有活跃卡片
                lastError = error.localizedDescription
            }
        }

        // 2) 存在活跃卡片：直接更新（同时清理多余或已结束的残留实例）
        if let first = activeActivities.first {
            let extras = Array(activeActivities.dropFirst()) + inactiveActivities
            if currentActivityStartedAt == nil {
                recordActivityStarted(Date())
            }
            isActive = true
            lastError = nil
            needsForegroundRebuild = false
            pushGeneration &+= 1
            let generation = pushGeneration
            // 申请短暂后台保活任务，确保在后台围栏/CLVisit唤醒时 Activity.update IPC 完成前不被系统挂起
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "wt16.liveActivity.update") {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            Task {
                defer {
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                        bgTaskID = .invalid
                    }
                }
                for extra in extras {
                    await extra.end(using: state, dismissalPolicy: .immediate)
                }
                await first.update(using: state)
                // 只有 update 真正返回后才记账；期间若又有更新推送，以最新一次为准
                if generation == pushGeneration {
                    lastPushedState = state
                }
            }
            return
        }

        // 3) 无活跃卡片：iOS 16 仅允许在前台新建 Live Activity；后台唤醒时跳过 request 避免无效报错，
        //    但必须记下 pending 标记，回前台后由 sync() 强制重建
        if !isForeground {
            needsForegroundRebuild = true
            isActive = false
            return
        }

        let attrs = TrackingActivityAttributes(urlScheme: currentURLScheme())
        do {
            _ = try Activity<TrackingActivityAttributes>.request(
                attributes: attrs,
                contentState: state,
                pushType: nil
            )
            recordActivityStarted(Date())
            lastPushedState = state
            needsForegroundRebuild = false
            isActive = true
            lastError = nil
            if !inactiveActivities.isEmpty {
                Task {
                    for old in inactiveActivities {
                        await old.end(dismissalPolicy: .immediate)
                    }
                }
            }
        } catch {
            lastError = error.localizedDescription
            isActive = false
            // 新建失败（例如 applicationState 尚未转 .active）时保留 pending，下次 sync 再试
            needsForegroundRebuild = true
        }
    }

    @available(iOS 16.1, *)
    private func endAll() {
        lastPushedState = nil
        needsForegroundRebuild = false
        recordActivityStarted(nil)
        let existing = Activity<TrackingActivityAttributes>.activities
        isActive = false
        guard !existing.isEmpty else { return }
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "wt16.liveActivity.end") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
        Task {
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            for act in existing {
                await act.end(dismissalPolicy: .immediate)
            }
        }
    }
    #endif
}
