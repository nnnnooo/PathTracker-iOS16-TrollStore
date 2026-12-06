import Foundation
import CoreLocation

/// Places an imported track stood still at, kept as visits so they stamp the passport and
/// light up their city, province and country.
enum ImportedPlaces {
    static let source = "tracks"

    /// Adds a visit for every dwell that no recorded or imported visit already covers.
    @MainActor
    @discardableResult
    static func add(_ dwells: [DwellFinder.Dwell], to store: DataStore) -> Int {
        guard !dwells.isEmpty else { return 0 }
        let existing = store.stays
            .filter { !$0.isRecalled }
            .sorted { $0.arrival < $1.arrival }
            .map { DateInterval(start: $0.arrival, end: max($0.departure ?? Date(), $0.arrival)) }
        let longest = existing.map(\.duration).max() ?? 0

        var newStays: [Stay] = []
        for dwell in dwells {
            let from = dwell.start.addingTimeInterval(-longest)
            var low = 0, high = existing.count
            while low < high {
                let mid = (low + high) / 2
                if existing[mid].start < from { low = mid + 1 } else { high = mid }
            }
            var covered = false
            while low < existing.count, existing[low].start < dwell.end {
                if existing[low].end > dwell.start { covered = true; break }
                low += 1
            }
            if covered { continue }

            var stay = Stay(
                arrival: dwell.start,
                departure: dwell.end,
                coordinate: CLLocationCoordinate2D(latitude: dwell.latitude, longitude: dwell.longitude),
                sampleCount: dwell.samples,
                sourceRaw: source
            )
            store.applyKnownName(to: &stay)
            newStays.append(stay)
        }

        if !newStays.isEmpty {
            store.insertStaysBatch(newStays)
        }
        return newStays.count
    }

    /// Removes visits extracted from imported tracks that are shorter than the current minimum visit duration.
    /// Visits with user notes or custom names are preserved.
    @MainActor
    @discardableResult
    static func removeShort(in store: DataStore, minimum: TimeInterval = VisitRule.imported) -> Int {
        let toRemove = store.stays.filter { stay in
            guard stay.sourceRaw == source,
                  let departure = stay.departure,
                  departure.timeIntervalSince(stay.arrival) < minimum,
                  stay.note == nil else { return false }
            return true
        }
        let ids = Set(toRemove.map(\.id))
        if !ids.isEmpty {
            store.deleteStays(ids: ids)
        }
        return ids.count
    }
}

/// Cleans already-stored tracks: removes drift spikes, cuts straight lines across pauses,
/// removes overly short imported visits if threshold was raised, and extracts visits from legacy GPX tracks.
enum TrackTidy {
    struct Result: Equatable, Sendable {
        var removedPoints = 0
        var cuts = 0
        var places = 0
        var removedPlaces = 0

        var isEmpty: Bool {
            removedPoints == 0 && cuts == 0 && places == 0 && removedPlaces == 0
        }
    }

    static func cameFromGPX(_ points: [TrackPoint]) -> Bool {
        !points.isEmpty && points.allSatisfy { $0.accuracy == 10 }
    }

    static func isFine(_ points: [TrackPoint]) -> Bool {
        guard points.count > 2 else { return false }
        return points.map(\.accuracy).sorted()[points.count / 2] <= 65
    }

    static func continues(_ end: TrackPoint, _ start: TrackPoint) -> Bool {
        end.latitude == start.latitude && end.longitude == start.longitude
            && abs(end.timestamp.timeIntervalSince(start.timestamp)) <= 60
    }

    @MainActor
    static func run(
        in store: DataStore,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> Result {
        let snapshot = store.chunks
            .filter { $0.mode != .flying }
            .sorted { $0.startDate < $1.startDate }
        let minimumDwell = VisitRule.imported

        let outcome = await Task.detached(priority: .userInitiated) { () -> (
            deleteIDs: [UUID],
            insertChunks: [TrackChunk],
            dwells: [DwellFinder.Dwell],
            removedPoints: Int,
            cuts: Int
        ) in
            var deleteIDs: [UUID] = []
            var insertChunks: [TrackChunk] = []
            var removedPoints = 0
            var cuts = 0
            var finder = DwellFinder(minimum: minimumDwell)

            var run: [(chunk: TrackChunk, points: [TrackPoint])] = []

            func flush() {
                defer { run = [] }
                guard !run.isEmpty else { return }
                var points = run[0].points
                for piece in run.dropFirst() {
                    points += piece.points.dropFirst()
                }
                let imported = cameFromGPX(points)
                guard isFine(points) else {
                    if imported { finder.add(points) }
                    return
                }
                let cleaned = TrackCleaner.clean(points)
                if imported { finder.add(cleaned.kept) }
                guard cleaned.removed > 0 || cleaned.segments.count != 1 || cleaned.kept.count != points.count else {
                    return
                }
                removedPoints += cleaned.removed
                cuts += max(0, cleaned.segments.count - 1)
                let tripID = run[0].chunk.tripID
                let modes = run.map { ($0.chunk.startDate, $0.chunk.mode) }
                for piece in run { deleteIDs.append(piece.chunk.id) }
                for segment in cleaned.segments {
                    for start in stride(from: 0, to: segment.count, by: 400) {
                        let slice = Array(segment[max(0, start - 1)..<min(start + 400, segment.count)])
                        guard slice.count > 1 else { continue }
                        let mode = modes.last { $0.0 <= slice[0].timestamp }?.1 ?? modes[0].1
                        guard mode == .flying || TrackPoint.distance(of: slice) >= 15 else { continue }
                        insertChunks.append(TrackChunk(points: slice, mode: mode, tripID: tripID))
                    }
                }
            }

            for (index, chunk) in snapshot.enumerated() {
                if Task.isCancelled { break }
                let points = chunk.points
                if let last = run.last,
                   last.chunk.tripID == chunk.tripID,
                   let end = last.points.last,
                   let start = points.first,
                   continues(end, start) {
                    run.append((chunk, points))
                } else {
                    flush()
                    run = [(chunk, points)]
                }
                if index % 50 == 49 {
                    let current = index + 1
                    let total = snapshot.count
                    await MainActor.run { progress(current, total) }
                }
            }
            flush()
            let total = snapshot.count
            await MainActor.run { progress(total, total) }
            return (deleteIDs, insertChunks, finder.finish(), removedPoints, cuts)
        }.value

        for id in outcome.deleteIDs {
            store.deleteChunk(id: id)
        }
        if !outcome.insertChunks.isEmpty {
            store.insertChunksBatch(outcome.insertChunks)
        }

        var result = Result(removedPoints: outcome.removedPoints, cuts: outcome.cuts)
        let shortRemoved = ImportedPlaces.removeShort(in: store, minimum: minimumDwell)
        _ = await PhotoFootprints.repairOverlappingPhotoStays(in: store)
        let photoOverlapRemoved = PhotoFootprints.deduplicateOverlappingStays(in: store)
        result.removedPlaces = shortRemoved + photoOverlapRemoved
        result.places = ImportedPlaces.add(outcome.dwells, to: store)
        return result
    }
}
