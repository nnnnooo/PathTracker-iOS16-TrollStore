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

    enum Precision: String, CaseIterable, Identifiable {
        case battery, balanced, precise
        var id: String { rawValue }

        var title: String {
            switch self {
            case .battery: return "省电"
            case .balanced: return "均衡"
            case .precise: return "精细"
            }
        }

        var subtitle: String {
            switch self {
            case .battery: return "仅用系统到访与显著位置变化，不常驻 GPS，全天几乎不耗电"
            case .balanced: return "移动时自适应精度（巡航自动降为百米级），静止 4 分钟或系统暂停即关 GPS 切 150 米围栏"
            case .precise: return "5 米高精度连续定位，路线最贴合街道，静止 8 分钟后休眠，适合徒步与骑行"
            }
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

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            guard activeTripID == nil else { return }
            isEnabled ? start() : stop()
        }
    }

    @Published var precision: Precision {
        didSet {
            UserDefaults.standard.set(precision.rawValue, forKey: Keys.precision)
            recordDiagnosticEvent(kind: "切换模式", detail: "切换为\(precision.title)模式")
            if activeTripID == nil, isRecording { restart() }
        }
    }

    /// 用户自定义的默认地理围栏半径（米）；0 表示自动（均衡 150m / 精细 80m）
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
                let highPrecision = (activeTripID != nil || precision == .precise)
                manager.pausesLocationUpdatesAutomatically = !(highPrecision || shortRangeWakeEnabled)
            }
        }
    }

    var effectiveDefaultFenceRadius: CLLocationDistance {
        if defaultFenceRadius >= 30 {
            return min(500, max(30, defaultFenceRadius))
        }
        return (precision == .precise) ? 80 : Tuning.fenceRadius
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
    var isRecording: Bool { (isEnabled && !isPaused) || activeTripID != nil }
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
        if isShortRangePatrol { return "100 米级（短距防漏巡检）" }
        guard isUpdatingGPS else { return "已关闭（省电）" }
        switch manager.desiredAccuracy {
        case kCLLocationAccuracyBest, kCLLocationAccuracyBestForNavigation:
            return "最佳精度 (Best)"
        case kCLLocationAccuracyNearestTenMeters:
            return "10 米级"
        case kCLLocationAccuracyHundredMeters:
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
    private let manager = CLLocationManager()
    private let delegate = LocationDelegate()

    private var anchor: (location: CLLocation, since: Date, latSum: Double, lonSum: Double, count: Int)?
    private var lastAcceptedLocation: CLLocation?
    private var lastSignificantMoveAt: Date?
    private var lastWakeAt: Date?
    private var lastFenceRadius: CLLocationDistance?
    private var cruiseFastSamples = 0
    private var rejectedJumps = 0
    private var dwellTask: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var idleGuardTask: Task<Void, Never>?

    private var diagnostics: LocationDiagnostics
    private var gpsSessionStartedAt: Date?
    private var gpsSessionModeKey: String?
    private var settledSessionStartedAt: Date?
    private var lastDiagnosticsPersistAt: Date = .distantPast

    private static let fenceID = "waytrace16.stay.fence"
    private static let placeFencePrefix = "waytrace16.place."

    private enum Keys {
        static let enabled = "wt16.tracking.enabled"
        static let precision = "wt16.tracking.precision"
        static let fenceRadius = "wt16.tracking.fenceRadius"
        static let shortRangeWake = "wt16.tracking.shortRangeWake"
        static let pausedUntil = "wt16.tracking.pausedUntil"
        static let alwaysRequested = "wt16.location.alwaysRequested"
        static let activeTripID = "wt16.tracking.activeTripID"
        static let diagnostics = "wt16.diagnostics.daily"
    }

    private enum Tuning {
        static let maxAccuracy: CLLocationAccuracy = 65
        static let maxAdaptiveAccuracy: CLLocationAccuracy = 120
        static let coarseAccuracy: CLLocationAccuracy = 300
        static let coarseMinStepDistance: CLLocationDistance = 80
        static let balancedMinStepDistance: CLLocationDistance = 15
        static let preciseMinStepDistance: CLLocationDistance = 5
        static let stayRadius: CLLocationDistance = 120
        static let stayMinimumDwell: TimeInterval = 4 * 60
        static let stayMinimumDuration: TimeInterval = 3 * 60
        static let stayMergeGap: TimeInterval = 15 * 60
        static let chunkMaxPoints = 400
        static let chunkMaxDuration: TimeInterval = 20 * 60
        static let gapBreak: TimeInterval = 10 * 60
        static let maxGroundSpeed: CLLocationSpeed = 75
        static let balancedSettleAfter: TimeInterval = 4 * 60
        static let preciseSettleAfter: TimeInterval = 8 * 60
        static let fenceRadius: CLLocationDistance = 150
        static let flightDistance: CLLocationDistance = 150_000
        static let flightSpeed: CLLocationSpeed = 50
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
        self.isEnabled = UserDefaults.standard.bool(forKey: Keys.enabled)
        self.activeTripID = UserDefaults.standard.string(forKey: Keys.activeTripID).flatMap(UUID.init)
        self.precision = Precision(rawValue: UserDefaults.standard.string(forKey: Keys.precision) ?? "") ?? .balanced
        self.defaultFenceRadius = UserDefaults.standard.double(forKey: Keys.fenceRadius)
        self.shortRangeWakeEnabled = UserDefaults.standard.bool(forKey: Keys.shortRangeWake)
        let paused = UserDefaults.standard.object(forKey: Keys.pausedUntil) as? Date
        self.pausedUntil = paused.flatMap { $0 > Date() ? $0 : nil }
        self.diagnostics = Self.loadDiagnostics()

        UIDevice.current.isBatteryMonitoringEnabled = true

        manager.delegate = delegate
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = true
        manager.showsBackgroundLocationIndicator = false

        delegate.onAuthChange = { [weak self] m in
            Task { @MainActor in self?.authorizationChanged(m) }
        }
        delegate.onLocations = { [weak self] locations in
            Task { @MainActor in self?.handleLocations(locations) }
        }
        delegate.onVisit = { [weak self] visit in
            Task { @MainActor in self?.handleVisit(visit) }
        }
        delegate.onEnterRegion = { [weak self] region in
            Task { @MainActor in
                if region.identifier.hasPrefix(Self.placeFencePrefix) {
                    let idStr = String(region.identifier.dropFirst(Self.placeFencePrefix.count))
                    if let id = UUID(uuidString: idStr) { self?.enteredPlaceRuleFence(id: id) }
                }
            }
        }
        delegate.onExitRegion = { [weak self] region in
            Task { @MainActor in
                if region.identifier == Self.fenceID {
                    self?.leftFence()
                } else if region.identifier.hasPrefix(Self.placeFencePrefix) {
                    let idStr = String(region.identifier.dropFirst(Self.placeFencePrefix.count))
                    if let id = UUID(uuidString: idStr) { self?.exitedPlaceRuleFence(id: id) }
                }
            }
        }
        delegate.onPauseUpdates = { [weak self] in
            Task { @MainActor in self?.handleSystemPause() }
        }

        if isPaused { schedulePauseEnd() }
        pendingPoints = PendingTrackStore.load()
        restoreOpenStay()
        validateActiveTrip()

        if isRecording {
            // 修复重启/冷启动后已有未关闭停留时直接白烧 GPS 的问题：
            // 若当前已有超过休眠阈值的 openStay 且非手动记录，直接进入地理围栏休眠态。
            if let stay = openStay, activeTripID == nil, usesContinuousGPS,
               Date().timeIntervalSince(stay.arrival) >= currentSettleDelay {
                resumeIntoSettledFence(for: stay)
            } else {
                start()
            }
        } else {
            releaseAllMonitoring()
        }
    }

    // MARK: - Diagnostics API

    func diagnosticsSnapshot() -> LocationDiagnostics {
        commitRunningDurations()
        persistDiagnostics(force: true)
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

    private var currentModeKey: String {
        activeTripID != nil ? "manual" : precision.rawValue
    }

    private var currentSettleDelay: TimeInterval {
        precision == .precise ? Tuning.preciseSettleAfter : Tuning.balancedSettleAfter
    }

    private var currentMinStepDistance: CLLocationDistance {
        (activeTripID != nil || precision == .precise) ? Tuning.preciseMinStepDistance : Tuning.balancedMinStepDistance
    }

    private var currentMaxAccuracy: CLLocationAccuracy {
        isAdaptiveCruise ? Tuning.maxAdaptiveAccuracy : Tuning.maxAccuracy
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
        if diagnostics.recentEvents.count > 40 {
            diagnostics.recentEvents.removeLast(diagnostics.recentEvents.count - 40)
        }
        persistDiagnostics(force: false)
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
        if isRecording, hasAnyPermission, !isUpdatingGPS, !isSettled { start() }
        if !hasAnyPermission { activity = .unavailable }
    }

    private var usesContinuousGPS: Bool { activeTripID != nil || precision != .battery }

    private func resumeIntoSettledFence(for stay: Stay) {
        guard hasAnyPermission else {
            activity = authorization == .notDetermined ? .off : .unavailable
            return
        }
        commitRunningDurations()
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = !hasAlwaysPermission
        manager.startMonitoringSignificantLocationChanges()
        isMonitoringSignificant = true
        stopContinuousGPS()
        isSettled = true
        settledSessionStartedAt = Date()
        activity = .stationary
        setStayFence(around: stay.coordinate)
        syncPlaceRuleFences()
        manager.startMonitoringVisits()
        isMonitoringVisits = true
        let fenceR = Int(effectiveFenceRadius(for: stay.location).rounded())
        if shortRangeWakeEnabled && usesContinuousGPS {
            startShortRangePatrol(for: stay)
            recordDiagnosticEvent(kind: "恢复休眠", detail: "冷启动检测到既有停留，保持 \(fenceR)m 围栏 + 短距巡检")
        } else {
            recordDiagnosticEvent(kind: "恢复休眠", detail: "冷启动检测到既有停留，直接保持 \(fenceR)m 围栏休眠")
        }
    }

    func refreshPlaceRuleFences() {
        syncPlaceRuleFences()
        if isSettled, let stay = openStay {
            setStayFence(around: stay.coordinate)
            checkOutOfFenceNow()
        }
    }

    func checkOutOfFenceNow() {
        guard isRecording, hasAnyPermission else { return }
        if isSettled {
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager.requestLocation()
            recordDiagnosticEvent(kind: "位置复核", detail: "休眠期单次拉取定位，校验是否已离开围栏")
        } else if !usesContinuousGPS {
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager.requestLocation()
            recordDiagnosticEvent(kind: "位置复核", detail: "省电模式手动单次拉取定位")
        } else if !isUpdatingGPS {
            start()
        }
    }

    func reloadAfterRestore() {
        unsettle()
        stopContinuousGPS()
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
            releaseAllMonitoring()
        }
    }

    func start() {
        guard isRecording else { return }
        guard hasAnyPermission else {
            activity = authorization == .notDetermined ? .off : .unavailable
            return
        }
        unsettle()
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = !hasAlwaysPermission
        manager.startMonitoringSignificantLocationChanges()
        isMonitoringSignificant = true
        syncPlaceRuleFences()
        activity = .starting

        guard usesContinuousGPS else {
            stopContinuousGPS()
            manager.startMonitoringVisits()
            isMonitoringVisits = true
            if let stay = openStay {
                setStayFence(around: stay.coordinate)
            } else {
                // 修复 Bug：省电模式刚打开记录时，单次拉取当前位置立即记录初始停留点，无需等到移动
                manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                manager.requestLocation()
            }
            activity = .stationary
            recordDiagnosticEvent(kind: "省电监听", detail: "开启系统到访、活跃地点围栏与显著位置变化")
            return
        }

        manager.stopMonitoringVisits()
        isMonitoringVisits = false
        cruiseFastSamples = 0
        isAdaptiveCruise = false

        let highPrecision = (activeTripID != nil || precision == .precise)
        manager.activityType = highPrecision ? .fitness : .other
        manager.desiredAccuracy = highPrecision ? kCLLocationAccuracyBest : kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = highPrecision ? 5 : 20
        // 均衡模式允许系统硬件协处理器自动暂停；精细/手动/短距防漏模式保持 false 防止提前暂停。
        let allowAutoPause = !(highPrecision || shortRangeWakeEnabled)
        manager.pausesLocationUpdatesAutomatically = allowAutoPause
        manager.startUpdatingLocation()
        markContinuousGPSStarted()
        recordDiagnosticEvent(
            kind: "启动 GPS",
            detail: highPrecision ? "精细/手动模式（Best · 5m）" : "均衡模式（10m · 20m过滤 · \(allowAutoPause ? "自动暂停" : "短距防漏")）",
            wake: true
        )

        // 修复 Bug：如果重启时已有 openStay，必须重新安排休眠计时器；否则启动静止兜底看门狗，
        // 防止室内精度差或一直不动时精细模式 GPS 永不休眠。
        if openStay != nil, activeTripID == nil {
            scheduleSettle()
        } else if activeTripID == nil {
            scheduleIdleGuard()
        }

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if self?.activity == .starting { self?.activity = .stationary }
        }
    }

    private func scheduleIdleGuard() {
        idleGuardTask?.cancel()
        guard activeTripID == nil, usesContinuousGPS, !isSettled else { return }
        let delay = currentSettleDelay
        let startedAt = Date()
        idleGuardTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.isRecording, self.usesContinuousGPS,
                  self.activeTripID == nil, !self.isSettled else { return }
            let movedSinceStart = self.lastSignificantMoveAt.map { $0 > startedAt } ?? false
            guard !movedSinceStart else { return }
            if self.openStay == nil {
                if let loc = self.anchor?.location ?? self.currentLocation ?? self.manager.location,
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
                self.manager.startMonitoringVisits()
                self.isMonitoringVisits = true
                self.activity = .stationary
                self.recordDiagnosticEvent(kind: "无信号休眠", detail: "长时间未获取到有效定位，暂关连续 GPS")
            }
        }
    }

    func stop() {
        unsettle()
        idleGuardTask?.cancel()
        idleGuardTask = nil
        stopContinuousGPS()
        releaseAllMonitoring()
        flushChunk(carryOver: false)
        if let openStay { close(openStay, at: Date()) }
        anchor = nil
        dwellTask?.cancel()
        activity = .off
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
        manager.startUpdatingLocation()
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

    func persistNow() {
        PendingTrackStore.save(pendingPoints)
        commitRunningDurations()
        persistDiagnostics(force: true)
    }

    func refreshState() {
        validateActiveTrip()
        if pausedUntil != nil, !isPaused { resume() }
        if isRecording, activity == .off, !isSettled {
            start()
        } else if isRecording, isSettled, hasAnyPermission {
            // 前台打开 App 时做一次低功耗单次定位校验，防止小半径围栏（如 40m）系统漏报离开事件
            checkOutOfFenceNow()
        }
    }

    func reloadAfterClear() {
        openStay = nil
        anchor = nil
        lastAcceptedLocation = nil
        pendingPoints = []
        activeTripID = nil
        UserDefaults.standard.removeObject(forKey: Keys.activeTripID)
        PendingTrackStore.save([])
    }

    func pause(until date: Date? = nil) {
        let target = date ?? .distantFuture
        pausedUntil = target
        UserDefaults.standard.set(target, forKey: Keys.pausedUntil)
        if activeTripID == nil { stop() }
        schedulePauseEnd()
        schedulePauseEndReminder(at: target)
    }

    func resume() {
        resumeTask?.cancel()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["wt16.pause.end"])
        pausedUntil = nil
        UserDefaults.standard.removeObject(forKey: Keys.pausedUntil)
        if isRecording { start() }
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
        guard isRecording, usesContinuousGPS, activeTripID == nil else { return }
        ensureDiagnosticsDay()
        diagnostics.systemPauseCount += 1
        activity = .stationary
        if let loc = lastAcceptedLocation { promoteAnchorIfStill(at: loc) }
        flushChunk(carryOver: true)
        if openStay != nil, precision == .balanced {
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
                manager.distanceFilter = 20
                recordDiagnosticEvent(kind: "恢复精度", detail: "低速/转弯恢复 10m 精度 / 20m 过滤")
            }
        }
    }

    private func handleLocations(_ locations: [CLLocation]) {
        guard isRecording else { return }
        if pausedUntil != nil, !isPaused { resume() }

        ensureDiagnosticsDay()
        diagnostics.totalLocationCallbacks += locations.count
        diagnostics.modeStats[currentModeKey, default: LocationModeUsage()].locationCallbacks += locations.count

        if isSettled, let stay = openStay, let last = locations.last {
            currentLocation = last
            let activeRadius = effectiveFenceRadius(for: stay.location)
            let dist = last.distance(from: stay.location)
            // 过滤室内极粗基站漂移（>100m），防止短距巡检误唤醒；确认超出围栏后先关闭旧停留再唤醒，避免 1 秒内秒睡
            if last.horizontalAccuracy > 0, last.horizontalAccuracy <= 100,
               dist > activeRadius + min(last.horizontalAccuracy, 35) {
                recordDiagnosticEvent(kind: "超出围栏", detail: "实测距停留点 \(Int(dist))m（阈值 \(Int(activeRadius))m），唤醒 GPS", wake: true)
                if pendingPoints.isEmpty {
                    pendingPoints = [TrackPoint(CLLocation(coordinate: stay.coordinate, altitude: 0, horizontalAccuracy: 10,
                                                           verticalAccuracy: -1, timestamp: last.timestamp))]
                }
                lastSignificantMoveAt = last.timestamp
                close(stay, at: last.timestamp)
                leftFence()
            } else {
                // 仍在围栏内休眠：保持静止态直接返回，避免穿透后因单次定位 speed == -1 被误判为移动中
                activity = .stationary
            }
            persistDiagnostics(force: false)
            return
        }

        if !usesContinuousGPS {
            handleCoarse(locations)
            return
        }

        for location in locations {
            currentLocation = location
            if activity == .starting {
                activity = location.speed > 0.5 ? .moving : .stationary
            }
            guard location.horizontalAccuracy > 0, location.horizontalAccuracy <= currentMaxAccuracy else { continue }
            guard abs(location.timestamp.timeIntervalSinceNow) < 60 else { continue }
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
            activity = (location.speed >= 0 && location.speed < 0.5 && openStay != nil) ? .stationary : .moving
            if !noteFlight(to: location) { bridgeGap(to: location) }
            record(location)
            detectStay(with: location)
        }
        persistDiagnostics(force: false)
    }

    private func handleCoarse(_ locations: [CLLocation]) {
        var added = 0
        for location in locations where location.horizontalAccuracy > 0 && location.horizontalAccuracy <= Tuning.coarseAccuracy {
            // 过滤冷启动时系统下发的过期缓存定位（>5分钟前），防止旧坐标把当前正在进行的停留点误关误删
            guard abs(location.timestamp.timeIntervalSinceNow) < 5 * 60 else { continue }
            currentLocation = location
            noteFlight(to: location)
            lastAcceptedLocation = nil
            if openStay == nil {
                // 省电模式刚开启时也要求精度 ≤80m 才建立初始停留点，避免基站粗定位飞点
                guard location.horizontalAccuracy <= 80 else { continue }
                beginStay(from: (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1))
                setStayFence(around: location.coordinate)
                recordDiagnosticEvent(kind: "初始落点", detail: "省电模式精度 \(Int(location.horizontalAccuracy.rounded()))m，已建立临时停留点")
                continue
            }
            if let stay = openStay,
               location.timestamp > stay.arrival,
               location.distance(from: stay.location) > effectiveStayRadius(for: stay.location) + location.horizontalAccuracy {
                close(stay, at: location.timestamp)
                clearStayFence()
                activity = .moving
            }
            if let last = pendingPoints.last?.location {
                let gap = location.timestamp.timeIntervalSince(last.timestamp)
                // 过滤乱序旧点；若距上一个待落盘点超过 10 分钟（如隔夜残留点），先清空/切片，避免把 18:26 与次日 07:37 拼进同一段轨迹
                if gap < 0 { continue }
                if gap > Tuning.gapBreak {
                    flushChunk(carryOver: false)
                } else if location.distance(from: last) < Tuning.coarseMinStepDistance && gap < 5 * 60 {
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
        if let first = pendingPoints.first, pendingPoints.count >= 2,
           pendingPoints.count >= 6 || Date().timeIntervalSince(first.timestamp) >= 5 * 60 {
            flushChunk(carryOver: true)
        }
        persistDiagnostics(force: false)
    }

    private func handleVisit(_ visit: CLVisit) {
        ensureDiagnosticsDay()
        diagnostics.visitCallbackCount += 1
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
                recordDiagnosticEvent(kind: "到访离开", detail: "CLVisit 触发离开，唤醒记录", wake: true)
                leftFence()
            }
        }
        guard !usesContinuousGPS, isRecording else { return }
        let arrived = visit.arrivalDate != .distantPast ? visit.arrivalDate : Date()
        let location = CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)

        if visit.departureDate == .distantFuture {
            guard openStay == nil else { return }
            beginStay(from: (location, arrived, visit.coordinate.latitude, visit.coordinate.longitude, 1))
            setStayFence(around: visit.coordinate)
            recordDiagnosticEvent(kind: "到访到达", detail: "CLVisit 识别新停留点")
            return
        }

        if let stay = openStay, location.distance(from: stay.location) <= 200 {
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
        let points = pendingPoints
        pendingPoints = carryOver ? Array(points.suffix(1)) : []
        if !carryOver { lastAcceptedLocation = nil }
        PendingTrackStore.save(pendingPoints)
        guard points.count >= 2, TrackPoint.distance(of: points) > 15 else { return }

        let tripID = activeTripID
        let initialMode = MotionClassifier.mode(forSpeeds: points.map(\.speed))
        let chunk = TrackChunk(points: points, mode: initialMode, tripID: tripID)
        store.insertChunk(chunk)

        Task {
            let legs = await classifier.legs(of: points)
            let validLegs = legs.filter { $0.points.count >= 2 }
            if validLegs.count > 1 {
                store.deleteChunk(id: chunk.id)
                for leg in validLegs {
                    store.insertChunk(TrackChunk(points: leg.points, mode: leg.mode, tripID: tripID))
                }
            } else if let leg = validLegs.first, leg.mode != initialMode {
                var updated = chunk
                updated.modeRaw = leg.mode.rawValue
                store.insertChunk(updated)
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
        let path = FlightPath.points(from: from.coordinate, to: location.coordinate,
                                     start: takeoff, end: min(landing, location.timestamp))
        flushChunk(carryOver: false)
        if let stay = openStay { close(stay, at: takeoff) }
        store.insertChunk(TrackChunk(points: path, mode: .flying, tripID: activeTripID))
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
        let tripID = activeTripID
        flushChunk(carryOver: false)
        Task {
            let journey = await classifier.journey(from: earliest, to: location.timestamp)
            var start = journey.map { max($0.start, earliest) } ?? known
            var end = journey.map { min($0.end, location.timestamp) } ?? location.timestamp
            if end.timeIntervalSince(start) < 60 {
                start = known
                end = location.timestamp
            }
            let speed = distance / max(end.timeIntervalSince(start), 1)
            let mode: MovementMode
            if let said = journey?.mode, [.walking, .running, .cycling, .automotive].contains(said) {
                mode = said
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
            store.insertChunk(TrackChunk(points: points, mode: mode, tripID: tripID))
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
        if location.timestamp.timeIntervalSince(current.since) >= Tuning.stayMinimumDwell {
            beginStay(from: current)
        }
    }

    private func setAnchor(_ location: CLLocation) {
        anchor = (location, location.timestamp, location.coordinate.latitude, location.coordinate.longitude, 1)
        dwellTask?.cancel()
        let since = location.timestamp
        dwellTask = Task { [weak self] in
            let wait = max(1, Tuning.stayMinimumDwell - Date().timeIntervalSince(since))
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

    private func beginStay(from anchor: (location: CLLocation, since: Date, latSum: Double, lonSum: Double, count: Int)) {
        dwellTask?.cancel()
        let center = CLLocationCoordinate2D(latitude: anchor.latSum / Double(anchor.count),
                                            longitude: anchor.lonSum / Double(anchor.count))
        self.anchor = nil
        flushChunk(carryOver: true)

        if var previous = lastClosedStay(),
           let left = previous.departure,
           anchor.since.timeIntervalSince(left) < Tuning.stayMergeGap,
           previous.location.distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude)) < Tuning.stayRadius {
            previous.departure = nil
            openStay = previous
            store.upsertStay(previous)
            scheduleSettle()
            return
        }

        var stay = Stay(arrival: anchor.since, coordinate: center, sampleCount: anchor.count)
        store.applyKnownName(to: &stay)
        store.upsertStay(stay)
        openStay = stay
        tagger.enqueue()
        scheduleSettle()
    }

    private func effectiveStayRadius(for location: CLLocation) -> CLLocationDistance {
        if let ruleRadius = store.activePlaceRule(containing: location)?.radius {
            return ruleRadius
        }
        return min(Tuning.stayRadius, effectiveDefaultFenceRadius)
    }

    private func effectiveMinDwellDuration(for location: CLLocation) -> TimeInterval {
        store.activePlaceRule(containing: location)?.minDwellSeconds ?? Tuning.stayMinimumDuration
    }

    /// 回写数据库前合并 DataStore 中已由 PlaceTagger 或用户更新的地点名称/类型/心情/备注，避免旧 openStay 覆盖新识别结果
    private func syncedStay(_ stay: Stay) -> Stay {
        guard var latest = store.stays.first(where: { $0.id == stay.id }) else { return stay }
        latest.latitude = stay.latitude
        latest.longitude = stay.longitude
        latest.sampleCount = stay.sampleCount
        return latest
    }

    private func close(_ stay: Stay, at date: Date) {
        // 绝不用早于到达时间的乱序/过期缓存时间戳关闭或误删既有停留
        guard date >= stay.arrival else { return }
        openStay = nil
        let minDuration = effectiveMinDwellDuration(for: stay.location)
        let effectiveDuration = max(date.timeIntervalSince(stay.arrival), Date().timeIntervalSince(stay.arrival))
        if effectiveDuration < minDuration {
            store.deleteStay(id: stay.id)
        } else {
            var closed = syncedStay(stay)
            closed.departure = max(date, stay.arrival.addingTimeInterval(minDuration))
            store.upsertStay(closed)
        }
    }

    private func scheduleSettle() {
        guard let stay = openStay, activeTripID == nil, usesContinuousGPS, !isSettled else { return }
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
        guard let stay = openStay, isRecording, activeTripID == nil, usesContinuousGPS, !isSettled else { return }
        settleTask?.cancel()
        settleTask = nil
        idleGuardTask?.cancel()
        idleGuardTask = nil
        // 休眠前把内存中收敛后的中心点落盘一次（保留 PlaceTagger 已识别的名称与用户修改）
        let merged = syncedStay(stay)
        openStay = merged
        store.upsertStay(merged, notify: false)
        commitRunningDurations()
        isSettled = true
        settledSessionStartedAt = Date()
        stopContinuousGPS()
        flushChunk(carryOver: false)
        setStayFence(around: stay.coordinate)
        manager.startMonitoringVisits()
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
        lastWakeAt = Date()
        ensureDiagnosticsDay()
        diagnostics.fenceExitCount += 1
        if isRecording, let stay = openStay, pendingPoints.isEmpty {
            pendingPoints = [TrackPoint(CLLocation(coordinate: stay.coordinate, altitude: 0, horizontalAccuracy: 10,
                                                   verticalAccuracy: -1, timestamp: Date()))]
        }
        if !usesContinuousGPS {
            if let stay = openStay {
                close(stay, at: Date())
            }
            clearStayFence()
            activity = .moving
            recordDiagnosticEvent(kind: "离开围栏", detail: "省电模式离开停留点围栏", wake: true)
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
        let fenceRadius = effectiveFenceRadius(for: centerLoc)
        lastFenceRadius = fenceRadius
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
        clearPlaceRuleFences()
        guard isRecording, hasAnyPermission,
              CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        let activeRules = store.placeRules.filter { $0.isActive }
        guard !activeRules.isEmpty else { return }
        let refLoc = currentLocation ?? openStay?.location
        let sorted: [PlaceRule]
        if let refLoc {
            sorted = activeRules.sorted { $0.location.distance(from: refLoc) < $1.location.distance(from: refLoc) }
        } else {
            sorted = activeRules
        }
        for rule in sorted.prefix(15) {
            let region = CLCircularRegion(
                center: rule.coordinate,
                radius: min(500, max(10, rule.radius)),
                identifier: Self.placeFencePrefix + rule.id.uuidString
            )
            region.notifyOnEntry = true
            region.notifyOnExit = true
            manager.startMonitoring(for: region)
        }
    }

    private func enteredPlaceRuleFence(id: UUID) {
        guard isRecording, let rule = store.placeRules.first(where: { $0.id == id && $0.isActive }) else { return }
        recordDiagnosticEvent(kind: "进入地点", detail: "触发活跃围栏：\(rule.name)（\(Int(rule.radius))m）", wake: true)
        guard !usesContinuousGPS, openStay == nil else { return }
        let loc = CLLocation(latitude: rule.latitude, longitude: rule.longitude)
        beginStay(from: (loc, Date(), rule.latitude, rule.longitude, 1))
    }

    private func exitedPlaceRuleFence(id: UUID) {
        guard isRecording, let rule = store.placeRules.first(where: { $0.id == id && $0.isActive }) else { return }
        recordDiagnosticEvent(kind: "离开地点", detail: "离开活跃围栏：\(rule.name)", wake: true)
        if let stay = openStay, rule.location.distance(from: stay.location) <= max(rule.radius, 150) {
            close(stay, at: Date())
            if isSettled, usesContinuousGPS {
                leftFence()
            } else {
                activity = .moving
            }
        }
    }

    private func lastClosedStay() -> Stay? {
        store.stays.first { $0.departure != nil && !$0.isFromPhotos }
    }

    private func restoreOpenStay() {
        guard isRecording else { openStay = nil; return }
        let open = store.stays.filter { $0.departure == nil }
        openStay = open.first
        for var stale in open.dropFirst() {
            stale.departure = stale.arrival.addingTimeInterval(Tuning.stayMinimumDuration)
            store.upsertStay(stale)
        }
    }
}

private final class LocationDelegate: NSObject, CLLocationManagerDelegate {
    var onAuthChange: ((CLLocationManager) -> Void)?
    var onLocations: (([CLLocation]) -> Void)?
    var onVisit: ((CLVisit) -> Void)?
    var onEnterRegion: ((CLRegion) -> Void)?
    var onExitRegion: ((CLRegion) -> Void)?
    var onPauseUpdates: (() -> Void)?

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { onAuthChange?(manager) }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) { onLocations?(locations) }
    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) { onVisit?(visit) }
    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) { onEnterRegion?(region) }
    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) { onExitRegion?(region) }
    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) { onPauseUpdates?() }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

enum PendingTrackStore {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("pending-track-v16.bin")
    }

    static func save(_ points: [TrackPoint]) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? TrackCodec.encode(points).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func load() -> [TrackPoint] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return TrackCodec.decode(data)
    }
}
