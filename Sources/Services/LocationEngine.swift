import Foundation
import CoreLocation
import UIKit
import UserNotifications

struct LocationDiagnosticEvent: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let kind: String
    let detail: String
    let batteryPercent: Int?

    init(timestamp: Date = Date(), kind: String, detail: String, batteryPercent: Int? = nil) {
        self.id = UUID()
        self.timestamp = timestamp
        self.kind = kind
        self.detail = detail
        self.batteryPercent = batteryPercent
    }
}

struct LocationModeUsage: Codable {
    var gpsSeconds: TimeInterval = 0
    var locationCallbacks: Int = 0
    var savedPoints: Int = 0
    var wakeEvents: Int = 0
}

struct LocationDiagnostics: Codable {
    var dayKey: String
    var gpsActiveSeconds: TimeInterval = 0
    var settledSeconds: TimeInterval = 0
    var totalLocationCallbacks: Int = 0
    var totalSavedPoints: Int = 0
    var systemPauseCount: Int = 0
    var fenceExitCount: Int = 0
    var visitCallbackCount: Int = 0
    var modeStats: [String: LocationModeUsage] = [:]
    var recentEvents: [LocationDiagnosticEvent] = []

    static func currentDayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func empty(for date: Date = Date()) -> LocationDiagnostics {
        LocationDiagnostics(dayKey: currentDayKey(date))
    }
}

@MainActor
final class LocationEngine: ObservableObject {
    enum Activity: Equatable {
        case off, starting, moving, stationary, unavailable

        var title: String {
            switch self {
            case .off: return "未开启自动记录"
            case .starting: return "正在获取定位…"
            case .moving: return "正在记录轨迹"
            case .stationary: return "静止休眠中"
            case .unavailable: return "缺少定位权限"
            }
        }
    }

    static weak var shared: LocationEngine?

    enum Precision: String, CaseIterable, Identifiable {
        case stayOnly, battery, balanced, precise, continuous
        var id: String { rawValue }

        var title: String {
            switch self {
            case .stayOnly: return "仅停留"
            case .battery: return "省电"
            case .balanced: return "均衡"
            case .precise: return "精细"
            case .continuous: return "持续"
            }
        }

        var subtitle: String {
            switch self {
            case .stayOnly: return "零 GPS 轨迹点，仅靠系统到访与围栏记录停留，事后反查协处理器生成交通段，最省电且时间线最清爽（对齐 Rond）"
            case .battery: return "静止时零 GPS 围栏休眠；移动时以百米级低功耗粗采点，兼顾低耗电与大致轨迹轮廓"
            case .balanced: return "移动时自适应精度（巡航自动降为百米级），静止 4 分钟或系统暂停即关 GPS 切 100 米围栏"
            case .precise: return "高精度连续定位，路线最贴合街道，静止 8 分钟后休眠，适合徒步与骑行"
            case .continuous: return "类似世界迷雾，高精度全天候连续定位且永不休眠，适合自驾插电或全程不漏街记录（耗电较高）"
            }
        }
    }

    /// 单个记录模式的「精度阈值 + 记录步长」（可在设置页按模式调整，持久化于 UserDefaults）
    struct PrecisionTuning: Codable, Equatable {
        /// 定位精度阈值（米）：horizontalAccuracy 差于该值的定位点直接丢弃，不写入轨迹
        var accuracy: CLLocationAccuracy
        /// 最小记录步长（米）：与上一个落盘点距离不足该值时不记录。
        /// 下限 = 该模式的系统硬件距离过滤（`hardwareDistanceFilter`），再小系统也不会下发更密的点。
        var step: CLLocationDistance

        static let accuracyRange: ClosedRange<Double> = 5...500
        static let stepRange: ClosedRange<Double> = 5...500

        init(accuracy: CLLocationAccuracy, step: CLLocationDistance) {
            self.accuracy = accuracy
            self.step = step
        }

        /// 夹到合法区间；步长下限取该模式的硬件距离过滤，非有限值回落到默认阈值，防止脏数据把过滤变成永真/永假
        func clamped(for precision: Precision) -> PrecisionTuning {
            let safeAccuracy = accuracy.isFinite
                ? min(max(accuracy, Self.accuracyRange.lowerBound), Self.accuracyRange.upperBound)
                : 100
            let lowerStep = LocationEngine.hardwareDistanceFilter(for: precision)
            let safeStep = step.isFinite
                ? min(max(step, lowerStep), Self.stepRange.upperBound)
                : lowerStep
            return PrecisionTuning(accuracy: safeAccuracy, step: safeStep)
        }
    }

    /// 各模式的系统硬件距离过滤（`CLLocationManager.distanceFilter`）：步长下限不能低于它
    nonisolated static func hardwareDistanceFilter(for precision: Precision) -> CLLocationDistance {
        switch precision {
        case .stayOnly: return Tuning.batteryDistanceFilter
        case .battery: return Tuning.batteryDistanceFilter
        case .balanced: return Tuning.balancedDistanceFilter
        case .precise, .continuous: return Tuning.preciseDistanceFilter
        }
    }

    /// 各模式内置默认参数：步长默认等于该模式的硬件距离过滤；精度阈值精细 25m / 持续 35m，均衡与省电保持原有宽松度
    nonisolated static func defaultTuning(for precision: Precision) -> PrecisionTuning {
        let step = hardwareDistanceFilter(for: precision)
        switch precision {
        case .stayOnly: return PrecisionTuning(accuracy: Tuning.maxAccuracy, step: step)
        case .battery: return PrecisionTuning(accuracy: 250, step: step)
        case .balanced: return PrecisionTuning(accuracy: Tuning.maxAccuracy, step: step)
        case .precise: return PrecisionTuning(accuracy: 25, step: step)
        case .continuous: return PrecisionTuning(accuracy: 35, step: step)
        }
    }

    @Published private(set) var authorization: CLAuthorizationStatus
    @Published private(set) var isPreciseLocation = true
    @Published private(set) var activity: Activity = .off
    @Published private(set) var currentLocation: CLLocation?
    @Published private(set) var pendingPoints: [TrackPoint] = []
    @Published private(set) var openStay: Stay?
    @Published private(set) var pausedUntil: Date?
    @Published private(set) var activeTripID: UUID?
    @Published private(set) var isSettled = false
    @Published private(set) var isUpdatingGPS = false
    @Published private(set) var isAdaptiveCruise = false
    @Published private(set) var isMonitoringSignificant = false
    @Published private(set) var isMonitoringVisits = false
    @Published private(set) var isShortRangePatrol = false
    @Published private(set) var isLockedByShortcut: Bool = false
    /// 连上指定 Wi-Fi 时锁定的停留点（后台只留基站级唤醒源，用来发现「已断开」）。
    /// 与快捷指令锁定的区别：快捷指令锁定是真正 0 耗电（全部监听都释放），
    /// Wi-Fi 锁定必须保留 `startMonitoringSignificantLocationChanges()`，否则永远检测不到断开。
    @Published private(set) var isLockedByWiFi: Bool = false
    @Published private(set) var isCharging: Bool = false

    /// 当前是否处于「位置被锁定」状态（快捷指令锁定或 Wi-Fi 锁定）。
    /// 锁定期间所有定位事件一律忽略，读取点统一走这个属性，避免漏改其中一种锁定。
    var isLocationLocked: Bool { isLockedByShortcut || isLockedByWiFi }

    /// 防漂移与静默保护配置（传感器防漂移 / 夜间静默时段 / 充电锁定停留 / 锁定超时提醒）
    @Published var antiDriftConfig: AntiDriftConfig {
        didSet {
            antiDriftConfig.save()
            if isLockedByShortcut {
                if antiDriftConfig.enableLockReminder {
                    scheduleLockReminderNotification()
                } else {
                    cancelLockReminderNotification()
                }
            }
        }
    }

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            guard activeTripID == nil else { return }
            if isEnabled {
                if !isLocationLocked { start() }
            } else {
                if isLockedByShortcut {
                    isLockedByShortcut = false
                    UserDefaults.standard.set(false, forKey: AntiDriftConfig.shortcutLockKey)
                }
                if isLockedByWiFi {
                    isLockedByWiFi = false
                    UserDefaults.standard.set(false, forKey: Keys.lockedByWiFi)
                }
                stop()
            }
        }
    }

    @Published var precision: Precision {
        didSet {
            UserDefaults.standard.set(precision.rawValue, forKey: Keys.precision)
            recordDiagnosticEvent(kind: "切换模式", detail: "切换为\(precision.title)模式")
            if activeTripID == nil, isRecording { restart() }
        }
    }

    /// 用户自定义的默认地理围栏半径（米）；0 表示自动（均衡 100m / 精细 80m）
    @Published var defaultFenceRadius: Double {
        didSet {
            UserDefaults.standard.set(defaultFenceRadius, forKey: Keys.fenceRadius)
            let label = defaultFenceRadius >= 30 ? "\(Int(defaultFenceRadius.rounded()))m" : "自动（\(Int(effectiveDefaultFenceRadius.rounded()))m）"
            recordDiagnosticEvent(kind: "围栏设置", detail: "默认地理围栏半径改为 \(label)")
            if isRecording, isSettled, let stay = openStay {
                setStayFence(around: stay.coordinate)
                if shortRangeWakeEnabled && usesContinuousGPS {
                    startShortRangePatrol(for: stay)
                }
            }
        }
    }

    /// 短距通勤保活：休眠期间维持 100m 低功耗距离过滤巡检，解决 100~200m 近距离两地后台不唤醒问题
    @Published var shortRangeWakeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(shortRangeWakeEnabled, forKey: Keys.shortRangeWake)
            recordDiagnosticEvent(kind: "短距防漏", detail: shortRangeWakeEnabled ? "已开启后台短距巡检（休眠期保持低功耗监听）" : "已关闭后台短距巡检（休眠期完全关闭 GPS）")
            guard isRecording, activeTripID == nil, usesContinuousGPS else { return }
            if isSettled, let stay = openStay {
                if shortRangeWakeEnabled {
                    startShortRangePatrol(for: stay)
                } else {
                    stopShortRangePatrol()
                }
            } else if isUpdatingGPS {
                let isBatteryTrackMode = (activeTripID == nil && precision == .battery)
                manager.pausesLocationUpdatesAutomatically = isBatteryTrackMode || !(isHighPrecisionMode || shortRangeWakeEnabled)
            }
        }
    }

    /// 各模式「精度阈值 + 步长」的用户自定义值（key 为 Precision.rawValue；未自定义的模式回落到 defaultTuning）
    @Published private(set) var precisionTunings: [String: PrecisionTuning]

    /// 「本次充电不再锁定」：仅在本次充电期间临时关闭充电锁定，拔掉充电线后自动复位
    @Published private(set) var chargingLockSuppressed = false

    func tuning(for precision: Precision) -> PrecisionTuning {
        precisionTunings[precision.rawValue] ?? Self.defaultTuning(for: precision)
    }

    func setTuning(_ tuning: PrecisionTuning, for precision: Precision) {
        let clamped = tuning.clamped(for: precision)
        var next = precisionTunings
        if clamped == Self.defaultTuning(for: precision) {
            guard next.removeValue(forKey: precision.rawValue) != nil else { return }
        } else {
            guard next[precision.rawValue] != clamped else { return }
            next[precision.rawValue] = clamped
        }
        precisionTunings = next
        if let data = try? JSONEncoder().encode(precisionTunings) {
            UserDefaults.standard.set(data, forKey: Keys.precisionTuning)
        }
        recordDiagnosticEvent(kind: "精度参数", detail: "\(precision.title)模式：精度阈值 \(Int(clamped.accuracy.rounded()))m / 步长 \(Int(clamped.step.rounded()))m")
    }

    func resetAllTunings() {
        guard !precisionTunings.isEmpty else { return }
        precisionTunings = [:]
        UserDefaults.standard.removeObject(forKey: Keys.precisionTuning)
        recordDiagnosticEvent(kind: "精度参数", detail: "全部模式恢复默认精度阈值与步长")
    }

    /// 本次充电期间临时关闭/恢复充电锁定（拔掉充电线后自动复位）
    func setChargingLockSuppressed(_ suppressed: Bool) {
        guard chargingLockSuppressed != suppressed else { return }
        chargingLockSuppressed = suppressed
        UserDefaults.standard.set(suppressed, forKey: Keys.chargingLockSuppressed)
        recordDiagnosticEvent(kind: "充电锁定", detail: suppressed ? "已选择本次充电不再锁定，临时解除充电停留锁定" : "已恢复充电锁定")
        if !suppressed {
            syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: true)
        }
    }

    /// 传给 AntiDriftGuard 的配置：用户选择「本次充电不再锁定」时临时关掉充电锁定
    private var effectiveAntiDriftConfig: AntiDriftConfig {
        guard chargingLockSuppressed else { return antiDriftConfig }
        var config = antiDriftConfig
        config.enableChargingLock = false
        return config
    }

    var effectiveDefaultFenceRadius: CLLocationDistance {
        if defaultFenceRadius >= 30 {
            return min(500, max(30, defaultFenceRadius))
        }
        return (precision == .precise || precision == .continuous) ? 80 : Tuning.fenceRadius
    }

    func effectiveFenceRadius(for location: CLLocation) -> CLLocationDistance {
        let raw = store.activePlaceRule(containing: location)?.radius ?? effectiveDefaultFenceRadius
        return min(500, max(10, raw))
    }

    var currentActiveFenceRadiusLabel: String {
        if isSettled, let stay = openStay {
            let r = Int(effectiveFenceRadius(for: stay.location).rounded())
            let fromRule = store.activePlaceRule(containing: stay.location) != nil
            return fromRule ? "\(r) 米（常用地点规则）" : "\(r) 米"
        }
        return "默认 \(Int(effectiveDefaultFenceRadius.rounded())) 米"
    }

    var isPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    var isPausedIndefinitely: Bool { pausedUntil == .distantFuture }
    /// 当前这次暂停是不是车机蓝牙触发的：断开蓝牙时只恢复这一种，不覆盖用户手动暂停
    private(set) var isPausedByCarBluetooth = false
    var isRecording: Bool { ((isEnabled && !isPaused && !isLocationLocked) || activeTripID != nil) }
    var isStayOnlyMode: Bool { activeTripID == nil && precision == .stayOnly }
    var isChargingLockedNow: Bool { antiDriftConfig.enableChargingLock && isCharging && openStay != nil && !chargingLockSuppressed }
    var isNightSilencedNow: Bool { antiDriftConfig.isInNightSilenceWindow() && openStay != nil }
    /// 当前是否处于低功耗休眠/围栏守候态（连续 GPS 已关闭）
    var isSleeping: Bool { isRecording && activeTripID == nil && (isSettled || !usesContinuousGPS) }
    var hasAlwaysPermission: Bool { authorization == .authorizedAlways }
    var hasAnyPermission: Bool { authorization == .authorizedAlways || authorization == .authorizedWhenInUse }

    var activeTrip: Trip? {
        guard let id = activeTripID else { return nil }
        return store.trips.first { $0.id == id && $0.endDate == nil }
    }

    var activeFenceCount: Int { manager.monitoredRegions.count }
    var pausesAutomaticallyEnabled: Bool { manager.pausesLocationUpdatesAutomatically }

    var currentAccuracyLabel: String {
        if isLockedByShortcut { return "已锁定（零耗电）" }
        if isLockedByWiFi { return "已锁定（仅基站唤醒）" }
        if isShortRangePatrol { return "100 米级（短距防漏巡检）" }
        guard isUpdatingGPS else { return isStayOnlyMode ? "已关闭（仅停留）" : "已关闭（省电）" }
        switch manager.desiredAccuracy {
        case kCLLocationAccuracyBest, kCLLocationAccuracyBestForNavigation:
            return "最佳精度 (Best)"
        case kCLLocationAccuracyNearestTenMeters:
            return "10 米级"
        case kCLLocationAccuracyHundredMeters:
            if precision == .battery && activeTripID == nil { return "100 米级（省电轨迹）" }
            return isAdaptiveCruise ? "100 米级（巡航省电）" : "100 米级"
        default:
            return "\(Int(manager.desiredAccuracy)) 米"
        }
    }

    var currentDistanceFilterLabel: String {
        guard isUpdatingGPS || isShortRangePatrol else { return "—" }
        return manager.distanceFilter == kCLDistanceFilterNone ? "无过滤" : "\(Int(manager.distanceFilter)) 米"
    }

    private let store: DataStore
    private let tagger: PlaceTagger
    private let classifier = MotionClassifier()
    private let driftGuard = AntiDriftGuard()
    private let manager = CLLocationManager()
    private let delegate = LocationDelegate()
    /// 供 willTerminate 通知回调（主队列、非隔离上下文）同步读取的「后台正在连续记录」镜像。
    private let activeRecordingMirror = ActiveRecordingMirror()

    private var anchor: (location: CLLocation, since: Date, latSum: Double, lonSum: Double, count: Int)?
    private var lastAcceptedLocation: CLLocation?
    private var lastSignificantMoveAt: Date?
    private var lastWakeAt: Date?
    private var lastFenceRadius: CLLocationDistance?
    /// 省电模式下后台围栏触发单次定位的冷却时间戳，避免室内漂移连续拉起定位耗电
    private var lastBackgroundSingleLocationAt: Date = .distantPast
    /// 收到活跃围栏进入回调后的待复核记录（防止 Wi-Fi/基站漂移隔夜误建公司停留）。
    /// `retries` 必须跟着记录一起存：单独放一个计数变量时，上一次复核的重试次数会残留到下一次围栏进入，
    /// 新进入的补发就被误判成「已经重试过」而直接放弃。
    private var pendingRuleEntry: (ruleID: UUID, enteredAt: Date, retries: Int)?
    /// 省电模式下用户手动触发单次位置复核的时间戳（60 秒内返回的精准静止点可直接建/切停留）
    private var pendingManualCoarseCheckAt: Date?
    /// 仅在省电模式刚启动且无 openStay 时为 true，避免移动途中每次关闭停留后又把下一个粗定位误建成停留
    private var needsInitialCoarseStay = false
    private var cruiseFastSamples = 0
    private var rejectedJumps = 0
    private var dwellTask: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var idleGuardTask: Task<Void, Never>?
    private var startingTimeoutTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var lastFixAt: Date?

    private var diagnostics: LocationDiagnostics
    /// 跨天保留的完整状态流转流水（最新在前）。今日统计仍按天重置，流水不再每天清空。
    private var diagnosticsHistory: [LocationDiagnosticEvent] = []
    private var gpsSessionStartedAt: Date?
    private var gpsSessionModeKey: String?
    private var settledSessionStartedAt: Date?
    private var lastDiagnosticsPersistAt: Date = .distantPast
    private var lastHistoryPersistAt: Date = .distantPast
    private var historyFlushTask: Task<Void, Never>?
    private var lastLocationPublishAt: Date = .distantPast
    private var hasLoggedInitialChargingLock = false
    /// 「仅停留监听」上一次写诊断日志的时间。start() 会被围栏唤醒/显著位置变化/回前台反复调用，
    /// 状态其实没变，无条件记录会把真正的异常事件淹没（实测一天刷出 30+ 条）。
    private var lastStayOnlyMonitorLogAt: Date?

    /// 避免静止期每秒无意义发布相同坐标或相同 activity，导致跨 Tab SwiftUI 视图树重绘掉帧
    private func publishLocationIfNeeded(_ location: CLLocation, force: Bool = false) {
        let now = Date()
        if !force, let prev = currentLocation {
            let moved = location.distance(from: prev)
            let accDelta = abs(location.horizontalAccuracy - prev.horizontalAccuracy)
            if moved < 2.0 && accDelta < 5.0 && now.timeIntervalSince(lastLocationPublishAt) < 2.5 {
                return
            }
        }
        lastLocationPublishAt = now
        currentLocation = location
    }

    private func setActivityIfChanged(_ next: Activity) {
        if activity != next {
            activity = next
        }
    }

    private static let fenceID = "waytrace16.stay.fence"
    private static let placeFencePrefix = "waytrace16.place."
    private static let lockReminderNotificationID = "wt16.antidrift.lockReminder"
    /// 跨天历史流水的条数上限。约 2000 条足够覆盖数周正常日志，
    /// 又不会让 UserDefaults 里的 JSON 无限膨胀拖慢冷启动。
    private static let diagnosticsHistoryLimit = 2000
    /// 历史流水的最小落盘间隔。全量编码两千条事件不适合每条都写，
    /// 但 1 秒窗口配合延迟补落盘任务，足以保证后台唤醒那几秒内的事件不会只留在内存里。
    private static let diagnosticsHistoryPersistInterval: TimeInterval = 1
    static let lockReminderCategoryID = "WT16_LOCK_REMINDER"
    static let lockReminderResumeActionID = "WT16_RESUME_TRACKING"

    private enum Keys {
        static let enabled = "wt16.tracking.enabled"
        static let precision = "wt16.tracking.precision"
        static let precisionTuning = "wt16.tracking.precisionTuning"
        static let chargingLockSuppressed = "wt16.tracking.chargingLockSuppressed"
        static let fenceRadius = "wt16.tracking.fenceRadius"
        static let shortRangeWake = "wt16.tracking.shortRangeWake"
        static let pausedUntil = "wt16.tracking.pausedUntil"
        /// 「这次暂停是车机蓝牙触发的」标记。必须跟着 pausedUntil 一起持久化：
        /// 否则 App 被挂起/杀掉重启后标志回到 false，熄火断开时 `guard isPausedByCarBluetooth` 直接 return，
        /// 记录会永远停在无限期暂停里，只能手动恢复。
        static let pausedByCarBluetooth = "wt16.tracking.pausedByCarBluetooth"
        /// 「当前停留被 Wi-Fi 锁定」标记。必须持久化：App 被挂起 / 杀掉后重启，
        /// 若不恢复这个标志，引擎会以为没锁过，直接按普通流程启动连续 GPS，白烧一整晚电。
        static let lockedByWiFi = "wt16.tracking.lockedByWiFi"
        static let alwaysRequested = "wt16.location.alwaysRequested"
        static let activeTripID = "wt16.tracking.activeTripID"
        static let diagnostics = "wt16.diagnostics.daily"
        /// 跨天保留的状态流转流水。**绝不能**跟着 dayKey 一起清空：
        /// 旧实现只有 `diagnostics` 一个 key，跨天时 `ensureDiagnosticsDay()` 整份换成空对象，
        /// 冷启动时 `loadDiagnostics()` 又要求 `dayKey == today`，于是昨天的日志每天被自动清掉。
        static let diagnosticsHistory = "wt16.diagnostics.history"
    }

    private enum Tuning {
        static let maxAccuracy: CLLocationAccuracy = 100
        static let maxAdaptiveAccuracy: CLLocationAccuracy = 200
        static let coarseAccuracy: CLLocationAccuracy = 1500
        /// 系统硬件距离过滤（`CLLocationManager.distanceFilter`），同时也是各模式步长的下限
        static let preciseDistanceFilter: CLLocationDistance = 5
        static let balancedDistanceFilter: CLLocationDistance = 20
        static let batteryDistanceFilter: CLLocationDistance = 150
        /// 粗采点去重：与上一个待写点不足该距离且间隔 < 5 分钟时跳过（省电/仅停留粗定位路径专用，与用户可见的「步长」无关）
        static let coarseDuplicateDistance: CLLocationDistance = 80
        static let stayRadius: CLLocationDistance = 100
        static let stayMinimumDwell: TimeInterval = 4 * 60
        static let stayMinimumDuration: TimeInterval = 3 * 60
        static let stayMergeGap: TimeInterval = 15 * 60
        static let chunkMaxPoints = 400
        static let chunkMaxDuration: TimeInterval = 20 * 60
        static let gapBreak: TimeInterval = 10 * 60
        static let coarseGapBreak: TimeInterval = 35 * 60
        static let maxGroundSpeed: CLLocationSpeed = 105
        static let balancedSettleAfter: TimeInterval = 4 * 60
        static let preciseSettleAfter: TimeInterval = 8 * 60
        static let fenceRadius: CLLocationDistance = 100
        static let flightDistance: CLLocationDistance = 200_000
        static let flightSpeed: CLLocationSpeed = 105
        static let cruiseSpeed: CLLocationSpeed = 230
        static let groundTime: TimeInterval = 40 * 60
        static let gapDistance: CLLocationDistance = 1_000
        static let gapSilence: TimeInterval = 3 * 60
        static let drivingSpeed: CLLocationSpeed = 7
    }

    init(store: DataStore, tagger: PlaceTagger) {
        self.store = store
        self.tagger = tagger
        self.authorization = manager.authorizationStatus
        self.isPreciseLocation = manager.accuracyAuthorization == .fullAccuracy
        self.antiDriftConfig = AntiDriftConfig.load()
        self.isLockedByShortcut = UserDefaults.standard.bool(forKey: AntiDriftConfig.shortcutLockKey)
        self.isLockedByWiFi = UserDefaults.standard.bool(forKey: Keys.lockedByWiFi)
        self.isEnabled = UserDefaults.standard.bool(forKey: Keys.enabled)
        self.activeTripID = UserDefaults.standard.string(forKey: Keys.activeTripID).flatMap(UUID.init)
        self.precision = Precision(rawValue: UserDefaults.standard.string(forKey: Keys.precision) ?? "") ?? .balanced
        self.precisionTunings = Self.loadPrecisionTunings()
        self.defaultFenceRadius = UserDefaults.standard.double(forKey: Keys.fenceRadius)
        self.shortRangeWakeEnabled = UserDefaults.standard.bool(forKey: Keys.shortRangeWake)
        let paused = UserDefaults.standard.object(forKey: Keys.pausedUntil) as? Date
        let restoredPause = paused.flatMap { $0 > Date() ? $0 : nil }
        self.pausedUntil = restoredPause
        // 只有暂停仍然有效时才认「车机触发」标记；过期暂停不恢复标记，避免残留标志误恢复用户的手动暂停
        self.isPausedByCarBluetooth = restoredPause != nil
            && UserDefaults.standard.bool(forKey: Keys.pausedByCarBluetooth)
        self.diagnostics = Self.loadDiagnostics()
        self.diagnosticsHistory = Self.loadDiagnosticsHistory()
        // 迁移：旧版本把当天流水只存在 daily 快照里，升级后并入历史流水，避免升级当天丢日志
        mergeLegacyEventsIntoHistory(self.diagnostics.recentEvents)
        LocationEngine.shared = self

        UIDevice.current.isBatteryMonitoringEnabled = true
        self.isCharging = AntiDriftGuard.isDeviceCharging()
        // 「本次充电不再锁定」只在仍处于充电状态时保留，拔线后重启则视为新的一次充电
        self.chargingLockSuppressed = UserDefaults.standard.bool(forKey: Keys.chargingLockSuppressed) && self.isCharging
        if !self.isCharging, UserDefaults.standard.bool(forKey: Keys.chargingLockSuppressed) {
            UserDefaults.standard.set(false, forKey: Keys.chargingLockSuppressed)
        }
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleBatteryStateChanged() }
        }

        manager.delegate = delegate
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = true
        manager.showsBackgroundLocationIndicator = false

        delegate.onAuthChange = { [weak self] m in
            Task { @MainActor in self?.authorizationChanged(m) }
        }
        delegate.onLocations = { [weak self] locations in
            Task { @MainActor in
                guard let self else { return }
                #if DEBUG
                if self.debugJoystickActive { return }
                #endif
                self.handleLocations(locations)
            }
        }
        delegate.onVisit = { [weak self] visit in
            Task { @MainActor in
                guard let self else { return }
                #if DEBUG
                if self.debugJoystickActive { return }
                #endif
                self.handleVisit(visit)
            }
        }
        delegate.onEnterRegion = { [weak self] region in
            Task { @MainActor in
                guard let self else { return }
                #if DEBUG
                if self.debugJoystickActive { return }
                #endif
                if region.identifier.hasPrefix(Self.placeFencePrefix) {
                    let idStr = String(region.identifier.dropFirst(Self.placeFencePrefix.count))
                    if let id = UUID(uuidString: idStr) { self.enteredPlaceRuleFence(id: id) }
                }
            }
        }
        delegate.onExitRegion = { [weak self] region in
            Task { @MainActor in
                guard let self else { return }
                #if DEBUG
                if self.debugJoystickActive { return }
                #endif
                if region.identifier == Self.fenceID {
                    self.leftFence()
                } else if region.identifier.hasPrefix(Self.placeFencePrefix) {
                    let idStr = String(region.identifier.dropFirst(Self.placeFencePrefix.count))
                    if let id = UUID(uuidString: idStr) { self.exitedPlaceRuleFence(id: id) }
                }
            }
        }
        delegate.onPauseUpdates = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                #if DEBUG
                if self.debugJoystickActive { return }
                #endif
                self.handleSystemPause()
            }
        }
        // ⚠️ 这个回调原先是空实现：`requestLocation` 失败（室内搜不到星 / 定位服务暂时不可用）时系统
        // **不会**自动重试，挂着的围栏进入复核就此静默失败，日志里只剩一条「进入地点」，
        // 用户看到的正是「日志说进入围栏了，实际停留没变，要手动打开 App 才变」。
        delegate.onFail = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                #if DEBUG
                if self.debugJoystickActive { return }
                #endif
                self.handleSingleLocationFailure()
            }
        }

        if isPaused { schedulePauseEnd() }
        pendingPoints = PendingTrackStore.load()
        restoreOpenStay()
        validateActiveTrip()
        #if DEBUG
        restorePersistedDebugJoystickStateIfNeeded()
        #endif

        if isRecording {
            // 修复重启/冷启动后已有未关闭停留时直接白烧 GPS 的问题：
            // 若当前已有超过休眠阈值的 openStay 且允许休眠，直接进入地理围栏休眠态。
            if let stay = openStay, allowsSettleSleep,
               Date().timeIntervalSince(stay.arrival) >= currentSettleDelay {
                resumeIntoSettledFence(for: stay)
            } else {
                start()
            }
        } else {
            releaseMonitoringForCurrentLockState()
        }
        refreshWatch()
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // 通知回调已在主队列：先同步排期「记录中断」提醒（applicationWillTerminate 只有几秒，
            // 整体包进 Task 会排在下一个 runloop 之后被系统杀掉），其余诊断写盘仍交给 MainActor 任务。
            RecordingWatch.armOnTerminateIfNeeded(isActive: self?.activeRecordingMirror.isActive ?? false)
            Task { @MainActor in self?.willTerminate() }
        }
        #if DEBUG
        if debugJoystickActive {
            suppressHardwareLocationManager()
            startDebugJoystickLoop()
        }
        #endif
    }

    /// Schedules or disarms the background recording interruption watchdog.
    func refreshWatch() {
        // 短距巡检期间定位硬件同样在跑（startUpdatingLocation），中断提醒也必须生效；
        // 原先只看 isUpdatingGPS，而巡检不会把它置 true，于是巡检期间守卫被整体关掉。
        let locating = isUpdatingGPS || isShortRangePatrol
        let watching = RecordingWatch.isOn && isRecording && locating && !isSettled && hasAlwaysPermission
        // 即使处于围栏/停留休眠态（isSettled == true），只要仍在录制且开启了中断提醒，被系统或手动杀掉时也应同步排期提醒。
        activeRecordingMirror.isActive = RecordingWatch.isOn && isRecording
        RecordingWatch.remindOfPause(isPausedIndefinitely && activeTripID == nil)
        guard watching else {
            if watchTask != nil {
                recordDiagnosticEvent(kind: "中断守卫", detail: "已关闭中断提醒守卫")
            }
            watchTask?.cancel()
            watchTask = nil
            RecordingWatch.disarm()
            return
        }
        guard watchTask == nil else { return }
        recordDiagnosticEvent(kind: "中断守卫", detail: "已开启后台记录中断提醒（\(Int(RecordingWatch.delay / 60)) 分钟无定位自动提醒）")
        RecordingWatch.clearDelivered()
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                RecordingWatch.arm()
                try? await Task.sleep(nanoseconds: UInt64(RecordingWatch.beat * 1_000_000_000))
                guard self != nil else { return }
            }
        }
    }

    private func willTerminate() {
        guard RecordingWatch.isOn, isRecording else { return }
        recordDiagnosticEvent(kind: "应用终止", detail: "记录进行中被关闭，3 秒后发送中断提醒")
        persistDiagnosticsHistory(force: true)
        persistDiagnostics(force: true)
        RecordingWatch.arm(after: 3)
    }

    /// Current physical memory footprint in MB (the metric iOS jetsam uses in background).
    static func currentMemoryMB() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int(info.phys_footprint / 1_048_576)
    }

    // MARK: - Diagnostics API

    func diagnosticsSnapshot() -> LocationDiagnostics {
        commitRunningDurations()
        persistDiagnostics(force: true)
        return diagnostics
    }

    /// 轻量只读快照（不触发 UserDefaults 写盘），供 DEBUG 实时诊断卡片高频刷新使用
    func liveDiagnosticsPreview() -> LocationDiagnostics {
        commitRunningDurations()
        return diagnostics
    }

    func resetDiagnostics() {
        let now = Date()
        diagnostics = LocationDiagnostics.empty(for: now)
        if isUpdatingGPS {
            gpsSessionStartedAt = now
            gpsSessionModeKey = currentModeKey
        }
        if isSettled {
            settledSessionStartedAt = now
        }
        persistDiagnostics(force: true)
    }

    /// 跨天保留的完整状态流转流水（最新在前）。今日统计仍按天重置，流水不会每天清空。
    func diagnosticsHistorySnapshot() -> [LocationDiagnosticEvent] {
        diagnosticsHistory
    }

    private var currentModeKey: String {
        activeTripID != nil ? "manual" : precision.rawValue
    }

    private var isHighPrecisionMode: Bool {
        activeTripID != nil || precision == .precise || precision == .continuous
    }

    private var allowsSettleSleep: Bool {
        activeTripID == nil && usesContinuousGPS && precision != .continuous
    }

    private var currentSettleDelay: TimeInterval {
        switch precision {
        case .precise: return Tuning.preciseSettleAfter
        case .battery: return 3 * 60
        default: return Tuning.balancedSettleAfter
        }
    }

    private var currentMinStepDistance: CLLocationDistance {
        // 手动记录沿用固定的 5m 步长；自动记录读取当前模式的用户参数（不会低于该模式的硬件距离过滤）
        if activeTripID != nil { return Tuning.preciseDistanceFilter }
        return tuning(for: precision).step
    }

    private var currentMaxAccuracy: CLLocationAccuracy {
        // 手动记录沿用固定的 100m 阈值；自动记录读取当前模式的用户参数
        if activeTripID != nil { return Tuning.maxAccuracy }
        let base = tuning(for: precision).accuracy
        // 巡航降级只在均衡模式生效，且不会比用户设定更严格
        return isAdaptiveCruise ? max(Tuning.maxAdaptiveAccuracy, base) : base
    }

    private static func loadPrecisionTunings() -> [String: PrecisionTuning] {
        guard let data = UserDefaults.standard.data(forKey: Keys.precisionTuning),
              let decoded = try? JSONDecoder().decode([String: PrecisionTuning].self, from: data) else {
            return [:]
        }
        var result: [String: PrecisionTuning] = [:]
        for (raw, tuning) in decoded {
            guard let precision = Precision(rawValue: raw) else { continue }
            result[raw] = tuning.clamped(for: precision)
        }
        return result
    }

    private static func loadDiagnostics() -> LocationDiagnostics {
        let today = LocationDiagnostics.currentDayKey()
        guard let data = UserDefaults.standard.data(forKey: Keys.diagnostics),
              let decoded = try? JSONDecoder().decode(LocationDiagnostics.self, from: data),
              decoded.dayKey == today else {
            return LocationDiagnostics.empty()
        }
        return decoded
    }

    private static func loadDiagnosticsHistory() -> [LocationDiagnosticEvent] {
        guard let data = UserDefaults.standard.data(forKey: Keys.diagnosticsHistory),
              let decoded = try? JSONDecoder().decode([LocationDiagnosticEvent].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.timestamp > $1.timestamp }
    }

    private func mergeLegacyEventsIntoHistory(_ events: [LocationDiagnosticEvent]) {
        guard !events.isEmpty else { return }
        var seen = Set(diagnosticsHistory.map { $0.id })
        var merged = diagnosticsHistory
        for event in events where !seen.contains(event.id) {
            seen.insert(event.id)
            merged.append(event)
        }
        merged.sort { $0.timestamp > $1.timestamp }
        if merged.count > Self.diagnosticsHistoryLimit {
            merged.removeLast(merged.count - Self.diagnosticsHistoryLimit)
        }
        diagnosticsHistory = merged
    }

    private func ensureDiagnosticsDay(_ now: Date = Date()) {
        let key = LocationDiagnostics.currentDayKey(now)
        if diagnostics.dayKey != key {
            diagnostics = LocationDiagnostics.empty(for: now)
            if isUpdatingGPS {
                gpsSessionStartedAt = now
                gpsSessionModeKey = currentModeKey
            }
            if isSettled {
                settledSessionStartedAt = now
            }
        }
    }

    private func commitRunningDurations(now: Date = Date()) {
        ensureDiagnosticsDay(now)
        if let started = gpsSessionStartedAt {
            let delta = max(0, now.timeIntervalSince(started))
            if delta > 0 {
                diagnostics.gpsActiveSeconds += delta
                let modeKey = gpsSessionModeKey ?? currentModeKey
                diagnostics.modeStats[modeKey, default: LocationModeUsage()].gpsSeconds += delta
            }
            gpsSessionStartedAt = isUpdatingGPS ? now : nil
            gpsSessionModeKey = isUpdatingGPS ? currentModeKey : nil
        }
        if let settledStart = settledSessionStartedAt {
            let delta = max(0, now.timeIntervalSince(settledStart))
            if delta > 0 {
                diagnostics.settledSeconds += delta
            }
            settledSessionStartedAt = isSettled ? now : nil
        }
    }

    private func currentBatteryPercent() -> Int? {
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return nil }
        return Int((level * 100).rounded())
    }

    private func recordDiagnosticEvent(kind: String, detail: String, wake: Bool = false) {
        let now = Date()
        ensureDiagnosticsDay(now)
        if wake {
            diagnostics.modeStats[currentModeKey, default: LocationModeUsage()].wakeEvents += 1
        }
        let event = LocationDiagnosticEvent(
            timestamp: now,
            kind: kind,
            detail: detail,
            batteryPercent: currentBatteryPercent()
        )
        diagnostics.recentEvents.insert(event, at: 0)
        if diagnostics.recentEvents.count > 200 {
            diagnostics.recentEvents.removeLast(diagnostics.recentEvents.count - 200)
        }
        diagnosticsHistory.insert(event, at: 0)
        if diagnosticsHistory.count > Self.diagnosticsHistoryLimit {
            diagnosticsHistory.removeLast(diagnosticsHistory.count - Self.diagnosticsHistoryLimit)
        }
        // 流水不能走 15 秒节流：后台围栏/显著位置唤醒只有几秒执行时间，
        // 15 秒窗口会让最后几条只留在内存里，进程被挂起或杀掉后冷启动读回旧快照就全丢了。
        persistDiagnosticsHistory(force: wake)
        persistDiagnostics(force: false)
    }

    /// 历史流水落盘。默认 1 秒节流 + 延迟补落盘；唤醒类事件与退后台强制立即写，
    /// 避免后台被系统挂起前最后几条只留在内存里。
    private func persistDiagnosticsHistory(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastHistoryPersistAt) >= Self.diagnosticsHistoryPersistInterval else {
            scheduleHistoryFlush()
            return
        }
        historyFlushTask?.cancel()
        historyFlushTask = nil
        lastHistoryPersistAt = now
        if let data = try? JSONEncoder().encode(diagnosticsHistory) {
            UserDefaults.standard.set(data, forKey: Keys.diagnosticsHistory)
        }
    }

    private func scheduleHistoryFlush() {
        guard historyFlushTask == nil else { return }
        historyFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.diagnosticsHistoryPersistInterval * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.historyFlushTask = nil
            self.persistDiagnosticsHistory(force: true)
        }
    }

    private func persistDiagnostics(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastDiagnosticsPersistAt) >= 15 else { return }
        lastDiagnosticsPersistAt = now
        if let data = try? JSONEncoder().encode(diagnostics) {
            UserDefaults.standard.set(data, forKey: Keys.diagnostics)
        }
    }

    // MARK: - Manual High-Precision Recording

    @discardableResult
    func beginRecording(activity: ActivityType, title: String) -> Trip {
        flushChunk(carryOver: true)
        let finalTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "\(activity.title) · \(Formatters.dayTitle(Date()))"
        let trip = Trip(
            title: finalTitle,
            startDate: Date(),
            endDate: nil,
            notes: "",
            coverEmoji: activity.emoji,
            activityRaw: activity.rawValue
        )
        store.upsertTrip(trip)
        activeTripID = trip.id
        UserDefaults.standard.set(trip.id.uuidString, forKey: Keys.activeTripID)
        recordDiagnosticEvent(kind: "手动记录", detail: "开始高精度记录：\(finalTitle)", wake: true)
        start()
        return trip
    }

    func endActiveRecording() {
        guard var trip = activeTrip else {
            activeTripID = nil
            UserDefaults.standard.removeObject(forKey: Keys.activeTripID)
            return
        }
        flushChunk(carryOver: true)
        trip.endDate = Date()
        store.upsertTrip(trip)
        activeTripID = nil
        UserDefaults.standard.removeObject(forKey: Keys.activeTripID)
        recordDiagnosticEvent(kind: "手动记录", detail: "结束手动记录")
        if isRecording { restart() } else { stop() }
    }

    private func validateActiveTrip() {
        guard let id = activeTripID else { return }
        if !store.trips.contains(where: { $0.id == id && $0.endDate == nil }) {
            activeTripID = nil
            UserDefaults.standard.removeObject(forKey: Keys.activeTripID)
        }
    }

    // MARK: - Permissions

    func requestWhenInUse() { manager.requestWhenInUseAuthorization() }

    func requestAlways() {
        // 直接调用系统弹窗升级为「始终允许」，不再通过 UserDefaults 拦截或自动跳转至设置页
        // （TrollStore 应用在系统设置首页没有独立入口，跳转 openSettingsURLString 无效）
        manager.requestAlwaysAuthorization()
    }

    private func authorizationChanged(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        isPreciseLocation = manager.accuracyAuthorization == .fullAccuracy
        // “始终”权限下关闭后台定位蓝条/灵动岛图标；仅“使用期间”时系统要求显示指示器才能后台持续定位
        manager.showsBackgroundLocationIndicator = !hasAlwaysPermission
        // 省电模式下 isUpdatingGPS 和 isSettled 均为 false，若已在监听则不重复调用 start() 重置围栏与消耗后台电量
        let alreadyMonitoringBattery = !usesContinuousGPS && isMonitoringSignificant && isMonitoringVisits
        if isRecording, hasAnyPermission, !isUpdatingGPS, !isSettled, !alreadyMonitoringBattery { start() }
        if !hasAnyPermission { activity = .unavailable }
    }

    private var usesContinuousGPS: Bool { activeTripID != nil || precision != .stayOnly }

    private var isHardwareGPSBlocked: Bool {
        #if DEBUG
        return debugJoystickActive
        #else
        return false
        #endif
    }

    private func resumeIntoSettledFence(for stay: Stay) {
        guard hasAnyPermission else {
            activity = authorization == .notDetermined ? .off : .unavailable
            return
        }
        commitRunningDurations()
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = !hasAlwaysPermission
        if !isHardwareGPSBlocked {
            manager.startMonitoringSignificantLocationChanges()
        }
        isMonitoringSignificant = true
        stopContinuousGPS()
        isSettled = true
        settledSessionStartedAt = Date()
        activity = .stationary
        syncPlaceRuleFences()
        setStayFence(around: stay.coordinate)
        if !isHardwareGPSBlocked {
            manager.startMonitoringVisits()
        }
        isMonitoringVisits = true
        let fenceR = Int(effectiveFenceRadius(for: stay.location).rounded())
        if shortRangeWakeEnabled && usesContinuousGPS {
            startShortRangePatrol(for: stay)
            recordDiagnosticEvent(kind: "恢复休眠", detail: "冷启动检测到既有停留，保持 \(fenceR)m 围栏 + 短距巡检")
        } else {
            recordDiagnosticEvent(kind: "恢复休眠", detail: "冷启动检测到既有停留，直接保持 \(fenceR)m 围栏休眠")
        }
        syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: true)
    }

    func refreshPlaceRuleFences() {
        syncPlaceRuleFences()
        if isSettled, let stay = openStay {
            setStayFence(around: stay.coordinate)
            checkOutOfFenceNow()
        }
    }

    private func requestSingleLocation(accuracy: CLLocationAccuracy = kCLLocationAccuracyNearestTenMeters, isManual: Bool = false) {
        #if DEBUG
        if debugJoystickActive {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.debugJoystickActive else { return }
                if let loc = self.makeDebugJoystickLocation() {
                    self.handleLocations([loc])
                }
            }
            return
        }
        #endif
        // 后台自动触发时增加 60 秒冷却防抖，防止小围栏抖动反复唤醒搜星耗电。
        // ⚠️ 冷却必须对省电模式同样生效：围栏进入复核现在会真正发起单次定位，
        // 若只在「仅停留」模式下限流，40m 小围栏在省电模式下抖动会反复烧 GPS。
        if !isManual {
            let now = Date()
            guard now.timeIntervalSince(lastBackgroundSingleLocationAt) >= 60 else {
                recordDiagnosticEvent(kind: "复核冷却", detail: "距上次后台单次定位不足 60 秒，跳过本次复核")
                // ⚠️ 不能只是 return：围栏进入复核的 pending 还挂着，而 60 秒内不会有第二次定位回来消费它，
                // 复核就此静默失败 —— 表现正是「日志说进入围栏了，实际停留没变，要手动打开 App 才变」。
                // 这里补发一次：冷却只该限制「抖动型重复拉起」，不该吞掉一次真正的围栏进入。
                schedulePendingRuleEntryRetry(after: 60 - now.timeIntervalSince(lastBackgroundSingleLocationAt))
                return
            }
            lastBackgroundSingleLocationAt = now
        }
        manager.desiredAccuracy = accuracy
        manager.requestLocation()
    }

    /// 围栏进入复核的兜底重试。
    /// `requestLocation` 只回一条定位：失败（`didFailWithError`）或精度不足时系统不会再主动给第二条，
    /// 不补发就只能干等到 120 秒超时，复核等于静默失败。延迟到冷却结束后重发一次（限 1 次）。
    private func schedulePendingRuleEntryRetry(after delay: TimeInterval) {
        guard let pending = pendingRuleEntry, pending.retries < 1 else { return }
        pendingRuleEntry = (pending.ruleID, pending.enteredAt, pending.retries + 1)
        let ruleID = pending.ruleID
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, delay) * 1_000_000_000))
            guard let self, self.isRecording else { return }
            // 120 秒窗口已过、或期间已经复核完/被清掉，就不再补发。
            guard let pending = self.pendingRuleEntry, pending.ruleID == ruleID,
                  Date().timeIntervalSince(pending.enteredAt) <= 120 else { return }
            guard self.store.placeRules.contains(where: { $0.id == ruleID && $0.isActive }) else { return }
            self.recordDiagnosticEvent(kind: "复核重试", detail: "上次单次定位未回或被冷却吞掉，补发一次围栏进入复核", wake: true)
            self.requestSingleLocation(accuracy: kCLLocationAccuracyHundredMeters, isManual: false)
        }
    }

    /// 单次定位失败时（`didFailWithError`）的兜底：系统不会自动重试，
    /// 挂着的围栏进入复核必须主动补发一次，否则用户只能靠手动打开 App 才会切换停留。
    func handleSingleLocationFailure() {
        guard pendingRuleEntry != nil else { return }
        recordDiagnosticEvent(kind: "定位失败", detail: "单次定位失败，补发一次围栏进入复核", wake: true)
        schedulePendingRuleEntryRetry(after: 2)
    }

    /// 当用户手动删除当前正在进行的停留时，立即同步清理内存中的 openStay 与停留围栏
    func handleDeletedStay(id: UUID) {
        guard openStay?.id == id else { return }
        openStay = nil
        anchor = nil
        let wasSettled = isSettled
        unsettle()
        recordDiagnosticEvent(kind: "删除停留", detail: "已清理被删除的当前停留状态")
        if wasSettled, isRecording, usesContinuousGPS, hasAnyPermission {
            start()
        }
    }

    /// 防御性校验：若 openStay 已被外部从数据库删除，立即清零避免阻塞后续定位建点
    private func pruneDeletedOpenStayIfNeeded() {
        if let stay = openStay, !store.stays.contains(where: { $0.id == stay.id }) {
            openStay = nil
            let wasSettled = isSettled
            unsettle()
            if wasSettled, isRecording, usesContinuousGPS, hasAnyPermission {
                start()
            }
            return
        }
        // 库里这条已经被闭合（例如手动把另一条改成"还在这里"后，旧的那条被自动结束）：
        // 改用库里最新的未结束停留，避免引擎继续往一条已结束的停留上追加
        if let stay = openStay,
           let latest = store.stays.first(where: { $0.id == stay.id }),
           latest.departure != nil {
            restoreOpenStay()
        }
    }

    func checkOutOfFenceNow() {
        guard isRecording, hasAnyPermission else { return }
        pruneDeletedOpenStayIfNeeded()
        if isSettled {
            requestSingleLocation(accuracy: kCLLocationAccuracyNearestTenMeters, isManual: true)
            recordDiagnosticEvent(kind: "位置复核", detail: "休眠期单次拉取定位，校验是否已离开围栏")
        } else if !usesContinuousGPS {
            pendingManualCoarseCheckAt = Date()
            requestSingleLocation(accuracy: kCLLocationAccuracyNearestTenMeters, isManual: true)
            recordDiagnosticEvent(kind: "位置复核", detail: "省电模式手动单次拉取定位")
        } else if !isUpdatingGPS {
            start()
        }
    }

    /// 供顶部信号强度徽章在省电/休眠模式下按需单次测信号（仅前台用户主动点击时触发，不增加后台耗电）
    func probeSignalNow() {
        guard hasAnyPermission else { return }
        if isRecording {
            checkOutOfFenceNow()
        } else {
            requestSingleLocation(accuracy: kCLLocationAccuracyNearestTenMeters, isManual: true)
        }
    }

    func reloadAfterRestore() {
        unsettle()
        stopContinuousGPS()
        pendingRuleEntry = nil
        anchor = nil
        lastAcceptedLocation = nil
        pendingPoints = []
        PendingTrackStore.save([])
        restoreOpenStay()
        validateActiveTrip()
        syncPlaceRuleFences()
        if isRecording {
            start()
        } else {
            releaseMonitoringForCurrentLockState()
        }
    }

    func start() {
        guard isRecording else { return }
        guard hasAnyPermission else {
            activity = authorization == .notDetermined ? .off : .unavailable
            return
        }
        unsettle()
        defer { refreshWatch() }
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = !hasAlwaysPermission
        if !isHardwareGPSBlocked {
            manager.startMonitoringSignificantLocationChanges()
        }
        isMonitoringSignificant = true
        syncPlaceRuleFences()
        activity = .starting

        guard usesContinuousGPS else {
            let wasMonitoringVisits = isMonitoringVisits
            stopContinuousGPS()
            if !isHardwareGPSBlocked {
                manager.startMonitoringVisits()
                if currentLocation == nil, let cached = manager.location {
                    currentLocation = cached
                }
            }
            isMonitoringVisits = true
            if let stay = openStay {
                needsInitialCoarseStay = false
                setStayFence(around: stay.coordinate)
            } else {
                // 仅停留模式刚打开记录时，仅做一次初始落点请求，后续完全不记录轨迹点
                needsInitialCoarseStay = true
                requestSingleLocation(accuracy: kCLLocationAccuracyHundredMeters)
            }
            activity = .stationary
            // 只在「真的从非监听切进监听」或距上次记录超过 10 分钟时才写日志，避免 start() 被反复调用时刷屏
            if !wasMonitoringVisits || lastStayOnlyMonitorLogAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                lastStayOnlyMonitorLogAt = Date()
                recordDiagnosticEvent(kind: "仅停留监听", detail: "零 GPS 采点，开启系统到访、活跃地点围栏与显著位置变化")
            }
            syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: true)
            return
        }

        manager.stopMonitoringVisits()
        isMonitoringVisits = false
        cruiseFastSamples = 0
        isAdaptiveCruise = false

        let highPrecision = isHighPrecisionMode
        let isBatteryTrackMode = (activeTripID == nil && precision == .battery)
        manager.activityType = highPrecision ? .fitness : .other
        if highPrecision {
            manager.desiredAccuracy = kCLLocationAccuracyBest
            manager.distanceFilter = Tuning.preciseDistanceFilter
        } else if isBatteryTrackMode {
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            manager.distanceFilter = Tuning.batteryDistanceFilter
        } else {
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager.distanceFilter = Tuning.balancedDistanceFilter
        }
        // 省电与均衡模式允许系统硬件协处理器自动暂停；精细/持续/手动/短距防漏模式保持 false 防止提前暂停。
        let allowAutoPause = isBatteryTrackMode || !(highPrecision || shortRangeWakeEnabled)
        manager.pausesLocationUpdatesAutomatically = allowAutoPause
        if !isHardwareGPSBlocked {
            manager.startUpdatingLocation()
        }
        markContinuousGPSStarted()
        let startDetail: String = {
            if activeTripID != nil { return "手动模式（Best · 5m · 不休眠）" }
            if precision == .continuous { return "持续模式（Best · 5m · 永不休眠）" }
            if precision == .precise { return "精细模式（Best · 5m）" }
            if isBatteryTrackMode { return "省电模式（100m · 150m粗采点 · 3分钟休眠）" }
            return "均衡模式（10m · 20m过滤 · \(allowAutoPause ? "自动暂停" : "短距防漏")）"
        }()
        recordDiagnosticEvent(kind: "启动 GPS", detail: startDetail, wake: true)
        syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: true)

        // 仅允许休眠的模式才排期休眠或静止兜底看门狗；持续模式保持全天候连续 GPS 不休眠
        if allowsSettleSleep {
            if openStay != nil {
                scheduleSettle()
            } else {
                scheduleIdleGuard()
            }
        }

        // [第三轮修复] 纳管 15 秒启动超时任务句柄，防止快速 stop/settle/restart 后残留任务篡改状态
        startingTimeoutTask?.cancel()
        startingTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.activity == .starting { self.activity = .stationary }
        }
    }

    private func scheduleIdleGuard() {
        idleGuardTask?.cancel()
        guard allowsSettleSleep, !isSettled else { return }
        let delay = currentSettleDelay
        let startedAt = Date()
        idleGuardTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.isRecording, self.usesContinuousGPS,
                  self.activeTripID == nil, !self.isSettled else { return }
            let movedSinceStart = self.lastSignificantMoveAt.map { $0 > startedAt } ?? false
            guard !movedSinceStart else { return }
            if self.openStay == nil {
                let fallbackManagerLoc: CLLocation? = self.isHardwareGPSBlocked ? nil : self.manager.location
                if let loc = self.anchor?.location ?? self.currentLocation ?? fallbackManagerLoc,
                   loc.horizontalAccuracy > 0, loc.horizontalAccuracy <= 250 {
                    self.promoteAnchorIfStill(at: loc)
                }
            }
            if self.openStay != nil {
                self.recordDiagnosticEvent(kind: "静止兜底", detail: "开启后持续未移动，自动建停留并休眠 GPS")
                self.settle()
            } else {
                // 地下室等完全无定位信号场景：超时先关连续 GPS，靠显著位置/到访恢复
                self.stopContinuousGPS()
                // [第三轮修复] 校验硬件定位屏蔽标志，避免虚拟摇杆模式下意外唤醒真机 CLVisit 硬件监听
                if !self.isHardwareGPSBlocked {
                    self.manager.startMonitoringVisits()
                }
                self.isMonitoringVisits = true
                self.activity = .stationary
                // 与 settle() 分支保持一致：状态已切到静止，必须同步手表/灵动岛，否则它们会一直停在「录制中」。
                self.refreshWatch()
                self.recordDiagnosticEvent(kind: "无信号休眠", detail: "长时间未获取到有效定位，暂关连续 GPS")
            }
        }
    }

    func stop(preserveCurrentStay: Bool = true) {
        unsettle()
        needsInitialCoarseStay = false
        pendingRuleEntry = nil
        pendingManualCoarseCheckAt = nil
        startingTimeoutTask?.cancel()
        startingTimeoutTask = nil
        idleGuardTask?.cancel()
        idleGuardTask = nil
        stopContinuousGPS()
        releaseMonitoringForCurrentLockState()
        flushChunk(carryOver: false)
        if let openStay { close(openStay, at: Date(), preserveShortStay: preserveCurrentStay) }
        anchor = nil
        dwellTask?.cancel()
        cancelLockReminderNotification()
        activity = .off
        refreshWatch()
        recordDiagnosticEvent(kind: "停止记录", detail: "已释放全部定位监听")
        persistDiagnostics(force: true)
    }

    private func restart() {
        guard isRecording else { return }
        flushChunk(carryOver: true)
        start()
    }

    private func markContinuousGPSStarted() {
        let now = Date()
        commitRunningDurations(now: now)
        isUpdatingGPS = true
        gpsSessionStartedAt = now
        gpsSessionModeKey = currentModeKey
    }

    private func stopContinuousGPS() {
        let now = Date()
        commitRunningDurations(now: now)
        manager.stopUpdatingLocation()
        isUpdatingGPS = false
        isShortRangePatrol = false
        isAdaptiveCruise = false
        cruiseFastSamples = 0
        gpsSessionStartedAt = nil
        gpsSessionModeKey = nil
    }

    private func startShortRangePatrol(for stay: Stay) {
        guard isRecording, isSettled, usesContinuousGPS, activeTripID == nil, shortRangeWakeEnabled else {
            stopShortRangePatrol()
            return
        }
        let activeRadius = effectiveFenceRadius(for: stay.location)
        let patrolFilter = min(80, max(25, (activeRadius * 0.75).rounded()))
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = !hasAlwaysPermission
        manager.activityType = .other
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = patrolFilter
        manager.pausesLocationUpdatesAutomatically = false
        if !isHardwareGPSBlocked {
            manager.startUpdatingLocation()
        }
        isShortRangePatrol = true
    }

    private func stopShortRangePatrol() {
        guard isShortRangePatrol else { return }
        isShortRangePatrol = false
        if !isUpdatingGPS {
            manager.stopUpdatingLocation()
        }
    }

    private func releaseAllMonitoring() {
        stopContinuousGPS()
        manager.stopMonitoringVisits()
        isMonitoringVisits = false
        manager.stopMonitoringSignificantLocationChanges()
        isMonitoringSignificant = false
        clearStayFence()
        clearPlaceRuleFences()
    }

    /// Wi-Fi 锁定专用：释放全部监听，但**保留基站级显著位置变化**。
    ///
    /// ⚠️ 不改 `releaseAllMonitoring()` 本身：快捷指令锁定必须真正 0 耗电。
    /// Wi-Fi 锁定不能 0 耗电——App 被系统彻底挂起后 `NWPathMonitor` 的回调也收不到，
    /// 不留这个唤醒源就永远检测不到「Wi-Fi 已断开」。显著位置变化是基站级，耗电极低，
    /// 代价是离开后要走出几百米才会被唤醒，**不是断开的那一瞬间**。
    private func releaseAllMonitoringKeepingSignificantChanges() {
        stopContinuousGPS()
        manager.stopMonitoringVisits()
        isMonitoringVisits = false
        if !isHardwareGPSBlocked {
            manager.startMonitoringSignificantLocationChanges()
        }
        isMonitoringSignificant = true
        clearStayFence()
        clearPlaceRuleFences()
    }

    /// 按当前锁定状态选择释放方式：Wi-Fi 锁定必须保留显著位置变化，快捷指令锁定真正 0 耗电。
    /// （冷启动 / 重载 / 停止记录时都可能落在 Wi-Fi 锁定态，不能一律走 `releaseAllMonitoring()`。）
    private func releaseMonitoringForCurrentLockState() {
        if isLockedByWiFi {
            releaseAllMonitoringKeepingSignificantChanges()
        } else {
            releaseAllMonitoring()
        }
    }

    func persistNow() {
        PendingTrackStore.save(pendingPoints)
        // 退后台时请求把最新快照落到串行 I/O 队列，并申请一小段后台执行时间。
        // 不能在主线程同步压缩 / 写盘：旧实现还会与 utility 队列里的旧快照并发写，
        // 旧快照晚完成时会把较新的快照覆盖回去。
        PendingTrackStore.requestFlushInBackground()
        commitRunningDurations()
        persistDiagnosticsHistory(force: true)
        persistDiagnostics(force: true)
        #if DEBUG
        if debugJoystickActive {
            persistDebugJoystickState()
        }
        #endif
    }

    func refreshState() {
        validateActiveTrip()
        if pausedUntil != nil, !isPaused { resume() }
        pruneDeletedOpenStayIfNeeded()
        // 回到前台时重新判断一次 Wi-Fi：锁定期间 App 可能被系统挂起过，
        // NWPathMonitor 不会补发挂起期间错过的路径变化（也可能仍连着但系统已经把 App 唤醒），
        // 这里强制拿一次当前路径，已断开就立刻解除锁定并恢复监听。
        if isLockedByWiFi || UserDefaults.standard.bool(forKey: WiFiLockWatcher.enabledKey) {
            WiFiLockWatcher.shared.refreshPathThenEvaluate()
        }
        if isRecording, !isSettled, (activity == .off || (usesContinuousGPS && !isUpdatingGPS && hasAnyPermission)) {
            start()
        } else if isRecording, isSettled, hasAnyPermission {
            // 前台打开 App 时做一次低功耗单次定位校验，防止小半径围栏（如 40m）系统漏报离开事件
            checkOutOfFenceNow()
        }
        syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: true)
    }

    func reloadAfterClear() {
        // 清空数据后库里已没有任何规则，但系统侧仍挂着停留围栏与地点围栏：
        // 不清掉的话，走出旧围栏仍会触发 leftFence() → performLeftFence() → start()，
        // 在空库上凭空重启连续 GPS（纯耗电）；isSettled 残留还会让 handleLocationsImpl
        // 走进「已休眠」分支静默吞掉定位，直到下次 refreshState() 才自愈。
        unsettle()
        clearPlaceRuleFences()
        openStay = nil
        pendingRuleEntry = nil
        anchor = nil
        lastAcceptedLocation = nil
        pendingPoints = []
        activeTripID = nil
        UserDefaults.standard.removeObject(forKey: Keys.activeTripID)
        PendingTrackStore.save([])
    }

    func pause(until date: Date? = nil, byCarBluetooth: Bool = false) {
        let target = date ?? .distantFuture
        pausedUntil = target
        isPausedByCarBluetooth = byCarBluetooth
        UserDefaults.standard.set(target, forKey: Keys.pausedUntil)
        UserDefaults.standard.set(byCarBluetooth, forKey: Keys.pausedByCarBluetooth)
        if activeTripID == nil { stop() }
        schedulePauseEnd()
        // 车机蓝牙触发的暂停不提醒：人在车上，手机本来就不该记录
        if !byCarBluetooth { schedulePauseEndReminder(at: target) }
        refreshWatch()
    }

    func resume() {
        resumeTask?.cancel()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["wt16.pause.end"])
        pausedUntil = nil
        isPausedByCarBluetooth = false
        UserDefaults.standard.removeObject(forKey: Keys.pausedUntil)
        UserDefaults.standard.removeObject(forKey: Keys.pausedByCarBluetooth)
        if isRecording { start() }
        // 暂停期间连上目标 Wi-Fi 不会锁定（暂停时 isRecording 为 false，setWiFiLockConnected 直接拒绝）。
        // 恢复记录后必须重新判断一次，否则人在家里会一直正常记录，直到下次网络路径变化或回到前台。
        if UserDefaults.standard.bool(forKey: WiFiLockWatcher.enabledKey) {
            WiFiLockWatcher.shared.refreshPathThenEvaluate()
        }
        refreshWatch()
    }

    /// 车机蓝牙连上/断开：连上就暂停手机记录（车机或行车记录仪会自己记），断开再恢复。
    /// 只恢复「自己因为车机暂停的那次」，用户手动暂停或手动恢复过都不会被覆盖。
    func setCarBluetoothConnected(_ connected: Bool) {
        if connected {
            guard !isPausedByCarBluetooth, !isPaused else { return }
            pause(byCarBluetooth: true)
        } else {
            guard isPausedByCarBluetooth else { return }
            resume()
        }
    }

    /// 快捷指令 / 手动一键「锁定当前停留点」：不结束 openStay，彻底释放全部定位监听（真正 0 耗电）
    func lockCurrentStayByShortcut() {
        isLockedByShortcut = true
        UserDefaults.standard.set(true, forKey: AntiDriftConfig.shortcutLockKey)
        unsettle()
        needsInitialCoarseStay = false
        pendingRuleEntry = nil
        pendingManualCoarseCheckAt = nil
        startingTimeoutTask?.cancel()
        startingTimeoutTask = nil
        idleGuardTask?.cancel()
        idleGuardTask = nil
        dwellTask?.cancel()
        if !isStayOnlyMode {
            flushChunk(carryOver: false)
        } else {
            pendingPoints = []
            PendingTrackStore.save([])
        }
        releaseAllMonitoring()
        activity = .stationary
        refreshWatch()
        scheduleLockReminderNotification()
        let placeName = openStay?.displayName ?? "当前位置"
        recordDiagnosticEvent(kind: "快捷指令锁定", detail: "已锁定「\(placeName)」并关闭全部后台定位（零耗电）")
        persistDiagnostics(force: true)
    }

    /// 快捷指令 / 手动一键「恢复定位记录」：解除停留锁定，无缝继续原有停留并按当前模式恢复监听
    func resumeFromShortcutLock() {
        let wasLocked = isLockedByShortcut
        isLockedByShortcut = false
        UserDefaults.standard.set(false, forKey: AntiDriftConfig.shortcutLockKey)
        cancelLockReminderNotification()
        let needsMonitoringRestore = isRecording && !isUpdatingGPS && !isSettled && !(isStayOnlyMode && isMonitoringVisits)
        guard wasLocked || needsMonitoringRestore else { return }
        recordDiagnosticEvent(kind: "快捷指令恢复", detail: "解除停留锁定，恢复\(precision.title)模式监听", wake: true)
        if isRecording {
            if let stay = openStay, allowsSettleSleep {
                resumeIntoSettledFence(for: stay)
                checkOutOfFenceNow()
            } else {
                start()
            }
        } else if isLockedByWiFi {
            // 叠在 Wi-Fi 锁定之上的快捷指令锁定刚解除，而 Wi-Fi 仍连着：快捷指令锁定走的是
            // `releaseAllMonitoring()`（真正 0 耗电），把基站级唤醒源也关掉了。此时必须补回来，
            // 否则 isLockedByWiFi 还挂着却再没有唤醒源，App 被挂起后永远发现不了 Wi-Fi 已断开。
            releaseAllMonitoringKeepingSignificantChanges()
        }
        refreshWatch()
        persistDiagnostics(force: true)
    }

    /// Wi-Fi 连上/断开：连上就锁定当前停留点（冻结停留、关掉 GPS 与全部定位监听），
    /// 断开再自动恢复。
    /// 只恢复「自己因为 Wi-Fi 锁定的那次」：用户手动暂停、手动解除快捷指令锁定都不会被覆盖。
    func setWiFiLockConnected(_ connected: Bool) {
        if connected {
            // 手动行程期间不锁：`isRecording` 在 activeTripID != nil 时恒为 true，会绕过位置锁定。
            // 真锁了的话 GPS 仍然开着（手动记录本来就不休眠），回到前台 / 车机蓝牙恢复 / 重载
            // 都会按 isRecording 重新 start()，等于一边锁着一边烧电，而且每次定位回调都要新建
            // 临时 monitor。手动行程语义上就是「我现在要完整记录」，不该被自动锁定打断。
            guard activeTripID == nil else { return }
            guard !isLockedByWiFi, !isLockedByShortcut, isRecording else { return }
            lockCurrentStayForWiFi()
        } else {
            guard isLockedByWiFi else { return }
            resumeFromWiFiLock()
        }
    }

    /// 连上指定 Wi-Fi：冻结当前停留并关掉 GPS 与全部定位监听（后台不耗电）。
    /// 与 `lockCurrentStayByShortcut()` 唯一区别：保留基站级显著位置变化作为唯一唤醒源，
    /// 否则 App 被挂起后永远检测不到「Wi-Fi 已断开」。
    func lockCurrentStayForWiFi() {
        guard !isLockedByShortcut else { return }
        isLockedByWiFi = true
        UserDefaults.standard.set(true, forKey: Keys.lockedByWiFi)
        unsettle()
        needsInitialCoarseStay = false
        pendingRuleEntry = nil
        pendingManualCoarseCheckAt = nil
        startingTimeoutTask?.cancel()
        startingTimeoutTask = nil
        idleGuardTask?.cancel()
        idleGuardTask = nil
        dwellTask?.cancel()
        if !isStayOnlyMode {
            flushChunk(carryOver: false)
        } else {
            pendingPoints = []
            PendingTrackStore.save([])
        }
        releaseAllMonitoringKeepingSignificantChanges()
        activity = .stationary
        refreshWatch()
        let placeName = openStay?.displayName ?? "当前位置"
        recordDiagnosticEvent(kind: "Wi-Fi 锁定", detail: "已锁定「\(placeName)」并关闭 GPS（保留基站级唤醒用于检测断开）")
        persistDiagnostics(force: true)
    }

    /// Wi-Fi 断开：解除 Wi-Fi 锁定，无缝继续原有停留并按当前模式恢复监听。
    /// - Parameter skipInitialRequest: 刚被「显著位置变化」唤醒时传 true：这条唤醒坐标马上会被
    ///   `handleLocationsImpl` 用掉，再额外发一次 `requestLocation` 只会白烧一次 GPS。
    func resumeFromWiFiLock(skipInitialRequest: Bool = false) {
        let wasLocked = isLockedByWiFi
        isLockedByWiFi = false
        UserDefaults.standard.set(false, forKey: Keys.lockedByWiFi)
        let needsMonitoringRestore = isRecording && !isUpdatingGPS && !isSettled && !(isStayOnlyMode && isMonitoringVisits)
        guard wasLocked || needsMonitoringRestore else { return }
        recordDiagnosticEvent(kind: "Wi-Fi 解锁", detail: "已断开指定 Wi-Fi，解除停留锁定，恢复\(precision.title)模式监听", wake: true)
        if isRecording {
            if let stay = openStay, allowsSettleSleep {
                resumeIntoSettledFence(for: stay)
                if !skipInitialRequest { checkOutOfFenceNow() }
            } else {
                start()
            }
        } else if wasLocked {
            // 锁定期间被暂停（手动暂停 / 车机蓝牙），随后 Wi-Fi 断开：标志已清，但 stop() 当时
            // 按 Wi-Fi 锁定保留了基站级显著位置变化。这里必须把它也释放掉，
            // 否则解锁后监听会无限期跑下去。暂停状态本身不动，等 resume() 自己恢复。
            releaseAllMonitoring()
        }
        refreshWatch()
        persistDiagnostics(force: true)
    }

    /// 锁定超时兜底本地提醒：若到了设定时间仍处于停留锁定态，推送通知提醒点击一键恢复
    private func scheduleLockReminderNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.lockReminderNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.lockReminderNotificationID])
        guard isLockedByShortcut, antiDriftConfig.enableLockReminder else { return }

        let now = Date()
        let cal = Calendar.current
        let clamped = ((antiDriftConfig.lockReminderMinutes % 1440) + 1440) % 1440
        var targetComps = cal.dateComponents([.year, .month, .day], from: now)
        targetComps.hour = clamped / 60
        targetComps.minute = clamped % 60
        targetComps.second = 0

        var fireDate = cal.date(from: targetComps) ?? now.addingTimeInterval(8 * 3600)
        if fireDate.timeIntervalSince(now) < 60 {
            fireDate = cal.date(byAdding: .day, value: 1, to: fireDate) ?? fireDate.addingTimeInterval(24 * 3600)
        }

        let triggerComps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let content = UNMutableNotificationContent()
        content.title = "定位仍处于锁定状态"
        let place = openStay?.displayName ?? "当前停留点"
        content.body = "「\(place)」的夜间停留锁定尚未解除，点击此通知立即恢复定位记录。"
        content.sound = .default
        content.categoryIdentifier = Self.lockReminderCategoryID
        content.userInfo = ["action": "resume_tracking"]

        let trigger = UNCalendarNotificationTrigger(dateMatching: triggerComps, repeats: false)
        center.add(UNNotificationRequest(identifier: Self.lockReminderNotificationID, content: content, trigger: trigger))
    }

    private func cancelLockReminderNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.lockReminderNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.lockReminderNotificationID])
    }

    /// 后台短唤醒保活封装：防止 iOS 16 在异步查询计步器/协处理器返回前挂起进程而静默丢弃事件
    private func runWithBackgroundTask(named name: String, operation: @escaping @MainActor () async -> Void) {
        let box = BackgroundTaskBox()
        box.begin(named: name)
        Task { @MainActor in
            defer { box.end() }
            await operation()
        }
    }

    private func handleBatteryStateChanged() {
        syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: false)
    }

    private func syncChargingStateAndLogIfNeeded(logIfAlreadyLocked: Bool) {
        let chargingNow = AntiDriftGuard.isDeviceCharging()
        let changed = (isCharging != chargingNow)
        if changed {
            isCharging = chargingNow
        }
        // 拔掉充电线即视为新的一次充电，自动复位「本次充电不再锁定」
        if !chargingNow, chargingLockSuppressed {
            chargingLockSuppressed = false
            UserDefaults.standard.set(false, forKey: Keys.chargingLockSuppressed)
        }
        guard antiDriftConfig.enableChargingLock, !chargingLockSuppressed, isRecording, !isLocationLocked else {
            if !chargingNow {
                hasLoggedInitialChargingLock = false
            }
            return
        }
        if chargingNow {
            if let stay = openStay {
                if changed || (logIfAlreadyLocked && !hasLoggedInitialChargingLock) {
                    hasLoggedInitialChargingLock = true
                    recordDiagnosticEvent(kind: "充电锁定", detail: "已插电，冻结当前停留「\(stay.displayName)」防漂移")
                }
                if isUpdatingGPS && allowsSettleSleep && !isSettled {
                    settle()
                }
            }
        } else {
            hasLoggedInitialChargingLock = false
            if changed, openStay != nil {
                recordDiagnosticEvent(kind: "充电解锁", detail: "已拔掉充电线，解除充电停留锁定")
            }
        }
    }

    private func schedulePauseEnd() {
        resumeTask?.cancel()
        guard let pausedUntil, pausedUntil != .distantFuture else { return }
        let delay = max(1, pausedUntil.timeIntervalSinceNow)
        resumeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.resume()
        }
    }

    private func schedulePauseEndReminder(at date: Date) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["wt16.pause.end"])
        guard date != .distantFuture, date.timeIntervalSinceNow > 60 else { return }
        let content = UNMutableNotificationContent()
        content.title = "暂停结束了"
        content.body = "打开漫迹 iOS 16，继续记录你的足迹。"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: date.timeIntervalSinceNow, repeats: false)
        center.add(UNNotificationRequest(identifier: "wt16.pause.end", content: content, trigger: trigger))
    }

    private func handleSystemPause() {
        guard isRecording, allowsSettleSleep else { return }
        ensureDiagnosticsDay()
        diagnostics.systemPauseCount += 1
        activity = .stationary
        if let loc = lastAcceptedLocation { promoteAnchorIfStill(at: loc) }
        flushChunk(carryOver: true)
        if openStay != nil, (precision == .balanced || precision == .battery) {
            let fenceR = openStay.map { Int(effectiveFenceRadius(for: $0.location).rounded()) } ?? Int(effectiveDefaultFenceRadius.rounded())
            recordDiagnosticEvent(kind: "系统暂停", detail: "硬件判定静止，立即切换 \(fenceR)m 围栏休眠")
            settle()
        } else {
            recordDiagnosticEvent(kind: "系统暂停", detail: "已排期进入地理围栏休眠")
            scheduleSettle()
        }
    }

    private func updateAdaptiveCruise(for location: CLLocation) {
        guard precision == .balanced, activeTripID == nil, isUpdatingGPS else { return }
        let speed = location.speed
        if speed >= 10 {
            cruiseFastSamples += 1
            if !isAdaptiveCruise || manager.distanceFilter < 55 {
                isAdaptiveCruise = true
                manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                manager.distanceFilter = 60
                recordDiagnosticEvent(kind: "巡航省电", detail: "车速巡航降级为 100m 精度 / 60m 过滤")
            }
        } else if speed >= 3 {
            cruiseFastSamples += 1
            if cruiseFastSamples >= 2 && !isAdaptiveCruise {
                isAdaptiveCruise = true
                manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                manager.distanceFilter = 35
                recordDiagnosticEvent(kind: "巡航省电", detail: "稳定移动降级为 100m 精度 / 35m 过滤")
            }
        } else if speed >= 0 && speed < 2.2 {
            cruiseFastSamples = 0
            if isAdaptiveCruise {
                isAdaptiveCruise = false
                manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
                manager.distanceFilter = Tuning.balancedDistanceFilter
                recordDiagnosticEvent(kind: "恢复精度", detail: "低速/转弯恢复 10m 精度 / 20m 过滤")
            }
        }
    }

    private func handleLocations(_ locations: [CLLocation]) {
        if isLockedByWiFi {
            // 手动行程（activeTripID != nil）期间不能被 Wi-Fi 锁定：见 setWiFiLockConnected 的注释。
            // 万一标志还在（例如旧版本留下的），这里必须放行，否则手动记录会全程没有轨迹点。
            guard activeTripID == nil else {
                if isLockedByWiFi {
                    isLockedByWiFi = false
                    UserDefaults.standard.set(false, forKey: Keys.lockedByWiFi)
                }
                handleLocationsImpl(locations)
                return
            }
            // Wi-Fi 锁定期间能收到的定位回调只可能来自基站级显著位置变化（唯一保留的唤醒源）。
            // App 被系统挂起时 NWPathMonitor 的回调收不到，旧缓存可能已经过期，
            // 所以这里用全新的 monitor 重新读一次网络路径：
            // · 仍连着 → 直接返回，保持锁定、继续 0 GPS（`handleLocationsImpl` 本来也会因 !isRecording 返回）；
            // · 已断开 → 解除锁定并**把这条唤醒坐标交给正常管线**：基站级坐标精度不够（常 >300m），
            //   不重投一次会被围栏判定整段丢掉，等于白唤醒几百米。
            //
            // `notifies: false`：这次判断**不**走 watcher 的 onChange。否则它会先用默认参数
            // 调一次 `resumeFromWiFiLock()`，多发一次 `requestLocation`，同一条唤醒坐标还会被
            // 两条管线各处理一遍。解锁统一在下面用 `skipInitialRequest: true` 做一次。
            WiFiLockWatcher.shared.refreshPathThenEvaluate(notifies: false) { [weak self] disconnected in
                guard let self, disconnected == true else { return }
                if self.isLockedByWiFi { self.resumeFromWiFiLock(skipInitialRequest: true) }
                self.handleLocationsImpl(locations)
            }
            return
        }
        #if DEBUG
        let t0 = CFAbsoluteTimeGetCurrent()
        handleLocationsImpl(locations)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        wtPerfTiming("后台定位回调", ms, "点数 \(locations.count) · 模式 \(currentModeKey)", thresholdMs: 60, minInterval: 5)
        #else
        handleLocationsImpl(locations)
        #endif
    }

    private func handleLocationsImpl(_ locations: [CLLocation]) {
        guard isRecording else {
            // 未开启记录时仍要接受单次定位（信号徽章探测 / 手动位置复核），
            // 否则 probeSignalNow() 发出的 requestLocation 会被整段丢弃，currentLocation 永远不更新。
            if let last = locations.last, last.horizontalAccuracy > 0 {
                publishLocationIfNeeded(last, force: true)
            }
            return
        }
        if pausedUntil != nil, !isPaused { resume() }

        let now = Date()
        if isUpdatingGPS, !isSettled, let last = lastFixAt, now.timeIntervalSince(last) > 120 {
            let mem = Self.currentMemoryMB().map { " · 内存 \($0)MB" } ?? ""
            recordDiagnosticEvent(kind: "定位恢复", detail: "中断 \(Int(now.timeIntervalSince(last))) 秒后恢复定位\(mem)")
        }
        if isUpdatingGPS && !isSettled { lastFixAt = now }

        ensureDiagnosticsDay()
        diagnostics.totalLocationCallbacks += locations.count
        diagnostics.modeStats[currentModeKey, default: LocationModeUsage()].locationCallbacks += locations.count

        if isSettled, let stay = openStay, let last = locations.last {
            publishLocationIfNeeded(last)
            // 过滤冷启动或单次复核时系统下发的过期缓存定位，防止旧坐标误关当前停留
            guard abs(last.timestamp.timeIntervalSince(engineNow)) < 5 * 60, last.timestamp >= stay.arrival else {
                // ⚠️ 挂着的围栏进入复核不能跟着这条过期定位一起被吞掉：`requestLocation` 只回这一条，
                // 这里 return 之后 120 秒窗口内不会再有第二条定位来消费 pending，复核就静默失败了。
                // 表现仍是「日志说进入围栏了，实际停留没变，要手动打开 App 才变」。
                if pendingRuleEntry != nil {
                    recordDiagnosticEvent(kind: "定位过期", detail: "围栏进入复核拿到的定位已过期，补发一次")
                    schedulePendingRuleEntryRetry(after: 2)
                }
                setActivityIfChanged(.stationary)
                persistDiagnostics(force: false)
                return
            }
            let activeRadius = effectiveFenceRadius(for: stay.location)
            let dist = last.distance(from: stay.location)
            // 围栏进入复核：休眠期收到「进入活跃地点围栏」后发起的那次单次定位回到这里。
            // ⚠️ 旧实现这段复核逻辑只存在于 `handleCoarse`（仅停留模式），而休眠态在它之前
            // 就整块 return，于是 `pendingRuleEntry` 在省电/均衡/精细模式下永远无人消费——
            // 表现为「日志说进入围栏了，实际停留没变，要手动打开 App 才变」。
            if let pending = pendingRuleEntry {
                if Date().timeIntervalSince(pending.enteredAt) > 120 {
                    pendingRuleEntry = nil
                    recordDiagnosticEvent(kind: "复核超时", detail: "围栏进入复核超过 120 秒未获准确定位，已放弃")
                } else if let rule = store.placeRules.first(where: { $0.id == pending.ruleID && $0.isActive }) {
                    let ruleTolerance = min(last.horizontalAccuracy, 20)
                    let distToRule = last.distance(from: rule.location)
                    // ⚠️ 无论精度够不够、复核过没过，都绝不能在这里 return：
                    // 下面常规的超出围栏判定仍要照常执行，否则这条定位会被整段吞掉，
                    // 人真的已经离开当前停留时反而不会唤醒 GPS。
                    if last.horizontalAccuracy > 80 {
                        // 精度不足：保留 pending，但**必须主动补发**一次定位。
                        // `requestLocation` 只回这一条，系统不会再主动给第二条，
                        // 只「等下一条」就等于干等到 120 秒超时，复核静默失败 ——
                        // 用户看到的还是「日志说进入围栏了，实际停留没变，要手动打开 App 才变」。
                        recordDiagnosticEvent(kind: "精度不足", detail: "围栏进入复核精度 \(Int(last.horizontalAccuracy.rounded()))m > 80m，补发一次更准的定位")
                        schedulePendingRuleEntryRetry(after: 2)
                    } else if distToRule <= rule.radius + ruleTolerance {
                        pendingRuleEntry = nil
                        guard !isLocationLocked else {
                            recordDiagnosticEvent(kind: "位置锁定", detail: "当前停留点已被锁定，忽略进入「\(rule.name)」围栏")
                            setActivityIfChanged(.stationary)
                            persistDiagnostics(force: false)
                            return
                        }
                        guard close(stay, at: last.timestamp) else {
                            setActivityIfChanged(.stationary)
                            persistDiagnostics(force: false)
                            return
                        }
                        clearStayFence()
                        beginStay(from: (last, last.timestamp, last.coordinate.latitude, last.coordinate.longitude, 1), matchedRule: rule)
                        setStayFence(around: last.coordinate)
                        // 休眠态下已直接换成新停留，必须同步刷新手表/灵动岛与运行计时，
                        // 否则它们会一直停在新停留建立之前的旧状态上。
                        refreshWatch()
                        activity = .stationary
                        recordDiagnosticEvent(kind: "围栏复核", detail: "实测进入 \(rule.name)（距中心 \(Int(distToRule))m，精度 \(Int(last.horizontalAccuracy.rounded()))m），已切换停留", wake: true)
                        persistDiagnostics(force: false)
                        return
                    } else {
                        pendingRuleEntry = nil
                        recordDiagnosticEvent(kind: "忽略漂移", detail: "围栏 \(rule.name) 复核未通过（实测距中心 \(Int(distToRule))m，精度 \(Int(last.horizontalAccuracy.rounded()))m）")
                    }
                } else {
                    pendingRuleEntry = nil
                }
            }
            // 常规唤醒要求精度 <= 300m 且超出围栏；若为高速/跨区显著位置变化（位移 > max(3倍围栏, 600m) 且精度 <= 1500m）也立即唤醒避免漏掉整段高速
            let normalExit = last.horizontalAccuracy > 0 && last.horizontalAccuracy <= 300 && dist > activeRadius + min(last.horizontalAccuracy, 80)
            let slcHighwayExit = last.horizontalAccuracy > 0 && last.horizontalAccuracy <= 1500 && dist > max(activeRadius * 3, 600)
            if normalExit || slcHighwayExit {
                if isLocationLocked {
                    setActivityIfChanged(.stationary)
                    persistDiagnostics(force: false)
                    return
                }
                let chargingLocked = antiDriftConfig.enableChargingLock && !chargingLockSuppressed && AntiDriftGuard.isDeviceCharging()
                let clearlyDrivingAway = (last.speed >= 5.0) || (dist > max(activeRadius * 3, 1500))
                if chargingLocked && !clearlyDrivingAway {
                    recordDiagnosticEvent(kind: "充电锁定", detail: "设备正在充电且未显著位移，保持停留休眠")
                    setActivityIfChanged(.stationary)
                    persistDiagnostics(force: false)
                    return
                }
                recordDiagnosticEvent(kind: "超出围栏", detail: "实测距停留点 \(Int(dist))m（精度 \(Int(last.horizontalAccuracy))m / 阈值 \(Int(activeRadius))m），唤醒 GPS", wake: true)
                if pendingPoints.isEmpty {
                    // 起点时间必须严格早于下面紧接着追加的实测点，否则两点的 timestamp 相同
                    pendingPoints = [TrackPoint(CLLocation(coordinate: stay.coordinate, altitude: 0, horizontalAccuracy: 10,
                                                           verticalAccuracy: -1, timestamp: last.timestamp.addingTimeInterval(-1)))]
                }
                lastSignificantMoveAt = last.timestamp
                // 关闭失败（乱序/过期时间戳导致 date < arrival）时绝不能继续唤醒 GPS，
                // 否则刚启动的连续定位会被 detectStay 立刻判回"仍在停留"并重新休眠。
                guard close(stay, at: last.timestamp) else {
                    setActivityIfChanged(.stationary)
                    persistDiagnostics(force: false)
                    return
                }
                performLeftFence()
                if last.horizontalAccuracy <= 1500 {
                    pendingPoints.append(TrackPoint(last))
                    lastAcceptedLocation = last
                }
            } else {
                // 仍在围栏内休眠：保持静止态直接返回，避免穿透后因单次定位 speed == -1 被误判为移动中
                setActivityIfChanged(.stationary)
            }
            persistDiagnostics(force: false)
            return
        }

        if !usesContinuousGPS {
            handleCoarse(locations)
            return
        }

        // 地下室/飞行模式等「无信号休眠」后，若显著位置变化重新送来有效定位，立即重启连续 GPS 解除死锁
        if !isUpdatingGPS, !isSettled, hasAnyPermission,
           locations.contains(where: { $0.horizontalAccuracy > 0 && $0.horizontalAccuracy <= 1500 }) {
            recordDiagnosticEvent(kind: "信号恢复", detail: "无信号休眠后重新收到有效定位，恢复连续 GPS", wake: true)
            start()
        }

        for location in locations {
            publishLocationIfNeeded(location)
            if activity == .starting {
                setActivityIfChanged(location.speed > 0.5 ? .moving : .stationary)
            }
            guard location.horizontalAccuracy > 0, location.horizontalAccuracy <= currentMaxAccuracy else { continue }
            guard abs(location.timestamp.timeIntervalSince(engineNow)) < 180 else { continue }
            guard !isJump(location) else { continue }

            // 原地刚开启记录时：仅在精度足够高（≤50m）且处于静止/极低速时立刻建立临时停留点，
            // 既能马上看到当前位置，又防止基站粗定位把点位甩飞几公里。
            // 后台冷启动首帧可能没有速度，不能把路边位置误当成初始停留点。
            if openStay == nil, anchor == nil, activeTripID == nil,
               UIApplication.shared.applicationState != .background,
               location.horizontalAccuracy <= 50,
               (location.speed < 0 || location.speed < 2.0) {
                beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1))
                activity = .stationary
                recordDiagnosticEvent(kind: "初始落点", detail: "精度 \(Int(location.horizontalAccuracy.rounded()))m，已立即建立临时停留点")
            }

            updateAdaptiveCruise(for: location)
            let isStationarySample: Bool
            if location.speed >= 0 {
                isStationarySample = location.speed < 0.8
            } else if openStay != nil {
                isStationarySample = true
            } else if let ref = lastAcceptedLocation ?? anchor?.location {
                isStationarySample = location.distance(from: ref) < 15
            } else {
                isStationarySample = true
            }
            setActivityIfChanged(isStationarySample ? .stationary : .moving)
            if !noteFlight(to: location) { bridgeGap(to: location) }
            record(location)
            detectStay(with: location)
        }
        persistDiagnostics(force: false)
    }

    private func handleCoarse(_ locations: [CLLocation]) {
        pruneDeletedOpenStayIfNeeded()
        var added = 0
        for location in locations where location.horizontalAccuracy > 0 && location.horizontalAccuracy <= Tuning.coarseAccuracy {
            // 过滤冷启动时系统下发的过期缓存定位（>5分钟前），防止旧坐标把当前正在进行的停留点误关误删
            guard abs(location.timestamp.timeIntervalSince(engineNow)) < 5 * 60 else { continue }
            currentLocation = location
            noteFlight(to: location)
            lastAcceptedLocation = nil
            if let manualAt = pendingManualCoarseCheckAt, Date().timeIntervalSince(manualAt) > 60 {
                pendingManualCoarseCheckAt = nil
            }
            let ruleTolerance = min(location.horizontalAccuracy, 20)
            // 若正在复核省电模式活跃围栏进入事件（无论当前 openStay 是否已关闭），只要实测精度 ≤80m 且落在目标围栏容差内，直接切换/建立新停留
            if let pending = pendingRuleEntry {
                if Date().timeIntervalSince(pending.enteredAt) > 120 {
                    pendingRuleEntry = nil
                } else if let rule = store.placeRules.first(where: { $0.id == pending.ruleID && $0.isActive }) {
                    // ⚠️ 精度不足时**只跳过本次复核**，绝不能 `continue` 丢掉整条定位：
                    // 旧实现的 `continue` 会让后续停留判定全部不执行，而 pending 又不清除，
                    // 于是复核永远等不到下一次定位，整条粗定位白丢。
                    // 这里保留 pending，在 120 秒窗口内等下一条更准的定位再复核。
                    if location.horizontalAccuracy <= 80 {
                        let dist = location.distance(from: rule.location)
                        if dist <= rule.radius + ruleTolerance {
                            pendingRuleEntry = nil
                            if let existing = openStay {
                                let existingDist = rule.location.distance(from: existing.location)
                                let alreadySame = existingDist <= rule.radius + 15 || existing.customName == rule.name || existing.placeName == rule.name
                                if alreadySame {
                                    activity = .stationary
                                    continue
                                }
                                // 与休眠态复核（见上）和超出围栏分支保持一致：关不掉（乱序时间戳导致
                                // date < arrival，close() 会直接 return false 且不动 openStay）时
                                // 绝不能继续切换停留，否则上一条记录还开着就再建一条，
                                // 两条重叠记录会被后续的重叠清理删掉其中一条。
                                guard close(existing, at: location.timestamp) else {
                                    activity = .stationary
                                    continue
                                }
                                clearStayFence()
                            }
                            needsInitialCoarseStay = false
                            pendingManualCoarseCheckAt = nil
                            beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1), matchedRule: rule)
                            setStayFence(around: location.coordinate)
                            activity = .stationary
                            recordDiagnosticEvent(kind: "围栏复核", detail: "实测进入 \(rule.name)（距中心 \(Int(dist))m，精度 \(Int(location.horizontalAccuracy.rounded()))m）")
                        } else {
                            // 省电模式不再后台挂起 35 秒重试，直接释放让系统尽快休眠省电
                            pendingRuleEntry = nil
                            recordDiagnosticEvent(kind: "忽略漂移", detail: "围栏 \(rule.name) 复核未通过（实测距中心 \(Int(dist))m）")
                        }
                        continue
                    }
                    // 精度不足：与休眠态复核同一条理由，必须主动补发一次定位。
                    // `requestLocation` 只回这一条，「等下一条」就等于干等到 120 秒超时，复核静默失败。
                    recordDiagnosticEvent(kind: "精度不足", detail: "围栏进入复核精度 \(Int(location.horizontalAccuracy.rounded()))m > 80m，补发一次更准的定位")
                    schedulePendingRuleEntryRetry(after: 2)
                } else {
                    pendingRuleEntry = nil
                }
            }
            if openStay == nil {
                // 仅在刚开启省电模式时建立一次初始停留点，避免移动途中每次离开停留后把下一个点误建成新停留并切碎轨迹
                if needsInitialCoarseStay {
                    guard location.horizontalAccuracy <= 80 else { continue }
                    needsInitialCoarseStay = false
                    if location.speed < 0 || location.speed < 2.0 {
                        pendingManualCoarseCheckAt = nil
                        let matchedRule = store.activePlaceRule(containing: location, tolerance: ruleTolerance)
                        beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1), matchedRule: matchedRule)
                        setStayFence(around: location.coordinate)
                        activity = .stationary
                        recordDiagnosticEvent(kind: "初始落点", detail: "省电模式精度 \(Int(location.horizontalAccuracy.rounded()))m，已建立临时停留点")
                        continue
                    }
                }
                // 实测已落入某个活跃常用地点围栏内且处于低速/静止时，直接建立停留
                if location.horizontalAccuracy <= 80, (location.speed < 0 || location.speed < 2.5),
                   let rule = store.activePlaceRule(containing: location, tolerance: ruleTolerance) {
                    pendingManualCoarseCheckAt = nil
                    beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1), matchedRule: rule)
                    setStayFence(around: location.coordinate)
                    activity = .stationary
                    recordDiagnosticEvent(kind: "进入地点", detail: "实测到达 \(rule.name)（精度 \(Int(location.horizontalAccuracy.rounded()))m）")
                    continue
                }
                // 用户手动触发位置复核：若当前高精度且静止/无速度，立即建立当前位置的临时停留
                if pendingManualCoarseCheckAt != nil, location.horizontalAccuracy <= 80, (location.speed < 0 || location.speed < 2.0) {
                    pendingManualCoarseCheckAt = nil
                    let matchedRule = store.activePlaceRule(containing: location, tolerance: ruleTolerance)
                    beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1), matchedRule: matchedRule)
                    setStayFence(around: location.coordinate)
                    activity = .stationary
                    recordDiagnosticEvent(kind: "手动定位", detail: "省电模式手动定位精度 \(Int(location.horizontalAccuracy.rounded()))m，已建立临时停留点")
                    continue
                }
                // 移动途中仅当连续在停留半径（100m）范围内停留满当前模式阈值才建立停留，彻底避免每走一点就切出一段碎行程
                if var current = anchor, location.distance(from: current.location) <= Tuning.stayRadius {
                    current.latSum += location.coordinate.latitude
                    current.lonSum += location.coordinate.longitude
                    current.count += 1
                    anchor = current
                    if location.timestamp.timeIntervalSince(current.since) >= currentModeMinDwellDuration {
                        beginStay(from: current)
                        setStayFence(around: current.location.coordinate)
                        activity = .stationary
                        continue
                    }
                } else {
                    anchor = (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1)
                }
            } else if let stay = openStay {
                let isManualCheck = (pendingManualCoarseCheckAt != nil)
                let dist = location.distance(from: stay.location)
                // 省电模式防室内基站/Wi-Fi夜间漂移误判离开：要求复核精度 ≤100m，且超出 max(围栏半径, 80m) + max(定位精度, 35m)
                let threshold = max(effectiveStayRadius(for: stay.location), 80) + max(location.horizontalAccuracy, 35)
                let confirmedLeave = (location.horizontalAccuracy <= 100 && dist > threshold) || (location.horizontalAccuracy <= 1500 && dist > max(threshold * 2, 1200))
                let currentRule = store.activePlaceRule(containing: stay.location, tolerance: 20)
                let matchedNewRule: PlaceRule? = (location.horizontalAccuracy <= 80 && (location.speed < 0 || location.speed < 2.5))
                    ? store.activePlaceRule(containing: location, tolerance: ruleTolerance)
                    : nil
                // 用户手动触发位置复核时，若实测精度 ≤80m 且已明确落入另一个不同的活跃地点围栏，允许直接跨出相邻围栏切换（不受 80+65m 放大阈值阻塞）
                let manualSwitchedToDifferentRule = isManualCheck && matchedNewRule != nil && matchedNewRule?.id != currentRule?.id

                if (confirmedLeave || manualSwitchedToDifferentRule) && location.timestamp > stay.arrival {
                    if isLocationLocked {
                        if isManualCheck {
                            pendingManualCoarseCheckAt = nil
                            recordDiagnosticEvent(kind: "手动定位跳过", detail: "当前处于位置锁定状态，保持「\(stay.displayName)」")
                        }
                        continue
                    }
                    // 充电锁定时，若速度 >= 18km/h、实测已远离停留点超过 1.5km，或为用户手动触发位置复核，放行切换
                    let chargingLocked = antiDriftConfig.enableChargingLock && !chargingLockSuppressed && AntiDriftGuard.isDeviceCharging()
                    let clearlyDrivingAway = (location.speed >= 5.0) || (dist > max(threshold * 3, 1500))
                    if chargingLocked && !clearlyDrivingAway && !isManualCheck {
                        recordDiagnosticEvent(kind: "充电锁定", detail: "设备正在充电且未显著位移，保持当前停留「\(stay.displayName)」")
                        continue
                    }
                    close(stay, at: location.timestamp)
                    clearStayFence()
                    if location.horizontalAccuracy <= 80, (location.speed < 0 || location.speed < 2.5),
                       let rule = matchedNewRule ?? store.activePlaceRule(containing: location, tolerance: ruleTolerance) {
                        pendingManualCoarseCheckAt = nil
                        needsInitialCoarseStay = false
                        beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1), matchedRule: rule)
                        setStayFence(around: location.coordinate)
                        activity = .stationary
                        recordDiagnosticEvent(kind: "切换地点", detail: "离开旧停留并实测到达 \(rule.name)（精度 \(Int(location.horizontalAccuracy.rounded()))m）")
                        continue
                    }
                    if isManualCheck, location.horizontalAccuracy <= 80, (location.speed < 0 || location.speed < 2.0) {
                        pendingManualCoarseCheckAt = nil
                        needsInitialCoarseStay = false
                        let matchedRule = store.activePlaceRule(containing: location, tolerance: ruleTolerance)
                        beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1), matchedRule: matchedRule)
                        setStayFence(around: location.coordinate)
                        activity = .stationary
                        recordDiagnosticEvent(kind: "手动定位", detail: "仅停留模式手动定位已离开旧停留，并建立新停留（精度 \(Int(location.horizontalAccuracy.rounded()))m）")
                        continue
                    }
                    recordDiagnosticEvent(kind: "离开停留", detail: "实测距「\(stay.displayName)」\(Int(dist.rounded()))m（精度 \(Int(location.horizontalAccuracy.rounded()))m，阈值 \(Int(threshold.rounded()))m），结束当前停留")
                    anchor = (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1)
                    activity = .moving
                } else {
                    // 「二次吸附」只用于**还没有地点身份**的临时停留：定位收敛后确认它其实落在某个活跃地点内，
                    // 把名字和坐标补上。
                    // ⚠️ 绝不允许改写一条**已经有名字**的停留 —— 那等于把一次真实到访原地改成另一个地点。
                    // 旧实现只用 `activePlaceRule(containing: stay.location)`（容差 0）判断"无名"，
                    // 停留点稍微漂出规则半径（例如 40m 规则实测距中心 43m）就会被误判为无名，
                    // 随后被改名改坐标成另一个邻近地点，数小时的停留记录就此消失。
                    // 现在：规则判断带 20m 容差，且停留已有 customName 时一律不吸附。
                    // 真正的换地点交给「围栏复核 / 离开停留」路径处理（它们会关闭旧停留并新建，保留两条记录）。
                    let snapRule = location.horizontalAccuracy <= 65
                        ? store.activePlaceRule(containing: location, tolerance: ruleTolerance)
                        : nil
                    if let rule = snapRule,
                       store.activePlaceRule(containing: stay.location, tolerance: 20) == nil {
                        var snapped = syncedStay(stay)
                        if (snapped.customName ?? "").isEmpty {
                            snapped.latitude = location.coordinate.latitude
                            snapped.longitude = location.coordinate.longitude
                            store.applyKnownName(to: &snapped, preferredRule: rule)
                            store.upsertStay(snapped)
                            openStay = snapped
                            setStayFence(around: snapped.coordinate)
                            pendingManualCoarseCheckAt = nil
                            recordDiagnosticEvent(kind: "二次吸附", detail: "定位收敛落入 \(rule.name)，已自动归并至该活跃地点")
                        }
                    } else if isManualCheck {
                        pendingManualCoarseCheckAt = nil
                        let ruleHint = matchedNewRule.map { "（已在「\($0.name)」内）" } ?? ""
                        recordDiagnosticEvent(kind: "手动定位未切换", detail: "距「\(stay.displayName)」\(Int(dist.rounded()))m，精度 \(Int(location.horizontalAccuracy.rounded()))m，未达切换阈值 \(Int(threshold.rounded()))m\(ruleHint)")
                    }
                    continue
                }
            }
            // 「仅停留」模式完全不保存 GPS 轨迹点，彻底杜绝直线或三点折线；交通段将在到达新停留点时由协处理器事后反查生成
            if isStayOnlyMode { continue }
            if let last = pendingPoints.last?.location {
                let gap = location.timestamp.timeIntervalSince(last.timestamp)
                if gap < 0 { continue }
                if gap > Tuning.coarseGapBreak {
                    if pendingPoints.count >= 2 || gap > 2 * 3600 {
                        flushChunk(carryOver: false)
                    }
                } else if location.distance(from: last) < Tuning.coarseDuplicateDistance && gap < 5 * 60 {
                    continue
                }
            }
            pendingPoints.append(TrackPoint(location))
            added += 1
        }
        if added > 0 {
            diagnostics.totalSavedPoints += added
            diagnostics.modeStats[currentModeKey, default: LocationModeUsage()].savedPoints += added
            if pendingPoints.count % 3 == 0 {
                PendingTrackStore.save(pendingPoints)
            }
        }
        if !isStayOnlyMode, let first = pendingPoints.first, pendingPoints.count >= 2,
           pendingPoints.count >= 30 || engineNow.timeIntervalSince(first.timestamp) >= Tuning.chunkMaxDuration {
            flushChunk(carryOver: true)
        }
        persistDiagnostics(force: false)
    }

    private func handleVisit(_ visit: CLVisit) {
        ensureDiagnosticsDay()
        diagnostics.visitCallbackCount += 1
        runWithBackgroundTask(named: "waytrace16.antidrift.visit") { [weak self] in
            guard let self else { return }
            await self.processVisitWithAntiDrift(visit)
        }
    }

    /// CLVisit 的事件时间：系统常延迟数十分钟才下发，必须按**事件发生时刻**而不是回调时刻
    /// 去反查步数/运动状态，否则用户早已静止，真实到访会被当成基站漂移误拦。
    private func visitEventTime(_ date: Date) -> Date {
        guard date != .distantPast, date != .distantFuture else { return Date() }
        return min(date, Date())
    }

    private func processVisitWithAntiDrift(_ visit: CLVisit) async {
        if isSettled, visit.departureDate != .distantFuture {
            let visitAge = Date().timeIntervalSince(visit.departureDate)
            let visitLoc = CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)
            let nearOpenStay: Bool
            if let stay = openStay {
                nearOpenStay = visitLoc.distance(from: stay.location) <= max(effectiveStayRadius(for: stay.location), 250)
            } else {
                nearOpenStay = true
            }
            if visitAge >= -60, visitAge <= 20 * 60, nearOpenStay {
                let decision = await driftGuard.evaluateDepartureEvent(
                    config: effectiveAntiDriftConfig,
                    isLockedByShortcut: isLocationLocked,
                    hasOpenStay: openStay != nil,
                    classifier: classifier,
                    eventLabel: "CLVisit 离开",
                    now: visitEventTime(visit.departureDate)
                )
                if case .block(let kind, let reason) = decision {
                    recordDiagnosticEvent(kind: kind, detail: reason)
                    return
                }
                recordDiagnosticEvent(kind: "到访离开", detail: "CLVisit 触发离开，唤醒记录", wake: true)
                performLeftFence()
            }
        } else if usesContinuousGPS, !isUpdatingGPS, !isSettled, isRecording, hasAnyPermission {
            // 无信号休眠期间收到系统到访事件，主动唤醒恢复连续定位
            recordDiagnosticEvent(kind: "到访唤醒", detail: "无信号休眠期间收到 CLVisit，恢复连续定位", wake: true)
            start()
        }
        guard !usesContinuousGPS, isRecording else { return }
        let arrived = visit.arrivalDate != .distantPast ? visit.arrivalDate : Date()
        let location = CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)

        if visit.departureDate == .distantFuture {
            let refLoc = openStay?.location ?? lastClosedStay()?.location ?? currentLocation
            let decision = await driftGuard.evaluateVisitArrival(
                visit,
                config: effectiveAntiDriftConfig,
                isLockedByShortcut: isLocationLocked,
                referenceLocation: refLoc,
                classifier: classifier,
                now: visitEventTime(visit.arrivalDate)
            )
            if case .block(let kind, let reason) = decision {
                recordDiagnosticEvent(kind: kind, detail: reason)
                return
            }
            guard openStay == nil else { return }
            beginStay(from: (location, arrived, visit.coordinate.latitude, visit.coordinate.longitude, 1))
            setStayFence(around: visit.coordinate)
            activity = .stationary
            recordDiagnosticEvent(kind: "到访到达", detail: "CLVisit 识别新停留点（精度 ±\(Int(visit.horizontalAccuracy.rounded()))m）")
            return
        }

        if let stay = openStay, location.distance(from: stay.location) <= 200 {
            let decision = await driftGuard.evaluateDepartureEvent(
                config: effectiveAntiDriftConfig,
                isLockedByShortcut: isLocationLocked,
                hasOpenStay: true,
                classifier: classifier,
                eventLabel: "CLVisit 离开",
                now: visitEventTime(visit.departureDate)
            )
            if case .block(let kind, let reason) = decision {
                recordDiagnosticEvent(kind: kind, detail: reason)
                return
            }
            if visit.departureDate > stay.arrival {
                close(stay, at: visit.departureDate)
                clearStayFence()
            }
            return
        }

        let minDuration = effectiveMinDwellDuration(for: location)
        guard visit.arrivalDate != .distantPast,
              visit.departureDate.timeIntervalSince(visit.arrivalDate) >= minDuration,
              !hasStay(overlapping: visit.arrivalDate, visit.departureDate) else { return }

        let decision = await driftGuard.evaluateVisitArrival(
            visit,
            config: effectiveAntiDriftConfig,
            isLockedByShortcut: isLocationLocked,
            referenceLocation: openStay?.location ?? currentLocation,
            classifier: classifier,
            now: visitEventTime(visit.departureDate)
        )
        if case .block(let kind, let reason) = decision {
            recordDiagnosticEvent(kind: kind, detail: reason)
            return
        }

        var stay = Stay(arrival: visit.arrivalDate, departure: visit.departureDate, coordinate: visit.coordinate)
        store.applyKnownName(to: &stay)
        store.upsertStay(stay)
        tagger.enqueue()
        recordDiagnosticEvent(kind: "到访记录", detail: "CLVisit 补录完整停留")
    }

    private func hasStay(overlapping start: Date, _ end: Date) -> Bool {
        store.stays.contains { stay in stay.arrival < end && (stay.departure ?? .distantFuture) > start }
    }

    private func isJump(_ location: CLLocation) -> Bool {
        guard let last = lastAcceptedLocation else { return false }
        let elapsed = location.timestamp.timeIntervalSince(last.timestamp)
        guard elapsed > 0, elapsed < Tuning.gapBreak else { rejectedJumps = 0; return false }
        let implied = location.distance(from: last) / elapsed
        let reported = max(location.speed, 0)
        if reported <= 50, implied > Tuning.maxGroundSpeed, implied > reported * 3 + 10, rejectedJumps < 3 {
            rejectedJumps += 1
            return true
        }
        rejectedJumps = 0
        return false
    }

    private func record(_ location: CLLocation) {
        if let last = lastAcceptedLocation ?? pendingPoints.last?.location {
            let gap = location.timestamp.timeIntervalSince(last.timestamp)
            // 过滤乱序旧时间戳，防止落盘时生成 startDate > endDate 的异常轨迹
            if gap < 0 { return }
            if gap > Tuning.gapBreak { flushChunk(carryOver: false) }
            let step = location.distance(from: last)
            let minStep = max(currentMinStepDistance, location.horizontalAccuracy * 0.45)
            guard step >= minStep || gap > Tuning.gapBreak else { return }
            if step >= 25 {
                lastSignificantMoveAt = location.timestamp
            }
        }
        lastAcceptedLocation = location
        pendingPoints.append(TrackPoint(location))
        diagnostics.totalSavedPoints += 1
        diagnostics.modeStats[currentModeKey, default: LocationModeUsage()].savedPoints += 1
        if pendingPoints.count % 10 == 0 { PendingTrackStore.save(pendingPoints) }

        if let first = pendingPoints.first,
           pendingPoints.count >= Tuning.chunkMaxPoints || location.timestamp.timeIntervalSince(first.timestamp) >= Tuning.chunkMaxDuration {
            flushChunk(carryOver: true)
        }
    }

    private func flushChunk(carryOver: Bool) {
        let rawPoints = pendingPoints
        // 保证落盘轨迹点时间单调不减，彻底杜绝 startDate > endDate 倒挂切片
        var points: [TrackPoint] = []
        points.reserveCapacity(rawPoints.count)
        for pt in rawPoints {
            if let last = points.last, pt.timestamp < last.timestamp { continue }
            points.append(pt)
        }
        let savable = points.count >= 2
            && (points.last?.timestamp ?? .distantPast) > (points.first?.timestamp ?? .distantFuture)
            && TrackPoint.distance(of: points) > 15
        // 这一段已经落盘时**不再把末点带进下一段**：同一个定位点只写进一段轨迹，
        // 否则轨迹点列表里会出现两条时间、坐标完全相同的点。
        // 这一段没落盘（点数不足 / 距离太短）时仍然带上，避免丢掉这个点。
        // 下一段的距离过滤继续用 `lastAcceptedLocation`，不受影响。
        pendingPoints = (carryOver && !savable) ? Array(points.suffix(1)) : []
        if !carryOver { lastAcceptedLocation = nil }
        PendingTrackStore.save(pendingPoints)
        guard savable else { return }

        let tripID = activeTripID
        let initialMode = MotionClassifier.mode(forSpeeds: points.map(\.speed))
        let chunk = TrackChunk(points: points, mode: initialMode, tripID: tripID, sourceRaw: TrackChunkSource.recording)
        store.insertChunk(chunk)

        runWithBackgroundTask(named: "waytrace16.chunk.classify") { [weak self] in
            guard let self else { return }
            let legs = await self.classifier.legs(of: points)
            let validLegs = legs.filter { $0.points.count >= 2 && ($0.points.last?.timestamp ?? .distantPast) > ($0.points.first?.timestamp ?? .distantFuture) }
            if validLegs.count > 1 {
                // 同一事务内完成「删旧 + 写新」，避免主流程（sanitizeOverlappingStays / beginStay 的
                // hasTravelBetween）在两者之间读到缺这段时间线的 chunks。
                self.store.replaceChunk(
                    id: chunk.id,
                    with: validLegs.map { TrackChunk(points: $0.points, mode: $0.mode, tripID: tripID, sourceRaw: TrackChunkSource.recording) }
                )
            } else if let leg = validLegs.first, leg.mode != initialMode {
                var updated = chunk
                updated.modeRaw = leg.mode.rawValue
                self.store.insertChunk(updated)
            }
        }
    }

    @discardableResult
    private func noteFlight(to location: CLLocation) -> Bool {
        var from: CLLocation?
        var left: Date?
        if let last = lastAcceptedLocation ?? pendingPoints.last?.location {
            from = last
            left = last.timestamp
        } else if let stay = openStay ?? lastClosedStay() {
            from = stay.location
            left = stay.departure ?? stay.arrival
        }
        guard let from, let left else { return false }
        let distance = location.distance(from: from)
        guard distance > Tuning.flightDistance else { return false }
        let flightTime = distance / Tuning.cruiseSpeed
        var takeoff = left
        if let stay = openStay {
            takeoff = max(stay.arrival.addingTimeInterval(Tuning.stayMinimumDuration),
                          location.timestamp.addingTimeInterval(-flightTime - Tuning.groundTime))
        }
        let elapsed = location.timestamp.timeIntervalSince(takeoff)
        guard elapsed > 0, distance / elapsed > Tuning.flightSpeed else { return false }

        let landing = max(takeoff.addingTimeInterval(flightTime), location.timestamp.addingTimeInterval(-15 * 60))
        // 首尾各让出 1 秒：飞行段不与起飞前的真实轨迹点、以及落地后立刻记录的那个点共用时间戳
        let flightStart = takeoff.addingTimeInterval(1)
        let flightEnd = min(landing, location.timestamp.addingTimeInterval(-1))
        guard flightEnd > flightStart else { return false }
        let path = FlightPath.points(from: from.coordinate, to: location.coordinate,
                                     start: flightStart, end: flightEnd)
        flushChunk(carryOver: false)
        if let stay = openStay { close(stay, at: takeoff) }
        store.insertChunk(TrackChunk(points: path, mode: .flying, tripID: activeTripID, sourceRaw: TrackChunkSource.recording))
        anchor = nil
        lastAcceptedLocation = nil
        pendingPoints = []
        return true
    }

    private func bridgeGap(to location: CLLocation) {
        let from: CLLocation
        var earliest: Date
        if let last = lastAcceptedLocation ?? pendingPoints.last?.location {
            from = last
            earliest = last.timestamp
        } else if let stay = openStay ?? lastClosedStay() {
            earliest = stay.departure ?? stay.arrival.addingTimeInterval(Tuning.stayMinimumDuration)
            from = CLLocation(coordinate: stay.location.coordinate, altitude: 0, horizontalAccuracy: 10,
                              verticalAccuracy: -1, timestamp: earliest)
        } else {
            return
        }
        let distance = location.distance(from: from)
        let silence = location.timestamp.timeIntervalSince(from.timestamp)
        guard distance >= Tuning.gapDistance, distance < Tuning.flightDistance, silence >= Tuning.gapSilence else { return }

        let drove = from.speed > Tuning.drivingSpeed
        let known = from.timestamp
        // Nothing accepted since GPS came on: GPS was off for a stay or relaunch, not a subway tunnel.
        let wasAway = (lastAcceptedLocation == nil)
        let tripID = activeTripID
        flushChunk(carryOver: false)
        runWithBackgroundTask(named: "waytrace16.gap.bridge") { [weak self] in
            guard let self else { return }
            let journey = await self.classifier.journey(from: earliest, to: location.timestamp)
            var start = journey.map { max($0.start, earliest) } ?? known
            var end = journey.map { min($0.end, location.timestamp) } ?? location.timestamp
            if end.timeIntervalSince(start) < 60 {
                start = known
                end = location.timestamp
            }
            // 两端各让出 1 秒：补线段的首尾点不与前后真实轨迹点共用时间戳，
            // 否则轨迹点列表里会出现两条时间相同的点。
            start = max(start, from.timestamp.addingTimeInterval(1))
            end = min(end, location.timestamp.addingTimeInterval(-1))
            guard end > start else { return }
            let speed = distance / max(end.timeIntervalSince(start), 1)
            let mode: MovementMode
            if let said = journey?.mode, [.walking, .running, .cycling, .automotive].contains(said) {
                mode = said
            } else if wasAway {
                mode = journey?.mode ?? MotionClassifier.mode(forSpeeds: [speed])
            } else if drove || speed >= 3.5 {
                mode = .automotive
            } else if speed >= 2.2 {
                mode = .cycling
            } else {
                mode = .walking
            }
            let points = [
                TrackPoint(latitude: from.coordinate.latitude, longitude: from.coordinate.longitude,
                           altitude: from.altitude, speed: speed, accuracy: 1000, timestamp: start),
                TrackPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                           altitude: location.altitude, speed: speed, accuracy: 1000, timestamp: end),
            ]
            self.store.insertChunk(TrackChunk(points: points, mode: mode, tripID: tripID, sourceRaw: TrackChunkSource.recording))
        }
    }

    private func detectStay(with location: CLLocation) {
        if let stay = openStay {
            let stayRadius = effectiveStayRadius(for: stay.location)
            if location.distance(from: stay.location) <= stayRadius + min(location.horizontalAccuracy, 35) {
                // 降低停留期 SQLite 写盘频率：仅收敛前 40 个高精度样本，且每 10 个样本落盘一次
                if location.horizontalAccuracy <= 30, stay.sampleCount < 40 {
                    let n = Double(stay.sampleCount)
                    var merged = syncedStay(stay)
                    merged.latitude = (merged.latitude * n + location.coordinate.latitude) / (n + 1)
                    merged.longitude = (merged.longitude * n + location.coordinate.longitude) / (n + 1)
                    merged.sampleCount += 1
                    openStay = merged
                    if merged.sampleCount % 10 == 0 || merged.sampleCount == 40 {
                        store.upsertStay(merged, notify: false)
                    }
                }
                // 防御性修复：确保静止在既有停留点内时一定有休眠任务在排期
                if !isSettled, settleTask == nil, activeTripID == nil, usesContinuousGPS {
                    scheduleSettle()
                }
            } else {
                close(stay, at: location.timestamp)
                setAnchor(location)
            }
            return
        }

        guard var current = anchor, location.distance(from: current.location) <= Tuning.stayRadius else {
            setAnchor(location)
            return
        }
        current.latSum += location.coordinate.latitude
        current.lonSum += location.coordinate.longitude
        current.count += 1
        anchor = current
        if location.timestamp.timeIntervalSince(current.since) >= currentModeMinDwellDuration {
            beginStay(from: current)
        }
    }

    private func setAnchor(_ location: CLLocation) {
        anchor = (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1)
        dwellTask?.cancel()
        #if DEBUG
        if debugIsReplayingGPX { return }
        #endif
        let since = location.timestamp
        let targetDwell = currentModeMinDwellDuration
        dwellTask = Task { [weak self] in
            let wait = max(1, targetDwell - Date().timeIntervalSince(since))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, self.openStay == nil,
                  let current = self.anchor, current.since == since, self.isRecording else { return }
            self.beginStay(from: current)
            self.activity = .stationary
        }
    }

    private func promoteAnchorIfStill(at location: CLLocation) {
        guard openStay == nil else { return }
        if let current = anchor, location.distance(from: current.location) <= Tuning.stayRadius {
            beginStay(from: current)
        } else {
            beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1))
        }
    }

    private func beginStay(from anchor: (location: CLLocation, since: Date, latSum: Double, lonSum: Double, count: Int), matchedRule: PlaceRule? = nil) {
        dwellTask?.cancel()
        let center = CLLocationCoordinate2D(latitude: anchor.latSum / Double(anchor.count),
                                            longitude: anchor.lonSum / Double(anchor.count))
        let centerLoc = CLLocation(latitude: center.latitude, longitude: center.longitude)
        self.anchor = nil
        flushChunk(carryOver: true)

        // 照片导入的停留绝不能被「复活」成引擎的 openStay：
        // 复活会先把它的 departure 清成 nil（真实跨度就此丢失），之后 close() 再按
        // 「到达 + 最短停留时长」写回一个合成离开时间。实测三条照片停留的到达/离开秒数
        // 完全相同、时长恰为 180s / 360s，就是这条路径的签名 —— 原本落在后段的照片
        // 全部掉出归属窗口，表现为「有照片徽章、下面一张照片都没有」。
        // 引擎只在同一条真实停留上做合并，照片停留交给相册自己的时间。
        if var previous = lastClosedStay(),
           !previous.isFromPhotos,
           let left = previous.departure {
            let gap = anchor.since.timeIntervalSince(left)
            let prevRule = store.activePlaceRule(containing: previous.location, tolerance: 20)
            let currRule = matchedRule ?? store.activePlaceRule(containing: centerLoc, tolerance: 20)
            let sameRule = (prevRule != nil && prevRule?.id == currRule?.id)
            let mergeRadius = max(Tuning.stayRadius, prevRule?.radius ?? 0, currRule?.radius ?? 0)
            let samePlace = sameRule || previous.location.distance(from: centerLoc) < mergeRadius
            // ⚠️ 合并（复活上一条已关闭停留）只允许在「同一个地点身份」内发生。
            // 旧实现只比距离（mergeRadius 至少 100m），于是相距不足 120m 的两个**不同具名地点**
            // （例如 40m 与 50m 两条规则）会互相合并：到达后者时，刚关闭的前者停留被重新打开、
            // 且 matchedRule 被整个丢弃；紧接着「二次吸附」又把这条停留原地改名改坐标 ——
            // 前者数小时的记录被彻底改写成后者（真实数据丢失）。
            // 规则：两边都无名（都没匹配到规则）→ 可按距离合并；同一条规则 → 可合并；
            //       一边有规则一边没有、或两条不同规则 → 一律不合并，宁可多一条记录也绝不改写历史。
            let sameIdentity: Bool = {
                switch (prevRule, currRule) {
                case let (p?, c?): return p.id == c.id
                case (nil, nil): return true
                default: return false
                }
            }()
            let hasTravelBetween: Bool = {
                guard gap > 0 else { return false }
                return store.chunks.contains { chunk in
                    chunk.endDate > left && chunk.startDate < anchor.since && chunk.distance > 50
                }
            }()
            if sameIdentity && samePlace && (gap < Tuning.stayMergeGap || (gap < 3 * 3600 && !hasTravelBetween)) {
                previous.departure = nil
                openStay = previous
                store.upsertStay(previous)
                scheduleSettle()
                return
            }
        }

        let previousClosed = lastClosedStay()
        var stay = Stay(arrival: anchor.since, coordinate: center, sampleCount: anchor.count)
        store.applyKnownName(to: &stay, preferredRule: matchedRule, tolerance: 20)
        store.upsertStay(stay)
        openStay = stay
        tagger.enqueue()
        scheduleSettle()

        // 「仅停留」模式：到达新停留点时，利用运动协处理器事后反查 [上一地点离开 T1, 本次到达 T2] 生成无轨迹交通段（对齐 Rond）
        if isStayOnlyMode, let prev = previousClosed, let leftAt = prev.departure, anchor.since > leftAt {
            let fromLoc = prev.location
            let toLoc = centerLoc
            let arrivedAt = anchor.since
            runWithBackgroundTask(named: "waytrace16.stayonly.transit") { [weak self] in
                await self?.generateStayOnlyTransitSegments(from: leftAt, to: arrivedAt, fromLocation: fromLoc, toLocation: toLoc)
            }
        }
    }

    /// 仅停留模式事后反查协处理器生成无轨迹交通段（零额外耗电）
    private func generateStayOnlyTransitSegments(from start: Date, to end: Date, fromLocation: CLLocation, toLocation: CLLocation) async {
        let span = end.timeIntervalSince(start)
        guard span >= 60, span <= 12 * 3600 else { return }
        let alreadyHasSegment = store.chunks.contains { chunk in
            chunk.endDate > start.addingTimeInterval(30) && chunk.startDate < end.addingTimeInterval(-30)
        }
        guard !alreadyHasSegment else { return }

        let straightDistance = toLocation.distance(from: fromLocation)
        if straightDistance > Tuning.flightDistance && (straightDistance / span) > Tuning.flightSpeed {
            store.insertChunk(TrackChunk(startDate: start, endDate: end, mode: .flying, distance: 0))
            recordDiagnosticEvent(kind: "仅停留交通", detail: "生成无轨迹飞行段（\(Int((span / 60).rounded())) 分钟）")
            return
        }

        let segments = await classifier.transitSegments(from: start, to: end)
        if !segments.isEmpty {
            for seg in segments {
                store.insertChunk(TrackChunk(startDate: seg.start, endDate: seg.end, mode: seg.mode, distance: 0))
            }
            let desc = segments.map { "\($0.mode.title)\(max(1, Int($0.end.timeIntervalSince($0.start) / 60)))分" }.joined(separator: " → ")
            recordDiagnosticEvent(kind: "仅停留交通", detail: "协处理器反查生成 \(segments.count) 段交通：\(desc)")
        } else if straightDistance >= 150 {
            let impliedSpeed = straightDistance / span
            let fallbackMode = MotionClassifier.mode(forSpeed: impliedSpeed)
            store.insertChunk(TrackChunk(startDate: start, endDate: end, mode: fallbackMode, distance: 0))
            recordDiagnosticEvent(kind: "仅停留交通", detail: "按起止耗时补录 \(fallbackMode.title) 交通段（\(max(1, Int(span / 60))) 分钟）")
        }
    }

    private func effectiveStayRadius(for location: CLLocation) -> CLLocationDistance {
        if let ruleRadius = store.activePlaceRule(containing: location)?.radius {
            return ruleRadius
        }
        return min(Tuning.stayRadius, effectiveDefaultFenceRadius)
    }

    private var currentModeMinDwellDuration: TimeInterval {
        VisitRule.dwellDuration(forModeRaw: precision.rawValue)
    }

    private func effectiveMinDwellDuration(for location: CLLocation) -> TimeInterval {
        if let ruleSeconds = store.activePlaceRule(containing: location)?.minDwellSeconds {
            return ruleSeconds
        }
        return currentModeMinDwellDuration
    }

    /// 回写数据库前合并 DataStore 中已由 PlaceTagger 或用户更新的地点名称/类型/心情/备注，避免旧 openStay 覆盖新识别结果
    private func syncedStay(_ stay: Stay) -> Stay {
        guard var latest = store.stays.first(where: { $0.id == stay.id }) else { return stay }
        latest.latitude = stay.latitude
        latest.longitude = stay.longitude
        latest.sampleCount = stay.sampleCount
        return latest
    }

    /// 返回是否真的关闭了停留。调用方必须据此决定是否继续执行"离开围栏 / 重启 GPS"等后续动作。
    @discardableResult
    private func close(_ stay: Stay, at date: Date, preserveShortStay: Bool = false) -> Bool {
        // 绝不用早于到达时间的乱序/过期缓存时间戳关闭或误删既有停留
        guard date >= stay.arrival else { return false }
        openStay = nil
        // 照片导入的停留不是引擎建的：它的到达/离开时间来自相册照片本身。
        // 引擎一旦接管，关闭时会把离开时间改写成「到达 + 最短停留时长」的合成值
        // （省电模式 3 分钟 = 180 秒），真实跨度被压扁，原本落在后段的照片全部掉出
        // 归属窗口 —— 表现就是「卡片上有照片徽章，下面一张照片都没有」。
        // 更糟的是短于门槛时下面还会直接 `deleteStay`：一条真实存在的照片停留被静默删掉。
        // 这里只清掉引擎自己的 openStay，绝不写库、绝不删除照片停留。
        if stay.isFromPhotos { return true }
        let minDuration = effectiveMinDwellDuration(for: stay.location)
        // 仅停留模式下，已在围栏复核/初始落点确认建立的停留只要达到模式基础门槛（3 分钟），
        // 不因常用地点规则的较长最短时长（默认 10 分钟）在短暂出围栏或漂移时被直接误删，保留原始到达时间以便后续归并。
        let effectiveMin = isStayOnlyMode ? min(minDuration, currentModeMinDwellDuration) : minDuration
        let effectiveDuration = max(date.timeIntervalSince(stay.arrival), engineNow.timeIntervalSince(stay.arrival))
        if effectiveDuration < effectiveMin && !preserveShortStay {
            store.deleteStay(id: stay.id)
            recordDiagnosticEvent(kind: "短停过滤", detail: "「\(stay.displayName)」停留 \(Int(effectiveDuration.rounded())) 秒 < \(Int(effectiveMin.rounded())) 秒，已自动过滤")
        } else {
            var closed = syncedStay(stay)
            closed.departure = preserveShortStay
                ? max(date, stay.arrival.addingTimeInterval(1))
                : max(date, stay.arrival.addingTimeInterval(effectiveMin))
            store.upsertStay(closed)
        }
        return true
    }

    private func scheduleSettle() {
        #if DEBUG
        if debugIsReplayingGPX { return }
        #endif
        guard let stay = openStay, allowsSettleSleep, !isSettled else { return }
        settleTask?.cancel()
        let targetDelay = currentSettleDelay
        let waitFromArrival = max(0, targetDelay - Date().timeIntervalSince(stay.arrival))
        // 刚被围栏/到访唤醒后至少给 2 分钟保护期，防止旧停留 arrival 早已超期导致 1 秒内秒睡
        let wakeGrace = min(targetDelay, 120)
        let waitFromWake = lastWakeAt.map { max(0, wakeGrace - Date().timeIntervalSince($0)) } ?? 0
        let wait = max(waitFromArrival, waitFromWake)
        settleTask = Task { [weak self] in
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            var deferred = 0
            while !Task.isCancelled, let self, self.openStay?.id == stay.id, deferred < 2 {
                // 仅当协处理器判断在移动 且 最近 3 分钟确有 >25m 位置位移时才延后，避免室内走动或旧缓存导致永不休眠
                let recentlyMoved = self.lastSignificantMoveAt.map { Date().timeIntervalSince($0) < 180 } ?? false
                if recentlyMoved, await self.classifier.isMoving() {
                    deferred += 1
                    try? await Task.sleep(nanoseconds: 90_000_000_000)
                } else {
                    break
                }
            }
            guard let self, !Task.isCancelled, self.openStay?.id == stay.id else { return }
            self.settle()
        }
    }

    private func settle() {
        guard let stay = openStay, isRecording, allowsSettleSleep, !isSettled else { return }
        settleTask?.cancel()
        settleTask = nil
        startingTimeoutTask?.cancel()
        startingTimeoutTask = nil
        idleGuardTask?.cancel()
        idleGuardTask = nil
        // 休眠前把内存中收敛后的中心点落盘一次（保留 PlaceTagger 已识别的名称与用户修改）
        let merged = syncedStay(stay)
        openStay = merged
        store.upsertStay(merged, notify: false)
        commitRunningDurations()
        isSettled = true
        lastFixAt = nil
        settledSessionStartedAt = Date()
        stopContinuousGPS()
        refreshWatch()
        flushChunk(carryOver: false)
        setStayFence(around: stay.coordinate)
        if !isHardwareGPSBlocked {
            manager.startMonitoringVisits()
        }
        isMonitoringVisits = true
        activity = .stationary
        let fenceR = Int(effectiveFenceRadius(for: stay.location).rounded())
        if shortRangeWakeEnabled {
            startShortRangePatrol(for: stay)
            let patrolFilter = Int(min(80, max(25, (Double(fenceR) * 0.75).rounded())))
            recordDiagnosticEvent(kind: "进入休眠", detail: "切入 \(fenceR)m 围栏 + 短距巡检（100m / \(patrolFilter)m过滤）")
        } else {
            recordDiagnosticEvent(kind: "进入休眠", detail: "已关闭连续 GPS，切入 \(fenceR)m 围栏休眠")
        }
        persistDiagnostics(force: true)
    }

    private func unsettle() {
        settleTask?.cancel()
        settleTask = nil
        stopShortRangePatrol()
        if isSettled {
            commitRunningDurations()
            isSettled = false
            settledSessionStartedAt = nil
        }
        clearStayFence()
    }

    private func leftFence() {
        guard isSettled || !usesContinuousGPS else { return }
        #if DEBUG
        if debugJoystickActive || debugIsReplayingGPX {
            performLeftFence()
            return
        }
        #endif
        runWithBackgroundTask(named: "waytrace16.antidrift.fence") { [weak self] in
            guard let self else { return }
            let decision = await self.driftGuard.evaluateDepartureEvent(
                config: self.effectiveAntiDriftConfig,
                isLockedByShortcut: self.isLocationLocked,
                hasOpenStay: self.openStay != nil,
                classifier: self.classifier,
                eventLabel: "停留围栏离开"
            )
            if case .block(let kind, let reason) = decision {
                self.recordDiagnosticEvent(kind: kind, detail: reason)
                return
            }
            self.performLeftFence()
        }
    }

    private func performLeftFence() {
        guard isSettled || !usesContinuousGPS else { return }
        lastWakeAt = Date()
        ensureDiagnosticsDay()
        diagnostics.fenceExitCount += 1
        if isRecording, !isStayOnlyMode, let stay = openStay, pendingPoints.isEmpty {
            pendingPoints = [TrackPoint(CLLocation(coordinate: stay.coordinate, altitude: 0, horizontalAccuracy: 10,
                                                   verticalAccuracy: -1, timestamp: Date()))]
        }
        if !usesContinuousGPS {
            requestSingleLocation(accuracy: kCLLocationAccuracyHundredMeters, isManual: false)
            recordDiagnosticEvent(kind: "离开围栏", detail: "仅停留模式触发停留围栏离开，正在低功耗复核", wake: true)
            return
        }
        let fenceR = lastFenceRadius.map { Int($0.rounded()) } ?? Int(effectiveDefaultFenceRadius.rounded())
        recordDiagnosticEvent(kind: "离开围栏", detail: "走出 \(fenceR)m 围栏，重新唤醒连续定位", wake: true)
        if isRecording { start() } else { unsettle() }
    }

    private func setStayFence(around center: CLLocationCoordinate2D) {
        clearStayFence()
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        let centerLoc = CLLocation(latitude: center.latitude, longitude: center.longitude)
        // 仅当当前停留所属活跃地点规则确实已注册在系统围栏中时，才跳过同心停留围栏，避免 15 个名额裁剪后漏挂围栏
        if let activeRule = store.activePlaceRule(containing: centerLoc, tolerance: 20) {
            let expectedID = Self.placeFencePrefix + activeRule.id.uuidString
            if manager.monitoredRegions.contains(where: { $0.identifier == expectedID }) {
                lastFenceRadius = activeRule.radius
                return
            }
        }
        let fenceRadius = effectiveFenceRadius(for: centerLoc)
        lastFenceRadius = fenceRadius
        guard !isHardwareGPSBlocked else { return }
        let region = CLCircularRegion(center: center, radius: fenceRadius, identifier: Self.fenceID)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        manager.startMonitoring(for: region)
    }

    private func clearStayFence() {
        for region in manager.monitoredRegions where region.identifier == Self.fenceID {
            manager.stopMonitoring(for: region)
        }
    }

    private func clearPlaceRuleFences() {
        for region in manager.monitoredRegions where region.identifier.hasPrefix(Self.placeFencePrefix) {
            manager.stopMonitoring(for: region)
        }
    }

    private func syncPlaceRuleFences() {
        // ⚠️ 必须是增量同步，不能「先全停再全建」：重新注册同一个 region 会重置 CoreLocation
        // 的边界检测状态，副作用是人在围栏内却不再补发 didEnterRegion、或刚离开就重复收到
        // didExitRegion —— 前者让进入事件丢失（回到「日志没进围栏」），后者会提前把正在进行的
        // 停留关掉。syncPlaceRuleFences 每次回前台 / 走出围栏 / 信号恢复都会调用，频率很高。
        let shouldMonitor = !isHardwareGPSBlocked && isRecording && hasAnyPermission
            && CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self)
        guard shouldMonitor else {
            clearPlaceRuleFences()
            return
        }
        let activeRules = store.placeRules.filter { $0.isActive }
        let openStayRuleID = openStay.flatMap { store.activePlaceRule(containing: $0.location, tolerance: 20)?.id }
        let refLoc = openStay?.location ?? currentLocation
        let sorted: [PlaceRule]
        if let refLoc {
            sorted = activeRules.sorted { a, b in
                if a.id == openStayRuleID { return true }
                if b.id == openStayRuleID { return false }
                return a.location.distance(from: refLoc) < b.location.distance(from: refLoc)
            }
        } else {
            sorted = activeRules
        }
        var wanted: [String: CLCircularRegion] = [:]
        for rule in sorted.prefix(15) {
            let region = CLCircularRegion(
                center: rule.coordinate,
                radius: min(500, max(10, rule.radius)),
                identifier: Self.placeFencePrefix + rule.id.uuidString
            )
            region.notifyOnEntry = true
            region.notifyOnExit = true
            wanted[region.identifier] = region
        }
        // 先停掉不再需要的（规则被删 / 停用 / 掉出前 15 名）。
        for region in manager.monitoredRegions where region.identifier.hasPrefix(Self.placeFencePrefix) {
            if wanted[region.identifier] == nil {
                manager.stopMonitoring(for: region)
            }
        }
        // 中心或半径改过的必须重建；完全没变的保持不动，避免重置边界检测状态。
        // 标识符只由规则 UUID 决定：改了规则中心/半径而 UUID 不变时，必须比实际几何，
        // 否则会沿用旧围栏，用户改完半径不生效。
        for (identifier, region) in wanted {
            if let existing = manager.monitoredRegions.first(where: { $0.identifier == identifier }) {
                // monitoredRegions 的元素类型是 CLRegion，center / radius 要先转成 CLCircularRegion 才能读。
                if let circle = existing as? CLCircularRegion {
                    let sameCenter = circle.center.latitude == region.center.latitude
                        && circle.center.longitude == region.center.longitude
                    if sameCenter, circle.radius == region.radius { continue }
                }
                manager.stopMonitoring(for: existing)
            }
            manager.startMonitoring(for: region)
        }
    }

    func syncOpenStayAfterMerge(mergedStay: Stay, removedIDs: Set<UUID>) {
        if let current = openStay, current.id == mergedStay.id || removedIDs.contains(current.id) {
            openStay = mergedStay.departure == nil ? mergedStay : nil
            if let stay = openStay, isSettled || !usesContinuousGPS {
                setStayFence(around: stay.coordinate)
            }
        }
    }

    private func enteredPlaceRuleFence(id: UUID) {
        guard isRecording, let rule = store.placeRules.first(where: { $0.id == id && $0.isActive }) else { return }
        recordDiagnosticEvent(kind: "进入地点", detail: "触发活跃围栏：\(rule.name)（\(Int(rule.radius))m）", wake: true)
        // 若当前 openStay 已属于该规则则无需重复复核；若是不同地点（例如近距离两地先触发进入新围栏、后触发离开旧围栏），必须照常拉取单次定位复核并切换
        if let stay = openStay {
            let distToRule = rule.location.distance(from: stay.location)
            let nameMatches = (stay.customName == rule.name || stay.placeName == rule.name)
            if distToRule <= rule.radius + 15 || (nameMatches && distToRule <= max(rule.radius * 2, 120)) {
                recordDiagnosticEvent(kind: "围栏已属当前停留", detail: "「\(rule.name)」就是当前停留，无需复核")
                return
            }
        }
        // ⚠️ 旧实现在这里 `guard !usesContinuousGPS else { return }`，
        // 于是省电/均衡/精细等所有连续 GPS 模式下「进入活跃围栏」只打一条日志就返回：
        // 不设 pendingRuleEntry、不拉定位、不碰 openStay。用户看到的现象就是
        // 「日志说进入围栏了，实际停留没变，要手动打开 App 才变」。
        guard !usesContinuousGPS || isSettled else {
            // 连续 GPS 正在跑：定位本就会持续回来，由常规的 detectStay / 离开围栏判定处理，
            // 这里既不需要额外拉一次定位，`pendingRuleEntry` 在那条路径上也没有消费者。
            return
        }
        // 只有「仅停留模式」与「围栏休眠态」需要这次低功耗复核（带 60 秒冷却），由实测定位裁决是否切换停留。
        pendingRuleEntry = (rule.id, Date(), 0)
        // 切换停留等价于「离开当前停留」，所以直接复用离开事件的防漂移门禁：
        // 位置锁定 / 充电锁定 / 夜间静默 / 传感器步数校验全部照常生效，
        // 绝不会因为围栏抖动在夜里或充电时静默改写停留。
        runWithBackgroundTask(named: "waytrace16.antidrift.placefence.entry") { [weak self] in
            guard let self else { return }
            let decision = await self.driftGuard.evaluateDepartureEvent(
                config: self.effectiveAntiDriftConfig,
                isLockedByShortcut: self.isLocationLocked,
                hasOpenStay: self.openStay != nil,
                classifier: self.classifier,
                eventLabel: "进入「\(rule.name)」围栏"
            )
            if case .block(let kind, let reason) = decision {
                self.pendingRuleEntry = nil
                self.recordDiagnosticEvent(kind: kind, detail: reason)
                return
            }
            self.requestSingleLocation(accuracy: kCLLocationAccuracyHundredMeters, isManual: false)
        }
    }

    private func exitedPlaceRuleFence(id: UUID) {
        guard isRecording, let rule = store.placeRules.first(where: { $0.id == id && $0.isActive }) else { return }
        #if DEBUG
        if debugJoystickActive || debugIsReplayingGPX {
            performExitedPlaceRuleFence(rule: rule)
            return
        }
        #endif
        runWithBackgroundTask(named: "waytrace16.antidrift.placefence") { [weak self] in
            guard let self else { return }
            let decision = await self.driftGuard.evaluateDepartureEvent(
                config: self.effectiveAntiDriftConfig,
                isLockedByShortcut: self.isLocationLocked,
                hasOpenStay: self.openStay != nil,
                classifier: self.classifier,
                eventLabel: "离开「\(rule.name)」围栏"
            )
            if case .block(let kind, let reason) = decision {
                self.recordDiagnosticEvent(kind: kind, detail: reason)
                return
            }
            self.performExitedPlaceRuleFence(rule: rule)
        }
    }

    private func performExitedPlaceRuleFence(rule: PlaceRule) {
        recordDiagnosticEvent(kind: "离开地点", detail: "离开活跃围栏：\(rule.name)", wake: true)
        pruneDeletedOpenStayIfNeeded()
        guard let stay = openStay else { return }
        let distToRule = rule.location.distance(from: stay.location)
        let nameMatches = (stay.customName == rule.name || stay.placeName == rule.name)
        let belongsToRule = distToRule <= rule.radius + 20 || (nameMatches && distToRule <= max(rule.radius * 2, 120))
        guard belongsToRule else { return }

        if !usesContinuousGPS {
            requestSingleLocation(accuracy: kCLLocationAccuracyHundredMeters, isManual: false)
            return
        }
        guard close(stay, at: Date()) else { return }
        if isSettled {
            performLeftFence()
        } else if isRecording, hasAnyPermission {
            // 「无信号休眠」态（连续 GPS 已关但未进入围栏休眠）必须重新拉起连续定位，
            // 否则引擎会停在既不围栏也不 GPS 的死状态，直到下次显著位置变化或回前台 refreshState 才自愈。
            start()
        } else {
            activity = .moving
        }
    }

    private func lastClosedStay() -> Stay? {
        store.stays.first { $0.departure != nil && !$0.isRecalled }
    }

    private func restoreOpenStay() {
        guard isRecording || isLocationLocked else { openStay = nil; return }
        // store.stays 按 arrival 降序存储；取出全部未结束停留后改为按到达时间升序排列。
        // 最新的一条作为当前 openStay，其余旧记录统一闭合到「下一条停留的到达时间」——
        // 闭合时间来自真实数据，而不是原来凭空写死的 arrival + 3 分钟（那会静默压扁历史停留时长）。
        // 照片停留不参与：它们的起止时间来自相册，引擎改写只会让照片掉出归属窗口。
        let open = store.stays.filter { $0.departure == nil && !$0.isFromPhotos }.sorted { $0.arrival < $1.arrival }
        guard !open.isEmpty else { openStay = nil; return }
        openStay = open.last
        for (index, var stale) in open.dropLast().enumerated() {
            stale.departure = max(open[index + 1].arrival, stale.arrival)
            store.upsertStay(stale, notify: false)
        }
    }

    private var engineNow: Date {
        #if DEBUG
        return debugVirtualNow ?? Date()
        #else
        return Date()
        #endif
    }

    #if DEBUG
    // MARK: - Debug 定位 / 漂移 / 走走停停 / GPX 虚拟时钟回放器（仅 Xcode 调试包生效，正式包自动剔除）

    enum DebugGPXReplaySpeed: String, CaseIterable, Identifiable {
        case fast10x = "10x"
        case turbo60x = "60x"
        case instant = "极速"
        var id: String { rawValue }

        /// 每帧之间在 UI 上的渲染等待（纳秒）
        var frameDelayNanoseconds: UInt64 {
            switch self {
            case .fast10x: return 65_000_000     // ~15 点/秒
            case .turbo60x: return 18_000_000    // ~55 点/秒
            case .instant: return 0              // 批量瞬跑
            }
        }
    }

    enum DebugGPSSignalLevel: Int, CaseIterable, Identifiable {
        case excellent = 0
        case good = 1
        case fair = 2
        case weak = 3
        case drift = 4

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .excellent: return "极佳"
            case .good: return "良好"
            case .fair: return "一般"
            case .weak: return "弱信号"
            case .drift: return "极差漂移"
            }
        }

        var accuracyMeters: CLLocationAccuracy {
            switch self {
            case .excellent: return 5
            case .good: return 15
            case .fair: return 45
            case .weak: return 150
            case .drift: return 250
            }
        }

        var bars: Int {
            switch self {
            case .excellent: return 4
            case .good: return 3
            case .fair: return 2
            case .weak: return 1
            case .drift: return 0
            }
        }

        func next() -> DebugGPSSignalLevel {
            let all = Self.allCases
            return all[(rawValue + 1) % all.count]
        }
    }

    @Published private(set) var debugSimStatus: String?
    @Published private(set) var debugJoystickActive: Bool = false
    @Published var debugJoystickSpeedKmh: Double = 5.0
    @Published var debugJoystickSignalLevel: DebugGPSSignalLevel = .excellent
    @Published private(set) var debugJoystickMoving: Bool = false
    @Published private(set) var debugJoystickHeading: Double = 0
    @Published var debugJoystickTapToMoveEnabled: Bool = false
    @Published private(set) var debugJoystickTarget: CLLocationCoordinate2D? = nil

    private enum DebugJoystickKeys {
        static let active = "wt16.debug.joystick.active"
        static let lat = "wt16.debug.joystick.lat"
        static let lon = "wt16.debug.joystick.lon"
        static let speed = "wt16.debug.joystick.speed"
        static let signal = "wt16.debug.joystick.signal"
    }

    private var debugSimTask: Task<Void, Never>?
    private var debugJoystickTask: Task<Void, Never>?
    private var debugJoystickCoord: CLLocationCoordinate2D?
    private var debugJoystickVector: CGVector = .zero
    private var debugInsideRuleIDs: Set<UUID> = []
    private var debugLastSLCLocation: CLLocation?
    private var debugStationarySince: Date?
    private var debugIsReplayingGPX = false
    private var debugVirtualNow: Date?
    private var debugLastJoystickPersistAt: Date = .distantPast
    private var debugLastIdlePublishAt: Date = .distantPast

    private var debugBaseCoordinate: CLLocationCoordinate2D {
        currentLocation?.coordinate ?? openStay?.coordinate ?? CLLocationCoordinate2D(latitude: 28.13800, longitude: 120.28900)
    }

    private func suppressHardwareLocationManager() {
        manager.stopUpdatingLocation()
        manager.stopMonitoringVisits()
        manager.stopMonitoringSignificantLocationChanges()
        clearStayFence()
        clearPlaceRuleFences()
    }

    private func persistDebugJoystickState() {
        let defaults = UserDefaults.standard
        defaults.set(debugJoystickActive, forKey: DebugJoystickKeys.active)
        if let coord = debugJoystickCoord {
            defaults.set(coord.latitude, forKey: DebugJoystickKeys.lat)
            defaults.set(coord.longitude, forKey: DebugJoystickKeys.lon)
        }
        defaults.set(debugJoystickSpeedKmh, forKey: DebugJoystickKeys.speed)
        defaults.set(debugJoystickSignalLevel.rawValue, forKey: DebugJoystickKeys.signal)
        debugLastJoystickPersistAt = Date()
    }

    private func clearPersistedDebugJoystickState() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: DebugJoystickKeys.active)
        defaults.removeObject(forKey: DebugJoystickKeys.lat)
        defaults.removeObject(forKey: DebugJoystickKeys.lon)
    }

    private func restorePersistedDebugJoystickStateIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: DebugJoystickKeys.active) else { return }
        let lat = defaults.double(forKey: DebugJoystickKeys.lat)
        let lon = defaults.double(forKey: DebugJoystickKeys.lon)
        let restoredCoord = (lat != 0 || lon != 0)
            ? CLLocationCoordinate2D(latitude: lat, longitude: lon)
            : debugBaseCoordinate
        let savedSpeed = defaults.double(forKey: DebugJoystickKeys.speed)
        if savedSpeed >= 1 {
            debugJoystickSpeedKmh = min(150, savedSpeed)
        }
        if let sig = DebugGPSSignalLevel(rawValue: defaults.integer(forKey: DebugJoystickKeys.signal)) {
            debugJoystickSignalLevel = sig
        }
        debugJoystickCoord = restoredCoord
        debugJoystickActive = true
        debugJoystickMoving = false
        debugJoystickVector = .zero
        let startLoc = CLLocation(latitude: restoredCoord.latitude, longitude: restoredCoord.longitude)
        debugLastSLCLocation = startLoc
        debugInsideRuleIDs = Set(store.placeRules.filter { $0.isActive && startLoc.distance(from: $0.location) <= $0.radius }.map(\.id))
        if let loc = makeDebugJoystickLocation() {
            currentLocation = loc
        }
        debugSimStatus = "摇杆已恢复 · \(Int(debugJoystickSpeedKmh)) km/h · \(debugJoystickSignalLevel.title) ±\(Int(debugJoystickSignalLevel.accuracyMeters))m"
        recordDiagnosticEvent(kind: "DEBUG摇杆", detail: "冷启动自动恢复虚拟摇杆坐标，继续完全屏蔽真机 GPS")
    }

    private func startDebugJoystickLoop() {
        debugJoystickTask?.cancel()
        debugJoystickTask = Task { @MainActor [weak self] in
            let dt: TimeInterval = 0.5
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(dt * 1_000_000_000))
                guard let self, !Task.isCancelled, self.debugJoystickActive else { return }
                self.debugJoystickTick(dt: dt)
            }
        }
    }

    func debugStopSimulation() {
        debugSimTask?.cancel()
        debugSimTask = nil
        debugJoystickTask?.cancel()
        debugJoystickTask = nil
        debugJoystickActive = false
        debugJoystickMoving = false
        debugJoystickTapToMoveEnabled = false
        debugJoystickTarget = nil
        debugJoystickVector = .zero
        debugJoystickCoord = nil
        debugInsideRuleIDs.removeAll()
        debugLastSLCLocation = nil
        debugStationarySince = nil
        debugIsReplayingGPX = false
        debugVirtualNow = nil
        debugSimStatus = nil
        clearPersistedDebugJoystickState()
    }

    func debugStartJoystick() {
        debugStopSimulation()
        if !isEnabled { isEnabled = true }
        let startCoord = debugBaseCoordinate
        debugJoystickCoord = startCoord
        debugJoystickActive = true
        debugJoystickMoving = false
        debugJoystickVector = .zero
        debugStationarySince = nil

        suppressHardwareLocationManager()
        let startLoc = CLLocation(latitude: startCoord.latitude, longitude: startCoord.longitude)
        debugLastSLCLocation = startLoc
        debugInsideRuleIDs = Set(store.placeRules.filter { $0.isActive && startLoc.distance(from: $0.location) <= $0.radius }.map(\.id))
        if let loc = makeDebugJoystickLocation() {
            currentLocation = loc
        }
        persistDebugJoystickState()
        debugSimStatus = "摇杆已开启 · \(Int(debugJoystickSpeedKmh)) km/h · ±\(Int(debugJoystickSignalLevel.accuracyMeters))m"
        recordDiagnosticEvent(kind: "DEBUG摇杆", detail: "已开启虚拟 GPS 摇杆（完全停止并屏蔽真机硬件定位）")
        startDebugJoystickLoop()
    }

    func debugStopJoystick() {
        guard debugJoystickActive else { return }
        recordDiagnosticEvent(kind: "DEBUG摇杆", detail: "已关闭虚拟 GPS 摇杆，恢复真机定位")
        debugStopSimulation()
        if isRecording, hasAnyPermission {
            if isSettled, let stay = openStay {
                manager.startMonitoringSignificantLocationChanges()
                manager.startMonitoringVisits()
                setStayFence(around: stay.coordinate)
                syncPlaceRuleFences()
                if shortRangeWakeEnabled && usesContinuousGPS {
                    startShortRangePatrol(for: stay)
                }
            } else {
                start()
            }
        }
    }

    func debugSetJoystickVector(dx: Double, dy: Double) {
        debugJoystickVector = CGVector(dx: max(-1, min(1, dx)), dy: max(-1, min(1, dy)))
        let mag = hypot(debugJoystickVector.dx, debugJoystickVector.dy)
        if mag > 0.08 {
            debugJoystickTarget = nil
            debugJoystickMoving = true
        } else if debugJoystickTarget == nil {
            debugJoystickMoving = false
        }
    }

    /// 点图瞬移定位：点击地图后直接将虚拟小人定位到目标坐标（WGS-84）并立即触发围栏与定位管线
    func debugTeleportJoystick(to gpsCoordinate: CLLocationCoordinate2D) {
        guard debugJoystickActive, CLLocationCoordinate2DIsValid(gpsCoordinate) else { return }
        let prevCoord = debugJoystickCoord ?? debugBaseCoordinate
        let dist = CLLocation(latitude: prevCoord.latitude, longitude: prevCoord.longitude)
            .distance(from: CLLocation(latitude: gpsCoordinate.latitude, longitude: gpsCoordinate.longitude))

        debugJoystickCoord = gpsCoordinate
        debugJoystickTarget = nil
        debugJoystickVector = .zero
        debugJoystickMoving = false
        debugStationarySince = nil
        persistDebugJoystickState()

        guard let loc = makeDebugJoystickLocation() else { return }
        let trueLoc = CLLocation(latitude: gpsCoordinate.latitude, longitude: gpsCoordinate.longitude)
        currentLocation = loc

        // 立即触发活跃地点围栏进/出检测
        for rule in store.placeRules where rule.isActive {
            let d = trueLoc.distance(from: rule.location)
            let wasInside = debugInsideRuleIDs.contains(rule.id)
            if !wasInside && d <= rule.radius + 15 {
                debugInsideRuleIDs.insert(rule.id)
                enteredPlaceRuleFence(id: rule.id)
            } else if wasInside && d > rule.radius + 20 {
                debugInsideRuleIDs.remove(rule.id)
                exitedPlaceRuleFence(id: rule.id)
            }
        }
        // 立即检测是否走出当前停留围栏
        if (isSettled || !usesContinuousGPS), let stay = openStay {
            let fenceR = effectiveFenceRadius(for: stay.location)
            if trueLoc.distance(from: stay.location) > fenceR + 10 {
                leftFence()
            }
        }
        // 立即投递定位点到真实引擎
        if isUpdatingGPS || isShortRangePatrol {
            handleLocations([loc])
        } else if !usesContinuousGPS {
            debugLastSLCLocation = trueLoc
            handleLocations([loc])
        }

        debugSimStatus = "已定位至点击位置（距原位 \(Int(dist.rounded()))m）"
        recordDiagnosticEvent(kind: "DEBUG点图", detail: "点图直接定位到新坐标（距原位置 \(Int(dist.rounded()))m）")
    }

    func debugCancelJoystickTarget() {
        guard debugJoystickTarget != nil else { return }
        debugJoystickTarget = nil
        let mag = hypot(debugJoystickVector.dx, debugJoystickVector.dy)
        debugJoystickMoving = mag > 0.08
        debugSimStatus = "摇杆 · \(Int(debugJoystickSpeedKmh)) km/h · \(debugJoystickSignalLevel.title) ±\(Int(debugJoystickSignalLevel.accuracyMeters))m"
    }

    func debugAdjustJoystickSpeed(delta: Double) {
        let next = max(1, min(150, (debugJoystickSpeedKmh + delta).rounded()))
        debugJoystickSpeedKmh = next
        if debugJoystickActive {
            persistDebugJoystickState()
            debugSimStatus = "摇杆 · \(Int(next)) km/h · \(debugJoystickSignalLevel.title) ±\(Int(debugJoystickSignalLevel.accuracyMeters))m"
        }
    }

    func debugCycleJoystickSpeedPreset() {
        let presets: [Double] = [5, 18, 60, 120]
        if let next = presets.first(where: { $0 > debugJoystickSpeedKmh + 0.5 }) {
            debugJoystickSpeedKmh = next
        } else {
            debugJoystickSpeedKmh = presets[0]
        }
        if debugJoystickActive {
            persistDebugJoystickState()
            debugSimStatus = "摇杆 · \(Int(debugJoystickSpeedKmh)) km/h · \(debugJoystickSignalLevel.title) ±\(Int(debugJoystickSignalLevel.accuracyMeters))m"
        }
    }

    func debugCycleJoystickSignal() {
        debugJoystickSignalLevel = debugJoystickSignalLevel.next()
        if debugJoystickActive {
            persistDebugJoystickState()
            debugSimStatus = "摇杆 · \(Int(debugJoystickSpeedKmh)) km/h · \(debugJoystickSignalLevel.title) ±\(Int(debugJoystickSignalLevel.accuracyMeters))m"
            recordDiagnosticEvent(kind: "DEBUG信号", detail: "模拟 GPS 精度切换为 \(debugJoystickSignalLevel.title)（±\(Int(debugJoystickSignalLevel.accuracyMeters))m）")
        }
    }

    private func makeDebugJoystickLocation() -> CLLocation? {
        guard let base = debugJoystickCoord else { return nil }
        let acc = debugJoystickSignalLevel.accuracyMeters
        var lat = base.latitude
        var lon = base.longitude
        // 弱信号/极差漂移时引入符合精度半径的随机抖动，方便实测室内漂移过滤
        if acc >= 45 {
            let jitterRadius = acc * (acc >= 150 ? 0.55 : 0.25)
            let angle = Double.random(in: 0..<(2 * .pi))
            let r = Double.random(in: 0...jitterRadius)
            lat += (r * cos(angle)) / 111_320.0
            lon += (r * sin(angle)) / (111_320.0 * max(0.1, cos(base.latitude * .pi / 180.0)))
        }
        let mag = hypot(debugJoystickVector.dx, debugJoystickVector.dy)
        let speedMS: Double
        if mag > 0.08 {
            speedMS = (debugJoystickSpeedKmh / 3.6) * min(1.0, mag)
        } else if debugJoystickTarget != nil {
            speedMS = debugJoystickSpeedKmh / 3.6
        } else {
            speedMS = 0.0
        }
        return CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            altitude: 25,
            horizontalAccuracy: acc,
            verticalAccuracy: max(6, acc * 0.5),
            course: debugJoystickHeading,
            speed: speedMS,
            timestamp: Date()
        )
    }

    private func debugJoystickTick(dt: TimeInterval) {
        guard var coord = debugJoystickCoord else { return }
        let dx = Double(debugJoystickVector.dx)
        let dy = Double(debugJoystickVector.dy)
        let mag = hypot(dx, dy)
        let wasMoving = debugJoystickMoving

        if mag > 0.08 {
            if debugJoystickTarget != nil { debugJoystickTarget = nil }
            if !debugJoystickMoving { debugJoystickMoving = true }
            debugStationarySince = nil
            let speedMS = (debugJoystickSpeedKmh / 3.6) * min(1.0, mag)
            let metersEast = (dx / mag) * speedMS * dt
            let metersNorth = (dy / mag) * speedMS * dt
            coord.latitude += metersNorth / 111_320.0
            coord.longitude += metersEast / (111_320.0 * max(0.1, cos(coord.latitude * .pi / 180.0)))
            debugJoystickCoord = coord
            var deg = atan2(dx, dy) * 180.0 / .pi
            if deg < 0 { deg += 360.0 }
            if abs(deg - debugJoystickHeading) >= 1.0 {
                debugJoystickHeading = deg
            }
            if Date().timeIntervalSince(debugLastJoystickPersistAt) >= 1.5 {
                persistDebugJoystickState()
            }
        } else if let target = debugJoystickTarget {
            let currentLoc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            let targetLoc = CLLocation(latitude: target.latitude, longitude: target.longitude)
            let remaining = currentLoc.distance(from: targetLoc)
            let speedMS = debugJoystickSpeedKmh / 3.6
            let stepMeters = max(0.5, speedMS * dt)

            if remaining <= max(3.0, stepMeters) {
                coord = target
                debugJoystickCoord = coord
                debugJoystickTarget = nil
                if debugJoystickMoving { debugJoystickMoving = false }
                persistDebugJoystickState()
                debugSimStatus = "已到达目标 · \(Int(debugJoystickSpeedKmh)) km/h · \(debugJoystickSignalLevel.title)"
                recordDiagnosticEvent(kind: "DEBUG点图", detail: "点图移动已到达目标位置")
            } else {
                if !debugJoystickMoving { debugJoystickMoving = true }
                debugStationarySince = nil
                let dNorth = (target.latitude - coord.latitude) * 111_320.0
                let dEast = (target.longitude - coord.longitude) * 111_320.0 * max(0.1, cos(coord.latitude * .pi / 180.0))
                let norm = max(0.001, hypot(dEast, dNorth))
                let moveEast = (dEast / norm) * stepMeters
                let moveNorth = (dNorth / norm) * stepMeters
                coord.latitude += moveNorth / 111_320.0
                coord.longitude += moveEast / (111_320.0 * max(0.1, cos(coord.latitude * .pi / 180.0)))
                debugJoystickCoord = coord
                var deg = atan2(dEast, dNorth) * 180.0 / .pi
                if deg < 0 { deg += 360.0 }
                if abs(deg - debugJoystickHeading) >= 1.0 {
                    debugJoystickHeading = deg
                }
                let remLeft = max(0, Int((remaining - stepMeters).rounded()))
                debugSimStatus = "点图移动中 · 剩 \(remLeft)m · \(Int(debugJoystickSpeedKmh)) km/h"
                if Date().timeIntervalSince(debugLastJoystickPersistAt) >= 1.5 {
                    persistDebugJoystickState()
                }
            }
        } else {
            if debugJoystickMoving { debugJoystickMoving = false }
            if wasMoving {
                persistDebugJoystickState()
                debugLastIdlePublishAt = .distantPast
            } else if currentLocation != nil,
                      debugJoystickSignalLevel.accuracyMeters < 45 {
                // 静止且未开启弱信号漂移测试时彻底跳过 @Published 广播，避免每 0.5 秒触发全 App 视图重绘掉帧
                if !usesContinuousGPS, isRecording, openStay == nil {
                    let now = Date()
                    if let since = debugStationarySince {
                        if now.timeIntervalSince(since) >= 30 {
                            debugStationarySince = nil
                            let trueLoc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                            debugLastSLCLocation = trueLoc
                            ensureDiagnosticsDay()
                            diagnostics.visitCallbackCount += 1
                            let matchedRule = store.activePlaceRule(containing: trueLoc, tolerance: 20)
                            beginStay(from: (trueLoc, since, coord.latitude, coord.longitude, 1), matchedRule: matchedRule)
                            setStayFence(around: coord)
                            setActivityIfChanged(.stationary)
                            recordDiagnosticEvent(kind: "DEBUG到访", detail: "省电摇杆静止 30 秒，模拟 CLVisit 触发落点")
                        }
                    } else {
                        debugStationarySince = now
                    }
                }
                return
            }
            debugLastIdlePublishAt = Date()
        }

        guard let loc = makeDebugJoystickLocation() else { return }
        let trueLoc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        publishLocationIfNeeded(loc, force: debugJoystickMoving)

        // 1. 模拟活跃常用地点围栏进/出（按真实围栏边界触发）
        for rule in store.placeRules where rule.isActive {
            let d = trueLoc.distance(from: rule.location)
            let wasInside = debugInsideRuleIDs.contains(rule.id)
            if !wasInside && d <= rule.radius + 15 {
                debugInsideRuleIDs.insert(rule.id)
                enteredPlaceRuleFence(id: rule.id)
            } else if wasInside && d > rule.radius + 20 {
                debugInsideRuleIDs.remove(rule.id)
                exitedPlaceRuleFence(id: rule.id)
            }
        }

        // 2. 模拟当前停留点地理围栏离开（休眠态/省电态走出围栏即唤醒）
        if (isSettled || !usesContinuousGPS), let stay = openStay {
            let fenceR = effectiveFenceRadius(for: stay.location)
            if trueLoc.distance(from: stay.location) > fenceR + 10 {
                leftFence()
            }
        }

        // 3. 按当前真实引擎状态投递定位回调
        if isUpdatingGPS || isShortRangePatrol {
            handleLocations([loc])
        } else if !usesContinuousGPS {
            if let lastSLC = debugLastSLCLocation, trueLoc.distance(from: lastSLC) >= 500 {
                debugLastSLCLocation = trueLoc
                handleLocations([loc])
            }
            // 省电模式摇杆松手静止满 30 秒且尚未落点时，模拟系统 CLVisit 触发到达落点
            if !debugJoystickMoving, isRecording, openStay == nil {
                let now = Date()
                if let since = debugStationarySince {
                    if now.timeIntervalSince(since) >= 30 {
                        debugStationarySince = nil
                        debugLastSLCLocation = trueLoc
                        ensureDiagnosticsDay()
                        diagnostics.visitCallbackCount += 1
                        let matchedRule = store.activePlaceRule(containing: trueLoc, tolerance: 20)
                        beginStay(from: (trueLoc, since, coord.latitude, coord.longitude, 1), matchedRule: matchedRule)
                        setStayFence(around: coord)
                        activity = .stationary
                        recordDiagnosticEvent(kind: "DEBUG到访", detail: "省电摇杆静止 30 秒，模拟 CLVisit 触发落点")
                    }
                } else {
                    debugStationarySince = now
                }
            } else {
                debugStationarySince = nil
            }
        }
    }

    /// 导入任意 GPX（支持 <trkpt> 和 <wpt>），使用虚拟时钟按原始时间戳快速回放，并自动平移到今天以便在「今天」页面实时验收
    func debugReplayGPX(from url: URL, speed: DebugGPXReplaySpeed) {
        debugStopSimulation()
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url) else {
            debugSimStatus = "读取 GPX 失败：无法访问文件"
            return
        }
        let rawPoints = DebugGPXParser.parse(data: data)
        guard rawPoints.count >= 2 else {
            debugSimStatus = "GPX 无有效轨迹点（需至少 2 个 <trkpt> 或 <wpt>）"
            return
        }

        // 自动裁掉开头/结尾超过 10 分钟的零星静止空档（前/后 10 点内），让回放一启动就进入真实行程
        var startIdx = 0
        let headLimit = min(rawPoints.count - 1, 10)
        for i in 0..<headLimit {
            if rawPoints[i + 1].timestamp.timeIntervalSince(rawPoints[i].timestamp) > 600 {
                startIdx = i + 1
            }
        }
        var endIdx = rawPoints.count - 1
        let tailLimit = max(startIdx, rawPoints.count - 1 - 10)
        if endIdx > tailLimit {
            for i in stride(from: rawPoints.count - 1, to: tailLimit, by: -1) {
                if rawPoints[i].timestamp.timeIntervalSince(rawPoints[i - 1].timestamp) > 600 {
                    endIdx = i - 1
                }
            }
        }
        let activePoints = Array(rawPoints[startIdx...endIdx])
        guard activePoints.count >= 2, let lastOriginalTS = activePoints.last?.timestamp else {
            debugSimStatus = "裁切后点数不足，无法回放"
            return
        }

        // 将整段轨迹时间平移到「以当前时刻结束」，保留全部原始相对时间间隔，直接在「今天」地图与时间线上实时可见
        let timeShift = Date().timeIntervalSince(lastOriginalTS)
        var locations: [CLLocation] = []
        locations.reserveCapacity(activePoints.count)
        for i in 0..<activePoints.count {
            let pt = activePoints[i]
            let shiftedTS = pt.timestamp.addingTimeInterval(timeShift)
            var spd = pt.speed
            if spd < 0, i > 0 {
                let prev = activePoints[i - 1]
                let dt = pt.timestamp.timeIntervalSince(prev.timestamp)
                if dt > 0 {
                    let d = CLLocation(latitude: pt.lat, longitude: pt.lon)
                        .distance(from: CLLocation(latitude: prev.lat, longitude: prev.lon))
                    spd = min(d / dt, 45)
                }
            }
            let loc = CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: pt.lat, longitude: pt.lon),
                altitude: pt.ele,
                horizontalAccuracy: 10,
                verticalAccuracy: 8,
                course: 0,
                speed: max(0, spd),
                timestamp: shiftedTS
            )
            locations.append(loc)
        }

        if !isEnabled { isEnabled = true }
        unsettle()
        needsInitialCoarseStay = false
        // 若当前已有一个时间更晚的 openStay，先闭合，避免新回放的早期点被过滤
        if let existing = openStay, let firstTS = locations.first?.timestamp, firstTS < existing.arrival {
            close(existing, at: existing.arrival.addingTimeInterval(1), preserveShortStay: true)
        }
        anchor = nil
        lastAcceptedLocation = nil
        pendingPoints = []

        // 省电模式下模拟 iOS 显著位置变化（SLC：约 500m 或 4 分钟触发一次），避免把 900 个高频 GPS 点原样灌入误导评估
        let replayLocations: [CLLocation]
        let isBatteryReplay = !usesContinuousGPS
        if isBatteryReplay {
            var throttled: [CLLocation] = []
            throttled.reserveCapacity(locations.count / 4)
            for (idx, loc) in locations.enumerated() {
                if idx == 0 || idx == locations.count - 1 {
                    throttled.append(loc)
                } else if let prev = throttled.last {
                    let dist = loc.distance(from: prev)
                    let dt = loc.timestamp.timeIntervalSince(prev.timestamp)
                    if dist >= 500 || dt >= 240 {
                        throttled.append(loc)
                    }
                }
            }
            replayLocations = throttled
        } else {
            replayLocations = locations
        }

        debugIsReplayingGPX = true
        let rawCount = locations.count
        let total = replayLocations.count
        let modeHint = isBatteryReplay ? "省电模拟 " : ""
        debugSimStatus = "GPX \(modeHint)(\(speed.rawValue)) 0/\(total)…"
        recordDiagnosticEvent(
            kind: "DEBUG回放",
            detail: isBatteryReplay
                ? "开始省电抽稀回放 \(url.lastPathComponent)（原始 \(rawCount) -> \(total) 点）"
                : "开始 \(speed.rawValue) 回放 \(url.lastPathComponent)（\(total) 点）"
        )

        let delayNS = speed.frameDelayNanoseconds
        let fileName = url.lastPathComponent

        debugSimTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for (idx, loc) in replayLocations.enumerated() {
                guard !Task.isCancelled else {
                    self.debugIsReplayingGPX = false
                    self.debugVirtualNow = nil
                    return
                }
                self.debugVirtualNow = loc.timestamp
                self.handleLocations([loc])

                if speed == .instant {
                    if idx % 40 == 0 || idx == total - 1 {
                        self.debugSimStatus = "GPX \(modeHint)极速回放 \(idx + 1)/\(total)…"
                        await Task.yield()
                    }
                } else {
                    if idx % 5 == 0 || idx == total - 1 {
                        let hm = Formatters.timeHM(loc.timestamp)
                        self.debugSimStatus = "GPX \(modeHint)(\(speed.rawValue)) \(idx + 1)/\(total) · \(hm)"
                    }
                    if delayNS > 0 {
                        try? await Task.sleep(nanoseconds: delayNS)
                    }
                }
            }
            self.flushChunk(carryOver: false)
            self.debugIsReplayingGPX = false
            self.debugVirtualNow = nil
            self.recordDiagnosticEvent(kind: "DEBUG回放", detail: "已完成 \(fileName) 回放（\(total) 点）")
            self.debugSimStatus = isBatteryReplay
                ? "省电回放完成：\(rawCount) -> \(total) 点（可查看今天地图与时间线）"
                : "回放完成：\(total) 点（可查看今天地图与时间线）"
            self.debugSimTask = nil
        }
    }

    /// 模拟完整「原地停留 -> 步行 360m -> 到达 B 点停下」流程（约 10 秒走完，直接走真实定位管线）
    func debugStartStopAndGoSimulation() {
        debugStopSimulation()
        if !isEnabled { isEnabled = true }
        let base = debugBaseCoordinate
        debugSimStatus = "模拟中：原地建立停留…"
        recordDiagnosticEvent(kind: "DEBUG模拟", detail: "开始「走走停停」行程模拟")

        debugSimTask = Task { @MainActor [weak self] in
            guard let self else { return }
            func makeLoc(dLat: Double, dLon: Double, speed: CLLocationSpeed, acc: CLLocationAccuracy = 10) -> CLLocation {
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: base.latitude + dLat, longitude: base.longitude + dLon),
                    altitude: 25,
                    horizontalAccuracy: acc,
                    verticalAccuracy: 8,
                    course: 45,
                    speed: speed,
                    timestamp: Date()
                )
            }

            // 1. 原地静止 3 帧
            for _ in 0..<3 {
                guard !Task.isCancelled else { return }
                self.handleLocations([makeLoc(dLat: 0, dLon: 0, speed: 0)])
                try? await Task.sleep(nanoseconds: 500_000_000)
            }

            // 2. 步行 12 步（约 360 米，步速 1.5 m/s）
            self.debugSimStatus = "模拟中：步行移动 360m…"
            for step in 1...12 {
                guard !Task.isCancelled else { return }
                let frac = Double(step) / 12.0
                let dLat = 0.0024 * frac
                let dLon = 0.0026 * frac
                self.handleLocations([makeLoc(dLat: dLat, dLon: dLon, speed: 1.5)])
                try? await Task.sleep(nanoseconds: 550_000_000)
            }

            // 3. 到达 B 点停下并落盘轨迹
            self.debugSimStatus = "模拟中：到达 B 点停下…"
            for _ in 0..<3 {
                guard !Task.isCancelled else { return }
                self.handleLocations([makeLoc(dLat: 0.0024, dLon: 0.0026, speed: 0)])
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            self.flushChunk(carryOver: false)
            self.recordDiagnosticEvent(kind: "DEBUG模拟", detail: "「走走停停」模拟完成（已落盘步行段）")
            self.debugSimStatus = "已完成：可返回「今天」查看地图与时间线"
            self.debugSimTask = nil
        }
    }

    /// 注入单次 GPS 漂移（可测高精度飞点 isJump，也可测 160m 室内基站粗定位过滤）
    func debugInjectGPSDrift(distanceMeters: Double, accuracy: CLLocationAccuracy) {
        if !isEnabled { isEnabled = true }
        let base = debugBaseCoordinate
        let dLat = distanceMeters / 111_000.0
        let drifted = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: base.latitude + dLat, longitude: base.longitude),
            altitude: 25,
            horizontalAccuracy: accuracy,
            verticalAccuracy: 15,
            course: 0,
            speed: accuracy <= 30 ? 0.5 : -1,
            timestamp: Date()
        )
        recordDiagnosticEvent(
            kind: "DEBUG漂移",
            detail: "注入偏移 \(Int(distanceMeters))m / 精度 \(Int(accuracy))m 定位点"
        )
        handleLocations([drifted])
        debugSimStatus = "已注入偏移 \(Int(distanceMeters))m（精度 \(Int(accuracy))m）漂移点"
    }

    /// 注入乱序旧时间戳（验证不会生成 startDate > endDate 的倒挂轨迹）
    func debugInjectOutOfOrderPoint() {
        if !isEnabled { isEnabled = true }
        let base = debugBaseCoordinate
        let stale = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: base.latitude + 0.0012, longitude: base.longitude + 0.0012),
            altitude: 25,
            horizontalAccuracy: 12,
            verticalAccuracy: 8,
            course: 0,
            speed: 1.2,
            timestamp: Date().addingTimeInterval(-30)
        )
        recordDiagnosticEvent(kind: "DEBUG乱序", detail: "注入 30 秒前乱序时间戳点（应被过滤）")
        handleLocations([stale])
        debugSimStatus = "已注入乱序旧时间戳，可核对时间线无倒挂切片"
    }

    /// 模拟夜间活跃围栏误触发（先离开再进入），验证不会误关家里停留或盲建公司停留
    func debugSimulateRuleFenceDrift() {
        if !isEnabled { isEnabled = true }
        guard let rule = store.placeRules.first(where: { $0.isActive }) else {
            debugSimStatus = "当前没有活跃地点规则（请先在某地点开启围栏规则）"
            return
        }
        recordDiagnosticEvent(kind: "DEBUG围栏", detail: "模拟「\(rule.name)」夜间误出/误入围栏")
        exitedPlaceRuleFence(id: rule.id)
        enteredPlaceRuleFence(id: rule.id)
        debugSimStatus = "已触发「\(rule.name)」围栏漂移测试，请看下方日志"
    }
    #endif
}

private final class LocationDelegate: NSObject, CLLocationManagerDelegate {    var onAuthChange: ((CLLocationManager) -> Void)?
    var onLocations: (([CLLocation]) -> Void)?
    var onVisit: ((CLVisit) -> Void)?
    var onEnterRegion: ((CLRegion) -> Void)?
    var onExitRegion: ((CLRegion) -> Void)?
    var onPauseUpdates: (() -> Void)?
    var onFail: ((Error) -> Void)?

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { onAuthChange?(manager) }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) { onLocations?(locations) }
    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) { onVisit?(visit) }
    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) { onEnterRegion?(region) }
    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) { onExitRegion?(region) }
    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) { onPauseUpdates?() }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { onFail?(error) }
}

/// 「后台正在连续记录」状态的线程安全镜像。
/// willTerminate 通知回调运行在主队列但属于非隔离上下文，无法直接读取 @MainActor 的 LocationEngine 状态；
/// 这里用锁保护一份镜像，让中断提醒能在回调里同步排期，而不是被包进 Task 后随进程一起被系统杀掉。
/// 幂等结束后台任务的小盒子。
/// 原先 `taskID` 是被两个逃逸闭包捕获的局部变量、且赋值在锁外：`beginBackgroundTask`
/// 的到期回调可能在返回之前就被同步触发，此时回调读到的还是 `.invalid` 直接返回，
/// 随后 `taskID` 才被赋成有效值 —— 这个后台任务就永远不会被 end，
/// 系统会报 Background task assertion 并在极端情况下杀掉进程。
/// 用锁把「赋值」也包进去，并保证 end 幂等。
private final class BackgroundTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    func begin(named name: String) {
        lock.lock()
        defer { lock.unlock() }
        guard taskID == .invalid else { return }
        taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        lock.lock()
        let current = taskID
        taskID = .invalid
        lock.unlock()
        guard current != .invalid else { return }
        UIApplication.shared.endBackgroundTask(current)
    }
}

private final class ActiveRecordingMirror: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

enum PendingTrackStore {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("pending-track-v16.bin")
    }

    private static let stateLock = NSLock()
    /// 唯一写入者。编码和文件替换都只在这个串行队列里执行，写盘顺序永远等于快照交接顺序。
    private static let ioQueue = DispatchQueue(label: "com.waytrace.ios16.pending-track", qos: .utility)
    /// 连续写入合并：定位回调高频落盘时只保留最后一次快照，
    /// 避免每次 save 都做一遍 LZFSE 压缩 + 原子写盘。
    private static var pendingSnapshot: [TrackPoint]?
    private static var drainScheduled = false

    static func save(_ points: [TrackPoint]) {
        stateLock.lock()
        pendingSnapshot = points
        stateLock.unlock()
        enqueueDrainIfNeeded()
    }

    private static func enqueueDrainIfNeeded() {
        stateLock.lock()
        let shouldDrain = pendingSnapshot != nil && !drainScheduled
        if shouldDrain { drainScheduled = true }
        // 入队也必须和「已调度」标志放在同一个临界区里。
        // 否则并发调用者可能先把完成标记排进串行队列，后台任务会在 drain 真正入队前结束。
        if shouldDrain { ioQueue.async { drainPending() } }
        stateLock.unlock()
    }

    private static func drainPending() {
        while true {
            stateLock.lock()
            guard let snapshot = pendingSnapshot else {
                drainScheduled = false
                stateLock.unlock()
                return
            }
            pendingSnapshot = nil
            stateLock.unlock()

            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? TrackCodec.encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// 退到后台 / 即将被系统挂起时请求刷新。
    /// 不阻塞调用线程：编码和写盘仍只在 `ioQueue` 上执行，随后排队的完成标记保证
    /// 正常结束前本次及此前排队的快照都已写完。到期回调不等待 I/O，只幂等结束后台任务。
    @MainActor
    static func requestFlushInBackground() {
        enqueueDrainIfNeeded()

        let box = BackgroundTaskBox()
        box.begin(named: "waytrace16.pending-track.flush")
        // FIFO：此前排队的 drain 一定先完成。完成回调回到主线程结束后台任务。
        ioQueue.async {
            DispatchQueue.main.async { box.end() }
        }
    }

    static func load() -> [TrackPoint] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return TrackCodec.decode(data)
    }
}

#if DEBUG
/// 轻量 GPX 解析器（同时兼容 <trkpt> 和 <wpt>，供 DEBUG 虚拟时钟回放使用）
private final class DebugGPXParser: NSObject, XMLParserDelegate {
    struct Point {
        let lat: Double
        let lon: Double
        let ele: Double
        let speed: Double
        let timestamp: Date
    }

    private var points: [Point] = []
    private var inPoint = false
    private var curLat: Double?
    private var curLon: Double?
    private var curEle: Double = 0
    private var curSpeed: Double = -1
    private var curTime: Date?
    private var currentElement = ""
    private var currentText = ""

    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(data: Data) -> [Point] {
        let delegate = DebugGPXParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.points.sorted { $0.timestamp < $1.timestamp }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
        if elementName == "trkpt" || elementName == "wpt" {
            inPoint = true
            curLat = attributeDict["lat"].flatMap(Double.init)
            curLon = attributeDict["lon"].flatMap(Double.init)
            curEle = 0
            curSpeed = -1
            curTime = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inPoint { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        guard inPoint else { return }
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "ele":
            if let v = Double(trimmed) { curEle = v }
        case "speed":
            if let v = Double(trimmed) { curSpeed = v }
        case "time":
            curTime = isoFractional.date(from: trimmed) ?? isoBasic.date(from: trimmed)
        case "trkpt", "wpt":
            if let lat = curLat, let lon = curLon {
                let ts = curTime ?? Date().addingTimeInterval(Double(points.count) * 5)
                points.append(Point(lat: lat, lon: lon, ele: curEle, speed: curSpeed, timestamp: ts))
            }
            inPoint = false
        default:
            break
        }
        currentText = ""
    }
}
#endif
