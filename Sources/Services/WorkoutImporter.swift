import Foundation
import HealthKit
import CoreLocation

/// Brings routes of past outdoor workouts from Apple Health (Apple Watch / fitness apps)
/// into Waytrace16 as TrackChunks, deduplicating against already-recorded intervals.
enum WorkoutImporter {
    struct Result: Equatable, Sendable {
        var imported = 0
        var alreadyRecorded = 0
        var withoutRoute = 0
        var distance: Double = 0

        var total: Int { imported + alreadyRecorded + withoutRoute }
    }

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    static func mode(for activity: HKWorkoutActivityType) -> MovementMode {
        switch activity {
        case .walking, .hiking: return .walking
        case .running: return .running
        case .cycling, .handCycling: return .cycling
        default: return .unknown
        }
    }

    /// Downsamples 1 Hz watch points to ~5 m spacing and splits across pauses (> 2 min).
    static func segments(of points: [TrackPoint], spacing: Double = 5, pause: TimeInterval = 120) -> [[TrackPoint]] {
        var segments: [[TrackPoint]] = []
        var current: [TrackPoint] = []
        var previous: TrackPoint?
        for point in points.sorted(by: { $0.timestamp < $1.timestamp }) {
            if let prev = previous, point.timestamp.timeIntervalSince(prev.timestamp) > pause {
                if current.last != prev { current.append(prev) }
                segments.append(current)
                current = []
            }
            if let kept = current.last {
                if TrackCleaner.distance(kept, point) >= spacing {
                    current.append(point)
                }
            } else {
                current.append(point)
            }
            previous = point
        }
        if let prev = previous, current.last != prev { current.append(prev) }
        segments.append(current)
        return segments.filter { $0.count > 1 }
    }

    @MainActor
    static func importAll(
        into store: DataStore,
        progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> Result {
        guard isAvailable else { return Result() }
        let healthStore = HKHealthStore()
        do {
            try await healthStore.requestAuthorization(
                toShare: [],
                read: [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
            )
        } catch {
            return Result()
        }

        let query = HKSampleQueryDescriptor(
            predicates: [.workout()],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )
        let workouts = (try? await query.result(for: healthStore)) ?? []
        var recorded = store.chunks.map { DateInterval(start: $0.startDate, end: max($0.endDate, $0.startDate)) }

        var result = Result()
        var newChunks: [TrackChunk] = []

        for (index, workout) in workouts.enumerated() {
            if Task.isCancelled { break }
            progress(index, workouts.count)
            let span = DateInterval(start: workout.startDate, end: max(workout.endDate, workout.startDate))
            if GPXImporter.isAlreadyRecorded(span, in: recorded) {
                result.alreadyRecorded += 1
                continue
            }
            let rawPoints = await route(of: workout, in: healthStore)
            let parts = segments(of: rawPoints)
            guard !parts.isEmpty else {
                result.withoutRoute += 1
                continue
            }
            let movementMode = mode(for: workout.workoutActivityType)
            for part in parts {
                for start in stride(from: 0, to: part.count, by: 400) {
                    // 相邻切片不再共用边界点：同一个点只写进一段轨迹
                    var end = min(start + 400, part.count)
                    // 末尾只剩 1 个点时并入本段：不足 2 个点的切片会被下面的 guard 丢掉，这个点不能凭空消失
                    if part.count - end == 1 { end += 1 }
                    let slice = Array(part[start..<end])
                    guard slice.count > 1 else { continue }
                    let chunk = TrackChunk(points: slice, mode: movementMode, tripID: nil, sourceRaw: TrackChunkSource.workoutImport)
                    newChunks.append(chunk)
                    result.distance += chunk.distance
                }
            }
            recorded.append(span)
            result.imported += 1
            if newChunks.count >= 50 {
                store.insertChunksBatch(newChunks)
                newChunks.removeAll()
            }
        }

        if !newChunks.isEmpty {
            store.insertChunksBatch(newChunks)
        }
        progress(workouts.count, workouts.count)
        return result
    }

    private static func route(of workout: HKWorkout, in healthStore: HKHealthStore) async -> [TrackPoint] {
        let query = HKSampleQueryDescriptor(
            predicates: [.workoutRoute(HKQuery.predicateForObjects(from: workout))],
            sortDescriptors: []
        )
        let routes = (try? await query.result(for: healthStore)) ?? []
        var points: [TrackPoint] = []
        for route in routes {
            do {
                for try await location in HKWorkoutRouteQueryDescriptor(route).results(for: healthStore)
                where location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= 100 {
                    points.append(TrackPoint(location))
                }
            } catch {
                continue
            }
        }
        return points
    }
}
