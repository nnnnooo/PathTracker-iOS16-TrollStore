import Foundation
import CoreLocation

/// Tidies tracks imported from other apps or already stored locally:
/// removes single-point spikes and multi-point consecutive cell-tower drift,
/// and splits straight lines across long pauses or impossible jumps.
enum TrackCleaner {
    struct Cleaned: Equatable, Sendable {
        /// Stretches of continuous movement, oldest first, each at least two points long.
        var segments: [[TrackPoint]] = []
        /// Remaining points in chronological order (including single points) for dwell detection.
        var kept: [TrackPoint] = []
        /// Number of drift points removed.
        var removed = 0
    }

    enum Tuning {
        static let needle: Double = 150
        static let needleWithoutHistory: Double = 300
        static let stepsAway: Double = 5
        static let returnShare: Double = 0.2
        static let fastLeap: Double = 15
        static let timesFaster: Double = 4
        /// Multi-point consecutive cell-tower drift: up to 6 points bouncing between far towers.
        static let longestRun = 6
        static let turns = 3
        static let towerRadius: Double = 150
        static let towerReturnShare: Double = 0.35
        static let silence: TimeInterval = 10 * 60
        static let intervalsOfSilence: Double = 6
        static let groundSpeed: Double = 75
        static let teleport: Double = 2_000
        static let teleportSteps: Double = 8
    }

    static func clean(_ points: [TrackPoint]) -> Cleaned {
        let sorted = points
            .filter { abs($0.latitude) <= 90 && abs($0.longitude) <= 180 && ($0.latitude != 0 || $0.longitude != 0) }
            .sorted { $0.timestamp < $1.timestamp }
        // Multi-pass sweep: false tower positions discovered in pass 1 help catch looser leaps in pass 2–3.
        var towers: [TrackPoint] = []
        var (cleaned, found) = sweep(sorted, towers: towers)
        for _ in 0..<2 where found.count > towers.count {
            towers = found
            (cleaned, found) = sweep(sorted, towers: towers)
        }
        cleaned.segments = split(cleaned.kept)
        return cleaned
    }

    private static func sweep(_ sorted: [TrackPoint], towers: [TrackPoint]) -> (Cleaned, [TrackPoint]) {
        var cleaned = Cleaned()
        var taken: [TrackPoint] = []
        cleaned.kept.reserveCapacity(sorted.count)

        var steps: [Double] = []
        var speeds: [Double] = []
        var index = 0
        while index < sorted.count {
            guard let last = cleaned.kept.last else {
                cleaned.kept.append(sorted[index])
                index += 1
                continue
            }
            let drift = leap(
                from: last,
                at: index,
                in: sorted,
                step: median(steps),
                speed: median(speeds),
                known: steps.count >= 3,
                towers: towers
            )
            if drift > 0 {
                cleaned.removed += drift
                taken.append(contentsOf: sorted[index..<(index + drift)])
                index += drift
                continue
            }
            let point = sorted[index]
            let step = distance(last, point)
            steps.append(step)
            speeds.append(step / max(point.timestamp.timeIntervalSince(last.timestamp), 1))
            if steps.count > 8 {
                steps.removeFirst()
                speeds.removeFirst()
            }
            cleaned.kept.append(point)
            index += 1
        }
        return (cleaned, taken)
    }

    private static func leap(
        from start: TrackPoint,
        at index: Int,
        in points: [TrackPoint],
        step: Double,
        speed: Double,
        known: Bool,
        towers: [TrackPoint]
    ) -> Int {
        let first = points[index]
        let out = distance(start, first)
        let far = max(known ? Tuning.needle : Tuning.needleWithoutHistory, step * Tuning.stepsAway)
        guard out >= far else { return 0 }

        for count in (1...Tuning.longestRun).reversed() where index + count < points.count {
            let run = points[index..<(index + count)]
            let last = points[index + count - 1]
            let after = points[index + count]
            let back = distance(last, after)
            guard back >= far, run.allSatisfy({ distance(start, $0) >= far }) else { continue }

            let onTower = run.contains { point in
                towers.contains {
                    ($0.timestamp < start.timestamp || $0.timestamp > after.timestamp)
                        && distance($0, point) <= Tuning.towerRadius
                }
            }
            let share = onTower ? Tuning.towerReturnShare : Tuning.returnShare
            guard distance(start, after) <= share * min(out, back) else { continue }
            if count == 1 { return 1 }

            let spot = run.allSatisfy { distance(first, $0) <= Tuning.returnShare * out }
            let fast = max(Tuning.fastLeap, speed * Tuning.timesFaster)
            let outSpeed = out / max(first.timestamp.timeIntervalSince(start.timestamp), 1)
            let backSpeed = back / max(after.timestamp.timeIntervalSince(last.timestamp), 1)
            if spot, outSpeed >= fast, backSpeed >= fast { return count }

            let path = [start] + run + [after]
            let leaps = zip(path, path.dropFirst()).allSatisfy { distance($0, $1) >= far }
            if leaps, onTower || turns(in: path) >= Tuning.turns { return count }
        }
        return 0
    }

    private static func turns(in path: [TrackPoint]) -> Int {
        guard path.count > 2 else { return 0 }
        return (1..<(path.count - 1)).filter { index in
            let a = path[index - 1], b = path[index], c = path[index + 1]
            let scale = cos(b.latitude * .pi / 180)
            let inX = (b.longitude - a.longitude) * scale
            let inY = b.latitude - a.latitude
            let outX = (c.longitude - b.longitude) * scale
            let outY = c.latitude - b.latitude
            let lengths = (inX * inX + inY * inY).squareRoot() * (outX * outX + outY * outY).squareRoot()
            return lengths > 0 && (inX * outX + inY * outY) / lengths < -0.5
        }.count
    }

    private static func split(_ points: [TrackPoint]) -> [[TrackPoint]] {
        guard points.count > 1 else { return [] }
        let pairs = Array(zip(points, points.dropFirst()))
        let interval = median(pairs.map { $1.timestamp.timeIntervalSince($0.timestamp) })
        let step = median(pairs.map { distance($0, $1) })
        let silence = max(Tuning.silence, interval * Tuning.intervalsOfSilence)

        var segments: [[TrackPoint]] = []
        var current = [points[0]]
        for (a, b) in pairs {
            let gap = b.timestamp.timeIntervalSince(a.timestamp)
            let leap = distance(a, b)
            let jumped = leap > max(Tuning.teleport, step * Tuning.teleportSteps) && leap / max(gap, 1) > Tuning.groundSpeed
            if gap > silence || jumped {
                segments.append(current)
                current = []
            }
            current.append(b)
        }
        segments.append(current)
        return segments.filter { $0.count > 1 }
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.sorted()[values.count / 2]
    }

    static func distance(_ a: TrackPoint, _ b: TrackPoint) -> Double {
        distance(a.latitude, a.longitude, b.latitude, b.longitude)
    }

    static func distance(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dLat = p2 - p1, dLon = (lon2 - lon1) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(p1) * cos(p2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * 6_371_000 * asin(min(1, h.squareRoot()))
    }
}

/// Finds stationary dwells in imported tracks so they become visits and light up city/province/country.
struct DwellFinder: Sendable {
    struct Dwell: Equatable, Sendable {
        var start: Date
        var end: Date
        var latitude: Double
        var longitude: Double
        var samples: Int
    }

    enum Tuning {
        static let radius: Double = 120
        static let mergeGap: TimeInterval = 15 * 60
        static let longestSilence: TimeInterval = 24 * 3600
        static let crawl: Double = 0.25
        static let reach: Double = 500
    }

    var minimum: TimeInterval
    private(set) var dwells: [Dwell] = []
    private var cluster: (latitude: Double, longitude: Double, latSum: Double, lonSum: Double, count: Int, since: Date, last: Date)?

    init(minimum: TimeInterval = VisitRule.imported) {
        self.minimum = minimum
    }

    mutating func add(_ points: [TrackPoint]) {
        for point in points {
            if var current = cluster {
                let wait = point.timestamp.timeIntervalSince(current.last)
                let dist = TrackCleaner.distance(current.latitude, current.longitude, point.latitude, point.longitude)
                if wait >= 0, wait <= Tuning.longestSilence, dist <= Tuning.radius {
                    current.latSum += point.latitude
                    current.lonSum += point.longitude
                    current.count += 1
                    current.latitude = current.latSum / Double(current.count)
                    current.longitude = current.lonSum / Double(current.count)
                    current.last = point.timestamp
                    cluster = current
                } else {
                    flush(next: point)
                    cluster = (point.latitude, point.longitude, point.latitude, point.longitude, 1, point.timestamp, point.timestamp)
                }
            } else {
                cluster = (point.latitude, point.longitude, point.latitude, point.longitude, 1, point.timestamp, point.timestamp)
            }
        }
    }

    mutating func finish() -> [Dwell] {
        flush(next: nil)
        return dwells
    }

    private mutating func flush(next: TrackPoint?) {
        guard let current = cluster else { return }
        cluster = nil
        var end = current.last
        if let next {
            let wait = next.timestamp.timeIntervalSince(current.last)
            let away = TrackCleaner.distance(current.latitude, current.longitude, next.latitude, next.longitude)
            if wait > 0, wait <= Tuning.longestSilence, away <= Tuning.reach, away / max(wait, 1) < Tuning.crawl {
                end = next.timestamp
            }
        }
        guard end.timeIntervalSince(current.since) >= minimum else { return }
        let dwell = Dwell(
            start: current.since,
            end: end,
            latitude: current.latSum / Double(current.count),
            longitude: current.lonSum / Double(current.count),
            samples: current.count
        )
        if var previous = dwells.last,
           dwell.start.timeIntervalSince(previous.end) < Tuning.mergeGap,
           TrackCleaner.distance(previous.latitude, previous.longitude, dwell.latitude, dwell.longitude) <= Tuning.radius {
            let total = previous.samples + dwell.samples
            previous.latitude = (previous.latitude * Double(previous.samples) + dwell.latitude * Double(dwell.samples)) / Double(total)
            previous.longitude = (previous.longitude * Double(previous.samples) + dwell.longitude * Double(dwell.samples)) / Double(total)
            previous.end = max(previous.end, dwell.end)
            previous.samples = total
            dwells[dwells.count - 1] = previous
        } else {
            dwells.append(dwell)
        }
    }
}
