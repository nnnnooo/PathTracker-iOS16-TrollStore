import Foundation
import SQLite3
import CoreLocation

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@MainActor
final class DataStore: ObservableObject {
    @Published private(set) var chunks: [TrackChunk] = []
    @Published private(set) var stays: [Stay] = []
    @Published private(set) var trips: [Trip] = []
    @Published private(set) var privacyZones: [PrivacyZone] = []
    @Published private(set) var placeRules: [PlaceRule] = []

    private var db: OpaquePointer?
    let dbURL: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.dbURL = support.appendingPathComponent("waytrace16.sqlite")
        openDatabase()
        createTables()
        reloadAll()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func openDatabase() {
        if sqlite3_open(dbURL.path, &db) == SQLITE_OK {
            execute("PRAGMA journal_mode=WAL;")
            execute("PRAGMA synchronous=NORMAL;")
        }
    }

    private func createTables() {
        execute("""
        CREATE TABLE IF NOT EXISTS track_chunks (
            id TEXT PRIMARY KEY,
            start_date REAL NOT NULL,
            end_date REAL NOT NULL,
            distance REAL NOT NULL,
            point_count INTEGER NOT NULL,
            min_lat REAL NOT NULL,
            max_lat REAL NOT NULL,
            min_lon REAL NOT NULL,
            max_lon REAL NOT NULL,
            mode_raw TEXT NOT NULL,
            trip_id TEXT,
            points_data BLOB NOT NULL
        );
        """)
        // Safe migration for existing MVP databases
        execute("ALTER TABLE track_chunks ADD COLUMN trip_id TEXT;")
        execute("CREATE INDEX IF NOT EXISTS idx_chunks_start ON track_chunks(start_date);")

        execute("""
        CREATE TABLE IF NOT EXISTS stays (
            id TEXT PRIMARY KEY,
            arrival REAL NOT NULL,
            departure REAL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            sample_count INTEGER NOT NULL,
            place_name TEXT,
            category_raw TEXT,
            street TEXT,
            city TEXT,
            region TEXT,
            country TEXT,
            country_code TEXT,
            is_landmark INTEGER NOT NULL,
            tag_state_raw INTEGER NOT NULL,
            custom_name TEXT,
            note TEXT,
            source_raw TEXT,
            time_zone_id TEXT,
            mood_raw TEXT
        );
        """)
        execute("ALTER TABLE stays ADD COLUMN mood_raw TEXT;")
        execute("CREATE INDEX IF NOT EXISTS idx_stays_arrival ON stays(arrival);")

        execute("""
        CREATE TABLE IF NOT EXISTS trips (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            start_date REAL NOT NULL,
            end_date REAL,
            notes TEXT NOT NULL,
            cover_emoji TEXT NOT NULL,
            activity_raw TEXT
        );
        """)
        execute("CREATE INDEX IF NOT EXISTS idx_trips_start ON trips(start_date);")

        execute("""
        CREATE TABLE IF NOT EXISTS privacy_zones (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            radius REAL NOT NULL
        );
        """)

        execute("""
        CREATE TABLE IF NOT EXISTS place_rules (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            category_raw TEXT,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            is_active INTEGER NOT NULL,
            radius REAL NOT NULL,
            min_dwell_minutes INTEGER NOT NULL
        );
        """)

        execute("""
        CREATE TABLE IF NOT EXISTS app_backup_state (
            key TEXT PRIMARY KEY,
            payload BLOB NOT NULL
        );
        """)
    }

    private func execute(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    func reloadAll() {
        self.chunks = fetchAllChunksFromDB()
        self.stays = fetchAllStaysFromDB()
        self.trips = fetchAllTripsFromDB()
        self.privacyZones = fetchAllPrivacyZonesFromDB()
        self.placeRules = fetchAllPlaceRulesFromDB()
        deduplicatePlaceRules()
    }

    // MARK: - Backup & Restore (Full Single-File SQLite Snapshot)

    private struct ChinaRegionsBackupPayload: Codable {
        var areas: VisitedAreasPayload
        var removed: [String]
    }

    private struct UserPrefsBackupPayload: Codable {
        var profileName: String?
        var profileSubtitle: String?
        var nationality: String?
        var passportTheme: String?
        var dismissedTrips: [String]?
        var photosLocatedOnly: Bool?
        var journeyRoute: String?
        var hapticsEnabled: Bool?
        var pinnedCategories: [String]?
        var showOnThisDay: Bool?
    }

    private func writeBackupStateBlob(key: String, data: Data) {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO app_backup_state (key, payload) VALUES (?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        _ = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
        sqlite3_step(stmt)
    }

    private func readBackupStateBlob(key: String, from targetDB: OpaquePointer? = nil) -> Data? {
        guard let activeDB = targetDB ?? db else { return nil }
        let sql = "SELECT payload FROM app_backup_state WHERE key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(activeDB, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let bytes = sqlite3_column_blob(stmt, 0)
        let len = Int(sqlite3_column_bytes(stmt, 0))
        return bytes.map { Data(bytes: $0, count: len) }
    }

    private func snapshotAuxiliaryStateIntoDB() {
        let encoder = JSONEncoder()
        execute("BEGIN TRANSACTION;")
        if let visasData = try? encoder.encode(VisaStore.shared.visas) {
            writeBackupStateBlob(key: "visas", data: visasData)
        }
        if let borderData = try? encoder.encode(BorderStampOverrides.load()) {
            writeBackupStateBlob(key: "border_overrides", data: borderData)
        }
        let chinaSnap = ChinaRegionsStore.shared.exportBackupSnapshot()
        if let chinaData = try? encoder.encode(ChinaRegionsBackupPayload(areas: chinaSnap.payload, removed: chinaSnap.removed)) {
            writeBackupStateBlob(key: "china_regions", data: chinaData)
        }
        let mustSeeSnap = MustSeeUserStore.shared.exportBackupSnapshot()
        if let mustSeeData = try? encoder.encode(mustSeeSnap) {
            writeBackupStateBlob(key: "must_see", data: mustSeeData)
        }
        if let blindBoxData = try? encoder.encode(BlindBoxStore.shared.savedPasses) {
            writeBackupStateBlob(key: "blind_box", data: blindBoxData)
        }
        if let categoryPrefsData = try? encoder.encode(PlaceCategoryPreferences.shared.exportBackupSnapshot()) {
            writeBackupStateBlob(key: "place_category_prefs", data: categoryPrefsData)
        }
        let ud = UserDefaults.standard
        let prefs = UserPrefsBackupPayload(
            profileName: ud.string(forKey: "wt16.profile.name"),
            profileSubtitle: ud.string(forKey: "wt16.profile.subtitle"),
            nationality: ud.string(forKey: "wt16.profile.nationality"),
            passportTheme: ud.string(forKey: "wt16.passport.theme"),
            dismissedTrips: ud.stringArray(forKey: "wt16.trips.dismissedDiscovered"),
            photosLocatedOnly: ud.object(forKey: StintPhotoFetcher.locatedOnlyKey) as? Bool,
            journeyRoute: ud.string(forKey: "wt16.journey.route"),
            hapticsEnabled: ud.object(forKey: Haptics.enabledKey) as? Bool,
            pinnedCategories: PlaceCategoryPreferences.shared.pinned,
            showOnThisDay: ud.object(forKey: "wt16.onThisDay.enabled") as? Bool
        )
        if let prefsData = try? encoder.encode(prefs) {
            writeBackupStateBlob(key: "user_prefs", data: prefsData)
        }
        // 记录备份导出时间戳，恢复时用于判断备份中未结束的停留是否已经"过旧"
        if let exportedAtData = try? encoder.encode(Date().timeIntervalSince1970) {
            writeBackupStateBlob(key: "backup_exported_at", data: exportedAtData)
        }
        // 日历导出标记：换机恢复后避免把同一批记录重复写入系统日历
        if let calendarData = try? encoder.encode(CalendarExportService.shared.exportBackupSnapshot()) {
            writeBackupStateBlob(key: "calendar_exported_ids", data: calendarData)
        }
        execute("COMMIT;")
    }

    // MARK: - Stale Restored Stay Handling

    /// 读取备份的导出时间戳。旧版备份没有该字段时，退化为备份库内最大的
    /// stays(arrival/departure) 与 track_chunks(end_date)，再与文件修改时间比较，取不超过当前时间的合理值。
    private func readBackupExportedAt(from targetDB: OpaquePointer?, fallbackFileURL: URL) -> Date? {
        let now = Date()
        let tolerance: TimeInterval = 5 * 60

        if let data = readBackupStateBlob(key: "backup_exported_at", from: targetDB),
           let interval = try? JSONDecoder().decode(TimeInterval.self, from: data),
           interval > 0 {
            let date = Date(timeIntervalSince1970: interval)
            if date <= now.addingTimeInterval(tolerance) { return date }
        }

        var candidates: [Date] = []
        if let targetDB {
            let sql = """
            SELECT MAX(ts) FROM (
                SELECT MAX(arrival) AS ts FROM stays
                UNION ALL SELECT MAX(departure) AS ts FROM stays
                UNION ALL SELECT MAX(end_date) AS ts FROM track_chunks
            );
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(targetDB, sql, -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL {
                    let value = sqlite3_column_double(stmt, 0)
                    if value > 0 { candidates.append(Date(timeIntervalSince1970: value)) }
                }
            }
            sqlite3_finalize(stmt)
        }

        if let modified = (try? fallbackFileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            candidates.append(modified)
        }

        return candidates.filter { $0 <= now.addingTimeInterval(tolerance) }.max()
    }

    /// 关闭恢复进来的"幽灵停留"：departure == nil 的历史停留不能一直挂到"现在"。
    /// - 当前未开启记录，或备份时间距现在超过 30 分钟，则闭合该停留。
    /// - 备份在 30 分钟内且正在记录，保留 departure == nil，支持当场换机无缝接续。
    private func closeStaleRestoredOpenStays(exportedAt: Date?, stayIDs: Set<UUID>? = nil) {
        let now = Date()
        let trackingEnabled = UserDefaults.standard.bool(forKey: "wt16.tracking.enabled")
        let staleThreshold: TimeInterval = 30 * 60

        var closed: [Stay] = []
        for stay in stays where stay.departure == nil {
            if let stayIDs, !stayIDs.contains(stay.id) { continue }
            let reference = exportedAt ?? stay.arrival
            let isStale = now.timeIntervalSince(reference) > staleThreshold
            guard !trackingEnabled || isStale else { continue }

            let upperBound = min(exportedAt ?? stay.arrival.addingTimeInterval(300), now)
            let departure = max(stay.arrival.addingTimeInterval(300), upperBound)
            var copy = stay
            copy.departure = departure
            closed.append(copy)
        }

        if !closed.isEmpty {
            updateStaysBatch(closed)
        }
    }

    private func restoreAuxiliaryStateFromDB(from targetDB: OpaquePointer? = nil, merge: Bool = false) -> [String] {
        let decoder = JSONDecoder()
        var summary: [String] = []

        if let data = readBackupStateBlob(key: "visas", from: targetDB),
           let visas = try? decoder.decode([VisaRecord].self, from: data) {
            if !merge || VisaStore.shared.visas.isEmpty {
                VisaStore.shared.replaceAll(visas)
            }
            if !visas.isEmpty { summary.append("\(visas.count) 张签证/护照") }
        }
        if let data = readBackupStateBlob(key: "border_overrides", from: targetDB),
           let overrides = try? decoder.decode(BorderStampOverridePayload.self, from: data) {
            BorderStampOverrides.save(overrides)
            BorderStampOverrideStore.shared.bump()
            let count = overrides.hiddenAutoIDs.count + overrides.editedAuto.count + overrides.manualStamps.count
            if count > 0 { summary.append("\(count) 条护照印章调整") }
        }
        var restoredChina = false
        if let data = readBackupStateBlob(key: "china_regions", from: targetDB),
           let china = try? decoder.decode(ChinaRegionsBackupPayload.self, from: data) {
            if merge {
                ChinaRegionsStore.shared.mergeFromBackup(payload: china.areas, removed: china.removed)
            } else {
                ChinaRegionsStore.shared.restoreFromBackup(payload: china.areas, removed: china.removed)
            }
            let store = ChinaRegionsStore.shared
            if store.litProvinceCount > 0 || store.litCityCount > 0 || store.litDistrictCount > 0 {
                restoredChina = true
                summary.append("省市县（\(store.litProvinceCount)省/\(store.litCityCount)市/\(store.litDistrictCount)县）")
            }
        }
        // 兜底：若旧版备份不含省市县快照或快照为空，但已有停留点，则增量根据停留点自动点亮省市县
        if !restoredChina && !stays.isEmpty {
            let staysSnap = stays
            Task {
                _ = await ChinaRegionsStore.shared.autoMatch(stays: staysSnap, includeDistricts: true)
            }
            summary.append("省市县（正在根据轨迹自动点亮）")
        }
        if let data = readBackupStateBlob(key: "must_see", from: targetDB),
           let mustSee = try? decoder.decode(MustSeeUserStore.BackupSnapshot.self, from: data) {
            MustSeeUserStore.shared.restoreFromBackup(mustSee)
            summary.append("此生必去记录")
        }
        if let data = readBackupStateBlob(key: "blind_box", from: targetDB),
           let passes = try? decoder.decode([BoardingPass].self, from: data) {
            BlindBoxStore.shared.replaceAll(passes)
        }
        var restoredCategoryPrefs = false
        if let data = readBackupStateBlob(key: "place_category_prefs", from: targetDB),
           let catPayload = try? decoder.decode(PlaceCategoryBackupPayload.self, from: data) {
            PlaceCategoryPreferences.shared.restoreFromBackup(catPayload, merge: merge)
            restoredCategoryPrefs = true
            let customCount = catPayload.customCategories.count
            let overrideCount = catPayload.overrides.count
            if customCount > 0 || overrideCount > 0 {
                summary.append("地点类型配置（\(customCount) 个自定义）")
            }
        }
        if let data = readBackupStateBlob(key: "calendar_exported_ids", from: targetDB),
           let calendarIDs = try? decoder.decode([String].self, from: data) {
            CalendarExportService.shared.restoreFromBackup(calendarIDs, merge: merge)
            if !calendarIDs.isEmpty { summary.append("日历导出标记（\(calendarIDs.count) 条）") }
        }
        if let data = readBackupStateBlob(key: "user_prefs", from: targetDB),
           let prefs = try? decoder.decode(UserPrefsBackupPayload.self, from: data) {
            let ud = UserDefaults.standard
            if let v = prefs.profileName { ud.set(v, forKey: "wt16.profile.name") }
            if let v = prefs.profileSubtitle { ud.set(v, forKey: "wt16.profile.subtitle") }
            if let v = prefs.nationality { ud.set(v, forKey: "wt16.profile.nationality") }
            if let v = prefs.passportTheme { ud.set(v, forKey: "wt16.passport.theme") }
            if let v = prefs.dismissedTrips { ud.set(v, forKey: "wt16.trips.dismissedDiscovered") }
            if let v = prefs.photosLocatedOnly { ud.set(v, forKey: StintPhotoFetcher.locatedOnlyKey) }
            if let v = prefs.journeyRoute { ud.set(v, forKey: "wt16.journey.route") }
            if let v = prefs.hapticsEnabled { ud.set(v, forKey: Haptics.enabledKey) }
            if !restoredCategoryPrefs, let v = prefs.pinnedCategories { PlaceCategoryPreferences.shared.setPinned(v) }
            if let v = prefs.showOnThisDay { ud.set(v, forKey: "wt16.onThisDay.enabled") }
        }
        return summary
    }

    func exportBackupFile() -> URL? {
        snapshotAuxiliaryStateIntoDB()
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
        let fm = FileManager.default
        let target = fm.temporaryDirectory.appendingPathComponent("Waytrace16-Backup.sqlite")
        try? fm.removeItem(at: target)
        try? fm.removeItem(atPath: target.path + "-wal")
        try? fm.removeItem(atPath: target.path + "-shm")

        // 优先使用 SQLite VACUUM INTO 生成干净独立的单文件备份（不带 WAL 依赖）
        let escapedPath = target.path.replacingOccurrences(of: "'", with: "''")
        if let db, sqlite3_exec(db, "VACUUM INTO '\(escapedPath)';", nil, nil, nil) == SQLITE_OK,
           fm.fileExists(atPath: target.path) {
            return target
        }

        // 兜底直接拷贝并转换为 DELETE 日志模式
        do {
            try fm.copyItem(at: dbURL, to: target)
            var outDB: OpaquePointer?
            if sqlite3_open_v2(target.path, &outDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let outDB {
                sqlite3_exec(outDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
                sqlite3_close(outDB)
                try? fm.removeItem(atPath: target.path + "-wal")
                try? fm.removeItem(atPath: target.path + "-shm")
            }
            return target
        } catch {
            return nil
        }
    }

    func restoreBackup(from sourceURL: URL) -> (success: Bool, errorMessage: String?) {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("waytrace16-restore-\(UUID().uuidString).sqlite")
        let backupOldURL = fm.temporaryDirectory.appendingPathComponent("waytrace16-old-\(UUID().uuidString).sqlite")
        defer {
            try? fm.removeItem(at: tempURL)
            try? fm.removeItem(atPath: tempURL.path + "-wal")
            try? fm.removeItem(atPath: tempURL.path + "-shm")
            try? fm.removeItem(at: backupOldURL)
        }

        // 1. 先拷贝到临时路径，以 READWRITE 打开以兼容旧版 WAL 头部的 .sqlite 备份文件
        do {
            try fm.copyItem(at: sourceURL, to: tempURL)
        } catch {
            return (false, "无法读取所选文件：\(error.localizedDescription)")
        }

        var testDB: OpaquePointer?
        let openRC = sqlite3_open_v2(tempURL.path, &testDB, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let testDB else {
            let msg = testDB.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(openRC)"
            if let testDB { sqlite3_close(testDB) }
            return (false, "无法打开 SQLite 数据库（\(msg)）")
        }

        // 兼容旧版 WAL 头部文件，先转为 DELETE 模式再校验主表
        sqlite3_exec(testDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        var hasSchema = false
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(
            testDB,
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('stays','track_chunks','trips');",
            -1,
            &stmt,
            nil
        )
        if prepRC == SQLITE_OK {
            hasSchema = (sqlite3_step(stmt) == SQLITE_ROW)
        }
        let prepErr = prepRC == SQLITE_OK ? nil : String(cString: sqlite3_errmsg(testDB))
        sqlite3_finalize(stmt)
        sqlite3_close(testDB)

        guard hasSchema else {
            if let prepErr {
                return (false, "数据库校验失败：\(prepErr)")
            }
            return (false, "文件不是有效的漫迹16 数据库备份（缺少主数据表）。")
        }

        // 2. 备份当前数据库后再替换，失败则自动回滚
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
        try? fm.copyItem(at: dbURL, to: backupOldURL)

        do {
            try? fm.removeItem(at: walURL)
            try? fm.removeItem(at: shmURL)
            try? fm.removeItem(at: dbURL)
            try fm.copyItem(at: tempURL, to: dbURL)
            openDatabase()
            createTables()
            reloadAll()
            let extras = restoreAuxiliaryStateFromDB()
            // 修复跨天幽灵停留：备份中最后一条 departure == nil 的停留不能一路连到今天
            let exportedAt = readBackupExportedAt(from: db, fallbackFileURL: sourceURL)
            closeStaleRestoredOpenStays(exportedAt: exportedAt)
            let extraSummary = extras.isEmpty ? nil : extras.joined(separator: "、")
            return (true, extraSummary)
        } catch {
            if fm.fileExists(atPath: backupOldURL.path) {
                try? fm.removeItem(at: dbURL)
                try? fm.copyItem(at: backupOldURL, to: dbURL)
            }
            openDatabase()
            createTables()
            reloadAll()
            return (false, "替换本地数据库失败：\(error.localizedDescription)")
        }
    }

    /// Merge records from a backup SQLite into the current database without overwriting today's/existing data.
    /// Automatically closes stale `departure == NULL` stays from the backup if newer local data exists.
    func mergeBackup(from sourceURL: URL) -> (success: Bool, summary: String) {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("waytrace16-merge-\(UUID().uuidString).sqlite")
        defer {
            try? fm.removeItem(at: tempURL)
            try? fm.removeItem(atPath: tempURL.path + "-wal")
            try? fm.removeItem(atPath: tempURL.path + "-shm")
        }

        do {
            try fm.copyItem(at: sourceURL, to: tempURL)
        } catch {
            return (false, "无法读取所选备份文件：\(error.localizedDescription)")
        }

        var srcDB: OpaquePointer?
        guard sqlite3_open_v2(tempURL.path, &srcDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let srcDB else {
            if let srcDB { sqlite3_close(srcDB) }
            return (false, "无法打开备份数据库文件。")
        }
        defer { sqlite3_close(srcDB) }
        sqlite3_exec(srcDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        // Validate schema
        var hasSchema = false
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(srcDB, "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('stays','track_chunks','trips');", -1, &checkStmt, nil) == SQLITE_OK {
            hasSchema = (sqlite3_step(checkStmt) == SQLITE_ROW)
        }
        sqlite3_finalize(checkStmt)
        guard hasSchema else {
            return (false, "文件不是有效的漫迹16 数据库备份（缺少主数据表）。")
        }

        // Earliest timestamp of existing local data (to close stale open stays imported from an older backup)
        let backupExportedAt = readBackupExportedAt(from: srcDB, fallbackFileURL: sourceURL)
        let existingChunkIDs = Set(chunks.map(\.id))
        let existingStayIDs = Set(stays.map(\.id))
        let existingTripIDs = Set(trips.map(\.id))
        let existingZoneIDs = Set(privacyZones.map(\.id))
        let existingRuleIDs = Set(placeRules.map(\.id))

        let localEventStarts: [Date] = stays.map(\.arrival) + chunks.map(\.startDate)

        // 1. Read & merge track_chunks
        var addedChunks: [TrackChunk] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(srcDB, "SELECT id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, points_data FROM track_chunks;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingChunkIDs.contains(id) else { continue }
                let bytes = sqlite3_column_blob(stmt, 11)
                let length = Int(sqlite3_column_bytes(stmt, 11))
                let data = bytes.map { Data(bytes: $0, count: length) } ?? Data()
                addedChunks.append(TrackChunk(
                    id: id,
                    startDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                    endDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    distance: sqlite3_column_double(stmt, 3),
                    pointCount: Int(sqlite3_column_int(stmt, 4)),
                    minLatitude: sqlite3_column_double(stmt, 5),
                    maxLatitude: sqlite3_column_double(stmt, 6),
                    minLongitude: sqlite3_column_double(stmt, 7),
                    maxLongitude: sqlite3_column_double(stmt, 8),
                    modeRaw: columnText(stmt, 9) ?? MovementMode.unknown.rawValue,
                    tripID: columnText(stmt, 10).flatMap(UUID.init),
                    pointsData: data
                ))
            }
        }
        sqlite3_finalize(stmt)
        if !addedChunks.isEmpty { insertChunksBatch(addedChunks) }

        // 2. Read & merge stays (auto-close stale open stays from backup when newer local records exist)
        // Ensure older backups lacking mood_raw column can be queried safely on the temp copy
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN mood_raw TEXT;", nil, nil, nil)
        var addedStays: [Stay] = []
        var backupOpenIDs = Set<UUID>()
        stmt = nil
        let staySQL = "SELECT id, arrival, departure, latitude, longitude, sample_count, place_name, category_raw, street, city, region, country, country_code, is_landmark, tag_state_raw, custom_name, note, source_raw, time_zone_id, mood_raw FROM stays;"
        if sqlite3_prepare_v2(srcDB, staySQL, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingStayIDs.contains(id) else { continue }
                let arrival = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
                let wasOpenInBackup = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                if wasOpenInBackup { backupOpenIDs.insert(id) }
                var departure: Date? = wasOpenInBackup ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                if departure == nil {
                    // If local device already has any stay/chunk after this backup openStay, close it cleanly so it never pretends to be "现在"
                    if let nextEvent = localEventStarts.filter({ $0 > arrival }).min() {
                        departure = max(arrival.addingTimeInterval(300), nextEvent)
                    } else if stays.contains(where: { $0.departure == nil }) {
                        departure = arrival.addingTimeInterval(300)
                    }
                }
                var stay = Stay(
                    id: id,
                    arrival: arrival,
                    departure: departure,
                    coordinate: CLLocationCoordinate2D(latitude: sqlite3_column_double(stmt, 3), longitude: sqlite3_column_double(stmt, 4)),
                    sampleCount: Int(sqlite3_column_int(stmt, 5))
                )
                stay.placeName = columnText(stmt, 6)
                stay.categoryRaw = columnText(stmt, 7)
                stay.street = columnText(stmt, 8)
                stay.city = columnText(stmt, 9)
                stay.region = columnText(stmt, 10)
                stay.country = columnText(stmt, 11)
                stay.countryCode = columnText(stmt, 12)
                stay.isLandmark = sqlite3_column_int(stmt, 13) != 0
                stay.tagStateRaw = Int(sqlite3_column_int(stmt, 14))
                stay.customName = columnText(stmt, 15)
                stay.note = columnText(stmt, 16)
                stay.sourceRaw = columnText(stmt, 17)
                stay.timeZoneID = columnText(stmt, 18)
                stay.moodRaw = columnText(stmt, 19)
                addedStays.append(stay)
            }
        }
        sqlite3_finalize(stmt)
        if !addedStays.isEmpty { insertStaysBatch(addedStays) }

        // 3. Read & merge trips
        var addedTripsCount = 0
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, title, start_date, end_date, notes, cover_emoji, activity_raw FROM trips;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingTripIDs.contains(id) else { continue }
                let endDate: Date? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                let trip = Trip(
                    id: id,
                    title: columnText(stmt, 1) ?? "未命名旅程",
                    startDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    endDate: endDate,
                    notes: columnText(stmt, 4) ?? "",
                    coverEmoji: columnText(stmt, 5) ?? "🧭",
                    activityRaw: columnText(stmt, 6)
                )
                upsertTrip(trip)
                addedTripsCount += 1
            }
        }
        sqlite3_finalize(stmt)

        // 4. Read & merge privacy_zones & place_rules
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, name, latitude, longitude, radius FROM privacy_zones;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingZoneIDs.contains(id) else { continue }
                upsertPrivacyZone(PrivacyZone(
                    id: id,
                    name: columnText(stmt, 1) ?? "隐私区域",
                    latitude: sqlite3_column_double(stmt, 2),
                    longitude: sqlite3_column_double(stmt, 3),
                    radius: sqlite3_column_double(stmt, 4)
                ))
            }
        }
        sqlite3_finalize(stmt)

        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes FROM place_rules;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingRuleIDs.contains(id) else { continue }
                upsertPlaceRule(PlaceRule(
                    id: id,
                    name: columnText(stmt, 1) ?? "常用地点",
                    categoryRaw: columnText(stmt, 2),
                    latitude: sqlite3_column_double(stmt, 3),
                    longitude: sqlite3_column_double(stmt, 4),
                    isActive: sqlite3_column_int(stmt, 5) != 0,
                    radius: sqlite3_column_double(stmt, 6),
                    minDwellMinutes: Int(sqlite3_column_int(stmt, 7))
                ))
            }
        }
        sqlite3_finalize(stmt)

        // 5. 用刚恢复的 PlaceRule / 常用地点，补全合并前本机刚记录但尚未命名的停留点
        var retaggedLocal: [Stay] = []
        for stay in stays where existingStayIDs.contains(stay.id) && stay.customName == nil {
            var copy = stay
            applyKnownName(to: &copy)
            if copy.customName != nil || copy.categoryRaw != stay.categoryRaw {
                retaggedLocal.append(copy)
            }
        }
        if !retaggedLocal.isEmpty {
            updateStaysBatch(retaggedLocal)
        }

        // 6. 若本机正在进行的停留点与备份中原本未结束的停留点属于同一地点，自动无缝接续为同一条停留
        var continuedStayID: UUID?
        if let localOpen = stays.first(where: { $0.departure == nil && existingStayIDs.contains($0.id) }),
           var backupOpen = stays.first(where: { backupOpenIDs.contains($0.id) }) {
            let sameRule: Bool = {
                if let r1 = placeRule(for: localOpen), let r2 = placeRule(for: backupOpen) {
                    return r1.id == r2.id
                }
                return false
            }()
            let sameName = !localOpen.displayName.isEmpty && localOpen.displayName == backupOpen.displayName
            let dist = localOpen.location.distance(from: backupOpen.location)
            let gap = localOpen.arrival.timeIntervalSince(backupOpen.departure ?? backupOpen.arrival)
            if (sameRule || sameName || dist <= 120) && abs(gap) <= 15 * 60 {
                let closedAt = backupOpen.departure ?? localOpen.arrival
                backupOpen.arrival = min(backupOpen.arrival, localOpen.arrival)
                backupOpen.departure = nil
                upsertStay(backupOpen)
                continuedStayID = backupOpen.id
                deleteStay(id: localOpen.id)
                // 顺便清理夹在两段同一地点之间的极短（<100m）开机漂移轨迹
                let jitterChunks = chunks.filter {
                    existingChunkIDs.contains($0.id) &&
                    $0.distance < 100 &&
                    $0.startDate >= closedAt.addingTimeInterval(-120) &&
                    $0.endDate <= localOpen.arrival.addingTimeInterval(180)
                }
                for c in jitterChunks {
                    deleteChunk(id: c.id)
                }
            }
        }

        // 6.5 修复跨天幽灵停留：备份中原本未结束、且没有和本机正在进行停留接续的停留，
        // 若当前未开启记录或备份已超过 30 分钟，则闭合到备份导出时间，绝不让几天前的旧停留继续挂着"现在"
        var staleIDs = backupOpenIDs
        if let continuedStayID { staleIDs.remove(continuedStayID) }
        closeStaleRestoredOpenStays(exportedAt: backupExportedAt, stayIDs: staleIDs)

        // 7. 同步恢复/合并辅助状态（省市县、签证、出入境章、此生必去、个人资料等）
        let extras = restoreAuxiliaryStateFromDB(from: srcDB, merge: true)
        let extraText = extras.isEmpty ? "" : "，并恢复了 \(extras.joined(separator: "、"))"
        return (true, "合并恢复完成：保留了本机已有记录，新增 \(addedChunks.count) 段轨迹、\(addedStays.count) 个地点、\(addedTripsCount) 段旅程\(extraText)。")
    }

    // MARK: - TrackChunk CRUD

    func insertChunk(_ chunk: TrackChunk) {
        guard let db else { return }
        let sql = """
        INSERT OR REPLACE INTO track_chunks
        (id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, points_data)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, chunk.id.uuidString)
        sqlite3_bind_double(stmt, 2, chunk.startDate.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, chunk.endDate.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 4, chunk.distance)
        sqlite3_bind_int(stmt, 5, Int32(chunk.pointCount))
        sqlite3_bind_double(stmt, 6, chunk.minLatitude)
        sqlite3_bind_double(stmt, 7, chunk.maxLatitude)
        sqlite3_bind_double(stmt, 8, chunk.minLongitude)
        sqlite3_bind_double(stmt, 9, chunk.maxLongitude)
        bindText(stmt, 10, chunk.modeRaw)
        bindOptionalText(stmt, 11, chunk.tripID?.uuidString)
        _ = chunk.pointsData.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 12, raw.baseAddress, Int32(chunk.pointsData.count), SQLITE_TRANSIENT)
        }
        sqlite3_step(stmt)

        if let idx = chunks.firstIndex(where: { $0.id == chunk.id }) {
            chunks[idx] = chunk
        } else {
            chunks.append(chunk)
            chunks.sort { $0.startDate < $1.startDate }
        }
    }

    func insertChunksBatch(_ newChunks: [TrackChunk]) {
        guard let db, !newChunks.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO track_chunks
        (id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, points_data)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        execute("BEGIN TRANSACTION;")
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for chunk in newChunks {
                sqlite3_reset(stmt)
                bindText(stmt, 1, chunk.id.uuidString)
                sqlite3_bind_double(stmt, 2, chunk.startDate.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 3, chunk.endDate.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 4, chunk.distance)
                sqlite3_bind_int(stmt, 5, Int32(chunk.pointCount))
                sqlite3_bind_double(stmt, 6, chunk.minLatitude)
                sqlite3_bind_double(stmt, 7, chunk.maxLatitude)
                sqlite3_bind_double(stmt, 8, chunk.minLongitude)
                sqlite3_bind_double(stmt, 9, chunk.maxLongitude)
                bindText(stmt, 10, chunk.modeRaw)
                bindOptionalText(stmt, 11, chunk.tripID?.uuidString)
                _ = chunk.pointsData.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 12, raw.baseAddress, Int32(chunk.pointsData.count), SQLITE_TRANSIENT)
                }
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        execute("COMMIT;")

        var map = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0) })
        for chunk in newChunks { map[chunk.id] = chunk }
        chunks = map.values.sorted { $0.startDate < $1.startDate }
    }

    func updateChunkMode(id: UUID, mode: MovementMode) {
        guard var chunk = chunks.first(where: { $0.id == id }) else { return }
        chunk.modeRaw = mode.rawValue
        insertChunk(chunk)
    }

    func deleteChunk(id: UUID) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM track_chunks WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, id.uuidString)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        chunks.removeAll { $0.id == id }
    }

    /// 修改某个切片内单个轨迹点的坐标（newCoordinate 必须是 WGS-84）。
    /// 仅替换经纬度，保留海拔 / 速度 / 精度 / 时间戳，并用原 id 重建，保证时间线、关联旅程不变。
    func updateTrackPoint(chunkID: UUID, pointIndex: Int, newCoordinate: CLLocationCoordinate2D) {
        guard let chunk = chunks.first(where: { $0.id == chunkID }) else { return }
        var pts = chunk.points
        guard pts.indices.contains(pointIndex) else { return }
        var point = pts[pointIndex]
        point.latitude = newCoordinate.latitude
        point.longitude = newCoordinate.longitude
        pts[pointIndex] = point
        let rebuilt = TrackChunk(id: chunk.id, points: pts, mode: chunk.mode, tripID: chunk.tripID)
        insertChunk(rebuilt)
    }

    /// 批量删除轨迹点。剩余点数不足 2 个时整段删除。
    func deleteTrackPoints(_ indicesByChunk: [UUID: Set<Int>]) {
        guard !indicesByChunk.isEmpty else { return }
        for (chunkID, indices) in indicesByChunk {
            guard let chunk = chunks.first(where: { $0.id == chunkID }) else { continue }
            let pts = chunk.points
            let remaining = pts.enumerated().filter { !indices.contains($0.offset) }.map { $0.element }
            if remaining.count < 2 {
                deleteChunk(id: chunkID)
            } else if remaining.count != pts.count {
                let rebuilt = TrackChunk(id: chunk.id, points: remaining, mode: chunk.mode, tripID: chunk.tripID)
                insertChunk(rebuilt)
            }
        }
    }

    // MARK: - Stay CRUD

    func upsertStay(_ stay: Stay, notify: Bool = true) {
        guard let db else { return }
        writeStayRow(stay, db: db)
        if let idx = stays.firstIndex(where: { $0.id == stay.id }) {
            stays[idx] = stay
        } else {
            stays.append(stay)
            if notify { stays.sort { $0.arrival > $1.arrival } }
        }
    }

    func insertStaysBatch(_ newStays: [Stay]) {
        guard let db, !newStays.isEmpty else { return }
        execute("BEGIN TRANSACTION;")
        for stay in newStays { writeStayRow(stay, db: db) }
        execute("COMMIT;")
        stays.append(contentsOf: newStays)
        stays.sort { $0.arrival > $1.arrival }
    }

    func updateStaysBatch(_ updated: [Stay]) {
        guard let db, !updated.isEmpty else { return }
        execute("BEGIN TRANSACTION;")
        for stay in updated { writeStayRow(stay, db: db) }
        execute("COMMIT;")
        var map = Dictionary(uniqueKeysWithValues: stays.map { ($0.id, $0) })
        for stay in updated { map[stay.id] = stay }
        stays = map.values.sorted { $0.arrival > $1.arrival }
    }

    func deleteStay(id: UUID) {
        guard let db else { return }
        if let existing = stays.first(where: { $0.id == id }), existing.isFromPhotos {
            DeletedPhotoVisits.remember(existing)
        }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM stays WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, id.uuidString)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        stays.removeAll { $0.id == id }
    }

    func deleteStays(ids: Set<UUID>) {
        guard let db, !ids.isEmpty else { return }
        for existing in stays where ids.contains(existing.id) && existing.isFromPhotos {
            DeletedPhotoVisits.remember(existing)
        }
        execute("BEGIN TRANSACTION;")
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM stays WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            for id in ids {
                sqlite3_reset(stmt)
                bindText(stmt, 1, id.uuidString)
                sqlite3_step(stmt)
            }
        }
        sqlite3_finalize(stmt)
        execute("COMMIT;")
        stays.removeAll { ids.contains($0.id) }
    }

    // MARK: - Trip CRUD

    func upsertTrip(_ trip: Trip) {
        guard let db else { return }
        let sql = """
        INSERT OR REPLACE INTO trips (id, title, start_date, end_date, notes, cover_emoji, activity_raw)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, trip.id.uuidString)
        bindText(stmt, 2, trip.title)
        sqlite3_bind_double(stmt, 3, trip.startDate.timeIntervalSince1970)
        if let end = trip.endDate {
            sqlite3_bind_double(stmt, 4, end.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        bindText(stmt, 5, trip.notes)
        bindText(stmt, 6, trip.coverEmoji)
        bindOptionalText(stmt, 7, trip.activityRaw)
        sqlite3_step(stmt)

        if let idx = trips.firstIndex(where: { $0.id == trip.id }) {
            trips[idx] = trip
        } else {
            trips.append(trip)
            trips.sort { $0.startDate > $1.startDate }
        }
    }

    func deleteTrip(id: UUID) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM trips WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, id.uuidString)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        trips.removeAll { $0.id == id }
    }

    func chunks(for trip: Trip) -> [TrackChunk] {
        if trip.isRecording {
            let direct = chunks.filter { $0.tripID == trip.id }
            if !direct.isEmpty { return direct }
        }
        let end = trip.endDate ?? Date()
        return chunks.filter { $0.endDate >= trip.startDate && $0.startDate <= end }
    }

    func stays(for trip: Trip) -> [Stay] {
        let end = trip.endDate ?? Date()
        return stays.filter { ($0.departure ?? Date()) >= trip.startDate && $0.arrival <= end }
            .sorted { $0.arrival < $1.arrival }
    }

    // MARK: - PrivacyZone CRUD

    func upsertPrivacyZone(_ zone: PrivacyZone) {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO privacy_zones (id, name, latitude, longitude, radius) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, zone.id.uuidString)
        bindText(stmt, 2, zone.name)
        sqlite3_bind_double(stmt, 3, zone.latitude)
        sqlite3_bind_double(stmt, 4, zone.longitude)
        sqlite3_bind_double(stmt, 5, zone.radius)
        sqlite3_step(stmt)

        if let idx = privacyZones.firstIndex(where: { $0.id == zone.id }) {
            privacyZones[idx] = zone
        } else {
            privacyZones.append(zone)
        }
    }

    func deletePrivacyZone(id: UUID) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM privacy_zones WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, id.uuidString)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        privacyZones.removeAll { $0.id == id }
    }

    func privacyZone(containing coord: CLLocationCoordinate2D) -> PrivacyZone? {
        privacyZones.first { $0.contains(coord) }
    }

    func isCoordinatePrivate(_ coord: CLLocationCoordinate2D) -> Bool {
        privacyZones.contains { $0.contains(coord) }
    }

    // MARK: - PlaceRule CRUD

    func upsertPlaceRule(_ rule: PlaceRule) {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO place_rules (id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, rule.id.uuidString)
        bindText(stmt, 2, rule.name)
        bindOptionalText(stmt, 3, rule.categoryRaw)
        sqlite3_bind_double(stmt, 4, rule.latitude)
        sqlite3_bind_double(stmt, 5, rule.longitude)
        sqlite3_bind_int(stmt, 6, rule.isActive ? 1 : 0)
        sqlite3_bind_double(stmt, 7, rule.radius)
        sqlite3_bind_int(stmt, 8, Int32(rule.minDwellMinutes))
        sqlite3_step(stmt)

        if let idx = placeRules.firstIndex(where: { $0.id == rule.id }) {
            placeRules[idx] = rule
        } else {
            placeRules.append(rule)
        }
        deduplicatePlaceRules(preferring: rule.id)
    }

    func deletePlaceRule(id: UUID) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM place_rules WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, id.uuidString)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        placeRules.removeAll { $0.id == id }
    }

    func placeRule(for stay: Stay) -> PlaceRule? {
        placeRules
            .filter { $0.location.distance(from: stay.location) <= $0.radius }
            .min { $0.location.distance(from: stay.location) < $1.location.distance(from: stay.location) }
    }

    func activePlaceRule(containing location: CLLocation) -> PlaceRule? {
        placeRules
            .filter { $0.isActive && $0.location.distance(from: location) <= $0.radius }
            .min { $0.location.distance(from: location) < $1.location.distance(from: location) }
    }

    func inactivePlaceRule(containing location: CLLocation) -> PlaceRule? {
        placeRules
            .filter { !$0.isActive && $0.location.distance(from: location) <= $0.radius }
            .min { $0.location.distance(from: location) < $1.location.distance(from: location) }
    }

    func visitCount(near coordinate: CLLocationCoordinate2D, radius: CLLocationDistance) -> Int {
        let lat0 = coordinate.latitude
        let lon0 = coordinate.longitude
        let latDeg = radius / 111_000.0
        let lonDeg = latDeg / max(0.2, cos(lat0 * .pi / 180.0))
        let rad = Double.pi / 180.0
        let cosLat0 = cos(lat0 * rad)
        var count = 0
        for stay in stays {
            if abs(stay.latitude - lat0) > latDeg || abs(stay.longitude - lon0) > lonDeg { continue }
            let dLat = (stay.latitude - lat0) * rad
            let dLon = (stay.longitude - lon0) * rad
            let a = sin(dLat * 0.5)
            let b = sin(dLon * 0.5)
            let h = a * a + cosLat0 * cos(stay.latitude * rad) * b * b
            if 12_742_000.0 * asin(min(1.0, sqrt(h))) <= radius {
                count += 1
            }
        }
        return count
    }

    func historicalDriftPoints(around coordinate: CLLocationCoordinate2D, searchRadius: CLLocationDistance = 600) -> [CLLocationCoordinate2D] {
        let center = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var coords: [CLLocationCoordinate2D] = []
        for stay in stays where stay.location.distance(from: center) <= searchRadius {
            coords.append(stay.coordinate)
        }
        return coords
    }

    func deleteAllData() {
        execute("DELETE FROM track_chunks;")
        execute("DELETE FROM stays;")
        execute("DELETE FROM trips;")
        execute("DELETE FROM privacy_zones;")
        execute("DELETE FROM place_rules;")
        DeletedPhotoVisits.clear()
        chunks = []
        stays = []
        trips = []
        privacyZones = []
        placeRules = []
    }

    // MARK: - Queries

    func chunks(on day: Date) -> [TrackChunk] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return chunks.filter { $0.endDate >= start && $0.startDate < end }
    }

    func stays(on day: Date) -> [Stay] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return stays.filter { stay in
            let dep = stay.departure ?? Date()
            return dep >= start && stay.arrival < end
        }.sorted { $0.arrival < $1.arrival }
    }

    var recordedDaysCount: Int {
        let cal = Calendar.current
        var days = Set<Date>()
        for stay in stays { days.insert(cal.startOfDay(for: stay.arrival)) }
        for chunk in chunks { days.insert(cal.startOfDay(for: chunk.startDate)) }
        return days.count
    }

    var totalDistance: Double {
        chunks.reduce(0) { $0 + $1.distance }
    }

    func applyKnownName(to stay: inout Stay) {
        if let rule = activePlaceRule(containing: stay.location) {
            stay.customName = rule.name
            if let raw = rule.categoryRaw {
                stay.categoryRaw = raw
                stay.isLandmark = (raw == "sight")
            }
            return
        }
        if inactivePlaceRule(containing: stay.location) != nil {
            return
        }
        // 兜底匹配未配置 PlaceRule 的历史自定义地点时，跳过已受 PlaceRule 管辖的地点，
        // 避免把某个已将活跃半径调小（如 40m）的地点在 100m 外又错误吸附回来。
        let fallbackRadius: CLLocationDistance = 80
        let named = stays.filter { candidate in
            guard candidate.customName != nil else { return false }
            return !placeRules.contains { rule in
                rule.location.distance(from: candidate.location) <= max(rule.radius, 80)
                    || rule.name == candidate.customName
            }
        }
        if let match = named.min(by: { $0.location.distance(from: stay.location) < $1.location.distance(from: stay.location) }),
           match.location.distance(from: stay.location) <= fallbackRadius {
            stay.customName = match.customName
            if let raw = match.categoryRaw, PlaceCategory.chosenRawValues.contains(raw) {
                stay.categoryRaw = raw
            }
        }
    }

    /// 删除自定义地点类型时，批量迁移或清除所有关联停留记录与地点规则的 categoryRaw
    func reassignCategory(from oldRaw: String, to newRaw: String?) {
        let updatedStays: [Stay] = stays.compactMap { stay in
            guard stay.categoryRaw == oldRaw else { return nil }
            var copy = stay
            copy.categoryRaw = newRaw
            copy.isLandmark = (newRaw == "sight" || newRaw == "MKPOICategoryLandmark")
            return copy
        }
        if !updatedStays.isEmpty {
            updateStaysBatch(updatedStays)
        }

        let affectedRules = placeRules.filter { $0.categoryRaw == oldRaw }
        for var rule in affectedRules {
            rule.categoryRaw = newRaw
            upsertPlaceRule(rule)
        }
    }

    func renameNearby(_ stay: Stay, to name: String?, categoryRaw: String?, updateCategory: Bool = true, note: String? = nil) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let radius: CLLocationDistance = placeRule(for: stay)?.radius ?? 80
        var changed: [Stay] = []
        for var other in stays where other.location.distance(from: stay.location) <= radius {
            other.customName = trimmed
            if updateCategory {
                other.categoryRaw = categoryRaw
                other.isLandmark = (categoryRaw == "sight")
            }
            if other.id == stay.id {
                other.note = trimmedNote
            }
            changed.append(other)
        }
        updateStaysBatch(changed)
        if var existingRule = placeRule(for: stay) {
            if let trimmed {
                existingRule.name = trimmed
            } else if let fallback = stay.placeName ?? stay.street ?? stay.city {
                existingRule.name = fallback
            }
            if updateCategory {
                existingRule.categoryRaw = categoryRaw
            }
            upsertPlaceRule(existingRule)
        }
    }

    /// 忽略/重置地点：移除该地点的自定义名称、自定义类型与 PlaceRule，恢复为当初自动识别的初始数据
    func resetPlaceToOriginal(_ stay: Stay, ruleID: UUID? = nil) {
        let matchedRule = ruleID.flatMap { id in placeRules.first(where: { $0.id == id }) } ?? placeRule(for: stay)
        let center = matchedRule?.location ?? stay.location
        let radius = max(matchedRule?.radius ?? 80, 80)

        // 删除该位置关联的所有 PlaceRule
        let rulesToDelete = placeRules.filter { rule in
            rule.id == ruleID || rule.id == matchedRule?.id || rule.location.distance(from: center) <= radius
        }
        for rule in rulesToDelete {
            deletePlaceRule(id: rule.id)
        }

        // 清除范围内所有停留记录的自定义名称与自定义类型，恢复当初识别的 placeName / street / city
        var changed: [Stay] = []
        for var other in stays where other.location.distance(from: center) <= radius {
            let needsReset = other.customName != nil || other.categoryRaw != nil || other.isLandmark
            guard needsReset else { continue }
            other.customName = nil
            other.categoryRaw = nil
            other.isLandmark = false
            changed.append(other)
        }
        updateStaysBatch(changed)
    }

    struct MergePlaceTarget: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let categoryRaw: String?
        let latitude: Double
        let longitude: Double
        let ruleID: UUID?
        let radius: CLLocationDistance
        let visitCount: Int
        let distanceMeters: Double

        var coordinate: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
    }

    /// 自动去重并合并完全相同的地点规则（同名且范围重叠/相邻）
    func deduplicatePlaceRules(preferring preferredID: UUID? = nil) {
        guard placeRules.count > 1 else { return }
        var visited = Set<UUID>()
        var toDelete = Set<UUID>()
        var updatedSurvivors: [PlaceRule] = []

        for rule in placeRules {
            if visited.contains(rule.id) { continue }
            let normName = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let group = placeRules.filter { other in
                if visited.contains(other.id) { return false }
                let otherName = other.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normName.isEmpty && normName == otherName else { return false }
                let dist = rule.location.distance(from: other.location)
                return dist <= max(rule.radius, other.radius, 120)
            }
            for item in group { visited.insert(item.id) }
            guard group.count > 1 else { continue }

            var survivor: PlaceRule
            if let preferredID, let pref = group.first(where: { $0.id == preferredID }) {
                survivor = pref
            } else {
                survivor = group.max { a, b in
                    let scoreA = (a.isActive ? 4 : 0) + (a.categoryRaw != nil ? 2 : 0) + (Int(a.radius) != 150 ? 1 : 0)
                    let scoreB = (b.isActive ? 4 : 0) + (b.categoryRaw != nil ? 2 : 0) + (Int(b.radius) != 150 ? 1 : 0)
                    return scoreA < scoreB
                } ?? group[0]
            }
            if survivor.categoryRaw == nil, let cat = group.first(where: { $0.categoryRaw != nil })?.categoryRaw {
                survivor.categoryRaw = cat
                updatedSurvivors.append(survivor)
            }
            for item in group where item.id != survivor.id {
                toDelete.insert(item.id)
            }
        }

        guard !toDelete.isEmpty else { return }
        for id in toDelete {
            deletePlaceRule(id: id)
        }
        for survivor in updatedSurvivors {
            writePlaceRuleDirect(survivor)
        }
    }

    private func writePlaceRuleDirect(_ rule: PlaceRule) {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO place_rules (id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, rule.id.uuidString)
        bindText(stmt, 2, rule.name)
        bindOptionalText(stmt, 3, rule.categoryRaw)
        sqlite3_bind_double(stmt, 4, rule.latitude)
        sqlite3_bind_double(stmt, 5, rule.longitude)
        sqlite3_bind_int(stmt, 6, rule.isActive ? 1 : 0)
        sqlite3_bind_double(stmt, 7, rule.radius)
        sqlite3_bind_int(stmt, 8, Int32(rule.minDwellMinutes))
        sqlite3_step(stmt)
        if let idx = placeRules.firstIndex(where: { $0.id == rule.id }) {
            placeRules[idx] = rule
        }
    }

    /// 手动将来源地点的规则与所有历史到访记录合并到目标地点
    func mergePlace(from sourceStay: Stay, sourceRuleID: UUID?, into target: MergePlaceTarget) {
        let sourceRule = sourceRuleID.flatMap { id in placeRules.first(where: { $0.id == id }) } ?? placeRule(for: sourceStay)
        let sourceCenter = sourceRule?.location ?? sourceStay.location
        let sourceRadius = max(sourceRule?.radius ?? 80, 80)

        let rulesToRemove = placeRules.filter { rule in
            guard rule.id != target.ruleID else { return false }
            return rule.id == sourceRuleID || rule.id == sourceRule?.id || rule.location.distance(from: sourceCenter) <= 35
        }
        for rule in rulesToRemove {
            deletePlaceRule(id: rule.id)
        }

        var changed: [Stay] = []
        for var other in stays where other.id == sourceStay.id || other.location.distance(from: sourceCenter) <= sourceRadius {
            other.customName = target.name
            other.latitude = target.latitude
            other.longitude = target.longitude
            if let cat = target.categoryRaw {
                other.categoryRaw = cat
                other.isLandmark = (cat == "sight")
            }
            changed.append(other)
        }
        updateStaysBatch(changed)
        deduplicatePlaceRules(preferring: target.ruleID)
    }

    // MARK: - SQLite Helpers

    private func writeStayRow(_ stay: Stay, db: OpaquePointer) {
        let sql = """
        INSERT OR REPLACE INTO stays
        (id, arrival, departure, latitude, longitude, sample_count, place_name, category_raw,
         street, city, region, country, country_code, is_landmark, tag_state_raw,
         custom_name, note, source_raw, time_zone_id, mood_raw)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, stay.id.uuidString)
        sqlite3_bind_double(stmt, 2, stay.arrival.timeIntervalSince1970)
        if let dep = stay.departure {
            sqlite3_bind_double(stmt, 3, dep.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_double(stmt, 4, stay.latitude)
        sqlite3_bind_double(stmt, 5, stay.longitude)
        sqlite3_bind_int(stmt, 6, Int32(stay.sampleCount))
        bindOptionalText(stmt, 7, stay.placeName)
        bindOptionalText(stmt, 8, stay.categoryRaw)
        bindOptionalText(stmt, 9, stay.street)
        bindOptionalText(stmt, 10, stay.city)
        bindOptionalText(stmt, 11, stay.region)
        bindOptionalText(stmt, 12, stay.country)
        bindOptionalText(stmt, 13, stay.countryCode)
        sqlite3_bind_int(stmt, 14, stay.isLandmark ? 1 : 0)
        sqlite3_bind_int(stmt, 15, Int32(stay.tagStateRaw))
        bindOptionalText(stmt, 16, stay.customName)
        bindOptionalText(stmt, 17, stay.note)
        bindOptionalText(stmt, 18, stay.sourceRaw)
        bindOptionalText(stmt, 19, stay.timeZoneID)
        bindOptionalText(stmt, 20, stay.moodRaw)
        sqlite3_step(stmt)
    }

    private func fetchAllChunksFromDB() -> [TrackChunk] {
        guard let db else { return [] }
        var result: [TrackChunk] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, points_data FROM track_chunks ORDER BY start_date ASC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let startDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let endDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let distance = sqlite3_column_double(stmt, 3)
            let pointCount = Int(sqlite3_column_int(stmt, 4))
            let minLat = sqlite3_column_double(stmt, 5)
            let maxLat = sqlite3_column_double(stmt, 6)
            let minLon = sqlite3_column_double(stmt, 7)
            let maxLon = sqlite3_column_double(stmt, 8)
            let modeRaw = columnText(stmt, 9) ?? MovementMode.unknown.rawValue
            let tripID = columnText(stmt, 10).flatMap(UUID.init)
            let bytes = sqlite3_column_blob(stmt, 11)
            let length = Int(sqlite3_column_bytes(stmt, 11))
            let data = bytes.map { Data(bytes: $0, count: length) } ?? Data()

            result.append(TrackChunk(
                id: id,
                startDate: startDate,
                endDate: endDate,
                distance: distance,
                pointCount: pointCount,
                minLatitude: minLat,
                maxLatitude: maxLat,
                minLongitude: minLon,
                maxLongitude: maxLon,
                modeRaw: modeRaw,
                tripID: tripID,
                pointsData: data
            ))
        }
        return result
    }

    private func fetchAllStaysFromDB() -> [Stay] {
        guard let db else { return [] }
        var result: [Stay] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, arrival, departure, latitude, longitude, sample_count, place_name, category_raw,
               street, city, region, country, country_code, is_landmark, tag_state_raw,
               custom_name, note, source_raw, time_zone_id, mood_raw
        FROM stays ORDER BY arrival DESC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let arrival = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let departure: Date? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let lat = sqlite3_column_double(stmt, 3)
            let lon = sqlite3_column_double(stmt, 4)
            let sampleCount = Int(sqlite3_column_int(stmt, 5))

            var stay = Stay(
                id: id,
                arrival: arrival,
                departure: departure,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                sampleCount: sampleCount
            )
            stay.placeName = columnText(stmt, 6)
            stay.categoryRaw = columnText(stmt, 7)
            stay.street = columnText(stmt, 8)
            stay.city = columnText(stmt, 9)
            stay.region = columnText(stmt, 10)
            stay.country = columnText(stmt, 11)
            stay.countryCode = columnText(stmt, 12)
            stay.isLandmark = sqlite3_column_int(stmt, 13) != 0
            stay.tagStateRaw = Int(sqlite3_column_int(stmt, 14))
            stay.customName = columnText(stmt, 15)
            stay.note = columnText(stmt, 16)
            stay.sourceRaw = columnText(stmt, 17)
            stay.timeZoneID = columnText(stmt, 18)
            stay.moodRaw = columnText(stmt, 19)
            result.append(stay)
        }
        return result
    }

    private func fetchAllTripsFromDB() -> [Trip] {
        guard let db else { return [] }
        var result: [Trip] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, title, start_date, end_date, notes, cover_emoji, activity_raw FROM trips ORDER BY start_date DESC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let title = columnText(stmt, 1) ?? "未命名旅程"
            let startDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let endDate: Date? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let notes = columnText(stmt, 4) ?? ""
            let emoji = columnText(stmt, 5) ?? "🧭"
            let activityRaw = columnText(stmt, 6)
            result.append(Trip(id: id, title: title, startDate: startDate, endDate: endDate, notes: notes, coverEmoji: emoji, activityRaw: activityRaw))
        }
        return result
    }

    private func fetchAllPrivacyZonesFromDB() -> [PrivacyZone] {
        guard let db else { return [] }
        var result: [PrivacyZone] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, latitude, longitude, radius FROM privacy_zones;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let name = columnText(stmt, 1) ?? "隐私区域"
            let lat = sqlite3_column_double(stmt, 2)
            let lon = sqlite3_column_double(stmt, 3)
            let radius = sqlite3_column_double(stmt, 4)
            result.append(PrivacyZone(id: id, name: name, latitude: lat, longitude: lon, radius: radius))
        }
        return result
    }

    private func fetchAllPlaceRulesFromDB() -> [PlaceRule] {
        guard let db else { return [] }
        var result: [PlaceRule] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes FROM place_rules;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let name = columnText(stmt, 1) ?? "常用地点"
            let catRaw = columnText(stmt, 2)
            let lat = sqlite3_column_double(stmt, 3)
            let lon = sqlite3_column_double(stmt, 4)
            let isActive = sqlite3_column_int(stmt, 5) != 0
            let radius = sqlite3_column_double(stmt, 6)
            let minDwell = Int(sqlite3_column_int(stmt, 7))
            result.append(PlaceRule(id: id, name: name, categoryRaw: catRaw, latitude: lat, longitude: lon, isActive: isActive, radius: radius, minDwellMinutes: minDwell))
        }
        return result
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr)
    }
}
