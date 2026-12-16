import Foundation
import CoreLocation

enum GPXImporter {
    struct Summary: Equatable, Sendable {
        var addedChunks = 0
        var addedStays = 0
        var skippedDuplicates = 0
        var removedDrift = 0
        var totalPoints = 0
        /// 坐标合法但没有 `<time>`、因此被丢弃的路点数。
        var skippedTimelessWaypoints = 0
        var errorMessage: String?
    }

    struct ParsedFile: Sendable {
        var segments: [[TrackPoint]]
        var waypoints: [RawWaypoint]
        var totalPoints: Int
        var errorMessage: String?
        /// 坐标合法但没有 `<time>`、因此被丢弃的路点数。必须在导入结果里提示，否则用户只会发现「标记点怎么没了」。
        var skippedTimelessWaypoints: Int = 0
    }

    struct RawWaypoint: Sendable {
        var lat: Double
        var lon: Double
        var name: String?
        var time: Date
    }

    /// A fix its own recorder rated worse than this accuracy (metres) is dropped from CSV imports.
    static let worstAccuracy: Double = 100

    /// Returns true if more than half of `span` is already covered by the recorded intervals.
    ///
    /// 覆盖率按**并集**计算：一条新轨迹往往横跨多条已有切片（导入时每 400 点切一段），
    /// 旧实现只看「单条已有区间是否覆盖过半」，重复导入同一份轨迹时每段都只被几条切片各盖一点，
    /// 于是全部漏判，库里就出现两份一模一样的轨迹。
    static func isAlreadyRecorded(_ span: DateInterval, in recorded: [DateInterval]) -> Bool {
        let length = max(span.duration, 1)
        var covered: TimeInterval = 0
        var cursor: Date?
        let overlaps = recorded.compactMap { existing -> DateInterval? in
            let start = max(existing.start, span.start)
            let end = min(existing.end, span.end)
            guard end > start else { return nil }
            return DateInterval(start: start, end: end)
        }.sorted { $0.start < $1.start }
        for iv in overlaps {
            if let c = cursor, iv.start <= c {
                let newEnd = max(c, iv.end)
                covered += newEnd.timeIntervalSince(c)
                cursor = newEnd
            } else {
                covered += iv.duration
                cursor = iv.end
            }
            if covered / length > 0.5 { return true }
        }
        return covered / length > 0.5
    }

    /// 按停留区间把一段轨迹切开：停留时间段内的点剔除，停留前后各成一段。
    /// 例如下午 13:00–15:00 的行车记录里 13:30 停下来休息，就会得到 13:00–13:30 与休息之后两段，
    /// 而不是按每 400 个点随便切。
    nonisolated static func splitAtDwells(_ points: [TrackPoint], dwells: [DwellFinder.Dwell]) -> [[TrackPoint]] {
        guard !dwells.isEmpty else { return [points] }
        let ordered = dwells.sorted { $0.start < $1.start }
        var pieces: [[TrackPoint]] = []
        var current: [TrackPoint] = []
        var index = 0
        for point in points {
            while index < ordered.count, point.timestamp > ordered[index].end { index += 1 }
            let inDwell = index < ordered.count
                && point.timestamp >= ordered[index].start
                && point.timestamp <= ordered[index].end
            if inDwell {
                if !current.isEmpty {
                    pieces.append(current)
                    current = []
                }
            } else {
                current.append(point)
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// GPX is XML (`<...`); anything else is tried as a CSV table (e.g. 灵敢足迹).
    static func looksLikeXML(_ data: Data) -> Bool {
        let blank: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF]
        return data.first { !blank.contains($0) } == UInt8(ascii: "<")
    }

    /// Streams and parses a GPX or CSV file (even 30MB+ multi-year backups) off the main thread.
    nonisolated static func parseFile(
        at url: URL,
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) -> ParsedFile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard FileManager.default.fileExists(atPath: url.path) else {
            return ParsedFile(segments: [], waypoints: [], totalPoints: 0, errorMessage: "找不到所选文件")
        }

        // Peek first 64 bytes to distinguish XML (GPX) vs CSV without loading huge files twice.
        let isXML: Bool = {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return true }
            defer { try? handle.close() }
            let prefix = (try? handle.read(upToCount: 64)) ?? Data()
            return looksLikeXML(prefix)
        }()

        if !isXML {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let points = CSVTable.points(in: data, onProgress: onProgress) else {
                return ParsedFile(segments: [], waypoints: [], totalPoints: 0, errorMessage: "无法读取这个文件，它可能不是有效的 GPX 或 CSV 格式。")
            }
            return ParsedFile(
                segments: points.isEmpty ? [] : [points],
                waypoints: [],
                totalPoints: points.count,
                errorMessage: nil
            )
        }

        guard let parser = XMLParser(contentsOf: url) else {
            return ParsedFile(segments: [], waypoints: [], totalPoints: 0, errorMessage: "无法打开 GPX 文件流")
        }

        let delegate = GPXParserDelegate(onProgress: onProgress)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        let ok = parser.parse()
        delegate.flushTrailing()

        if !ok && delegate.trackSegments.isEmpty && delegate.waypoints.isEmpty {
            let err = parser.parserError?.localizedDescription ?? "GPX XML 格式解析失败"
            return ParsedFile(segments: [], waypoints: [], totalPoints: 0, errorMessage: err)
        }

        return ParsedFile(
            segments: delegate.trackSegments,
            waypoints: delegate.waypoints,
            totalPoints: delegate.totalPoints,
            errorMessage: nil,
            skippedTimelessWaypoints: delegate.skippedTimelessWaypoints
        )
    }

    struct ImportOptions: Sendable, Equatable {
        var dateRange: ClosedRange<Date>? = nil
        var importTracks: Bool = true
        var detectStaysFromTracks: Bool = true
        var importWaypoints: Bool = true
    }

    struct Preview: Identifiable, Sendable {
        let id = UUID()
        let fileNames: [String]
        let parsedFiles: [ParsedFile]
        let totalTrackPoints: Int
        let totalSegments: Int
        let totalWaypoints: Int
        let skippedTimelessWaypoints: Int
        let earliestDate: Date?
        let latestDate: Date?
        let errorMessage: String?

        var hasTracks: Bool { totalTrackPoints >= 2 }
        var hasWaypoints: Bool { totalWaypoints > 0 }
        var hasAnything: Bool { hasTracks || hasWaypoints }

        func counts(in dateRange: ClosedRange<Date>?) -> (points: Int, waypoints: Int) {
            guard let range = dateRange else { return (totalTrackPoints, totalWaypoints) }
            var pts = 0
            var wpts = 0
            for file in parsedFiles {
                for seg in file.segments {
                    for p in seg where range.contains(p.timestamp) { pts += 1 }
                }
                for w in file.waypoints where range.contains(w.time) { wpts += 1 }
            }
            return (pts, wpts)
        }
    }

    /// 预检解析所选 GPX / CSV 文件，识别时间范围、轨迹点数与路点数，供用户筛选后再正式写入。
    @MainActor
    static func preparePreview(
        at urls: [URL],
        onProgress: (@MainActor @Sendable (Double, String) -> Void)? = nil
    ) async -> Preview {
        let report: @Sendable (Double, String) -> Void = { prog, msg in
            Task { @MainActor in onProgress?(prog, msg) }
        }
        onProgress?(0.04, "正在准备解析文件…")
        await Task.yield()

        let fileNames = urls.map(\.lastPathComponent)
        return await Task.detached(priority: .userInitiated) { () -> Preview in
            var parsedFiles: [ParsedFile] = []
            var totalTrackPoints = 0
            var totalSegments = 0
            var totalWaypoints = 0
            var skippedTimelessWaypoints = 0
            var earliest: Date?
            var latest: Date?
            var firstError: String?

            let totalFiles = max(1, urls.count)
            for (fileIdx, url) in urls.enumerated() {
                let baseFrac = 0.05 + 0.85 * (Double(fileIdx) / Double(totalFiles))
                let fileSpan = 0.85 / Double(totalFiles)
                let filePrefix = totalFiles > 1 ? "（第 \(fileIdx + 1)/\(totalFiles) 个）" : ""
                report(baseFrac, "正在读取轨迹文件\(filePrefix)…")
                let parsed = parseFile(at: url) { count in
                    let subFrac = min(0.9, Double(count) / 120_000.0) * fileSpan
                    let text = count >= 10_000
                        ? String(format: "正在解析文件%@（已读 %.1f 万点）…", filePrefix, Double(count) / 10_000.0)
                        : "正在解析文件\(filePrefix)（已读 \(count) 点）…"
                    report(baseFrac + subFrac, text)
                }
                if let err = parsed.errorMessage, firstError == nil {
                    firstError = err
                }
                parsedFiles.append(parsed)
                totalSegments += parsed.segments.count
                for seg in parsed.segments {
                    totalTrackPoints += seg.count
                    for p in seg {
                        if earliest == nil || p.timestamp < earliest! { earliest = p.timestamp }
                        if latest == nil || p.timestamp > latest! { latest = p.timestamp }
                    }
                }
                totalWaypoints += parsed.waypoints.count
                skippedTimelessWaypoints += parsed.skippedTimelessWaypoints
                for w in parsed.waypoints {
                    if earliest == nil || w.time < earliest! { earliest = w.time }
                    if latest == nil || w.time > latest! { latest = w.time }
                }
            }

            report(1.0, "预检完成")
            let err: String? = (totalTrackPoints < 2 && totalWaypoints == 0)
                ? (firstError ?? "未在文件中找到有效的轨迹点或路点。")
                : nil
            return Preview(
                fileNames: fileNames,
                parsedFiles: parsedFiles,
                totalTrackPoints: totalTrackPoints,
                totalSegments: totalSegments,
                totalWaypoints: totalWaypoints,
                skippedTimelessWaypoints: skippedTimelessWaypoints,
                earliestDate: earliest,
                latestDate: latest,
                errorMessage: err
            )
        }.value
    }

    @MainActor
    static func commitImport(
        preview: Preview,
        options: ImportOptions = ImportOptions(),
        into store: DataStore,
        onStatus: (@MainActor @Sendable (String) -> Void)? = nil,
        onProgress: (@MainActor @Sendable (Double, String) -> Void)? = nil
    ) async -> Summary {
        let report: @Sendable (Double, String) -> Void = { prog, msg in
            Task { @MainActor in
                onStatus?(msg)
                onProgress?(prog, msg)
            }
        }
        onStatus?("正在整理并查重…")
        onProgress?(0.06, "正在整理并查重…")
        await Task.yield()

        let existingRanges: [DateInterval] = store.chunks.map {
            DateInterval(start: $0.startDate, end: max($0.endDate, $0.startDate))
        }
        let existingStays: [(start: TimeInterval, end: TimeInterval, lat: Double, lon: Double)] = store.stays
            .filter { !$0.isRecalled }
            .map {
                ($0.arrival.timeIntervalSince1970, ($0.departure ?? $0.arrival.addingTimeInterval(300)).timeIntervalSince1970, $0.latitude, $0.longitude)
            }
        let minimumDwell = VisitRule.imported
        let parsedFiles = preview.parsedFiles

        let work = await Task.detached(priority: .userInitiated) { () -> (chunks: [TrackChunk], stays: [Stay], summary: Summary) in
            var summary = Summary()
            var newChunks: [TrackChunk] = []
            var newStays: [Stay] = []
            var knownRanges = existingRanges
            var knownStays = existingStays

            func isDuplicateStay(start: TimeInterval, end: TimeInterval, lat: Double, lon: Double) -> Bool {
                knownStays.contains { existing in
                    let overlapStart = max(existing.start, start)
                    let overlapEnd = min(existing.end, end)
                    let overlap = max(0, overlapEnd - overlapStart)
                    let shorter = max(1, min(existing.end - existing.start, end - start))
                    let dist = fastDistanceMeters(lat1: existing.lat, lon1: existing.lon, lat2: lat, lon2: lon)
                    if overlap / shorter >= 0.5 && dist < 800 {
                        return true
                    }
                    let timeNearOrOverlap = (existing.start - 300 <= end) && (existing.end + 300 >= start)
                    return timeNearOrOverlap && dist < 150
                }
            }

            let totalFiles = max(1, parsedFiles.count)
            for (fileIdx, parsed) in parsedFiles.enumerated() {
                let baseFrac = 0.08 + 0.52 * (Double(fileIdx) / Double(totalFiles))
                let fileSpan = 0.52 / Double(totalFiles)
                let filePrefix = totalFiles > 1 ? "（第 \(fileIdx + 1)/\(totalFiles) 个）" : ""
                summary.skippedTimelessWaypoints += parsed.skippedTimelessWaypoints

                if (options.importTracks || options.detectStaysFromTracks) && !parsed.segments.isEmpty {
                    report(baseFrac + fileSpan * 0.25, "正在清理漂移并切分轨迹\(filePrefix)…")
                    var dwellFinder = DwellFinder(minimum: minimumDwell)

                    for rawSegment in parsed.segments where !rawSegment.isEmpty {
                        let filteredSegment: [TrackPoint]
                        if let range = options.dateRange {
                            filteredSegment = rawSegment.filter { range.contains($0.timestamp) }
                        } else {
                            filteredSegment = rawSegment
                        }
                        guard !filteredSegment.isEmpty else { continue }
                        summary.totalPoints += filteredSegment.count

                        let cleaned = TrackCleaner.clean(filteredSegment)
                        summary.removedDrift += cleaned.removed
                        if options.detectStaysFromTracks {
                            dwellFinder.add(cleaned.kept)
                        }

                        if options.importTracks {
                            for segment in cleaned.segments where segment.count >= 2 {
                                let segStart = segment.first!.timestamp
                                let segEnd = max(segment.last!.timestamp, segStart)
                                let span = DateInterval(start: segStart, end: segEnd)

                                if isAlreadyRecorded(span, in: knownRanges) {
                                    summary.skippedDuplicates += 1
                                    continue
                                }

                                // 停留处断开：中途停下来休息的那段时间不并进轨迹，前后各成一段
                                var splitFinder = DwellFinder(minimum: minimumDwell)
                                splitFinder.add(segment)
                                let pieces = Self.splitAtDwells(segment, dwells: splitFinder.finish())
                                for piece in pieces where piece.count >= 2 {
                                for idx in stride(from: 0, to: piece.count, by: 400) {
                                    // 相邻切片不再共用边界点：同一个点只写进一段轨迹，否则轨迹点列表里会出现两条相同的点
                                    var end = min(idx + 400, piece.count)
                                    // 末尾只剩 1 个点时并入本段：不足 2 个点的切片会被下面的 guard 丢掉，这个点不能凭空消失
                                    if piece.count - end == 1 { end += 1 }
                                    let slice = Array(piece[idx..<end])
                                    guard slice.count >= 2 else { continue }
                                    guard let sliceStart = slice.first?.timestamp,
                                          let sliceLast = slice.last?.timestamp else { continue }
                                    // 切片级查重：整段只被部分覆盖时（例如上次只导到某个日期），
                                    // 已经存在的那几段切片也要跳过，否则会多出一份重复轨迹
                                    let sliceSpan = DateInterval(start: sliceStart, end: max(sliceLast, sliceStart))
                                    if isAlreadyRecorded(sliceSpan, in: knownRanges) {
                                        summary.skippedDuplicates += 1
                                        continue
                                    }
                                    let dist = TrackPoint.distance(of: slice)
                                    guard dist >= 15 else { continue }
                                    let dur = max(1, slice.last!.timestamp.timeIntervalSince(slice.first!.timestamp))
                                    let avgSpeed = dist / dur
                                    let sortedSpeeds = slice.map(\.speed).filter { $0 > 0.3 }.sorted()
                                    let p85Speed = sortedSpeeds.isEmpty
                                        ? avgSpeed
                                        : sortedSpeeds[min(sortedSpeeds.count - 1, Int(Double(sortedSpeeds.count) * 0.85))]
                                    let mode: MovementMode
                                    if (dist > 200_000 && avgSpeed > 105) || (dist > 300_000 && avgSpeed > 85) || p85Speed >= 105 {
                                        mode = .flying
                                    } else if (dist > 15_000 && (p85Speed >= 44.5 || avgSpeed >= 42)) || p85Speed >= 46 {
                                        mode = .train
                                    } else {
                                        mode = MotionClassifier.mode(forSpeeds: slice.map(\.speed))
                                    }
                                    newChunks.append(TrackChunk(points: slice, mode: mode, sourceRaw: TrackChunkSource.gpxImport))
                                    summary.addedChunks += 1
                                }
                                }
                                knownRanges.append(span)
                            }
                        }
                    }

                    if options.detectStaysFromTracks {
                        let dwells = dwellFinder.finish()
                        if !dwells.isEmpty {
                            report(baseFrac + fileSpan * 0.85, "正在从轨迹识别停留地点\(filePrefix)…")
                            for dwell in dwells {
                                let startTs = dwell.start.timeIntervalSince1970
                                let endTs = dwell.end.timeIntervalSince1970
                                if isDuplicateStay(start: startTs, end: endTs, lat: dwell.latitude, lon: dwell.longitude) {
                                    continue
                                }
                                let stay = Stay(
                                    arrival: dwell.start,
                                    departure: dwell.end,
                                    coordinate: CLLocationCoordinate2D(latitude: dwell.latitude, longitude: dwell.longitude),
                                    sampleCount: dwell.samples,
                                    sourceRaw: ImportedPlaces.source
                                )
                                newStays.append(stay)
                                knownStays.append((startTs, endTs, dwell.latitude, dwell.longitude))
                                summary.addedStays += 1
                            }
                        }
                    }
                }

                if options.importWaypoints {
                    for wpt in parsed.waypoints {
                        if let range = options.dateRange, !range.contains(wpt.time) { continue }
                        let ts = wpt.time.timeIntervalSince1970
                        let endTs = ts + 300
                        if isDuplicateStay(start: ts, end: endTs, lat: wpt.lat, lon: wpt.lon) {
                            summary.skippedDuplicates += 1
                            continue
                        }
                        var stay = Stay(
                            arrival: wpt.time,
                            departure: wpt.time.addingTimeInterval(300),
                            coordinate: CLLocationCoordinate2D(latitude: wpt.lat, longitude: wpt.lon),
                            sourceRaw: ImportedPlaces.source
                        )
                        stay.customName = wpt.name
                        newStays.append(stay)
                        knownStays.append((ts, endTs, wpt.lat, wpt.lon))
                        summary.addedStays += 1
                    }
                }
            }

            if summary.addedChunks == 0 && summary.addedStays == 0 && summary.skippedDuplicates == 0 {
                summary.errorMessage = "所选时间与内容范围内没有可导入的轨迹或地点。"
            }
            return (newChunks, newStays, summary)
        }.value

        if !work.chunks.isEmpty || !work.stays.isEmpty {
            onProgress?(0.62, "正在创建导入前自动快照…")
            await Task.yield()
            store.createAutoBackup(reason: .beforeImport, skipIfEmpty: true)
        }

        if !work.chunks.isEmpty {
            let totalChunks = work.chunks.count
            let batchSize = 200
            var offset = 0
            while offset < totalChunks {
                let end = min(offset + batchSize, totalChunks)
                store.insertChunksBatch(Array(work.chunks[offset..<end]))
                offset = end
                let frac = 0.65 + 0.18 * (Double(offset) / Double(totalChunks))
                let msg = "正在写入轨迹切片（\(offset)/\(totalChunks)）…"
                onStatus?(msg)
                onProgress?(frac, msg)
                await Task.yield()
            }
        }
        if !work.stays.isEmpty {
            var namedStays = work.stays
            for idx in namedStays.indices where namedStays[idx].customName == nil {
                store.applyKnownName(to: &namedStays[idx])
            }
            let totalStays = namedStays.count
            let batchSize = 400
            var offset = 0
            while offset < totalStays {
                let end = min(offset + batchSize, totalStays)
                store.insertStaysBatch(Array(namedStays[offset..<end]))
                offset = end
                let frac = 0.83 + 0.12 * (Double(offset) / Double(totalStays))
                let msg = "正在写入停留地点（\(offset)/\(totalStays)）…"
                onStatus?(msg)
                onProgress?(frac, msg)
                await Task.yield()
            }
            onProgress?(0.96, "正在清理重叠停留与同步省市县…")
            await Task.yield()
            store.sanitizeOverlappingStays()
            await StintPhotoFetcher.shared.invalidateCaches()
            Task {
                _ = await ChinaRegionsStore.shared.autoMatch(stays: namedStays, includeDistricts: true)
            }
        }

        onProgress?(1.0, "导入完成")
        return work.summary
    }

    @MainActor
    static func importFiles(
        at urls: [URL],
        into store: DataStore,
        onStatus: (@MainActor @Sendable (String) -> Void)? = nil,
        onProgress: (@MainActor @Sendable (Double, String) -> Void)? = nil
    ) async -> Summary {
        let preview = await preparePreview(at: urls) { prog, msg in
            onStatus?(msg)
            onProgress?(prog * 0.5, msg)
        }
        if let err = preview.errorMessage {
            return Summary(errorMessage: err)
        }
        return await commitImport(
            preview: preview,
            options: ImportOptions(),
            into: store,
            onStatus: onStatus,
            onProgress: { prog, msg in
                onProgress?(0.5 + prog * 0.5, msg)
            }
        )
    }

    // MARK: - Footprint Recorder CSV Table Parser (e.g. 灵敢足迹)

    enum CSVTable {
        private enum Field { case time, latitude, longitude, altitude, accuracy, speed }

        private static let names: [(field: Field, names: [String])] = [
            (.time, ["geotime", "datatime", "timestamp", "datetime", "time", "date"]),
            (.latitude, ["wgslatitude", "latitude", "lat"]),
            (.longitude, ["wgslongitude", "longitude", "lon", "lng"]),
            (.altitude, ["altitude", "elevation", "ele", "alt"]),
            (.accuracy, ["horizontalaccuracy", "accuracy", "hacc"]),
            (.speed, ["speed"]),
        ]

        static func points(in data: Data, onProgress: (@Sendable (Int) -> Void)? = nil) -> [TrackPoint]? {
            var columns: [Field: Int] = [:]
            var points: [TrackPoint] = []
            var header = true
            var readable = true
            var count = 0

            eachLine(of: data) { line in
                let cells = line.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t\u{FEFF}")) }
                if header {
                    header = false
                    let titles = cells.map { $0.lowercased().filter { $0.isLetter } }
                    for (field, wanted) in names {
                        if let matched = wanted.first(where: titles.contains) {
                            columns[field] = titles.firstIndex(of: matched)
                        }
                    }
                    readable = columns[.time] != nil && columns[.latitude] != nil && columns[.longitude] != nil
                    return readable
                }

                func cell(_ field: Field) -> String? {
                    columns[field].flatMap { $0 < cells.count ? cells[$0] : nil }
                }

                guard let time = cell(.time).flatMap(parseDate),
                      let latitude = cell(.latitude).flatMap(Double.init),
                      let longitude = cell(.longitude).flatMap(Double.init),
                      latitude.isFinite, longitude.isFinite,
                      abs(latitude) <= 90, abs(longitude) <= 180,
                      (latitude != 0 || longitude != 0) else { return true }

                let accuracy = cell(.accuracy).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
                if let accuracy, accuracy < 0 || accuracy > GPXImporter.worstAccuracy { return true }
                let altitude = cell(.altitude).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } ?? 0
                let rawSpeed = cell(.speed).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } ?? 0

                points.append(
                    TrackPoint(
                        latitude: latitude,
                        longitude: longitude,
                        altitude: altitude,
                        speed: max(rawSpeed, 0),
                        accuracy: accuracy.map { max($0, 1) } ?? 10,
                        timestamp: time
                    )
                )
                count += 1
                if count % 5000 == 0 {
                    onProgress?(count)
                }
                return true
            }
            return readable && !header ? points : nil
        }

        private static func parseDate(_ text: String) -> Date? {
            if let number = Double(text) {
                guard number > 0 else { return nil }
                return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1_000 : number)
            }
            if let iso = fastParseISO8601(text) { return iso }
            return written.date(from: text)
        }

        private static let written: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f
        }()

        private static func eachLine(of data: Data, _ body: (String) -> Bool) {
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var start = 0
                while start < bytes.count {
                    var end = start
                    while end < bytes.count, bytes[end] != 0x0A, bytes[end] != 0x0D {
                        end += 1
                    }
                    if end > start {
                        let slice = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
                        let line = String(decoding: slice, as: UTF8.self)
                        if !body(line) { return }
                    }
                    while end < bytes.count, bytes[end] == 0x0A || bytes[end] == 0x0D {
                        end += 1
                    }
                    start = end
                }
            }
        }
    }
}

// MARK: - Fast Math & Date Helpers (Zero ObjC / DateFormatter Overhead)

@inline(__always)
private func fastDistanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
    let rad = Double.pi / 180.0
    let dLat = (lat2 - lat1) * rad
    let dLon = (lon2 - lon1) * rad
    let a = sin(dLat * 0.5)
    let b = sin(dLon * 0.5)
    let h = a * a + cos(lat1 * rad) * cos(lat2 * rad) * b * b
    return 12_742_000.0 * asin(min(1.0, sqrt(h)))
}

/// Fast ASCII ISO-8601 parser: handles "2024-05-01T12:34:56Z", "2024-05-01T12:34:56.789Z",
/// "2024-05-01T12:34:56+08:00", and "2024-05-01 12:34:56" ~100x faster than ISO8601DateFormatter.
private func fastParseISO8601(_ s: String) -> Date? {
    let bytes = Array(s.utf8)
    guard bytes.count >= 19 else { return nil }
    func d(_ i: Int) -> Int? {
        let c = bytes[i]
        guard c >= 48 && c <= 57 else { return nil }
        return Int(c - 48)
    }
    guard let y1 = d(0), let y2 = d(1), let y3 = d(2), let y4 = d(3),
          let m1 = d(5), let m2 = d(6),
          let d1 = d(8), let d2 = d(9),
          let h1 = d(11), let h2 = d(12),
          let n1 = d(14), let n2 = d(15),
          let s1 = d(17), let s2 = d(18) else { return nil }

    let year = y1 * 1000 + y2 * 100 + y3 * 10 + y4
    let month = m1 * 10 + m2
    let day = d1 * 10 + d2
    let hour = h1 * 10 + h2
    let minute = n1 * 10 + n2
    let second = s1 * 10 + s2

    var tmVal = tm()
    tmVal.tm_year = Int32(year - 1900)
    tmVal.tm_mon = Int32(month - 1)
    tmVal.tm_mday = Int32(day)
    tmVal.tm_hour = Int32(hour)
    tmVal.tm_min = Int32(minute)
    tmVal.tm_sec = Int32(second)

    var epoch = Double(timegm(&tmVal))

    var idx = 19
    if idx < bytes.count && bytes[idx] == 46 { // '.'
        idx += 1
        var frac = 0.0
        var scale = 0.1
        while idx < bytes.count, let digit = d(idx) {
            frac += Double(digit) * scale
            scale *= 0.1
            idx += 1
        }
        epoch += frac
    }

    if idx < bytes.count {
        let tz = bytes[idx]
        if tz == 43 || tz == 45 { // '+' or '-'
            let sign: Double = (tz == 43) ? 1.0 : -1.0
            if idx + 2 < bytes.count, let tzh1 = d(idx + 1), let tzh2 = d(idx + 2) {
                var offset = Double((tzh1 * 10 + tzh2) * 3600)
                let minStart = (idx + 3 < bytes.count && bytes[idx + 3] == 58) ? idx + 4 : idx + 3
                if minStart + 1 < bytes.count, let tzm1 = d(minStart), let tzm2 = d(minStart + 1) {
                    offset += Double((tzm1 * 10 + tzm2) * 60)
                }
                epoch -= sign * offset
            }
        }
    }

    return Date(timeIntervalSince1970: epoch)
}

// MARK: - Streaming XML Parser Delegate

private final class GPXParserDelegate: NSObject, XMLParserDelegate {
    var trackSegments: [[TrackPoint]] = []
    var waypoints: [GPXImporter.RawWaypoint] = []
    var totalPoints = 0
    var skippedTimelessWaypoints = 0

    private let onProgress: (@Sendable (Int) -> Void)?
    private var currentSegment: [TrackPoint] = []
    private var inPoint = false
    private var inWpt = false
    private var currentLat: Double = 0
    private var currentLon: Double = 0
    private var currentEle: Double = 0
    private var currentTime: Date?
    private var currentName: String?
    private var textBuffer = ""

    init(onProgress: (@Sendable (Int) -> Void)?) {
        self.onProgress = onProgress
    }

    func flushTrailing() {
        if !currentSegment.isEmpty {
            trackSegments.append(currentSegment)
        }
        currentSegment = []
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        textBuffer.removeAll(keepingCapacity: true)
        switch elementName {
        case "trkpt", "rtept", "TRKPT", "RTEPT":
            inPoint = true
            currentLat = Double(attributeDict["lat"] ?? "") ?? 0
            currentLon = Double(attributeDict["lon"] ?? "") ?? 0
            currentEle = 0
            currentTime = nil
        case "trkseg", "rte", "TRKSEG", "RTE":
            flushTrailing()
        case "wpt", "WPT":
            inWpt = true
            currentLat = Double(attributeDict["lat"] ?? "") ?? 0
            currentLon = Double(attributeDict["lon"] ?? "") ?? 0
            currentTime = nil
            currentName = nil
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inPoint || inWpt {
            textBuffer += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "ele", "ELE":
            if inPoint {
                let parsed = Double(textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                currentEle = parsed.isFinite ? parsed : 0
            }
        case "time", "TIME":
            if inPoint || inWpt {
                let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                currentTime = fastParseISO8601(trimmed)
            }
        case "name", "NAME":
            if inWpt {
                currentName = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            }
        case "trkpt", "rtept", "TRKPT", "RTEPT":
            if inPoint {
                inPoint = false
                guard currentLat.isFinite, currentLon.isFinite,
                      abs(currentLat) <= 90, abs(currentLon) <= 180,
                      (currentLat != 0 || currentLon != 0) else { return }
                // ⚠️ 没有 <time> 且段内也没有前点时**无法确定时间锚点**，必须丢弃。
                // 旧实现回退成 `Date()`，会让整条历史轨迹被平移到「现在」。
                guard let ts = currentTime ?? currentSegment.last?.timestamp.addingTimeInterval(5) else { return }
                totalPoints += 1
                if totalPoints % 5000 == 0 {
                    onProgress?(totalPoints)
                }

                var speed = 0.0
                if let prev = currentSegment.last {
                    let dt = ts.timeIntervalSince(prev.timestamp)
                    let dist = fastDistanceMeters(lat1: prev.latitude, lon1: prev.longitude, lat2: currentLat, lon2: currentLon)
                    if dt >= 0 && dt < 2 && dist < 4 {
                        return
                    }
                    if dt > 0 {
                        speed = dist / dt
                    }
                }

                currentSegment.append(
                    TrackPoint(
                        latitude: currentLat,
                        longitude: currentLon,
                        altitude: currentEle.isFinite ? currentEle : 0,
                        speed: speed.isFinite ? max(speed, 0) : 0,
                        accuracy: 10,
                        timestamp: ts
                    )
                )
            }
        case "trkseg", "rte", "TRKSEG", "RTE":
            flushTrailing()
        case "wpt", "WPT":
            if inWpt {
                inWpt = false
                guard currentLat.isFinite, currentLon.isFinite,
                      abs(currentLat) <= 90, abs(currentLon) <= 180,
                      (currentLat != 0 || currentLon != 0) else { return }
                // 路点同样不能回退 `Date()`：没有 <time> 就无法确定它属于哪一天，只能丢弃。
                // 但必须计数并提示 —— 很多导出工具不给路点写 <time>，静默丢弃等于数据消失。
                guard let wptTime = currentTime else {
                    skippedTimelessWaypoints += 1
                    return
                }
                waypoints.append(
                    GPXImporter.RawWaypoint(
                        lat: currentLat,
                        lon: currentLon,
                        name: currentName,
                        time: wptTime
                    )
                )
            }
        default:
            break
        }
    }
}
