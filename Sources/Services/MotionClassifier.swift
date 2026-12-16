import Foundation
import CoreMotion
import CoreLocation

final class MotionClassifier {
    private let manager = CMMotionActivityManager()
    private let activityQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "waytrace16.motion.classifier"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = 1
        return q
    }()

    private final class OnceResumeFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    struct Leg {
        let points: [TrackPoint]
        let mode: MovementMode
    }

    struct Reading {
        let start: Date
        let mode: MovementMode?
        var still = false
    }

    struct Journey: Equatable {
        let start: Date
        let end: Date
        let mode: MovementMode?
    }

    private enum Tuning {
        static let window: TimeInterval = 30
        static let minimumLegDuration: TimeInterval = 120
        static let minimumLegDistance: Double = 300
        static let notOnFoot: Double = 7
        static let notWalking: Double = 3
        static let notRunning: Double = 5.5
        static let notOnBike: Double = 12
        static let bikeBursts: Double = 8.5
        static let trafficPace: Double = 4.5
        static let journeyPause: TimeInterval = 5 * 60
    }

    func legs(of points: [TrackPoint]) async -> [Leg] {
        guard let first = points.first, let last = points.last, points.count >= 2 else {
            return [Leg(points: points, mode: Self.mode(forSpeeds: points.map(\.speed)))]
        }
        let readings = await history(from: first.timestamp.addingTimeInterval(-120), to: last.timestamp)
        return Self.legs(of: points, readings: readings)
    }

    func mode(from start: Date, to end: Date, points: [TrackPoint]) async -> MovementMode {
        let legs = await legs(of: points)
        return legs.max { TrackPoint.distance(of: $0.points) < TrackPoint.distance(of: $1.points) }?.mode
            ?? Self.mode(forSpeeds: points.map(\.speed))
    }

    func journey(from start: Date, to end: Date) async -> Journey? {
        let readings = await history(from: start.addingTimeInterval(-600), to: end)
        return Self.journey(in: readings, from: start, to: end)
    }

    struct TransitSegment: Equatable {
        let start: Date
        let end: Date
        let mode: MovementMode
    }

    func isMoving() async -> Bool {
        let readings = await history(from: Date().addingTimeInterval(-30 * 60), to: Date())
        guard let latest = readings.max(by: { $0.start < $1.start }) else { return false }
        return latest.mode != nil && latest.mode != .unknown
    }

    /// 供传感器防漂移校验：近 N 分钟内是否检测到乘车/骑行/跑步等非步行位移
    func hasVehicleOrActiveMotion(withinMinutes minutes: Int, now: Date = Date()) async -> Bool {
        let start = now.addingTimeInterval(-Double(minutes) * 60)
        let readings = await history(from: start, to: now)
        let sorted = readings.sorted { $0.start < $1.start }
        var activeSeconds: TimeInterval = 0
        for (idx, r) in sorted.enumerated() {
            guard let mode = r.mode, !r.still else { continue }
            if mode == .automotive || mode == .cycling || mode == .running {
                let segStart = max(r.start, start)
                let segEnd = min(idx + 1 < sorted.count ? sorted[idx + 1].start : now, now)
                if segEnd > segStart {
                    activeSeconds += segEnd.timeIntervalSince(segStart)
                }
            }
        }
        return activeSeconds >= 45
    }

    /// 供夜间静默运动唤醒：近 N 分钟内是否存在连续步行/骑行/乘车 ≥ minimumMotionSeconds（默认 120 秒）
    func hasSustainedMotion(withinMinutes minutes: Int, minimumMotionSeconds: TimeInterval = 120, now: Date = Date()) async -> Bool {
        let start = now.addingTimeInterval(-Double(minutes) * 60)
        let readings = await history(from: start, to: now)
        let sorted = readings.sorted { $0.start < $1.start }
        var totalMoving: TimeInterval = 0
        for (idx, r) in sorted.enumerated() {
            guard let mode = r.mode, !r.still, mode != .unknown else { continue }
            let segStart = max(r.start, start)
            let segEnd = min(idx + 1 < sorted.count ? sorted[idx + 1].start : now, now)
            if segEnd > segStart {
                totalMoving += segEnd.timeIntervalSince(segStart)
            }
        }
        return totalMoving >= minimumMotionSeconds
    }

    /// 供「仅停留」模式事后反查协处理器活动流，聚合 [start, end] 区间内的多段交通方式（对齐 Rond，过滤 <60s 抖动杂讯）
    func transitSegments(from start: Date, to end: Date) async -> [TransitSegment] {
        guard end.timeIntervalSince(start) >= 60 else { return [] }
        let readings = await history(from: start.addingTimeInterval(-120), to: end)
        let sorted = readings.sorted { $0.start < $1.start }
        var raw: [TransitSegment] = []
        for (idx, r) in sorted.enumerated() {
            guard let mode = r.mode, !r.still, mode != .unknown else { continue }
            let segStart = max(r.start, start)
            let segEnd = min(idx + 1 < sorted.count ? sorted[idx + 1].start : end, end)
            guard segEnd > segStart else { continue }
            if let last = raw.last, last.mode == mode, segStart.timeIntervalSince(last.end) <= 180 {
                raw[raw.count - 1] = TransitSegment(start: last.start, end: segEnd, mode: mode)
            } else {
                raw.append(TransitSegment(start: segStart, end: segEnd, mode: mode))
            }
        }
        // 过滤小于 60 秒的抖动杂讯，并合并相邻同类型片段
        let filtered = raw.filter { $0.end.timeIntervalSince($0.start) >= 60 }
        var merged: [TransitSegment] = []
        for seg in filtered {
            if let last = merged.last, last.mode == seg.mode, seg.start.timeIntervalSince(last.end) <= 240 {
                merged[merged.count - 1] = TransitSegment(start: last.start, end: seg.end, mode: seg.mode)
            } else {
                merged.append(seg)
            }
        }
        return merged
    }

    private func history(from start: Date, to end: Date) async -> [Reading] {
        guard CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() != .denied else { return [] }
        let activities: [CMMotionActivity] = await withCheckedContinuation { continuation in
            let flag = OnceResumeFlag()
            manager.queryActivityStarting(from: start, to: end, to: activityQueue) { activities, _ in
                if flag.claim() { continuation.resume(returning: activities ?? []) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5.0) {
                if flag.claim() { continuation.resume(returning: []) }
            }
        }
        return activities.map { activity in
            let mode: MovementMode? =
                activity.confidence == .low ? nil :
                activity.automotive ? .automotive :
                activity.cycling ? .cycling :
                activity.running ? .running :
                activity.walking ? .walking : nil
            return Reading(start: activity.startDate, mode: mode, still: activity.stationary && activity.confidence != .low)
        }
    }

    static func journey(in readings: [Reading], from start: Date, to end: Date) -> Journey? {
        let sorted = readings.sorted { $0.start < $1.start }
        var spans: [(start: Date, end: Date, modes: [MovementMode: TimeInterval])] = []
        for (index, reading) in sorted.enumerated() {
            guard let mode = reading.mode, !reading.still else { continue }
            let from = max(reading.start, start)
            let to = min(index + 1 < sorted.count ? sorted[index + 1].start : end, end)
            guard to > from else { continue }
            if let last = spans.last, from.timeIntervalSince(last.end) < Tuning.journeyPause {
                spans[spans.count - 1].end = to
                spans[spans.count - 1].modes[mode, default: 0] += to.timeIntervalSince(from)
            } else {
                spans.append((from, to, [mode: to.timeIntervalSince(from)]))
            }
        }
        guard let longest = spans.max(by: { $0.end.timeIntervalSince($0.start) < $1.end.timeIntervalSince($1.start) }),
              longest.end.timeIntervalSince(longest.start) >= Tuning.minimumLegDuration else { return nil }
        let mode = longest.modes.max { $0.value < $1.value }?.key
        return Journey(start: longest.start, end: longest.end, mode: mode)
    }

    static func legs(of points: [TrackPoint], readings: [Reading]) -> [Leg] {
        guard points.count >= 2 else { return [Leg(points: points, mode: mode(forSpeeds: points.map(\.speed)))] }
        let sorted = readings.sorted { $0.start < $1.start }
        let said = chipModes(for: points, readings: sorted)
        let speeds = windowSpeeds(points)
        let labels = labels(for: points, said: said, speeds: speeds)
        var runs = runs(of: labels)
        runs = merged(runs, points: points)
        runs = checked(runs, said: said, speeds: speeds)
        // 每段只取自己的区间，**不再把下一段的首点并进来**。
        // 旧实现让相邻两段共用边界点，于是同一个定位点被写进两段轨迹，
        // 轨迹点列表里会出现两条时间、坐标完全相同、只有交通方式颜色不同的点。
        var segments = runs.map { (lower: $0.range.lowerBound, upper: $0.range.upperBound, mode: $0.mode) }
        // 不足 2 个点、或首尾时间相同的碎片段并入相邻段：调用方会过滤掉这种段，不合并就会丢点。
        var index = 0
        while segments.count > 1, index < segments.count {
            let segment = segments[index]
            let tooSmall = segment.upper - segment.lower < 1
            let flat = points[segment.upper].timestamp <= points[segment.lower].timestamp
            guard tooSmall || flat else { index += 1; continue }
            if index > 0 {
                segments[index - 1].upper = segment.upper
                segments.remove(at: index)
            } else {
                segments[1].lower = segment.lower
                segments.remove(at: 0)
            }
        }
        return segments.map { Leg(points: Array(points[$0.lower...$0.upper]), mode: $0.mode) }
    }

    static func labels(for points: [TrackPoint], said: [MovementMode?], speeds: [Double]) -> [MovementMode] {
        points.indices.map { index in
            let speed = speeds[index]
            // >= 378 km/h (105 m/s) 判飞机；160~378 km/h (44.5~105 m/s) 判高铁/火车（覆盖苹果协处理器常把高铁标为 automotive 的情况）
            if speed >= 105 { return .flying }
            if speed >= 44.5 { return .train }
            switch said[index] {
            case .walking?:
                return speed > Tuning.notOnFoot ? .automotive : speed > Tuning.notWalking ? .cycling : .walking
            case .running?:
                return speed > Tuning.notOnFoot ? .automotive : speed > Tuning.notRunning ? .cycling : .running
            case .cycling?:
                return speed > Tuning.notOnBike ? .automotive : .cycling
            case let mode?:
                return mode
            case nil:
                return mode(forSpeed: speed)
            }
        }
    }

    static func chipModes(for points: [TrackPoint], readings: [Reading]) -> [MovementMode?] {
        var reading = 0
        return points.map { point in
            let time = point.timestamp
            while reading + 1 < readings.count, readings[reading + 1].start <= time { reading += 1 }
            return readings.indices.contains(reading) && readings[reading].start <= time ? readings[reading].mode : nil
        }
    }

    static func checked(_ runs: [Run], said: [MovementMode?], speeds: [Double]) -> [Run] {
        var runs = runs
        func vouched(_ run: Run) -> Bool { said[run.range].contains(.cycling) }
        func percentile(_ run: Run, _ p: Double) -> Double {
            let sorted = speeds[run.range].sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
        }
        for index in runs.indices where runs[index].mode == .cycling && !vouched(runs[index]) {
            let before = index > 0 ? runs[index - 1].mode : nil
            let after = index + 1 < runs.count ? runs[index + 1].mode : nil
            let betweenDrives = before == .automotive && after == .automotive
            let besideDrive = before == .automotive || after == .automotive
            if percentile(runs[index], 0.85) > Tuning.bikeBursts || betweenDrives
                || (besideDrive && percentile(runs[index], 0.5) > Tuning.trafficPace) {
                runs[index].mode = .automotive
            }
        }
        var joined: [Run] = []
        for run in runs {
            if let last = joined.last, last.mode == run.mode {
                joined[joined.count - 1].range = last.range.lowerBound...run.range.upperBound
            } else {
                joined.append(run)
            }
        }
        return joined
    }

    static func windowSpeeds(_ points: [TrackPoint]) -> [Double] {
        let own: [Double] = points.indices.map { index in
            if points[index].speed > 0 { return points[index].speed }
            guard index > 0 else { return 0 }
            let elapsed = points[index].timestamp.timeIntervalSince(points[index - 1].timestamp)
            return elapsed > 0 ? points[index].location.distance(from: points[index - 1].location) / elapsed : 0
        }
        var low = 0, high = 0
        return points.indices.map { index in
            let time = points[index].timestamp
            while low + 1 < points.count, points[low].timestamp < time.addingTimeInterval(-Tuning.window) { low += 1 }
            while high + 1 < points.count, points[high + 1].timestamp <= time.addingTimeInterval(Tuning.window) { high += 1 }
            let lo = min(low, index)
            let hi = max(high, index)
            let window = own[lo...hi].sorted()
            return window[window.count / 2]
        }
    }

    struct Run {
        var range: ClosedRange<Int>
        var mode: MovementMode
    }

    static func runs(of labels: [MovementMode]) -> [Run] {
        var runs: [Run] = []
        for (index, label) in labels.enumerated() {
            if let last = runs.last, last.mode == label {
                runs[runs.count - 1].range = last.range.lowerBound...index
            } else {
                runs.append(Run(range: index...index, mode: label))
            }
        }
        return runs
    }

    static func merged(_ runs: [Run], points: [TrackPoint]) -> [Run] {
        var runs = runs
        func duration(_ run: Run) -> TimeInterval {
            let end = min(run.range.upperBound + 1, points.count - 1)
            return points[end].timestamp.timeIntervalSince(points[run.range.lowerBound].timestamp)
        }
        func distance(_ run: Run) -> Double {
            let end = min(run.range.upperBound + 1, points.count - 1)
            return TrackPoint.distance(of: Array(points[run.range.lowerBound...end]))
        }
        while runs.count > 1 {
            let minor = runs.indices.filter { duration(runs[$0]) < Tuning.minimumLegDuration || distance(runs[$0]) < Tuning.minimumLegDistance }
            guard let shortest = minor.min(by: { duration(runs[$0]) < duration(runs[$1]) }) else { break }
            let before = shortest > 0 ? shortest - 1 : nil
            let after = shortest + 1 < runs.count ? shortest + 1 : nil
            let target: Int
            switch (before, after) {
            case let (b?, a?): target = duration(runs[b]) >= duration(runs[a]) ? b : a
            case let (b?, nil): target = b
            case let (nil, a?): target = a
            default: return runs
            }
            let lower = min(runs[shortest].range.lowerBound, runs[target].range.lowerBound)
            let upper = max(runs[shortest].range.upperBound, runs[target].range.upperBound)
            runs[target].range = lower...upper
            runs.remove(at: shortest)
            var joined: [Run] = []
            for run in runs {
                if let last = joined.last, last.mode == run.mode {
                    joined[joined.count - 1].range = last.range.lowerBound...run.range.upperBound
                } else {
                    joined.append(run)
                }
            }
            runs = joined
        }
        return runs
    }

    static func mode(forSpeed speed: Double) -> MovementMode {
        switch speed {
        case 105...: return .flying
        case 44.5..<105: return .train
        case Tuning.notOnFoot..<44.5: return .automotive
        case 2.6..<Tuning.notOnFoot: return .cycling
        default: return .walking
        }
    }

    static func mode(forSpeeds speeds: [Double]) -> MovementMode {
        let moving = speeds.filter { $0 > 0.3 }.sorted()
        guard !moving.isEmpty else { return .walking }
        // 高铁/航班进出站或起降拉低中位数时，优先看 P85 巡航速度
        let p85 = moving[min(moving.count - 1, Int(Double(moving.count) * 0.85))]
        if p85 >= 105 { return .flying }
        if p85 >= 44.5 { return .train }
        return mode(forSpeed: moving[moving.count / 2])
    }
}

enum FlightPath {
    static func points(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, start: Date, end: Date) -> [TrackPoint] {
        func vector(_ c: CLLocationCoordinate2D) -> (Double, Double, Double) {
            let lat = c.latitude * .pi / 180, lon = c.longitude * .pi / 180
            return (cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
        }
        let a = vector(from), b = vector(to)
        let angle = acos(max(-1, min(1, a.0 * b.0 + a.1 * b.1 + a.2 * b.2)))
        let distance = angle * 6_371_000
        let count = max(2, min(160, Int(distance / 40_000) + 2))
        let duration = max(end.timeIntervalSince(start), 1)
        let speed = distance / duration
        return (0..<count).map { index in
            let t = Double(index) / Double(count - 1)
            var x = a.0, y = a.1, z = a.2
            if angle > 1e-9 {
                let wa = sin((1 - t) * angle) / sin(angle), wb = sin(t * angle) / sin(angle)
                x = wa * a.0 + wb * b.0; y = wa * a.1 + wb * b.1; z = wa * a.2 + wb * b.2
            }
            let lat = atan2(z, sqrt(x * x + y * y)) * 180 / .pi
            let lon = atan2(y, x) * 180 / .pi
            return TrackPoint(latitude: lat, longitude: lon, altitude: 0, speed: speed, accuracy: 1000,
                              timestamp: start.addingTimeInterval(duration * t))
        }
    }
}
