import Foundation
import SQLite3
import CoreLocation
import CryptoKit

/// Native iOS 16 importer for Rond backups (`LifeEasy.sqlite`) and exported Rond visit CSVs.
/// Supports two-step preview-and-confirm import with automatic category matching, manual overrides,
/// auto-creating custom categories, and dual-layer deduplication (UUID + spatio-temporal overlap).
enum RondImporter {
    enum CategoryTarget: Hashable, Sendable {
        case existing(rawValue: String, isLandmark: Bool)
        case createCustom(name: String)
        case none
    }

    struct CategoryGroupSummary: Identifiable, Hashable, Sendable {
        var id: String { rondName }
        let rondName: String
        let count: Int
        let defaultTarget: CategoryTarget
    }

    struct ParsedStayItem: Sendable {
        var stay: Stay
        var rawRondCategory: String?
        var locUserAdded: Bool
        var visitUserAdded: Bool
    }

    /// 时空重叠被判定为「疑似重复」的一条 Rond 记录，以及它撞上的本机记录。
    /// 默认仍然跳过，但会在确认页列出来，让用户自己决定要不要照样导入。
    struct SuspectedDuplicate: Identifiable, Sendable {
        var id: UUID { item.stay.id }
        let item: ParsedStayItem
        let existingName: String
        let existingStart: Date
        let existingEnd: Date
        let distanceMeters: Double
    }

    struct ImportOptions: Sendable, Equatable {
        var dateRange: ClosedRange<Date>? = nil
        var importStays: Bool = true
        var importTrips: Bool = true
        var allowRegeocodePlaces: Bool = false
        /// 用户在确认页手动打开「仍然导入」的疑似重复记录
        var forceImportStayIDs: Set<UUID> = []
    }

    struct Preview: Identifiable, Sendable {
        let id = UUID()
        let fileName: String
        let totalParsedStays: Int
        let newStays: [ParsedStayItem]
        let skippedByUUID: Int
        let skippedByOverlap: Int
        let newTrips: [Trip]
        let categorySummaries: [CategoryGroupSummary]
        /// 时空重叠被判为疑似重复的记录（默认跳过，可在确认页逐条打开「仍然导入」）
        let suspectedDuplicates: [SuspectedDuplicate]
        let errorMessage: String?

        var totalSkipped: Int { skippedByUUID + skippedByOverlap }
        var hasAnythingToImport: Bool { !newStays.isEmpty || !newTrips.isEmpty }

        var earliestDate: Date? {
            let stayMin = newStays.map(\.stay.arrival).min()
            let tripMin = newTrips.map(\.startDate).min()
            switch (stayMin, tripMin) {
            case (let a?, let b?): return min(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }

        var latestDate: Date? {
            let stayMax = newStays.map { $0.stay.departure ?? $0.stay.arrival }.max()
            let tripMax = newTrips.map { $0.endDate ?? $0.startDate }.max()
            switch (stayMax, tripMax) {
            case (let a?, let b?): return max(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }

        func filteredStays(in dateRange: ClosedRange<Date>?) -> [ParsedStayItem] {
            guard let range = dateRange else { return newStays }
            return newStays.filter { item in
                let dep = item.stay.departure ?? item.stay.arrival
                return dep >= range.lowerBound && item.stay.arrival <= range.upperBound
            }
        }

        func filteredTrips(in dateRange: ClosedRange<Date>?) -> [Trip] {
            guard let range = dateRange else { return newTrips }
            return newTrips.filter { trip in
                let end = trip.endDate ?? trip.startDate
                return end >= range.lowerBound && trip.startDate <= range.upperBound
            }
        }

        func filteredSuspected(in dateRange: ClosedRange<Date>?) -> [SuspectedDuplicate] {
            guard let range = dateRange else { return suspectedDuplicates }
            return suspectedDuplicates.filter { dup in
                let dep = dup.item.stay.departure ?? dup.item.stay.arrival
                return dep >= range.lowerBound && dup.item.stay.arrival <= range.upperBound
            }
        }
    }

    struct ImportResult: Sendable {
        var addedStays: Int = 0
        var skippedDuplicates: Int = 0
        var addedTrips: Int = 0
        var createdCategories: Int = 0
        var errorMessage: String?

        var isSuccess: Bool { errorMessage == nil }
    }

    private struct ParsedPayload: Sendable {
        var items: [ParsedStayItem]
        var trips: [Trip]
        var errorMessage: String?
    }

    private struct ExistingStayFingerprint: Sendable {
        let id: UUID
        let start: TimeInterval
        let end: TimeInterval
        let lat: Double
        let lon: Double
        let name: String
        /// 原样名称（`name` 是小写化后用于比对的版本，不适合展示）
        let displayName: String
    }

    private struct ExistingTripFingerprint: Sendable {
        let id: UUID
        let title: String
        let start: TimeInterval
    }

    private static let coreDataEpochOffset: TimeInterval = 978_307_200.0 // 2001-01-01T00:00:00Z

    private static let categoryMap: [String: (raw: String, isLandmark: Bool)] = [
        "家": ("home", false),
        "工作": ("work", false),
        "餐饮美食": ("restaurant", false),
        "酒店": ("hotel", false),
        "医疗": ("MKPOICategoryHospital", false),
        "商超购物": ("mall", false),
        "健身运动": ("MKPOICategoryFitnessCenter", false),
        "娱乐": ("entertainment", false),
        "博物馆": ("MKPOICategoryMuseum", false),
        "学习": ("school", false),
        "地标": ("sight", true),
        "户外活动": ("MKPOICategoryPark", false),
    ]

    private static let moodMap: [String: String] = [
        "grinningFaceWithSmilingEyes": "ecstatic",
        "slightlySmilingFace": "happy",
        "neutralFace": "neutral",
        "partyingFace": "party",
        "cryingFace": "sad",
        "tiredFace": "frustrated",
        "angryFace": "angry",
    ]

    private static let countryMap: [String: String] = [
        "CN": "中国",
        "HK": "中国香港",
        "MO": "中国澳门",
        "TW": "中国台湾",
        "JP": "日本",
        "KR": "韩国",
        "SG": "新加坡",
        "TH": "泰国",
        "MY": "马来西亚",
        "US": "美国",
        "GB": "英国",
    ]

    // MARK: - Step 1: Preview + Auto-Match + Dual-Layer Deduplication

    @MainActor
    static func preparePreview(
        at sourceURL: URL,
        into store: DataStore,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> Preview {
        let fileName = sourceURL.lastPathComponent
        onProgress(0.05, "正在读取文件…")
        await Task.yield()

        let accessed = sourceURL.startAccessingSecurityScopedResource()
        let fm = FileManager.default
        let ext = sourceURL.pathExtension.lowercased()
        let tempURL = fm.temporaryDirectory.appendingPathComponent("rond-import-\(UUID().uuidString).\(ext.isEmpty ? "dat" : ext)")
        do {
            try? fm.removeItem(at: tempURL)
            try fm.copyItem(at: sourceURL, to: tempURL)
        } catch {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
            return Preview(
                fileName: fileName,
                totalParsedStays: 0,
                newStays: [],
                skippedByUUID: 0,
                skippedByOverlap: 0,
                newTrips: [],
                categorySummaries: [],
                suspectedDuplicates: [],
                errorMessage: "无法读取所选文件：\(error.localizedDescription)"
            )
        }
        if accessed { sourceURL.stopAccessingSecurityScopedResource() }

        defer {
            try? fm.removeItem(at: tempURL)
            try? fm.removeItem(atPath: tempURL.path + "-wal")
            try? fm.removeItem(atPath: tempURL.path + "-shm")
        }

        let isSQLite: Bool = {
            guard let handle = try? FileHandle(forReadingFrom: tempURL) else { return false }
            defer { try? handle.close() }
            let header = (try? handle.read(upToCount: 16)) ?? Data()
            return header == Data("SQLite format 3\0".utf8)
        }()

        // Snapshot existing stays & trips on MainActor for thread-safe off-main-thread dedup
        let existingStayFingerprints: [ExistingStayFingerprint] = store.stays.map { s in
            let start = s.arrival.timeIntervalSince1970
            let end = (s.departure ?? s.arrival.addingTimeInterval(300)).timeIntervalSince1970
            let rawName = (s.customName ?? s.placeName ?? s.street ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.lowercased()
            return ExistingStayFingerprint(id: s.id, start: start, end: max(start + 60, end), lat: s.latitude, lon: s.longitude, name: name, displayName: rawName)
        }
        let existingTripFingerprints: [ExistingTripFingerprint] = store.trips.map { t in
            ExistingTripFingerprint(
                id: t.id,
                title: t.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                start: t.startDate.timeIntervalSince1970
            )
        }

        let dedupResult: (
            totalParsed: Int,
            newItems: [ParsedStayItem],
            skippedUUID: Int,
            skippedOverlap: Int,
            newTrips: [Trip],
            catCounts: [String: Int],
            suspected: [SuspectedDuplicate],
            error: String?
        ) = await Task.detached(priority: .userInitiated) {
            let payload: ParsedPayload
            if isSQLite {
                payload = parseRondSQLite(at: tempURL) { prog, msg in
                    Task { @MainActor in onProgress(prog, msg) }
                }
            } else {
                payload = parseRondCSV(at: tempURL) { prog, msg in
                    Task { @MainActor in onProgress(prog, msg) }
                }
            }

            if let err = payload.errorMessage {
                return (0, [], 0, 0, [], [:], [], err)
            }

            Task { @MainActor in onProgress(0.75, "正在查重比对历史数据（UUID + 时空重叠）…") }

            let existingIDs = Set(existingStayFingerprints.map(\.id))
            // Bucket existing stays by day index (86400s) for O(1) spatio-temporal lookup
            var existingByDay: [Int: [ExistingStayFingerprint]] = [:]
            existingByDay.reserveCapacity(existingStayFingerprints.count / 3 + 16)
            for fp in existingStayFingerprints {
                let d0 = Int(floor(fp.start / 86_400.0))
                let d1 = Int(floor(fp.end / 86_400.0))
                for d in d0...max(d0, d1) {
                    existingByDay[d, default: []].append(fp)
                }
            }

            var newItems: [ParsedStayItem] = []
            newItems.reserveCapacity(payload.items.count)
            var skippedUUID = 0
            var skippedOverlap = 0
            var catCounts: [String: Int] = [:]
            var suspected: [SuspectedDuplicate] = []

            for item in payload.items {
                let s = item.stay
                // 第一层：确定性 UUID 精确去重
                if existingIDs.contains(s.id) {
                    skippedUUID += 1
                    continue
                }

                // 第二层：时空相似度兜底去重（防 SQLite/CSV 混导、重建库主键变化、或与本机实时记录撞车）
                let sStart = s.arrival.timeIntervalSince1970
                let sEnd = max(sStart + 60, (s.departure ?? s.arrival.addingTimeInterval(300)).timeIntervalSince1970)
                let sName = (s.customName ?? s.placeName ?? s.street ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let d0 = Int(floor((sStart - 300) / 86_400.0))
                let d1 = Int(floor((sEnd + 300) / 86_400.0))

                var isOverlapDup = false
                var matched: (fp: ExistingStayFingerprint, dist: Double)?
                outerLoop: for d in d0...max(d0, d1) {
                    guard let candidates = existingByDay[d] else { continue }
                    for fp in candidates {
                        let overlap = max(0, min(fp.end, sEnd) - max(fp.start, sStart))
                        let shorter = max(1, min(fp.end - fp.start, sEnd - sStart))
                        let nearExact = abs(fp.start - sStart) <= 300 && abs(fp.end - sEnd) <= 300
                        let highOverlap = (overlap / shorter) >= 0.5
                        guard nearExact || highOverlap else { continue }

                        let dist = fastDistanceMeters(lat1: fp.lat, lon1: fp.lon, lat2: s.latitude, lon2: s.longitude)
                        let sameName = !sName.isEmpty && sName == fp.name
                        if dist <= 200 || (sameName && dist <= 500) {
                            isOverlapDup = true
                            matched = (fp, dist)
                            break outerLoop
                        }
                    }
                }

                if isOverlapDup {
                    skippedOverlap += 1
                    // 仍然默认跳过，但把撞上的本机记录一起带出来，让用户在确认页逐条决定
                    if let matched {
                        suspected.append(SuspectedDuplicate(
                            item: item,
                            existingName: matched.fp.displayName,
                            existingStart: Date(timeIntervalSince1970: matched.fp.start),
                            existingEnd: Date(timeIntervalSince1970: matched.fp.end),
                            distanceMeters: matched.dist
                        ))
                    }
                    // 疑似重复被手动放行时也要能映射类型，所以它的 Rond 类型同样进统计
                    if let rawCat = item.rawRondCategory?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCat.isEmpty {
                        catCounts[rawCat, default: 0] += 1
                    }
                    continue
                }

                newItems.append(item)
                if let rawCat = item.rawRondCategory?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCat.isEmpty {
                    catCounts[rawCat, default: 0] += 1
                }
            }

            // Deduplicate trips by UUID or same title + start date within 24h
            let existingTripIDs = Set(existingTripFingerprints.map(\.id))
            let newTrips = payload.trips.filter { trip in
                if existingTripIDs.contains(trip.id) { return false }
                let tTitle = trip.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let tStart = trip.startDate.timeIntervalSince1970
                return !existingTripFingerprints.contains { fp in
                    fp.title == tTitle && abs(fp.start - tStart) <= 86_400
                }
            }

            return (payload.items.count, newItems, skippedUUID, skippedOverlap, newTrips, catCounts, suspected, nil)
        }.value

        if let err = dedupResult.error {
            return Preview(
                fileName: fileName,
                totalParsedStays: 0,
                newStays: [],
                skippedByUUID: 0,
                skippedByOverlap: 0,
                newTrips: [],
                categorySummaries: [],
                suspectedDuplicates: [],
                errorMessage: err
            )
        }

        onProgress(0.95, "正在自动匹配地点类型…")
        await Task.yield()

        let prefs = PlaceCategoryPreferences.shared
        let summaries: [CategoryGroupSummary] = dedupResult.catCounts
            .map { rondName, count in
                CategoryGroupSummary(
                    rondName: rondName,
                    count: count,
                    defaultTarget: suggestTarget(for: rondName, prefs: prefs)
                )
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.rondName < rhs.rondName
            }

        onProgress(1.0, "预检完成")
        return Preview(
            fileName: fileName,
            totalParsedStays: dedupResult.totalParsed,
            newStays: dedupResult.newItems,
            skippedByUUID: dedupResult.skippedUUID,
            skippedByOverlap: dedupResult.skippedOverlap,
            newTrips: dedupResult.newTrips,
            categorySummaries: summaries,
            suspectedDuplicates: dedupResult.suspected,
            errorMessage: nil
        )
    }

    @MainActor
    static func suggestTarget(for rondName: String, prefs: PlaceCategoryPreferences) -> CategoryTarget {
        let trimmed = rondName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }

        // 1. 静态 Rond 官方分类映射
        if let mapped = categoryMap[trimmed] {
            return .existing(rawValue: mapped.raw, isLandmark: mapped.isLandmark)
        }
        // 2. 精确匹配用户已有的自定义类型名
        if let custom = prefs.customCategories.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return .existing(rawValue: custom.id, isLandmark: false)
        }
        // 3. 精确匹配内置「个人与常用」类型名
        if let kind = prefs.orderedKindEntries.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return .existing(rawValue: kind.id, isLandmark: kind.id == "sight")
        }
        // 4. 精确匹配内置 POI 目录中文名
        if let opt = PlaceCategory.optionCatalog.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return .existing(rawValue: opt.id, isLandmark: opt.id == "MKPOICategoryLandmark")
        }
        // 5. 关键词智能匹配
        if let kwRaw = PlaceCategoryPreferences.matchCategoryRawValue(forMerchantName: trimmed) {
            return .existing(rawValue: kwRaw, isLandmark: kwRaw == "sight" || kwRaw == "MKPOICategoryLandmark")
        }
        // 6. 未找到现成类型：默认建议自动新建同名自定义类型
        return .createCustom(name: trimmed)
    }

    // MARK: - Step 2: Commit User-Confirmed Import

    @MainActor
    static func commitImport(
        preview: Preview,
        mappings: [String: CategoryTarget],
        options: ImportOptions = ImportOptions(),
        into store: DataStore,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> ImportResult {
        onProgress(0.05, "正在处理地点类型映射…")
        await Task.yield()

        var selectedStays = options.importStays ? preview.filteredStays(in: options.dateRange) : []
        // 用户手动放行的疑似重复：与「导入到访记录」开关无关，打开了就一定导入
        selectedStays += preview.filteredSuspected(in: options.dateRange)
            .filter { options.forceImportStayIDs.contains($0.id) }
            .map(\.item)
        let selectedTrips = options.importTrips ? preview.filteredTrips(in: options.dateRange) : []
        let activeCategories = Set(selectedStays.compactMap { $0.rawRondCategory?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty })

        let prefs = PlaceCategoryPreferences.shared
        var resolvedCategoryMap: [String: (raw: String?, isLandmark: Bool)] = [:]
        var createdCount = 0
        let palette = PlaceCategoryColor.selectableCases

        for summary in preview.categorySummaries where activeCategories.contains(summary.rondName) {
            let target = mappings[summary.rondName] ?? summary.defaultTarget
            switch target {
            case .existing(let rawValue, let isLandmark):
                resolvedCategoryMap[summary.rondName] = (rawValue, isLandmark)
            case .createCustom(let customName):
                let cleaned = customName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? summary.rondName
                if let existingCustom = prefs.customCategories.first(where: { $0.title.caseInsensitiveCompare(cleaned) == .orderedSame }) {
                    resolvedCategoryMap[summary.rondName] = (existingCustom.id, false)
                } else {
                    let color = palette[abs(cleaned.hashValue) % palette.count]
                    let created = prefs.addCustomCategory(
                        title: cleaned,
                        symbol: "tag.fill",
                        color: color,
                        pinToMainMenu: false,
                        keywords: [cleaned]
                    )
                    resolvedCategoryMap[summary.rondName] = (created.id, false)
                    createdCount += 1
                }
            case .none:
                resolvedCategoryMap[summary.rondName] = (nil, false)
            }
        }

        // Apply confirmed category mappings to selected stays
        var toInsert: [Stay] = []
        toInsert.reserveCapacity(selectedStays.count)
        for item in selectedStays {
            var stay = item.stay
            var isPersonal = false
            if let rawCat = item.rawRondCategory?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCat.isEmpty,
               let mapped = resolvedCategoryMap[rawCat] {
                stay.categoryRaw = mapped.raw
                stay.isLandmark = mapped.isLandmark
                isPersonal = mapped.raw.map { ["home", "work", "school"].contains($0) } ?? false
                stay.isUserLabeled = (mapped.raw != nil) || item.locUserAdded || item.visitUserAdded
                if isPersonal || item.locUserAdded {
                    stay.customName = stay.customName ?? stay.placeName
                }
            }
            if options.allowRegeocodePlaces && !isPersonal && !item.locUserAdded && stay.customName == nil {
                stay.placeName = nil
                stay.tagState = .pending
            }
            toInsert.append(stay)
        }

        let totalInsert = toInsert.count
        if totalInsert > 0 || !selectedTrips.isEmpty {
            onProgress(0.12, "正在创建导入前自动快照…")
            await Task.yield()
            store.createAutoBackup(reason: .beforeImport, skipIfEmpty: true)
        }

        if totalInsert > 0 {
            let batchSize = 400
            var offset = 0
            while offset < totalInsert {
                let end = min(offset + batchSize, totalInsert)
                let slice = Array(toInsert[offset..<end])
                store.insertStaysBatch(slice)
                offset = end
                let frac = 0.15 + 0.72 * (Double(offset) / Double(totalInsert))
                onProgress(frac, "正在写入停留记录（\(offset)/\(totalInsert)）…")
                await Task.yield()
            }
        }

        var addedTrips = 0
        for trip in selectedTrips {
            store.upsertTrip(trip)
            addedTrips += 1
        }

        if !toInsert.isEmpty {
            onProgress(0.92, "正在清理重叠停留与同步省市县…")
            await Task.yield()
            store.sanitizeOverlappingStays()
            await StintPhotoFetcher.shared.invalidateCaches()
            let staysSnap = store.stays
            Task {
                _ = await ChinaRegionsStore.shared.autoMatch(stays: staysSnap, includeDistricts: true)
            }
        }

        onProgress(1.0, "导入完成")
        return ImportResult(
            addedStays: totalInsert,
            skippedDuplicates: preview.totalSkipped,
            addedTrips: addedTrips,
            createdCategories: createdCount,
            errorMessage: nil
        )
    }

    // MARK: - Deterministic UUID & Fast Distance

    private static func deterministicUUID(seed: String) -> UUID {
        let digest = SHA256.hash(data: Data("waytrace16.rond:\(seed)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    @inline(__always)
    private static func fastDistanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let rad = Double.pi / 180.0
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat * 0.5)
        let b = sin(dLon * 0.5)
        let h = a * a + cos(lat1 * rad) * cos(lat2 * rad) * b * b
        return 12_742_000.0 * asin(min(1.0, sqrt(h)))
    }

    // MARK: - Rond SQLite Parser

    private static func parseRondSQLite(
        at url: URL,
        report: @escaping (Double, String) -> Void
    ) -> ParsedPayload {
        report(0.12, "正在打开 Rond 数据库…")
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return ParsedPayload(items: [], trips: [], errorMessage: "无法打开 SQLite 数据库文件。")
        }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        var hasRondTables = false
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('ZVISIT','ZLOCATION');", -1, &checkStmt, nil) == SQLITE_OK {
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                hasRondTables = sqlite3_column_int(checkStmt, 0) >= 2
            }
        }
        sqlite3_finalize(checkStmt)
        guard hasRondTables else {
            return ParsedPayload(
                items: [],
                trips: [],
                errorMessage: "该 SQLite 文件不是 Rond（LifeEasy.sqlite）备份。如果是漫迹16 备份文件，请使用「从备份文件恢复数据库」。"
            )
        }

        var totalExpected = 0
        var cntStmt: OpaquePointer?
        let cntSQL = "SELECT COUNT(*) FROM ZVISIT WHERE COALESCE(ZUSERIGNORED, 0) = 0 AND ZMERGEDTO IS NULL AND ZPARENT IS NULL;"
        if sqlite3_prepare_v2(db, cntSQL, -1, &cntStmt, nil) == SQLITE_OK {
            if sqlite3_step(cntStmt) == SQLITE_ROW {
                totalExpected = Int(sqlite3_column_int(cntStmt, 0))
            }
        }
        sqlite3_finalize(cntStmt)

        report(0.20, "正在解析 Rond 到访记录（共 \(totalExpected) 条）…")

        let query = """
        SELECT
            v.Z_PK,
            v.ZARRIVALDATE_,
            v.ZDEPARTUREDATE_,
            v.ZREMARK_,
            v.ZEMOJINAME_,
            COALESCE(NULLIF(l.ZNAME_, ''), NULLIF(rv.ZNAME, '')),
            a.ZNAME_,
            COALESCE(l.ZLATITUDE, rv.ZLATITUDE),
            COALESCE(l.ZLONGITUDE, rv.ZLONGITUDE),
            COALESCE(NULLIF(l.ZISOCOUNTRYCODE, ''), NULLIF(rv.ZISOCOUNTRYCODE, '')),
            COALESCE(NULLIF(l.ZADMINISTRATIVEAREA, ''), NULLIF(rv.ZADMINISTRATIVEAREA, '')),
            COALESCE(NULLIF(l.ZLOCALITY, ''), NULLIF(rv.ZLOCALITY, '')),
            COALESCE(NULLIF(l.ZSUBLOCALITY, ''), NULLIF(rv.ZSUBLOCALITY, '')),
            COALESCE(NULLIF(l.ZTHOROUGHFARE, ''), NULLIF(rv.ZTHOROUGHFARE, '')),
            COALESCE(NULLIF(l.ZSUBTHOROUGHFARE, ''), NULLIF(rv.ZSUBTHOROUGHFARE, '')),
            COALESCE(NULLIF(v.ZTIMEZONEIDENTIFIER, ''), NULLIF(l.ZTIMEZONE, ''), NULLIF(rv.ZTIMEZONE, '')),
            COALESCE(l.ZUSERADDED, 0),
            COALESCE(v.ZUSERADDED, 0)
        FROM ZVISIT v
        LEFT JOIN ZLOCATION l ON v.ZLOCATION = l.Z_PK
        LEFT JOIN ZRAWVISIT rv ON v.ZRAW = rv.Z_PK
        LEFT JOIN ZACTIVITY a ON COALESCE(v.ZACTIVITY_, l.ZUSERACTIVITY_) = a.Z_PK
        WHERE COALESCE(v.ZUSERIGNORED, 0) = 0 AND v.ZMERGEDTO IS NULL AND v.ZPARENT IS NULL
        ORDER BY v.ZARRIVALDATE_ DESC;
        """

        var items: [ParsedStayItem] = []
        items.reserveCapacity(max(64, totalExpected))

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            return ParsedPayload(items: [], trips: [], errorMessage: "读取 Rond 数据表失败：\(msg)")
        }
        defer { sqlite3_finalize(stmt) }

        var processed = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            processed += 1
            if processed % 300 == 0 && totalExpected > 0 {
                let frac = 0.20 + 0.48 * min(1.0, Double(processed) / Double(totalExpected))
                report(frac, "已解析 \(processed)/\(totalExpected) 条 Rond 记录…")
            }

            let pk = sqlite3_column_int64(stmt, 0)
            guard sqlite3_column_type(stmt, 1) != SQLITE_NULL,
                  sqlite3_column_type(stmt, 7) != SQLITE_NULL,
                  sqlite3_column_type(stmt, 8) != SQLITE_NULL else {
                continue
            }

            let arrUnix = sqlite3_column_double(stmt, 1) + coreDataEpochOffset
            let depUnix: TimeInterval
            if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                let rawDep = sqlite3_column_double(stmt, 2) + coreDataEpochOffset
                depUnix = rawDep >= arrUnix ? rawDep : (arrUnix + 300)
            } else {
                depUnix = arrUnix + 300
            }

            let lat = sqlite3_column_double(stmt, 7)
            let lon = sqlite3_column_double(stmt, 8)
            guard lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180, (lat != 0 || lon != 0) else { continue }
            // Rond 在中国大陆保存的是高德/苹果地图 GCJ-02 坐标；漫迹16 统一按 WGS-84 入库，渲染时再转 GCJ-02
            let wgsCoord = CLLocationCoordinate2D(latitude: lat, longitude: lon).asGPS

            let remark = colText(stmt, 3)
            let emoji = colText(stmt, 4)
            let placeName = colText(stmt, 5)
            let catCN = colText(stmt, 6)
            let cc = colText(stmt, 9)
            let region = colText(stmt, 10)
            let city = colText(stmt, 11)
            let district = colText(stmt, 12)
            let thoroughfare = colText(stmt, 13)
            let subThoroughfare = colText(stmt, 14)
            let tz = colText(stmt, 15) ?? "Asia/Shanghai"
            let locUserAdded = sqlite3_column_int(stmt, 16) != 0
            let visitUserAdded = sqlite3_column_int(stmt, 17) != 0

            let streetCombined = [thoroughfare, subThoroughfare].compactMap { $0 }.joined().nilIfEmpty

            var stay = Stay(
                id: deterministicUUID(seed: "visit_\(pk)"),
                arrival: Date(timeIntervalSince1970: arrUnix),
                departure: Date(timeIntervalSince1970: depUnix),
                coordinate: wgsCoord,
                sampleCount: 1,
                sourceRaw: "rond_import"
            )
            stay.placeName = placeName
            stay.street = streetCombined
            stay.city = city
            stay.district = district
            stay.region = region
            stay.countryCode = cc
            stay.country = cc.map { countryMap[$0] ?? $0 }
            stay.tagState = .tagged
            stay.customName = locUserAdded ? placeName : nil
            stay.note = remark
            stay.moodRaw = emoji.flatMap { moodMap[$0] }
            stay.timeZoneID = tz
            stay.isUserLabeled = locUserAdded || visitUserAdded
            items.append(ParsedStayItem(stay: stay, rawRondCategory: catCN, locUserAdded: locUserAdded, visitUserAdded: visitUserAdded))
        }

        // Parse ZTRIP if present
        var trips: [Trip] = []
        var tripStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT Z_PK, ZTITLE_, ZSTARTDATE_, ZENDDATE_, ZNOTE_ FROM ZTRIP;", -1, &tripStmt, nil) == SQLITE_OK {
            while sqlite3_step(tripStmt) == SQLITE_ROW {
                guard sqlite3_column_type(tripStmt, 2) != SQLITE_NULL else { continue }
                let pk = sqlite3_column_int64(tripStmt, 0)
                let title = colText(tripStmt, 1) ?? "未命名旅程"
                let startDate = Date(timeIntervalSince1970: sqlite3_column_double(tripStmt, 2) + coreDataEpochOffset)
                let endDate: Date? = sqlite3_column_type(tripStmt, 3) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(tripStmt, 3) + coreDataEpochOffset)
                let note = colText(tripStmt, 4) ?? ""
                trips.append(Trip(
                    id: deterministicUUID(seed: "trip_\(pk)"),
                    title: title,
                    startDate: startDate,
                    endDate: endDate,
                    notes: note,
                    coverEmoji: "🧭",
                    activityRaw: nil
                ))
            }
        }
        sqlite3_finalize(tripStmt)

        return ParsedPayload(items: items, trips: trips, errorMessage: nil)
    }

    // MARK: - Rond Visit CSV Parser

    private static func parseRondCSV(
        at url: URL,
        report: @escaping (Double, String) -> Void
    ) -> ParsedPayload {
        report(0.15, "正在读取 Rond CSV 文件…")
        guard let rawData = try? Data(contentsOf: url),
              var text = String(data: rawData, encoding: .utf8) ?? String(data: rawData, encoding: .utf16) else {
            return ParsedPayload(items: [], trips: [], errorMessage: "无法按 UTF-8 编码读取该 CSV 文件。")
        }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }

        let rows = parseCSVRows(text)
        guard rows.count >= 2 else {
            return ParsedPayload(items: [], trips: [], errorMessage: "CSV 文件内容为空或缺少数据行。")
        }

        let headers = rows[0].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func idx(_ names: [String]) -> Int? {
            for name in names {
                if let i = headers.firstIndex(of: name) { return i }
            }
            return nil
        }

        guard let arrIdx = idx(["到达时间", "arrival", "Arrival", "start", "Start"]),
              let latIdx = idx(["纬度", "latitude", "Latitude", "lat"]),
              let lonIdx = idx(["经度", "longitude", "Longitude", "lon", "lng"]) else {
            return ParsedPayload(
                items: [],
                trips: [],
                errorMessage: "未识别为 Rond 到访记录 CSV（需要包含「到达时间」「纬度」「经度」列）。如果是 Rond 原始数据库，请直接选择 LifeEasy.sqlite。"
            )
        }

        let depIdx = idx(["离开时间", "departure", "Departure", "end", "End"])
        let nameIdx = idx(["地点名称", "名称", "place_name", "name", "Name"])
        let catIdx = idx(["分类", "category", "Category"])
        let noteIdx = idx(["备注", "note", "Note", "remark"])
        let moodIdx = idx(["心情", "mood", "emoji"])
        let ccIdx = idx(["国家或地区", "country_code"])
        let regionIdx = idx(["行政区域", "region", "province"])
        let cityIdx = idx(["城市", "城市/地区", "city"])
        let distIdx = idx(["区县", "区", "district"])
        let streetIdx = idx(["街道", "street"])
        let houseIdx = idx(["门牌号", "house_no"])
        let tzIdx = idx(["时区", "timezone"])
        let statusIdx = idx(["记录状态"])

        let fmt1 = DateFormatter()
        fmt1.locale = Locale(identifier: "en_US_POSIX")
        fmt1.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        fmt1.dateFormat = "yyyy-MM-dd HH:mm:ss"

        let isoFmt = ISO8601DateFormatter()

        func parseDate(_ s: String) -> Date? {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return fmt1.date(from: trimmed) ?? isoFmt.date(from: trimmed)
        }

        func field(_ row: [String], _ i: Int?) -> String? {
            guard let i, row.indices.contains(i) else { return nil }
            return row[i].trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }

        let dataRows = rows.dropFirst()
        let total = dataRows.count
        var items: [ParsedStayItem] = []
        items.reserveCapacity(total)

        for (offset, row) in dataRows.enumerated() {
            if offset > 0 && offset % 400 == 0 {
                let frac = 0.20 + 0.48 * (Double(offset) / Double(max(1, total)))
                report(frac, "已解析 \(offset)/\(total) 行 CSV…")
            }
            if let st = field(row, statusIdx), st != "有效" { continue }
            guard let arrStr = field(row, arrIdx), let arrival = parseDate(arrStr),
                  let latStr = field(row, latIdx), let lat = Double(latStr),
                  let lonStr = field(row, lonIdx), let lon = Double(lonStr),
                  lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180,
                  (lat != 0 || lon != 0) else { continue }

            let departure: Date
            if let depStr = field(row, depIdx), let d = parseDate(depStr), d >= arrival {
                departure = d
            } else {
                departure = arrival.addingTimeInterval(300)
            }

            let placeName = field(row, nameIdx)
            let catCN = field(row, catIdx)
            let cc = field(row, ccIdx)
            let street = [field(row, streetIdx), field(row, houseIdx)].compactMap { $0 }.joined().nilIfEmpty

            // Rond CSV 中的中国大陆坐标为 GCJ-02，入库前还原为 WGS-84，避免高德底图二次偏移 ~500m
            let wgsCoord = CLLocationCoordinate2D(latitude: lat, longitude: lon).asGPS
            let seed = "csv_\(Int(arrival.timeIntervalSince1970))_\(String(format: "%.5f", lat))_\(String(format: "%.5f", lon))"
            var stay = Stay(
                id: deterministicUUID(seed: seed),
                arrival: arrival,
                departure: departure,
                coordinate: wgsCoord,
                sampleCount: 1,
                sourceRaw: "rond_import"
            )
            stay.placeName = placeName
            stay.street = street
            stay.city = field(row, cityIdx)
            stay.district = field(row, distIdx)
            stay.region = field(row, regionIdx)
            stay.countryCode = cc
            stay.country = cc.map { countryMap[$0] ?? $0 }
            stay.tagState = .tagged
            stay.note = field(row, noteIdx)
            stay.moodRaw = field(row, moodIdx).flatMap { moodMap[$0] ?? $0 }
            stay.timeZoneID = field(row, tzIdx) ?? "Asia/Shanghai"
            items.append(ParsedStayItem(stay: stay, rawRondCategory: catCN, locUserAdded: false, visitUserAdded: false))
        }

        return ParsedPayload(items: items, trips: [], errorMessage: nil)
    }

    private static func parseCSVRows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(c)
                }
            } else {
                if c == "\"" {
                    inQuotes = true
                } else if c == "," {
                    row.append(field)
                    field = ""
                } else if c == "\r" {
                    // skip CR; LF will finish the row
                } else if c == "\n" {
                    row.append(field)
                    field = ""
                    if !(row.count == 1 && row[0].isEmpty) {
                        rows.append(row)
                    }
                    row = []
                } else {
                    field.append(c)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    private static func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}
