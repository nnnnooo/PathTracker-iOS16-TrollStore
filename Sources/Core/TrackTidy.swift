import Foundation
import CoreLocation

/// Places an imported track stood still at, kept as visits so they stamp the passport and
/// light up their city, province and country.
enum ImportedPlaces {
    static let source = "tracks"

    /// 预检并返回尚未被现有停留覆盖的新增导入停留（不直接写入）。
    @MainActor
    static func uncoveredDwells(_ dwells: [DwellFinder.Dwell], in store: DataStore) -> [DwellFinder.Dwell] {
        guard !dwells.isEmpty else { return [] }
        let existing = store.stays
            .filter { !$0.isRecalled }
            .sorted { $0.arrival < $1.arrival }
            .map { DateInterval(start: $0.arrival, end: max($0.departure ?? Date(), $0.arrival)) }
        let longest = existing.map(\.duration).max() ?? 0

        var result: [DwellFinder.Dwell] = []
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
            if !covered {
                result.append(dwell)
            }
        }
        return result
    }

    /// Adds a visit for every dwell that no recorded or imported visit already covers.
    @MainActor
    @discardableResult
    static func add(_ dwells: [DwellFinder.Dwell], to store: DataStore) -> Int {
        let uncovered = uncoveredDwells(dwells, in: store)
        guard !uncovered.isEmpty else { return 0 }

        var newStays: [Stay] = []
        for dwell in uncovered {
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

    /// 只读查找低于阈值的导入短停留（保留带用户备注的记录）。
    @MainActor
    static func findShort(in store: DataStore, minimum: TimeInterval = VisitRule.imported) -> [Stay] {
        store.stays
            .filter { stay in
                guard stay.sourceRaw == source,
                      let departure = stay.departure,
                      departure.timeIntervalSince(stay.arrival) < minimum,
                      stay.note == nil else { return false }
                return true
            }
            .sorted { $0.arrival > $1.arrival }
    }

    /// Removes visits extracted from imported tracks that are shorter than the current minimum visit duration.
    /// Visits with user notes or custom names are preserved.
    @MainActor
    @discardableResult
    static func removeShort(in store: DataStore, minimum: TimeInterval = VisitRule.imported) -> Int {
        let ids = Set(findShort(in: store, minimum: minimum).map(\.id))
        if !ids.isEmpty {
            store.deleteStays(ids: ids)
        }
        return ids.count
    }
}

/// Cleans already-stored tracks: supports read-only preview (`analyze`) and user-selected commit (`apply`).
enum TrackTidy {
    struct DriftChunkItem: Identifiable, Sendable {
        let id = UUID()
        let startDate: Date
        let endDate: Date
        let mode: MovementMode
        let removedPoints: Int
        let cuts: Int
        let deleteIDs: [UUID]
        let insertChunks: [TrackChunk]
    }

    struct RemovableStayItem: Identifiable, Sendable {
        let id: UUID
        let stay: Stay
        let reason: String

        init(stay: Stay, reason: String) {
            self.id = stay.id
            self.stay = stay
            self.reason = reason
        }
    }

    struct DetectedDwellItem: Identifiable, Sendable {
        let id = UUID()
        let dwell: DwellFinder.Dwell
        let knownName: String?
    }

    struct Plan: Identifiable, Sendable {
        let id = UUID()
        let driftItems: [DriftChunkItem]
        let shortImportedStays: [RemovableStayItem]
        let overlappingPhotoStays: [RemovableStayItem]
        let newDwells: [DetectedDwellItem]

        var isEmpty: Bool {
            driftItems.isEmpty
                && shortImportedStays.isEmpty
                && overlappingPhotoStays.isEmpty
                && newDwells.isEmpty
        }
    }

    struct Selection: Sendable {
        var driftIDs: Set<UUID>
        var shortStayIDs: Set<UUID>
        var overlapStayIDs: Set<UUID>
        var dwellIDs: Set<UUID>
    }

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

    /// 只读预检：扫描所有待清理的漂移轨迹段、过短导入停留、重叠照片停留及可补全停留，不改动本地数据。
    @MainActor
    static func analyze(
        in store: DataStore,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> Plan {
        let snapshot = store.chunks
            .filter { $0.mode != .flying }
            .sorted { $0.startDate < $1.startDate }
        let minimumDwell = VisitRule.imported

        let outcome = await Task.detached(priority: .userInitiated) { () -> (
            driftItems: [DriftChunkItem],
            dwells: [DwellFinder.Dwell]
        ) in
            var driftItems: [DriftChunkItem] = []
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
                let tripID = run[0].chunk.tripID
                let modes = run.map { ($0.chunk.startDate, $0.chunk.mode) }
                let deleteIDs = run.map(\.chunk.id)
                var insertChunks: [TrackChunk] = []
                for segment in cleaned.segments {
                    for start in stride(from: 0, to: segment.count, by: 400) {
                        // 相邻切片不再共用边界点：同一个点只写进一段轨迹
                        var end = min(start + 400, segment.count)
                        // 末尾只剩 1 个点时并入本段：不足 2 个点的切片会被下面的 guard 丢掉，这个点不能凭空消失
                        if segment.count - end == 1 { end += 1 }
                        let slice = Array(segment[start..<end])
                        guard slice.count > 1 else { continue }
                        let mode = modes.last { $0.0 <= slice[0].timestamp }?.1 ?? modes[0].1
                        guard mode == .flying || TrackPoint.distance(of: slice) >= 15 else { continue }
                        insertChunks.append(TrackChunk(points: slice, mode: mode, tripID: tripID, sourceRaw: run[0].chunk.sourceRaw))
                    }
                }
                let startDate = run.first?.chunk.startDate ?? points.first?.timestamp ?? Date()
                let endDate = run.last?.chunk.endDate ?? points.last?.timestamp ?? startDate
                let primaryMode = run.first?.chunk.mode ?? .unknown
                driftItems.append(DriftChunkItem(
                    startDate: startDate,
                    endDate: endDate,
                    mode: primaryMode,
                    removedPoints: cleaned.removed,
                    cuts: max(0, cleaned.segments.count - 1),
                    deleteIDs: deleteIDs,
                    insertChunks: insertChunks
                ))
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
            return (driftItems.sorted { $0.startDate > $1.startDate }, finder.finish())
        }.value

        let minMins = max(1, Int((minimumDwell / 60).rounded()))
        let shortStays = ImportedPlaces.findShort(in: store, minimum: minimumDwell).map { stay in
            RemovableStayItem(stay: stay, reason: "导入轨迹停留低于 \(minMins) 分钟阈值")
        }
        let overlapStays = PhotoFootprints.findOverlappingStaysToRemove(in: store).map { pair in
            RemovableStayItem(stay: pair.stay, reason: pair.reason)
        }
        let uncovered = ImportedPlaces.uncoveredDwells(outcome.dwells, in: store).map { dwell -> DetectedDwellItem in
            var probe = Stay(
                arrival: dwell.start,
                departure: dwell.end,
                coordinate: CLLocationCoordinate2D(latitude: dwell.latitude, longitude: dwell.longitude),
                sampleCount: dwell.samples,
                sourceRaw: ImportedPlaces.source
            )
            store.applyKnownName(to: &probe)
            let known = probe.customName ?? probe.placeName
            return DetectedDwellItem(dwell: dwell, knownName: known)
        }.sorted { $0.dwell.start > $1.dwell.start }

        return Plan(
            driftItems: outcome.driftItems,
            shortImportedStays: shortStays,
            overlappingPhotoStays: overlapStays,
            newDwells: uncovered
        )
    }

    /// 仅执行用户勾选确认的整理项。
    @MainActor
    static func apply(plan: Plan, selection: Selection, in store: DataStore) -> Result {
        var result = Result()

        let selectedDrift = plan.driftItems.filter { selection.driftIDs.contains($0.id) }
        var stayIDsToDelete = Set<UUID>()
        for item in plan.shortImportedStays where selection.shortStayIDs.contains(item.id) {
            stayIDsToDelete.insert(item.stay.id)
        }
        for item in plan.overlappingPhotoStays where selection.overlapStayIDs.contains(item.id) {
            stayIDsToDelete.insert(item.stay.id)
        }
        let selectedDwells = plan.newDwells
            .filter { selection.dwellIDs.contains($0.id) }
            .map(\.dwell)

        // 整理轨迹高危改动前先自动保存一份本地快照
        if !selectedDrift.isEmpty || !stayIDsToDelete.isEmpty || !selectedDwells.isEmpty {
            store.createAutoBackup(reason: .beforeTrackTidy, skipIfEmpty: true)
        }

        var insertChunks: [TrackChunk] = []
        for item in selectedDrift {
            for id in item.deleteIDs {
                store.deleteChunk(id: id)
            }
            insertChunks.append(contentsOf: item.insertChunks)
            result.removedPoints += item.removedPoints
            result.cuts += item.cuts
        }
        if !insertChunks.isEmpty {
            store.insertChunksBatch(insertChunks)
        }

        if !stayIDsToDelete.isEmpty {
            store.deleteStays(ids: stayIDsToDelete, createAutoBackup: false)
            result.removedPlaces = stayIDsToDelete.count
        }

        if !selectedDwells.isEmpty {
            result.places = ImportedPlaces.add(selectedDwells, to: store)
        }

        return result
    }

    @MainActor
    static func run(
        in store: DataStore,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> Result {
        let plan = await analyze(in: store, progress: progress)
        let all = Selection(
            driftIDs: Set(plan.driftItems.map(\.id)),
            shortStayIDs: Set(plan.shortImportedStays.map(\.id)),
            overlapStayIDs: Set(plan.overlappingPhotoStays.map(\.id)),
            dwellIDs: Set(plan.newDwells.map(\.id))
        )
        return apply(plan: plan, selection: all, in: store)
    }
}
