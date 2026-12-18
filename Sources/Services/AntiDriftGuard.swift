import Foundation
import CoreLocation
import CoreMotion
import UIKit

/// 防漂移与静默保护配置（持久化于 UserDefaults）
struct AntiDriftConfig: Codable, Equatable {
    /// 1. 传感器防漂移：步数 + 运动状态 + 精度/误差圆重叠门禁
    var enableSensorGuard: Bool = true
    /// 2. 夜间静默时段：在设定时间段内屏蔽室内/基站漂移，支持运动自动唤醒
    var enableNightSilence: Bool = false
    /// 静默开始分钟数（从 00:00 起算，默认 01:00 = 60）
    var nightStartMinutes: Int = 60
    /// 静默结束分钟数（从 00:00 起算，默认 07:00 = 420）
    var nightEndMinutes: Int = 420
    /// 静默时段内检测到连续步行/乘车 ≥ 2 分钟时自动打破静默恢复记录
    var enableNightMotionWake: Bool = true
    /// 3. 充电锁定当前停留点（插电时冻结当前停留点，拔电自动解除）
    var enableChargingLock: Bool = false
    /// 4. 快捷指令锁定超时提醒：到点仍未解除锁定时发送本地通知，点击通知一键恢复
    var enableLockReminder: Bool = true
    /// 最晚提醒时间（从 00:00 起算的分钟数，默认 07:30 = 450）
    var lockReminderMinutes: Int = 450

    static let defaultsKey = "wt16.antidrift.config"
    static let shortcutLockKey = "wt16.antidrift.lockedByShortcut"

    init(
        enableSensorGuard: Bool = true,
        enableNightSilence: Bool = false,
        nightStartMinutes: Int = 60,
        nightEndMinutes: Int = 420,
        enableNightMotionWake: Bool = true,
        enableChargingLock: Bool = false,
        enableLockReminder: Bool = true,
        lockReminderMinutes: Int = 450
    ) {
        self.enableSensorGuard = enableSensorGuard
        self.enableNightSilence = enableNightSilence
        self.nightStartMinutes = nightStartMinutes
        self.nightEndMinutes = nightEndMinutes
        self.enableNightMotionWake = enableNightMotionWake
        self.enableChargingLock = enableChargingLock
        self.enableLockReminder = enableLockReminder
        self.lockReminderMinutes = lockReminderMinutes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enableSensorGuard = try c.decodeIfPresent(Bool.self, forKey: .enableSensorGuard) ?? true
        enableNightSilence = try c.decodeIfPresent(Bool.self, forKey: .enableNightSilence) ?? false
        nightStartMinutes = try c.decodeIfPresent(Int.self, forKey: .nightStartMinutes) ?? 60
        nightEndMinutes = try c.decodeIfPresent(Int.self, forKey: .nightEndMinutes) ?? 420
        enableNightMotionWake = try c.decodeIfPresent(Bool.self, forKey: .enableNightMotionWake) ?? true
        enableChargingLock = try c.decodeIfPresent(Bool.self, forKey: .enableChargingLock) ?? false
        enableLockReminder = try c.decodeIfPresent(Bool.self, forKey: .enableLockReminder) ?? true
        lockReminderMinutes = try c.decodeIfPresent(Int.self, forKey: .lockReminderMinutes) ?? 450
    }

    var lockReminderTimeLabel: String {
        Self.formatMinutes(lockReminderMinutes)
    }

    static func load() -> AntiDriftConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AntiDriftConfig.self, from: data) else {
            return AntiDriftConfig()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    var nightRangeLabel: String {
        "\(Self.formatMinutes(nightStartMinutes)) – \(Self.formatMinutes(nightEndMinutes))"
    }

    static func formatMinutes(_ totalMinutes: Int) -> String {
        let clamped = ((totalMinutes % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    /// 判断给定时间是否落在夜间静默时段内（支持跨午夜如 23:00–07:00 与同日如 01:00–07:00）
    func isInNightSilenceWindow(now: Date = Date()) -> Bool {
        guard enableNightSilence else { return false }
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: now)
        let currentMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        if nightStartMinutes == nightEndMinutes {
            return false
        } else if nightStartMinutes < nightEndMinutes {
            return currentMinutes >= nightStartMinutes && currentMinutes < nightEndMinutes
        } else {
            return currentMinutes >= nightStartMinutes || currentMinutes < nightEndMinutes
        }
    }

    /// 供设置页摘要展示已启用的保护项数量
    var enabledSummary: String {
        var parts: [String] = []
        if enableSensorGuard { parts.append("传感器") }
        if enableNightSilence { parts.append("夜间静默") }
        if enableChargingLock { parts.append("充电锁定") }
        return parts.isEmpty ? "未开启" : parts.joined(separator: " · ")
    }
}

/// 夜间/室内防漂移交叉校验门禁（计步器 + 运动协处理器 + 精度/误差圆重叠 + 夜间静默 + 充电锁定）
final class AntiDriftGuard {
    enum Decision {
        case allow
        case block(kind: String, reason: String)
    }

    private let pedometer = CMPedometer()

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// ⚠️ `UIDevice` 只能在主线程访问。`AntiDriftGuard` 的两个 `evaluate*` 是 nonisolated async，
    /// 函数体会脱离主线程执行，直接读 `UIDevice.current` 属于 UIKit 主线程违规，必须标 @MainActor。
    @MainActor
    static func isDeviceCharging() -> Bool {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        return state == .charging || state == .full
    }

    /// 校验一次 CLVisit 到达事件是否属于基站/室内漂移
    /// - Parameter isLockedByShortcut: 位置是否被锁定（快捷指令锁定或 Wi-Fi 锁定，调用方传 `isLocationLocked`）。
    ///   参数名沿用旧名以免改动全部调用点，语义已扩大到「任意位置锁定」。
    func evaluateVisitArrival(
        _ visit: CLVisit,
        config: AntiDriftConfig,
        isLockedByShortcut: Bool,
        referenceLocation: CLLocation?,
        classifier: MotionClassifier,
        now: Date = Date()
    ) async -> Decision {
        if isLockedByShortcut {
            return .block(kind: "位置锁定", reason: "当前停留点已被锁定，忽略 CLVisit")
        }
        // `await` 不能写在 `&&` 右侧（自动闭包不支持并发），改用逗号条件列表。
        if config.enableChargingLock, await Self.isDeviceCharging() {
            // 防止车载充电 / 有线 CarPlay 误锁停留：检测到持续乘车或活跃运动时自动破锁放行
            let movingWhileCharging = await classifier.hasVehicleOrActiveMotion(withinMinutes: 5, now: now)
            if !movingWhileCharging {
                return .block(kind: "充电锁定", reason: "设备正在充电且处于静止，冻结当前停留点，忽略 CLVisit")
            }
        }
        if config.isInNightSilenceWindow(now: now) {
            if config.enableNightMotionWake, await classifier.hasSustainedMotion(withinMinutes: 10, minimumMotionSeconds: 120, now: now) {
                // 检测到持续步行/乘车 ≥ 2 分钟，打破夜间静默
            } else {
                return .block(kind: "夜间静默", reason: "处于夜间静默时段（\(config.nightRangeLabel)），未检测到持续运动，忽略 CLVisit")
            }
        }
        guard config.enableSensorGuard else { return .allow }

        // 1. 精度过滤：断网后纯基站 CLVisit 误差通常 > 200m
        if visit.horizontalAccuracy > 200 {
            return .block(kind: "防漂移拦截", reason: "CLVisit 精度过差（±\(Int(visit.horizontalAccuracy.rounded()))m > 200m），判定为基站漂移")
        }

        // 2. 误差圆重叠过滤：新旧两点距离 < 两点精度半径之和
        if let ref = referenceLocation {
            let newLoc = CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)
            let dist = newLoc.distance(from: ref)
            let refAcc = max(ref.horizontalAccuracy, 20)
            if dist < (visit.horizontalAccuracy + refAcc) {
                return .block(kind: "防漂移拦截", reason: "CLVisit 距参考点 \(Int(dist.rounded()))m < 误差圆之和 \(Int((visit.horizontalAccuracy + refAcc).rounded()))m，判定为室内漂移")
            }
        }

        // 3. 步数与运动状态交叉校验（反查过去 15 分钟）
        return await checkSensorGate(classifier: classifier, eventLabel: "CLVisit 到访", now: now)
    }

    /// 校验一次围栏离开或低功耗模式离开停留事件是否属于漂移
    /// - Parameter isLockedByShortcut: 位置是否被锁定（快捷指令锁定或 Wi-Fi 锁定，调用方传 `isLocationLocked`）。
    ///   参数名沿用旧名以免改动全部调用点，语义已扩大到「任意位置锁定」。
    func evaluateDepartureEvent(
        config: AntiDriftConfig,
        isLockedByShortcut: Bool,
        hasOpenStay: Bool,
        classifier: MotionClassifier,
        eventLabel: String,
        now: Date = Date()
    ) async -> Decision {
        if isLockedByShortcut {
            return .block(kind: "位置锁定", reason: "当前停留点已被锁定，忽略\(eventLabel)")
        }
        // `await` 不能写在 `&&` 右侧（自动闭包不支持并发），改用逗号条件列表。
        if config.enableChargingLock, await Self.isDeviceCharging(), hasOpenStay {
            // 车载充电 / CarPlay 自动破锁：检测到乘车或骑行/奔跑运动时不拦截离开
            let movingWhileCharging = await classifier.hasVehicleOrActiveMotion(withinMinutes: 5, now: now)
            if !movingWhileCharging {
                return .block(kind: "充电锁定", reason: "设备正在充电且处于静止，冻结当前停留点，忽略\(eventLabel)")
            }
        }
        if config.isInNightSilenceWindow(now: now) && hasOpenStay {
            if config.enableNightMotionWake, await classifier.hasSustainedMotion(withinMinutes: 10, minimumMotionSeconds: 120, now: now) {
                // 夜间真出门（连续运动 ≥ 2 分钟），放行唤醒
            } else {
                return .block(kind: "夜间静默", reason: "处于夜间静默时段（\(config.nightRangeLabel)），未检测到持续运动，忽略\(eventLabel)")
            }
        }
        guard config.enableSensorGuard && hasOpenStay else { return .allow }
        return await checkSensorGate(classifier: classifier, eventLabel: eventLabel, now: now)
    }

    /// 过去 15 分钟步数 < 15 步 且 协处理器未检测到乘车/骑行/步行 -> 拦截
    private func checkSensorGate(
        classifier: MotionClassifier,
        eventLabel: String,
        now: Date
    ) async -> Decision {
        // 仅在用户已授权运动权限时才执行传感器拦截，避免未授权导致误拦截正常出行
        guard CMPedometer.isStepCountingAvailable(),
              CMPedometer.authorizationStatus() == .authorized else {
            return .allow
        }
        let start = now.addingTimeInterval(-15 * 60)
        let steps = await querySteps(from: start, to: now)
        guard let steps else { return .allow }
        if steps >= 15 {
            return .allow
        }
        // 步数 < 15 步，进一步核查是否在乘车或骑行（开车/坐车时步数为 0 但协处理器为 automotive）
        let movingByVehicle = await classifier.hasVehicleOrActiveMotion(withinMinutes: 15, now: now)
        if movingByVehicle {
            return .allow
        }
        return .block(
            kind: "防漂移拦截",
            reason: "近 15 分钟仅 \(steps) 步且协处理器为静止，拦截\(eventLabel)基站漂移"
        )
    }

    private func querySteps(from start: Date, to end: Date) async -> Int? {
        await withCheckedContinuation { continuation in
            let flag = OnceFlag()
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                if flag.claim() {
                    continuation.resume(returning: data?.numberOfSteps.intValue)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) {
                if flag.claim() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
