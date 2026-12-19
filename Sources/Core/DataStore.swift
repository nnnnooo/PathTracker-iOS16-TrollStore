import Foundation
import SQLite3
import CoreLocation

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 从 SQLite 读 REAL 列并保证有限值。
/// 脏库里的 NaN / ±Infinity 会一路传到 `Int(Double)`（Swift 运行时陷阱 SIGTRAP）
/// 和 `CLLocationCoordinate2D`（MapKit 断言），所以必须在读库出口就归零。
private func columnFiniteDouble(_ stmt: OpaquePointer?, _ idx: Int32) -> Double {
    let value = sqlite3_column_double(stmt, idx)
    return value.isFinite ? value : 0
}

@MainActor
final class DataStore: ObservableObject {
    @Published private(set) var chunks: [TrackChunk] = [] {
        didSet {
            cachedDayChunks.removeAll(keepingCapacity: true)
            chunksRevision &+= 1
        }
    }
    @Published private(set) var stays: [Stay] = [] {
        didSet {
            cachedDayStays.removeAll(keepingCapacity: true)
            placesRevision &+= 1
        }
    }
    @Published private(set) var trips: [Trip] = [] {
        didSet { tripsRevision &+= 1 }
    }

    /// `trips` 的变更计数。故意不加 @Published：它只和 `trips` 一起变，
    /// 视图已因 `trips` 自身发布而重算，再发布一次只会让 objectWillChange 多发一遍。
    /// 供 TripsView 把 `.task(id:)` 的签名从「遍历全部 trips 哈希」降为 O(1)。
    private(set) var tripsRevision: Int = 0
    /// `chunks` 的变更计数（用法同 `tripsRevision`）：停留详情页用它判断「当天的交通段变了，照片归属要重算」。
    private(set) var chunksRevision: Int = 0

    /// `replaceChunk` 拆分留下的「原切片 ID → 拆分后的新切片 ID」。
    /// 异步出行方式分类会把一个切片拆成多段并全部换成新 ID；只认原 ID 的视图会把仍在的行程误判成已删除。
    /// 只在内存里维护：需要追溯旧 ID 的只有本次运行期间已经打开的视图，重启后不存在这种场景。
    private var chunkSuccessors: [UUID: [UUID]] = [:]
    /// `chunkSuccessors` 的写入顺序，用来在条目过多时淘汰最早的映射。
    private var chunkSuccessorOrder: [UUID] = []

    private var cachedDayChunks: [Date: [TrackChunk]] = [:]
    private var cachedDayStays: [Date: [Stay]] = [:]
    @Published private(set) var privacyZones: [PrivacyZone] = []
    @Published private(set) var placeRules: [PlaceRule] = [] {
        didSet { placesRevision &+= 1 }
    }
    @Published private(set) var placesRevision: Int = 0

    private var db: OpaquePointer?
    let dbURL: URL
    /// 备份恢复 / 合并会连续写多张表并重载内存。同一时刻只允许一个这样的流程，
    /// 否则两个流程会互相覆盖内存快照，甚至在同一个数据库连接上交错开启事务。
    private var isBackupMutationInProgress = false

    init() {
        // ⚠️ 不能用 `first!`：这是全 App 的启动单点，沙盒在极端场景（磁盘完全满 / 容器异常）下
        // `urls(for:)` 会返回空数组，强制解包直接 `Fatal error` —— 启动即崩，且崩在 DataStore 初始化，
        // 早于任何日志与 CrashBlackbox，连崩溃记录都不会留下。降级到临时目录虽然库位置不持久，
        // 但 App 至少能启动，用户可以把数据导出出来。
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.dbURL = support.appendingPathComponent("waytrace16.sqlite")
        openDatabase()
        excludeDatabaseFromBackup()
        createTables()
        reloadAll()
    }

    /// 轨迹库是完整位置历史，不应进入 iCloud / iTunes 备份。
    /// App 自带导出与自动快照，不依赖系统备份恢复。
    ///
    /// ⚠️ 必须排除**目录**，不能只排除 `waytrace16.sqlite` / `-wal` / `-shm` 三个文件：
    /// WAL / SHM 在第一次写入时才创建，正常关闭时还会被 SQLite 删掉、下次启动重建；
    /// 文件级标记只对「设标记那一刻已经存在的文件」有效，文件不存在时 `try?` 直接吞掉失败，
    /// 于是最近写入的轨迹照样被系统备份带走。目录级标记对之后重建的文件同样生效。
    private func excludeDatabaseFromBackup() {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = dbURL.deletingLastPathComponent()
        try? dir.setResourceValues(values)
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func openDatabase() {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        if sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK {
            execute("PRAGMA busy_timeout=5000;")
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
            source_raw TEXT,
            points_data BLOB NOT NULL
        );
        """)
        // Safe migration for existing MVP databases
        execute("ALTER TABLE track_chunks ADD COLUMN trip_id TEXT;")
        execute("ALTER TABLE track_chunks ADD COLUMN source_raw TEXT;")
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
            mood_raw TEXT,
            district TEXT,
            is_user_labeled INTEGER NOT NULL DEFAULT 0
        );
        """)
        execute("ALTER TABLE stays ADD COLUMN mood_raw TEXT;")
        execute("ALTER TABLE stays ADD COLUMN district TEXT;")
        execute("ALTER TABLE stays ADD COLUMN is_user_labeled INTEGER NOT NULL DEFAULT 0;")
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

    @discardableResult
    private func execute(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    /// 在 SQLite 写事务（BEGIN IMMEDIATE）内原子执行批量写操作；任何步骤失败自动 ROLLBACK，避免半截写入或挂起事务导致后续写库失败。
    @discardableResult
    private func runTransaction(_ body: (OpaquePointer) -> Bool) -> Bool {
        guard let db else { return false }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        let ok = body(db)
        if ok, sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
            return true
        }
        sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        return false
    }

    /// 合并恢复时「本机进行中停留 → 备份中同地点的未结束停留」的处理结果。
    /// 候选停留故意不提前入库：接续事务失败时它仍不存在，下次合并可以重新识别并重试。
    private struct StayContinuationResult {
        let continuedStayID: UUID?
        let remainingBackupOpenStays: [Stay]
        let failed: Bool
    }

    /// 判断备份中的未结束停留能否与本机进行中的停留接续。
    private func canContinueStay(_ localOpen: Stay, _ backupOpen: Stay) -> Bool {
        let sameRule: Bool = {
            if let r1 = placeRule(for: localOpen), let r2 = placeRule(for: backupOpen) {
                return r1.id == r2.id
            }
            return false
        }()
        let sameName = PlaceMatch.sameName(localOpen, backupOpen)
        let dist = localOpen.location.distance(from: backupOpen.location)
        let gap = localOpen.arrival.timeIntervalSince(backupOpen.departure ?? backupOpen.arrival)
        // 同名也必须受距离约束，否则两个同名但相距很远的地点会被当成同一地点接续。
        return (sameRule || (sameName && dist <= PlaceMatch.mergeSameNameRadius) || dist <= 120)
            && abs(gap) <= 15 * 60
    }

    /// 在同一个 SQLite 事务内完成「删除本机 open + 写入接续记录 + 清理漂移轨迹」。
    /// 任一步失败都会 ROLLBACK；只有 COMMIT 成功后才一次性更新内存。
    /// 接续不是用户删除，因此绝不能调用 `DeletedPhotoVisits.remember`。
    private func commitStayContinuation(
        localID: UUID,
        merged: Stay,
        jitterChunkIDs: Set<UUID>
    ) -> Bool {
        guard localID != merged.id else { return false }
        // 候选必须仍然不存在。并发写入已让同一 ID 落地时宁可放弃接续，也不覆盖已有记录。
        guard !stays.contains(where: { $0.id == merged.id }) else { return false }

        let committed = runTransaction { db in
            // 候选必须仍然不存在。不能只查内存：数据库与内存若因旧版本的部分写入而分叉，
            // `writeStayRow` 的 INSERT OR REPLACE 会静默覆盖库里已有的记录。
            var existsStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT 1 FROM stays WHERE id = ? LIMIT 1;", -1, &existsStmt, nil) == SQLITE_OK else {
                return false
            }
            bindText(existsStmt, 1, merged.id.uuidString)
            let existsResult = sqlite3_step(existsStmt)
            sqlite3_finalize(existsStmt)
            // 只有 SQLITE_DONE 能证明「确实没有这条记录」。
            // BUSY / IOERR 等错误也必须失败，否则后面的 INSERT OR REPLACE 可能覆盖已有记录。
            guard existsResult == SQLITE_DONE else { return false }

            var stayStmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "DELETE FROM stays WHERE id = ? AND departure IS NULL;",
                -1,
                &stayStmt,
                nil
            ) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stayStmt) }
            bindText(stayStmt, 1, localID.uuidString)
            // 等待期间本机停留可能已被定位引擎闭合或删除；此时必须整步回滚。
            guard sqlite3_step(stayStmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }

            guard writeStayRow(merged, db: db) else { return false }

            guard !jitterChunkIDs.isEmpty else { return true }
            var chunkStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM track_chunks WHERE id = ?;", -1, &chunkStmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(chunkStmt) }
            for id in jitterChunkIDs {
                sqlite3_reset(chunkStmt)
                bindText(chunkStmt, 1, id.uuidString)
                guard sqlite3_step(chunkStmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }
            }
            return true
        }
        guard committed else { return false }

        var nextStays = stays
        nextStays.removeAll { $0.id == localID }
        nextStays.append(merged)
        stays = nextStays.sorted { $0.arrival > $1.arrival }
        if !jitterChunkIDs.isEmpty {
            chunks.removeAll { jitterChunkIDs.contains($0.id) }
        }
        return true
    }

    /// 从所有备份 open 候选里选出第一个真正匹配的记录并原子接续。
    /// 失败时本机 open、候选和漂移轨迹都保持事务前状态。
    private func resolveStayContinuation(
        backupOpenStays: [Stay],
        existingStayIDs: Set<UUID>,
        existingChunkIDs: Set<UUID>
    ) -> StayContinuationResult {
        let candidates = backupOpenStays.sorted {
            if $0.arrival != $1.arrival { return $0.arrival > $1.arrival }
            return $0.id.uuidString < $1.id.uuidString
        }
        guard let localOpen = stays
            .filter({ $0.departure == nil && existingStayIDs.contains($0.id) })
            .max(by: {
                if $0.arrival != $1.arrival { return $0.arrival < $1.arrival }
                return $0.id.uuidString < $1.id.uuidString
            }) else {
            return StayContinuationResult(continuedStayID: nil, remainingBackupOpenStays: candidates, failed: false)
        }
        guard let backupOpen = candidates.first(where: { canContinueStay(localOpen, $0) }) else {
            return StayContinuationResult(continuedStayID: nil, remainingBackupOpenStays: candidates, failed: false)
        }

        let closedAt = backupOpen.departure ?? localOpen.arrival
        var merged = backupOpen
        merged.arrival = min(backupOpen.arrival, localOpen.arrival)
        merged.departure = nil
        // 夹在两段同一地点之间的极短（<100m）开机漂移轨迹也放进同一个事务。
        let jitterChunkIDs = Set(chunks.filter {
            existingChunkIDs.contains($0.id)
                && $0.distance < 100
                && $0.startDate >= closedAt.addingTimeInterval(-120)
                && $0.endDate <= localOpen.arrival.addingTimeInterval(180)
        }.map(\.id))
        let remaining = candidates.filter { $0.id != backupOpen.id }
        guard commitStayContinuation(localID: localOpen.id, merged: merged, jitterChunkIDs: jitterChunkIDs) else {
            return StayContinuationResult(continuedStayID: nil, remainingBackupOpenStays: remaining, failed: true)
        }
        return StayContinuationResult(continuedStayID: backupOpen.id, remainingBackupOpenStays: remaining, failed: false)
    }

    /// 是否已完成首次冷启动加载。仅首次加载时，sanitize 逻辑在真正删改数据前会先留一份自动快照。
    private var hasPerformedInitialReload = false

    /// - Parameter protectSanitize: 本次重载是否由「恢复备份」触发。
    ///   恢复备份时 `isInitialLaunch` 必然为 false，于是 `sanitizeOverlappingStays` 会在**没有任何快照**的
    ///   情况下批量删改刚从备份恢复出来的停留；而 `performRestoreBackup` 事先建的那份
    ///   `.beforeRestore` 快照是「替换前的旧库」，不是恢复后的状态，删错了无从回退。
    func reloadAll(protectSanitize: Bool = false) {
        let isInitialLaunch = !hasPerformedInitialReload
        hasPerformedInitialReload = true
        invalidateChunkSuccessors()
        self.chunks = fetchAllChunksFromDB()
        sanitizeCorruptedChunks()
        self.stays = fetchAllStaysFromDB()
        sanitizeOverlappingStays(protectWithAutoBackup: isInitialLaunch || protectSanitize)
        enforceSingleOpenStay()
        self.trips = fetchAllTripsFromDB()
        self.privacyZones = fetchAllPrivacyZonesFromDB()
        self.placeRules = fetchAllPlaceRulesFromDB()
        deduplicatePlaceRules()
        backfillMissingCategoriesFromActivePlaceRules()
    }

    /// 保证同一时刻只有一条"进行中"的停留。
    ///
    /// 多条未结束停留并存时（例如此前有一条还在进行，又手动把另一条改成"还在这里"），
    /// 只保留到达时间最晚的那条，其余的在下一条的到达时间处结束 —— 时间线上不会再出现两个"现在"。
    @discardableResult
    func enforceSingleOpenStay() -> Bool {
        let open = stays.filter { $0.departure == nil }.sorted { $0.arrival < $1.arrival }
        guard open.count > 1 else { return false }
        var updated: [Stay] = []
        for (index, var stale) in open.dropLast().enumerated() {
            stale.departure = max(open[index + 1].arrival, stale.arrival)
            updated.append(stale)
        }
        return updateStaysBatch(updated)
    }

    /// 将「活跃地点规则」已配置的地点类型（如家/公司/学校）自动补全到其半径内仍为「无类型」的历史停留记录，
    /// 不覆盖任何已有分类的记录，也不覆盖已有手动改名。
    private func backfillMissingCategoriesFromActivePlaceRules() {
        let activeRulesWithCategory = placeRules.filter {
            $0.isActive && ($0.categoryRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }
        guard !activeRulesWithCategory.isEmpty, !stays.isEmpty else { return }

        var updates: [Stay] = []
        for stay in stays where stay.categoryRaw == nil && !stay.isLandmark {
            var matchedRule: PlaceRule?
            var bestDist = CLLocationDistance.greatestFiniteMagnitude
            for rule in activeRulesWithCategory {
                let latDeg = rule.radius / 111_000.0
                let lonDeg = latDeg / max(0.2, cos(rule.latitude * .pi / 180.0))
                if abs(stay.latitude - rule.latitude) > latDeg || abs(stay.longitude - rule.longitude) > lonDeg {
                    continue
                }
                let d = rule.location.distance(from: stay.location)
                if d <= rule.radius && d < bestDist {
                    bestDist = d
                    matchedRule = rule
                }
            }
            guard let rule = matchedRule, let catRaw = rule.categoryRaw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
                continue
            }
            var copy = stay
            copy.categoryRaw = catRaw
            copy.isLandmark = (catRaw == "sight" || catRaw == "MKPOICategoryLandmark")
            if copy.customName == nil {
                copy.customName = rule.name
            }
            updates.append(copy)
        }
        if !updates.isEmpty {
            updateStaysBatch(updates)
        }
    }

    /// 修复历史遗留的时间倒挂异常轨迹切片（endDate < startDate，导致用时显示 1 分钟、均速 0.0 km/h 且拆出多条碎片）。
    /// 只做「按时间戳重排轨迹点并原地重建切片」的修复，绝不删除任何轨迹数据（距离/点数/包围盒随之重新计算）。
    private func sanitizeCorruptedChunks() {
        let badIDs = chunks.compactMap { chunk -> UUID? in
            chunk.endDate < chunk.startDate ? chunk.id : nil
        }
        guard !badIDs.isEmpty else { return }
        for id in badIDs {
            guard let chunk = chunks.first(where: { $0.id == id }) else { continue }
            let sorted = chunk.points.sorted { $0.timestamp < $1.timestamp }
            guard sorted.count >= 2 else { continue }
            insertChunk(TrackChunk(id: chunk.id, points: sorted, mode: chunk.mode, tripID: chunk.tripID, sourceRaw: chunk.sourceRaw))
        }
    }

    /// 自动清理与截断时间区间重叠的停留记录（如 16:40-16:44 嵌套在 16:12-20:10 内），保证同一时刻只位于一个地点
    func sanitizeOverlappingStays(around targetDate: Date? = nil, protectWithAutoBackup: Bool = false) {
        guard stays.count > 1 else { return }
        let candidateStays: [Stay]
        if let targetDate {
            let minDate = targetDate.addingTimeInterval(-2 * 86_400)
            let maxDate = targetDate.addingTimeInterval(2 * 86_400)
            candidateStays = stays.filter { ($0.departure ?? $0.arrival) >= minDate && $0.arrival <= maxDate }
        } else {
            candidateStays = stays
        }
        guard candidateStays.count > 1 else { return }
        let ordered = candidateStays.sorted {
            if $0.arrival != $1.arrival { return $0.arrival < $1.arrival }
            return $0.duration > $1.duration
        }
        var kept: [Stay] = []
        kept.reserveCapacity(ordered.count)
        var toDelete = Set<UUID>()
        var toUpdate: [UUID: Stay] = [:]

        /// 删除重叠停留前，把被删记录上的用户手写备注、心情、自定义名称与类型无损吸纳到保留记录上
        func absorbUserMetadata(from loser: Stay, into winner: inout Stay) -> Bool {
            var mutated = false
            if let loserNote = loser.note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let existing = winner.note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                if existing == nil {
                    winner.note = loserNote
                    mutated = true
                } else if let existing, !existing.contains(loserNote) {
                    winner.note = existing + "\n" + loserNote
                    mutated = true
                }
            }
            if winner.moodRaw == nil, let mood = loser.moodRaw {
                winner.moodRaw = mood
                mutated = true
            }
            if winner.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty == nil,
               let name = loser.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                winner.customName = name
                winner.isUserLabeled = true
                mutated = true
            }
            if winner.categoryRaw == nil, let cat = loser.categoryRaw {
                winner.categoryRaw = cat
                winner.isLandmark = winner.isLandmark || loser.isLandmark
                if loser.isUserLabeled { winner.isUserLabeled = true }
                mutated = true
            }
            return mutated
        }

        for var cur in ordered {
            if let dep = cur.departure, dep < cur.arrival {
                cur.departure = cur.arrival.addingTimeInterval(60)
                toUpdate[cur.id] = cur
            }
            guard var prev = kept.last else {
                kept.append(cur)
                continue
            }
            // 手动补录的停留是用户显式写进去的，绝不能被「重叠清理」静默删掉。
            // 补录的时间常常正好落在当天已有的 GPS 停留区间里（用户就是去那儿待过），
            // 旧逻辑会把「被完全包含的短停留」直接 toDelete —— 表现就是「点了添加，什么都没发生」。
            // 这里两条都保留，宁可时间线上一段时间重叠，也不能丢用户手写的数据。
            if cur.isManual || prev.isManual {
                kept.append(cur)
                continue
            }
            let prevEnd = prev.departure ?? Date.distantFuture
            let curEnd = cur.departure ?? Date.distantFuture

            if cur.arrival < prevEnd {
                // 特殊保护：两条均未闭合（departure == nil）时，绝不能用较早的旧幽灵停留删掉更新的活跃 openStay
                if prev.departure == nil && cur.departure == nil {
                    if cur.arrival.timeIntervalSince(prev.arrival) >= 60 {
                        prev.departure = cur.arrival
                        kept[kept.count - 1] = prev
                        toUpdate[prev.id] = prev
                        kept.append(cur)
                    } else if cur.isFromPhotos && !prev.isFromPhotos {
                        if absorbUserMetadata(from: cur, into: &prev) {
                            kept[kept.count - 1] = prev
                            toUpdate[prev.id] = prev
                        }
                        toDelete.insert(cur.id)
                    } else {
                        if absorbUserMetadata(from: prev, into: &cur) {
                            toUpdate[cur.id] = cur
                        }
                        toDelete.insert(prev.id)
                        kept[kept.count - 1] = cur
                    }
                    continue
                }
                // 情况 1：cur 完全被 prev 包裹（例如长停留中间插进一条几分钟的漂移/照片停留）
                if curEnd <= prevEnd {
                    if cur.isFromPhotos && !prev.isFromPhotos {
                        if absorbUserMetadata(from: cur, into: &prev) {
                            kept[kept.count - 1] = prev
                            toUpdate[prev.id] = prev
                        }
                        toDelete.insert(cur.id)
                        continue
                    } else if prev.isFromPhotos && !cur.isFromPhotos && prev.departure != nil {
                        if cur.arrival.timeIntervalSince(prev.arrival) >= 60 {
                            prev.departure = cur.arrival
                            kept[kept.count - 1] = prev
                            toUpdate[prev.id] = prev
                            kept.append(cur)
                        } else if prevEnd.timeIntervalSince(curEnd) >= 120 {
                            // 相册长停留与真实短停留起点相同但结束更晚：只把相册停留起点后移到短停留结束处，绝不整条删除长停留
                            prev.arrival = curEnd
                            toUpdate[prev.id] = prev
                            kept[kept.count - 1] = cur
                            kept.append(prev)
                        } else {
                            if absorbUserMetadata(from: prev, into: &cur) {
                                toUpdate[cur.id] = cur
                            }
                            toDelete.insert(prev.id)
                            kept.removeLast()
                            kept.append(cur)
                        }
                        continue
                    } else {
                        // 均来自同源时丢弃被完全包含的短停留，但完整保留其备注/心情/自定义名称
                        if absorbUserMetadata(from: cur, into: &prev) {
                            kept[kept.count - 1] = prev
                            toUpdate[prev.id] = prev
                        }
                        toDelete.insert(cur.id)
                        continue
                    }
                } else {
                    // 情况 2：部分重叠，截断前一条停留的离开时间到后一条到达时间
                    if cur.arrival.timeIntervalSince(prev.arrival) >= 60 {
                        prev.departure = cur.arrival
                        kept[kept.count - 1] = prev
                        toUpdate[prev.id] = prev
                        kept.append(cur)
                    } else if cur.isFromPhotos && !prev.isFromPhotos {
                        // 绝不用相册停留覆盖几乎同时开始的真实定位停留：若相册停留尾部超出 >=2 分钟则后移其起点，否则丢弃相册停留
                        if curEnd.timeIntervalSince(prevEnd) >= 120 && prev.departure != nil {
                            cur.arrival = prevEnd
                            toUpdate[cur.id] = cur
                            kept.append(cur)
                        } else {
                            if absorbUserMetadata(from: cur, into: &prev) {
                                kept[kept.count - 1] = prev
                                toUpdate[prev.id] = prev
                            }
                            toDelete.insert(cur.id)
                        }
                    } else {
                        // 两条几乎同时开始，保留持续更久的那条并吸纳被删记录的用户元数据
                        if absorbUserMetadata(from: prev, into: &cur) {
                            toUpdate[cur.id] = cur
                        }
                        toDelete.insert(prev.id)
                        kept[kept.count - 1] = cur
                    }
                }
            } else {
                kept.append(cur)
            }
        }

        if protectWithAutoBackup, !toUpdate.isEmpty || !toDelete.isEmpty {
            // 冷启动 sanitize 会在无备份的情况下删改用户数据；首次真正发生变更前先留一份可回退快照。
            createAutoBackup(reason: .beforeBatchDelete, skipIfEmpty: true)
        }
        if !toUpdate.isEmpty {
            // ⚠️ 更新失败时必须整步放弃：接着删下去会让内存（已按 sanitize 结果重排）与库
            // （仍是旧记录）分叉，之后的写库会把分叉固化进磁盘。
            guard updateStaysBatch(Array(toUpdate.values)) else { return }
        }
        if !toDelete.isEmpty {
            guard deleteStays(ids: toDelete, createAutoBackup: false) else { return }
        }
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

    @discardableResult
    private func writeBackupStateBlob(key: String, data: Data) -> Bool {
        guard let db else { return false }
        let sql = "INSERT OR REPLACE INTO app_backup_state (key, payload) VALUES (?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        _ = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
        return sqlite3_step(stmt) == SQLITE_DONE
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
        let ud = UserDefaults.standard
        let visitRuleModes = ["stayOnly", "battery", "balanced", "precise", "continuous", "imported"]
        var visitRulesMap: [String: Int] = [:]
        for mode in visitRuleModes {
            visitRulesMap[mode] = VisitRule.minutes(forModeRaw: mode)
        }
        runTransaction { _ in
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
            if let antiDriftData = try? encoder.encode(AntiDriftConfig.load()) {
                writeBackupStateBlob(key: "anti_drift_config", data: antiDriftData)
            }
            if let visitRulesData = try? encoder.encode(visitRulesMap) {
                writeBackupStateBlob(key: "visit_rules", data: visitRulesData)
            }
            let deletedPhotoRows = DeletedPhotoVisits.exportRawRows()
            if !deletedPhotoRows.isEmpty, let deletedPhotoData = try? encoder.encode(deletedPhotoRows) {
                writeBackupStateBlob(key: "deleted_photo_visits", data: deletedPhotoData)
            }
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
            return true
        }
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
            if merge {
                VisaStore.shared.mergeFromBackup(visas)
            } else {
                VisaStore.shared.replaceAll(visas)
            }
            if !visas.isEmpty { summary.append("\(visas.count) 张签证/护照") }
        }
        if let data = readBackupStateBlob(key: "border_overrides", from: targetDB),
           let overrides = try? decoder.decode(BorderStampOverridePayload.self, from: data) {
            if merge {
                BorderStampOverrides.merge(overrides)
            } else {
                BorderStampOverrides.save(overrides)
            }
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
            MustSeeUserStore.shared.restoreFromBackup(mustSee, merge: merge)
            summary.append("此生必去记录")
        }
        if let data = readBackupStateBlob(key: "blind_box", from: targetDB),
           let passes = try? decoder.decode([BoardingPass].self, from: data) {
            if merge {
                BlindBoxStore.shared.mergeFromBackup(passes)
            } else {
                BlindBoxStore.shared.replaceAll(passes)
            }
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
        if let data = readBackupStateBlob(key: "anti_drift_config", from: targetDB),
           let antiDrift = try? decoder.decode(AntiDriftConfig.self, from: data) {
            antiDrift.save()
        }
        if let data = readBackupStateBlob(key: "visit_rules", from: targetDB),
           let rulesMap = try? decoder.decode([String: Int].self, from: data) {
            for (mode, mins) in rulesMap {
                VisitRule.setMinutes(mins, forModeRaw: mode)
            }
        }
        if let data = readBackupStateBlob(key: "deleted_photo_visits", from: targetDB),
           let rows = try? decoder.decode([[Double]].self, from: data) {
            DeletedPhotoVisits.restoreRawRows(rows, merge: merge)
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

    struct BackupScope: OptionSet, Sendable, Equatable {
        let rawValue: Int

        static let tracks            = BackupScope(rawValue: 1 << 0)
        static let stays             = BackupScope(rawValue: 1 << 1)
        static let trips             = BackupScope(rawValue: 1 << 2)
        static let chinaRegions      = BackupScope(rawValue: 1 << 3)
        static let placesAndPrivacy  = BackupScope(rawValue: 1 << 4)
        static let passportAndExtras = BackupScope(rawValue: 1 << 5)

        static let all: BackupScope = [.tracks, .stays, .trips, .chinaRegions, .placesAndPrivacy, .passportAndExtras]
        static let core: BackupScope = [.tracks, .stays, .trips]

        var hasTimeFilteredData: Bool {
            contains(.tracks) || contains(.stays) || contains(.trips)
        }

        var shortLabel: String {
            if self == .all { return "完整" }
            var parts: [String] = []
            if contains(.tracks) { parts.append("轨迹") }
            if contains(.stays) { parts.append("停留") }
            if contains(.trips) { parts.append("旅程") }
            if contains(.chinaRegions) { parts.append("省市县") }
            if contains(.placesAndPrivacy) { parts.append("地点规则") }
            if contains(.passportAndExtras) { parts.append("护照与偏好") }
            return parts.prefix(2).joined(separator: "_") + (parts.count > 2 ? "等" : "")
        }
    }

    func exportBackupFile(
        scope: BackupScope = .all,
        dateRange: ClosedRange<Date>? = nil
    ) -> URL? {
        guard !scope.isEmpty else { return nil }
        snapshotAuxiliaryStateIntoDB()
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
        let fm = FileManager.default

        let fileName: String = {
            var parts = ["Waytrace16-Backup"]
            if scope != .all {
                parts.append(scope.shortLabel)
            }
            if let range = dateRange, scope.hasTimeFilteredData {
                let lo = Formatters.string(range.lowerBound, format: "yyyyMMdd", localeID: "en_US_POSIX")
                let hi = Formatters.string(range.upperBound, format: "yyyyMMdd", localeID: "en_US_POSIX")
                parts.append("\(lo)-\(hi)")
            }
            return parts.joined(separator: "-") + ".sqlite"
        }()

        let target = fm.temporaryDirectory.appendingPathComponent(fileName)
        try? fm.removeItem(at: target)
        try? fm.removeItem(atPath: target.path + "-wal")
        try? fm.removeItem(atPath: target.path + "-shm")

        // 优先使用 SQLite VACUUM INTO 生成干净独立的单文件备份（不带 WAL 依赖）
        let escapedPath = target.path.replacingOccurrences(of: "'", with: "''")
        var created = false
        if let db, sqlite3_exec(db, "VACUUM INTO '\(escapedPath)';", nil, nil, nil) == SQLITE_OK,
           fm.fileExists(atPath: target.path) {
            created = true
        } else {
            // 兜底拷贝主库及未合并的 WAL/SHM（防止 checkpoint busy 时丢失最新写入），再转换为独立 DELETE 模式
            do {
                try fm.copyItem(at: dbURL, to: target)
                let srcWal = dbURL.path + "-wal"
                let srcShm = dbURL.path + "-shm"
                if fm.fileExists(atPath: srcWal) {
                    try? fm.copyItem(atPath: srcWal, toPath: target.path + "-wal")
                }
                if fm.fileExists(atPath: srcShm) {
                    try? fm.copyItem(atPath: srcShm, toPath: target.path + "-shm")
                }
                var outDB: OpaquePointer?
                if sqlite3_open_v2(target.path, &outDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let outDB {
                    sqlite3_exec(outDB, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
                    sqlite3_exec(outDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
                    sqlite3_close(outDB)
                    try? fm.removeItem(atPath: target.path + "-wal")
                    try? fm.removeItem(atPath: target.path + "-shm")
                }
                created = fm.fileExists(atPath: target.path)
            } catch {
                return nil
            }
        }
        guard created else { return nil }

        // 完整备份且无时间范围限制：直接返回
        if scope == .all && dateRange == nil {
            return target
        }

        // 按选定范围与时间段裁剪临时备份副本（保留完整表结构，确保与恢复/合并完全兼容）
        var outDB: OpaquePointer?
        guard sqlite3_open_v2(target.path, &outDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let outDB else {
            if let outDB { sqlite3_close(outDB) }
            return nil
        }
        sqlite3_exec(outDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
        // 裁剪的每一步返回值都必须检查：这里原本全部丢弃，一旦 BEGIN / DELETE / COMMIT 因磁盘满或
        // 库被锁而失败，函数仍会返回这个**未裁剪**的文件，UI 也提示导出成功 —— 用户以为已排除的
        // 轨迹和隐私数据会原样进入备份。失败时必须删掉临时副本并返回 nil。
        func exec(_ sql: String) -> Bool {
            sqlite3_exec(outDB, sql, nil, nil, nil) == SQLITE_OK
        }
        func failTrim() -> URL? {
            sqlite3_close(outDB)
            try? fm.removeItem(at: target)
            return nil
        }
        guard exec("BEGIN TRANSACTION;") else { return failTrim() }

        if !scope.contains(.tracks) {
            guard exec("DELETE FROM track_chunks;") else { return failTrim() }
        } else if let range = dateRange {
            let startTS = range.lowerBound.timeIntervalSince1970
            let endTS = range.upperBound.timeIntervalSince1970
            guard exec("DELETE FROM track_chunks WHERE end_date < \(startTS) OR start_date > \(endTS);") else { return failTrim() }
        }

        if !scope.contains(.stays) {
            guard exec("DELETE FROM stays;") else { return failTrim() }
        } else if let range = dateRange {
            let startTS = range.lowerBound.timeIntervalSince1970
            let endTS = range.upperBound.timeIntervalSince1970
            guard exec("DELETE FROM stays WHERE COALESCE(departure, arrival) < \(startTS) OR arrival > \(endTS);") else { return failTrim() }
        }

        if !scope.contains(.trips) {
            guard exec("DELETE FROM trips;") else { return failTrim() }
        } else if let range = dateRange {
            let startTS = range.lowerBound.timeIntervalSince1970
            let endTS = range.upperBound.timeIntervalSince1970
            guard exec("DELETE FROM trips WHERE COALESCE(end_date, start_date) < \(startTS) OR start_date > \(endTS);") else { return failTrim() }
        }

        if !scope.contains(.placesAndPrivacy) {
            guard exec("DELETE FROM place_rules;") else { return failTrim() }
            guard exec("DELETE FROM privacy_zones;") else { return failTrim() }
        }

        if !scope.contains(.chinaRegions) {
            guard exec("DELETE FROM app_backup_state WHERE key = 'china_regions';") else { return failTrim() }
        }

        if !scope.contains(.passportAndExtras) {
            guard exec(
                "DELETE FROM app_backup_state WHERE key IN ('visas','border_overrides','must_see','blind_box','place_category_prefs','calendar_exported_ids','anti_drift_config','visit_rules','deleted_photo_visits','user_prefs');",
            ) else { return failTrim() }
        }

        guard exec("COMMIT;") else { return failTrim() }
        sqlite3_exec(outDB, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
        if sqlite3_exec(outDB, "VACUUM;", nil, nil, nil) != SQLITE_OK {
            let compacted = fm.temporaryDirectory.appendingPathComponent("compact-\(UUID().uuidString).sqlite")
            let escapedCompact = compacted.path.replacingOccurrences(of: "'", with: "''")
            if sqlite3_exec(outDB, "VACUUM INTO '\(escapedCompact)';", nil, nil, nil) == SQLITE_OK,
               fm.fileExists(atPath: compacted.path) {
                sqlite3_close(outDB)
                try? fm.removeItem(at: target)
                try? fm.moveItem(at: compacted, to: target)
                return target
            }
        }
        sqlite3_close(outDB)
        return target
    }

    // MARK: - Anti-Data-Loss Fuse (Auto Local Snapshots & SQLite Integrity Validation)

    enum AutoBackupReason: String, CaseIterable, Sendable {
        case dailyColdStart    = "daily"
        case beforeRestore     = "before_restore"
        case beforeMerge       = "before_merge"
        case beforeTrackTidy   = "before_tidy"
        case beforeClearAll    = "before_clear"
        case beforeBatchDelete = "before_batch_delete"
        case beforePhotoFix    = "before_photo_fix"
        case beforeImport      = "before_import"
        case manual            = "manual"

        var title: String {
            switch self {
            case .dailyColdStart:    return "每日冷启动自动快照"
            case .beforeRestore:     return "覆盖恢复前自动快照"
            case .beforeMerge:       return "合并恢复前自动快照"
            case .beforeTrackTidy:   return "整理轨迹前自动快照"
            case .beforeClearAll:    return "清空数据前自动快照"
            case .beforeBatchDelete: return "批量删除地点前自动快照"
            case .beforePhotoFix:    return "相册坐标纠偏前自动快照"
            case .beforeImport:      return "导入轨迹/Rond 前自动快照"
            case .manual:            return "手动创建本地快照"
            }
        }
    }

    struct AutoBackupSnapshot: Identifiable, Sendable {
        let id: String
        let url: URL
        let createdAt: Date
        let reasonTitle: String
        let fileSize: Int64
        let chunkCount: Int
        let stayCount: Int
        let tripCount: Int
    }

    static let maxAutoBackupCount = 5
    private static let dailyAutoBackupDefaultsKey = "wt16.autobackup.lastDailyKey"

    var autoBackupsDirectoryURL: URL {
        dbURL.deletingLastPathComponent().appendingPathComponent("AutoBackups", isDirectory: true)
    }

    /// 在高危操作前或每日首次冷启动时静默创建一份独立单文件 SQLite 快照，并滚动保留最近 5 份。
    @discardableResult
    func createAutoBackup(reason: AutoBackupReason, skipIfEmpty: Bool = true) -> AutoBackupSnapshot? {
        if skipIfEmpty && chunks.isEmpty && stays.isEmpty && trips.isEmpty {
            return nil
        }
        let fm = FileManager.default
        let dir = autoBackupsDirectoryURL
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        snapshotAuxiliaryStateIntoDB()
        execute("PRAGMA wal_checkpoint(TRUNCATE);")

        let stamp = Formatters.string(Date(), format: "yyyyMMdd-HHmmss", localeID: "en_US_POSIX")
        var fileName = "auto-\(stamp)-\(reason.rawValue).sqlite"
        var targetURL = dir.appendingPathComponent(fileName)
        if fm.fileExists(atPath: targetURL.path) {
            let shortID = String(UUID().uuidString.prefix(4))
            fileName = "auto-\(stamp)-\(shortID)-\(reason.rawValue).sqlite"
            targetURL = dir.appendingPathComponent(fileName)
        }

        let escapedPath = targetURL.path.replacingOccurrences(of: "'", with: "''")
        var created = false
        if let db, sqlite3_exec(db, "VACUUM INTO '\(escapedPath)';", nil, nil, nil) == SQLITE_OK,
           fm.fileExists(atPath: targetURL.path) {
            created = true
        } else {
            do {
                try fm.copyItem(at: dbURL, to: targetURL)
                let srcWal = dbURL.path + "-wal"
                let srcShm = dbURL.path + "-shm"
                if fm.fileExists(atPath: srcWal) {
                    try? fm.copyItem(atPath: srcWal, toPath: targetURL.path + "-wal")
                }
                if fm.fileExists(atPath: srcShm) {
                    try? fm.copyItem(atPath: srcShm, toPath: targetURL.path + "-shm")
                }
                var outDB: OpaquePointer?
                if sqlite3_open_v2(targetURL.path, &outDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let outDB {
                    sqlite3_exec(outDB, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
                    sqlite3_exec(outDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
                    sqlite3_close(outDB)
                    try? fm.removeItem(atPath: targetURL.path + "-wal")
                    try? fm.removeItem(atPath: targetURL.path + "-shm")
                }
                created = fm.fileExists(atPath: targetURL.path)
            } catch {
                created = false
            }
        }

        guard created else { return nil }
        pruneOldAutoBackups(keeping: Self.maxAutoBackupCount)
        return Self.inspectAutoBackupFile(at: targetURL)
    }

    /// 每天首次冷启动打开主库后静默备份一份（每日最多 1 份，空库跳过）。
    func performDailyColdStartBackupIfNeeded() {
        guard !chunks.isEmpty || !stays.isEmpty || !trips.isEmpty else { return }
        let todayKey = Formatters.string(Date(), format: "yyyy-MM-dd", localeID: "en_US_POSIX")
        let ud = UserDefaults.standard
        guard ud.string(forKey: Self.dailyAutoBackupDefaultsKey) != todayKey else { return }
        if createAutoBackup(reason: .dailyColdStart, skipIfEmpty: true) != nil {
            ud.set(todayKey, forKey: Self.dailyAutoBackupDefaultsKey)
        }
    }

    /// 列出本地自动快照（最新在前，最多保留 5 份）。
    func listAutoBackups() -> [AutoBackupSnapshot] {
        let fm = FileManager.default
        let dir = autoBackupsDirectoryURL
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let sqliteFiles = files.filter { $0.pathExtension.lowercased() == "sqlite" }
        let snapshots = sqliteFiles.compactMap { Self.inspectAutoBackupFile(at: $0) }
        return snapshots.sorted { $0.createdAt > $1.createdAt }
    }

    func deleteAutoBackup(_ snapshot: AutoBackupSnapshot) {
        let fm = FileManager.default
        try? fm.removeItem(at: snapshot.url)
        try? fm.removeItem(atPath: snapshot.url.path + "-wal")
        try? fm.removeItem(atPath: snapshot.url.path + "-shm")
    }

    private func pruneOldAutoBackups(keeping maxCount: Int) {
        let fm = FileManager.default
        let dir = autoBackupsDirectoryURL
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let sorted = files
            .filter { $0.pathExtension.lowercased() == "sqlite" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if da != db { return da > db }
                return a.lastPathComponent > b.lastPathComponent
            }

        guard sorted.count > maxCount else { return }
        for oldURL in sorted.dropFirst(maxCount) {
            try? fm.removeItem(at: oldURL)
            try? fm.removeItem(atPath: oldURL.path + "-wal")
            try? fm.removeItem(atPath: oldURL.path + "-shm")
        }
    }

    nonisolated private static func inspectAutoBackupFile(at url: URL) -> AutoBackupSnapshot? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let modDate = (attrs?[.modificationDate] as? Date) ?? Date()

        let stem = url.deletingPathExtension().lastPathComponent
        let reasonTitle: String = {
            if let reason = AutoBackupReason.allCases.first(where: { stem.hasSuffix("-" + $0.rawValue) }) {
                return reason.title
            }
            return "自动本地快照"
        }()

        var chunkCount = 0
        var stayCount = 0
        var tripCount = 0
        var db: OpaquePointer?
        if sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
            defer { sqlite3_close(db) }
            chunkCount = queryTableCount(db: db, table: "track_chunks") ?? 0
            stayCount = queryTableCount(db: db, table: "stays") ?? 0
            tripCount = queryTableCount(db: db, table: "trips") ?? 0
        }

        return AutoBackupSnapshot(
            id: url.lastPathComponent,
            url: url,
            createdAt: modDate,
            reasonTitle: reasonTitle,
            fileSize: size,
            chunkCount: chunkCount,
            stayCount: stayCount,
            tripCount: tripCount
        )
    }

    nonisolated private static func queryTableCount(db: OpaquePointer, table: String) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table);", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// 在动主库之前对备份临时副本执行 `PRAGMA quick_check` + 核心表可读性校验。
    /// 返回 `nil` 表示通过；返回非空中文错误字符串表示应立即中止并保持原主库完好无损。
    nonisolated static func validateSQLiteBackup(at tempURL: URL) -> String? {
        var testDB: OpaquePointer?
        let openRC = sqlite3_open_v2(tempURL.path, &testDB, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let testDB else {
            let msg = testDB.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(openRC)"
            if let testDB { sqlite3_close(testDB) }
            return "无法打开 SQLite 数据库（\(msg)），原本地数据未受影响。"
        }
        defer { sqlite3_close(testDB) }

        // 兼容旧版 WAL 头部文件，先转为 DELETE 日志模式
        sqlite3_exec(testDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        // 1. PRAGMA quick_check 结构完整性校验
        var qcStmt: OpaquePointer?
        let qcPrep = sqlite3_prepare_v2(testDB, "PRAGMA quick_check;", -1, &qcStmt, nil)
        guard qcPrep == SQLITE_OK else {
            let err = String(cString: sqlite3_errmsg(testDB))
            sqlite3_finalize(qcStmt)
            return "备份文件已损坏（无法执行 PRAGMA quick_check：\(err)），已中止操作，原本地数据完好无损。"
        }
        var qcRows: [String] = []
        while sqlite3_step(qcStmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(qcStmt, 0) {
                qcRows.append(String(cString: cStr))
            }
        }
        sqlite3_finalize(qcStmt)

        guard !qcRows.isEmpty, qcRows.allSatisfy({ $0.lowercased() == "ok" }) else {
            let detail = qcRows.first ?? "无返回结果"
            return "备份文件完整性校验未通过（PRAGMA quick_check：\(detail)），已中止恢复，原本地数据完好无损。"
        }

        // 2. 校验核心数据表（track_chunks、stays）存在且可读
        var tableNames = Set<String>()
        var tblStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            testDB,
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('track_chunks','stays');",
            -1,
            &tblStmt,
            nil
        ) == SQLITE_OK {
            while sqlite3_step(tblStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(tblStmt, 0) {
                    tableNames.insert(String(cString: cStr))
                }
            }
        }
        sqlite3_finalize(tblStmt)

        guard tableNames.contains("track_chunks") && tableNames.contains("stays") else {
            return "文件不是有效的漫迹16 数据库备份（缺少 track_chunks 或 stays 核心数据表）。如果是 Rond 备份，请使用「导入 Rond 数据」。"
        }

        guard queryTableCount(db: testDB, table: "track_chunks") != nil,
              queryTableCount(db: testDB, table: "stays") != nil else {
            return "备份文件核心表（track_chunks / stays）无法正常读取，已中止恢复，原本地数据完好无损。"
        }

        return nil
    }

    func restoreBackup(from sourceURL: URL) -> (success: Bool, errorMessage: String?) {
        guard !isBackupMutationInProgress else {
            return (false, "已有备份恢复或合并正在进行，请等待当前操作结束后再试。")
        }
        isBackupMutationInProgress = true
        defer { isBackupMutationInProgress = false }
        return performRestoreBackup(from: sourceURL)
    }

    private func performRestoreBackup(from sourceURL: URL) -> (success: Bool, errorMessage: String?) {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("waytrace16-restore-\(UUID().uuidString).sqlite")
        let stagedURL = dbURL.deletingLastPathComponent().appendingPathComponent("waytrace16-staged-\(UUID().uuidString).sqlite")
        defer {
            try? fm.removeItem(at: tempURL)
            try? fm.removeItem(atPath: tempURL.path + "-wal")
            try? fm.removeItem(atPath: tempURL.path + "-shm")
            try? fm.removeItem(at: stagedURL)
            try? fm.removeItem(atPath: stagedURL.path + "-wal")
            try? fm.removeItem(atPath: stagedURL.path + "-shm")
        }

        // 1. 先拷贝到临时路径，在不碰主库的前提下执行 PRAGMA quick_check + 核心表可读性校验
        do {
            try fm.copyItem(at: sourceURL, to: tempURL)
        } catch {
            return (false, "无法读取所选文件：\(error.localizedDescription)")
        }

        if let validationError = Self.validateSQLiteBackup(at: tempURL) {
            return (false, validationError)
        }

        // 2. 校验全部通过后，高危替换前先自动保存一份本地快照
        createAutoBackup(reason: .beforeRestore, skipIfEmpty: true)

        // 3. 将校验通过的副本暂存到主库同目录，确保 replaceItemAt 同卷原子替换（严禁先删旧库再拷新库）
        do {
            try fm.copyItem(at: tempURL, to: stagedURL)
        } catch {
            return (false, "准备原子替换副本失败：\(error.localizedDescription)，原本地数据未受影响。")
        }

        execute("PRAGMA wal_checkpoint(TRUNCATE);")
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")

        do {
            if fm.fileExists(atPath: dbURL.path) {
                _ = try fm.replaceItemAt(dbURL, withItemAt: stagedURL, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: stagedURL, to: dbURL)
            }
            try? fm.removeItem(at: walURL)
            try? fm.removeItem(at: shmURL)
            openDatabase()
            createTables()
            // 恢复出来的库要先留快照再让 sanitize 删改：`.beforeRestore` 那份是替换前的旧库，
            // 恢复后的状态没有任何可回退点。
            reloadAll(protectSanitize: true)
            let extras = restoreAuxiliaryStateFromDB()
            // 修复跨天幽灵停留：备份中最后一条 departure == nil 的停留不能一路连到今天
            let exportedAt = readBackupExportedAt(from: db, fallbackFileURL: sourceURL)
            closeStaleRestoredOpenStays(exportedAt: exportedAt)
            let extraSummary = extras.isEmpty ? nil : extras.joined(separator: "、")
            return (true, extraSummary)
        } catch {
            openDatabase()
            createTables()
            reloadAll()
            return (false, "原子替换本地数据库失败：\(error.localizedDescription)，原本地数据完好无损。")
        }
    }

    /// Merge records from a backup SQLite into the current database without overwriting today's/existing data.
    /// Automatically closes stale `departure == NULL` stays from the backup if newer local data exists.
    func mergeBackup(from sourceURL: URL) -> (success: Bool, summary: String) {
        guard !isBackupMutationInProgress else {
            return (false, "已有备份恢复或合并正在进行，请等待当前操作结束后再试。")
        }
        isBackupMutationInProgress = true
        defer { isBackupMutationInProgress = false }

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

        if let validationError = Self.validateSQLiteBackup(at: tempURL) {
            return (false, validationError)
        }

        // 合并写入前先自动保存本地快照
        createAutoBackup(reason: .beforeMerge, skipIfEmpty: true)

        var srcDB: OpaquePointer?
        guard sqlite3_open_v2(tempURL.path, &srcDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let srcDB else {
            if let srcDB { sqlite3_close(srcDB) }
            return (false, "无法打开备份数据库文件。")
        }
        defer { sqlite3_close(srcDB) }
        sqlite3_exec(srcDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        // Earliest timestamp of existing local data (to close stale open stays imported from an older backup)
        let backupExportedAt = readBackupExportedAt(from: srcDB, fallbackFileURL: sourceURL)
        let existingChunkIDs = Set(chunks.map(\.id))
        let existingStayIDs = Set(stays.map(\.id))
        let existingTripIDs = Set(trips.map(\.id))
        let existingZoneIDs = Set(privacyZones.map(\.id))
        let existingRuleIDs = Set(placeRules.map(\.id))

        let localEventStarts: [Date] = stays.map(\.arrival) + chunks.map(\.startDate)

        // 写库失败标记。与异步路径 applyBackupPayload 的 writeFailed 语义保持一致：
        // 旧实现无视所有写库返回值并硬编码 return (true, …)，用户以为恢复成功、实则数据缺失。
        var writeFailed = false

        // 1. Read & merge track_chunks
        var addedChunks: [TrackChunk] = []
        var stmt: OpaquePointer?
        // 旧备份可能没有 source_raw 列（来源标记是后加的）：先补列再查，否则整段轨迹合并会被 prepare 失败整块跳过
        sqlite3_exec(srcDB, "ALTER TABLE track_chunks ADD COLUMN source_raw TEXT;", nil, nil, nil)
        if sqlite3_prepare_v2(srcDB, "SELECT id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, source_raw, points_data FROM track_chunks;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingChunkIDs.contains(id) else { continue }
                let bytes = sqlite3_column_blob(stmt, 12)
                let length = Int(sqlite3_column_bytes(stmt, 12))
                let data = bytes.map { Data(bytes: $0, count: length) } ?? Data()
                addedChunks.append(TrackChunk(
                    id: id,
                    startDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                    endDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    distance: columnFiniteDouble(stmt, 3),
                    pointCount: Int(sqlite3_column_int(stmt, 4)),
                    minLatitude: columnFiniteDouble(stmt, 5),
                    maxLatitude: columnFiniteDouble(stmt, 6),
                    minLongitude: columnFiniteDouble(stmt, 7),
                    maxLongitude: columnFiniteDouble(stmt, 8),
                    modeRaw: columnText(stmt, 9) ?? MovementMode.unknown.rawValue,
                    tripID: columnText(stmt, 10).flatMap(UUID.init),
                    pointsData: data,
                    // 来源标记必须一起带回来：漏读会让合并回来的轨迹全变成「来源未知」，不同来源不再互相隔离
                    sourceRaw: columnText(stmt, 11)
                ))
            }
        }
        sqlite3_finalize(stmt)
        if !addedChunks.isEmpty, !insertChunksBatch(addedChunks) { writeFailed = true }

        // 2. Read & merge stays (auto-close stale open stays from backup when newer local records exist)
        // Ensure older backups lacking mood_raw / district columns can be queried safely on the temp copy
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN mood_raw TEXT;", nil, nil, nil)
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN district TEXT;", nil, nil, nil)
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN is_user_labeled INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        var addedStays: [Stay] = []
        var backupOpenIDs = Set<UUID>()
        stmt = nil
        let staySQL = "SELECT id, arrival, departure, latitude, longitude, sample_count, place_name, category_raw, street, city, region, country, country_code, is_landmark, tag_state_raw, custom_name, note, source_raw, time_zone_id, mood_raw, district, is_user_labeled FROM stays;"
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
                    coordinate: CLLocationCoordinate2D(latitude: columnFiniteDouble(stmt, 3), longitude: columnFiniteDouble(stmt, 4)),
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
                stay.district = columnText(stmt, 20)
                stay.isUserLabeled = sqlite3_column_int(stmt, 21) != 0
                addedStays.append(stay)
            }
        }
        sqlite3_finalize(stmt)
        // 备份中原本未结束的停留先不写入：它们可能要与本机进行中的停留原子接续。
        // 提前入库会让接续事务失败后无法重试（下次合并会把它们当成已有记录跳过）。
        let backupOpenStays = addedStays.filter { backupOpenIDs.contains($0.id) }
        let regularStays = addedStays.filter { !backupOpenIDs.contains($0.id) }
        if !regularStays.isEmpty, !insertStaysBatch(regularStays) { writeFailed = true }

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
                if !upsertTrip(trip) { writeFailed = true }
                addedTripsCount += 1
            }
        }
        sqlite3_finalize(stmt)

        // 4. Read & merge privacy_zones & place_rules
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, name, latitude, longitude, radius FROM privacy_zones;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingZoneIDs.contains(id) else { continue }
                if !upsertPrivacyZone(PrivacyZone(
                    id: id,
                    name: columnText(stmt, 1) ?? "隐私区域",
                    latitude: columnFiniteDouble(stmt, 2),
                    longitude: columnFiniteDouble(stmt, 3),
                    radius: columnFiniteDouble(stmt, 4)
                )) { writeFailed = true }
            }
        }
        sqlite3_finalize(stmt)

        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes FROM place_rules;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr), !existingRuleIDs.contains(id) else { continue }
                if !upsertPlaceRule(PlaceRule(
                    id: id,
                    name: columnText(stmt, 1) ?? "常用地点",
                    categoryRaw: columnText(stmt, 2),
                    latitude: columnFiniteDouble(stmt, 3),
                    longitude: columnFiniteDouble(stmt, 4),
                    isActive: sqlite3_column_int(stmt, 5) != 0,
                    radius: columnFiniteDouble(stmt, 6),
                    minDwellMinutes: Int(sqlite3_column_int(stmt, 7))
                )) { writeFailed = true }
            }
        }
        sqlite3_finalize(stmt)

        // 5. 用刚恢复的 PlaceRule / 常用地点，补全合并前本机刚记录但尚未命名的停留点
        //    用户手动选过类型或改过名的停留（isUserLabeled）一律跳过：合并恢复不能把手动校对过的类型改回规则里的类型
        var retaggedLocal: [Stay] = []
        // 备份 open 候选尚未入库，但仍要参与补名：否则会丢掉旧逻辑里
        // 「候选的自定义名称给 80 米内未命名本地停留补名」这一层信息。
        let namedIndex = NamedPlaceIndex(stays: stays + backupOpenStays, placeRules: placeRules)
        for stay in stays where existingStayIDs.contains(stay.id) && stay.customName == nil && !stay.isUserLabeled {
            var copy = stay
            applyKnownName(to: &copy, namedIndex: namedIndex)
            if copy.customName != nil || copy.categoryRaw != stay.categoryRaw {
                retaggedLocal.append(copy)
            }
        }
        if !retaggedLocal.isEmpty, !updateStaysBatch(retaggedLocal) { writeFailed = true }

        // 6. 若本机正在进行的停留点与备份中原本未结束的停留点属于同一地点，自动无缝接续为同一条停留。
        // 「删本机 open + 写接续记录 + 清理漂移轨迹」在同一个 SQLite 事务内完成；
        // 失败时三者全部回滚，匹配候选也保持未入库，下一次合并可以重试。
        let continuation = resolveStayContinuation(
            backupOpenStays: backupOpenStays,
            existingStayIDs: existingStayIDs,
            existingChunkIDs: existingChunkIDs
        )
        let continuedStayID = continuation.continuedStayID
        if continuation.failed { writeFailed = true }
        if !continuation.remainingBackupOpenStays.isEmpty,
           !insertStaysBatch(continuation.remainingBackupOpenStays) {
            writeFailed = true
        }

        // 6.5 修复跨天幽灵停留：备份中原本未结束、且没有和本机正在进行停留接续的停留，
        // 若当前未开启记录或备份已超过 30 分钟，则闭合到备份导出时间，绝不让几天前的旧停留继续挂着"现在"
        var staleIDs = backupOpenIDs
        if let continuedStayID { staleIDs.remove(continuedStayID) }
        closeStaleRestoredOpenStays(exportedAt: backupExportedAt, stayIDs: staleIDs)

        // 接续事务失败时不能再用全量清理补偿：它可能截断或删除本机 open，破坏“失败即保留”的语义。
        if !continuation.failed {
            sanitizeOverlappingStays()
        }
        Task { await StintPhotoFetcher.shared.invalidateCaches() }

        // 7. 同步恢复/合并辅助状态（省市县、签证、出入境章、此生必去、个人资料等）
        let extras = restoreAuxiliaryStateFromDB(from: srcDB, merge: true)
        let extraText = extras.isEmpty ? "" : "，并恢复了 \(extras.joined(separator: "、"))"
        if writeFailed {
            if continuation.failed {
                return (false, "正在进行的停留接续写入失败，本机进行中停留已保留；其余合并内容可能只写入了一部分。请用恢复前自动生成的快照回退后重试。")
            }
            return (false, "合并恢复未完全成功：部分记录写入数据库失败，本机数据可能不完整。请重试或改用完整恢复。")
        }
        return (true, "合并恢复完成：保留了本机已有记录，新增 \(addedChunks.count) 段轨迹、\(addedStays.count) 个地点、\(addedTripsCount) 段旅程\(extraText)。")
    }

    // MARK: - Async Progress-Reporting Backup Restore & Merge

    private struct ParsedBackupPayload: Sendable {
        var chunks: [TrackChunk]
        var stays: [Stay]
        var backupOpenIDs: Set<UUID>
        var trips: [Trip]
        var privacyZones: [PrivacyZone]
        var placeRules: [PlaceRule]
        var exportedAt: Date?
        var auxBlobs: [String: Data]
        var errorMessage: String?
    }

    struct BackupSummary: Sendable {
        let chunkCount: Int
        let stayCount: Int
        let tripCount: Int
        let placeRuleCount: Int
        let privacyZoneCount: Int
        let hasChinaRegions: Bool
        let hasPassportAndExtras: Bool
        let earliestDate: Date?
        let latestDate: Date?
    }

    nonisolated static func inspectBackupSummary(at url: URL) -> BackupSummary? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let header = (try? handle.read(upToCount: 16)) ?? Data()
        try? handle.close()
        guard header == Data("SQLite format 3\0".utf8) else { return nil }

        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        var tableNames = Set<String>()
        var tblStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('track_chunks','stays');",
            -1,
            &tblStmt,
            nil
        ) == SQLITE_OK {
            while sqlite3_step(tblStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(tblStmt, 0) {
                    tableNames.insert(String(cString: cStr))
                }
            }
        }
        sqlite3_finalize(tblStmt)
        guard tableNames.contains("track_chunks"), tableNames.contains("stays"),
              let chunkCount = queryTableCount(db: db, table: "track_chunks"),
              let stayCount = queryTableCount(db: db, table: "stays") else {
            return nil
        }
        let tripCount = queryTableCount(db: db, table: "trips") ?? 0
        let placeRuleCount = queryTableCount(db: db, table: "place_rules") ?? 0
        let privacyZoneCount = queryTableCount(db: db, table: "privacy_zones") ?? 0

        var hasChinaRegions = false
        var hasPassportAndExtras = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT key FROM app_backup_state;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    let k = String(cString: cStr)
                    if k == "china_regions" { hasChinaRegions = true }
                    if ["visas", "border_overrides", "must_see", "blind_box"].contains(k) {
                        hasPassportAndExtras = true
                    }
                }
            }
        }
        sqlite3_finalize(stmt)

        func minMaxTimestamp(sql: String) -> (Date?, Date?) {
            var s: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { return (nil, nil) }
            defer { sqlite3_finalize(s) }
            guard sqlite3_step(s) == SQLITE_ROW else { return (nil, nil) }
            let lo = sqlite3_column_type(s, 0) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(s, 0))
            let hi = sqlite3_column_type(s, 1) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(s, 1))
            return (lo, hi)
        }

        let (cMin, cMax) = minMaxTimestamp(sql: "SELECT MIN(start_date), MAX(end_date) FROM track_chunks;")
        let (sMin, sMax) = minMaxTimestamp(sql: "SELECT MIN(arrival), MAX(COALESCE(departure, arrival)) FROM stays;")
        let (tMin, tMax) = minMaxTimestamp(sql: "SELECT MIN(start_date), MAX(COALESCE(end_date, start_date)) FROM trips;")
        let earliest = [cMin, sMin, tMin].compactMap { $0 }.min()
        let latest = [cMax, sMax, tMax].compactMap { $0 }.max()

        return BackupSummary(
            chunkCount: chunkCount,
            stayCount: stayCount,
            tripCount: tripCount,
            placeRuleCount: placeRuleCount,
            privacyZoneCount: privacyZoneCount,
            hasChinaRegions: hasChinaRegions,
            hasPassportAndExtras: hasPassportAndExtras,
            earliestDate: earliest,
            latestDate: latest
        )
    }

    /// 异步覆盖恢复备份（支持按类别与时间段局部覆盖，或全库原子替换）
    func restoreBackupAsync(
        from sourceURL: URL,
        scope: BackupScope = .all,
        dateRange: ClosedRange<Date>? = nil,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> (success: Bool, errorMessage: String?) {
        guard !isBackupMutationInProgress else {
            return (false, "已有备份恢复或合并正在进行，请等待当前操作结束后再试。")
        }
        isBackupMutationInProgress = true
        defer { isBackupMutationInProgress = false }

        if scope == .all && dateRange == nil {
            onProgress(0.10, "正在校验备份数据库…")
            await Task.yield()
            try? await Task.sleep(nanoseconds: 60_000_000)

            onProgress(0.40, "正在替换并重载本地数据…")
            await Task.yield()

            // 外层异步入口已经持有重入保护，这里必须调用不带保护的实现。
            let result = performRestoreBackup(from: sourceURL)
            if result.success {
                onProgress(1.0, "覆盖恢复完成")
            }
            return result
        }

        guard !scope.isEmpty else {
            return (false, "请至少选择一项需要恢复的数据类别。")
        }

        // 必须先拷贝并校验解析备份文件，确认有效后再动本地数据，防止损坏或无权限文件导致误删
        let prepared = await prepareFilteredBackupPayload(
            from: sourceURL,
            scope: scope,
            dateRange: dateRange,
            overwriteSelectedScope: true,
            onProgress: onProgress
        )
        guard let payload = prepared.payload else {
            return (false, prepared.errorMessage ?? "备份文件校验或读取失败，原本地数据完好无损。")
        }

        onProgress(0.42, "正在创建恢复前快照并清理所选旧数据…")
        await Task.yield()
        createAutoBackup(reason: .beforeRestore, skipIfEmpty: true)
        let purge = deleteData(scope: scope, dateRange: dateRange, skipAutoBackup: true)
        guard purge.success else {
            return (false, "清理所选范围的旧数据时写入失败（常见原因：磁盘空间不足或数据库被占用），已中止覆盖恢复。原本地数据未被改动，可稍后重试。")
        }

        let postDeleteChunkIDs = Set(chunks.map(\.id))
        let postDeleteStayIDs = Set(stays.map(\.id))
        let outcome = await applyBackupPayload(
            payload,
            existingChunkIDs: postDeleteChunkIDs,
            existingStayIDs: postDeleteStayIDs,
            mergeAuxState: true,
            onProgress: onProgress
        )
        // 失败时把原因放进 errorMessage，调用方已有 success == false 分支可直接展示。
        return (outcome.success, outcome.summary)
    }

    /// 异步合并恢复备份：后台线程读取解析源 SQLite，主线程分批写入并实时更新进度条
    func mergeBackupAsync(
        from sourceURL: URL,
        scope: BackupScope = .all,
        dateRange: ClosedRange<Date>? = nil,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> (success: Bool, summary: String) {
        guard !isBackupMutationInProgress else {
            return (false, "已有备份恢复或合并正在进行，请等待当前操作结束后再试。")
        }
        isBackupMutationInProgress = true
        defer { isBackupMutationInProgress = false }

        guard !scope.isEmpty else {
            return (false, "请至少选择一项需要恢复的数据类别。")
        }

        let prepared = await prepareFilteredBackupPayload(
            from: sourceURL,
            scope: scope,
            dateRange: dateRange,
            overwriteSelectedScope: false,
            onProgress: onProgress
        )
        guard let payload = prepared.payload else {
            return (false, prepared.errorMessage ?? "无法读取所选备份文件。")
        }

        // 写入主库前自动保存一份本地快照
        onProgress(0.42, "正在创建恢复前自动快照…")
        await Task.yield()
        createAutoBackup(reason: .beforeMerge, skipIfEmpty: true)

        let outcome = await applyBackupPayload(
            payload,
            existingChunkIDs: prepared.existingChunkIDs,
            existingStayIDs: prepared.existingStayIDs,
            mergeAuxState: true,
            onProgress: onProgress
        )
        return (outcome.success, outcome.summary)
    }

    private func prepareFilteredBackupPayload(
        from sourceURL: URL,
        scope: BackupScope,
        dateRange: ClosedRange<Date>?,
        overwriteSelectedScope: Bool,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> (payload: ParsedBackupPayload?, existingChunkIDs: Set<UUID>, existingStayIDs: Set<UUID>, errorMessage: String?) {
        onProgress(0.05, "正在读取备份文件…")
        await Task.yield()

        let accessed = sourceURL.startAccessingSecurityScopedResource()
        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("waytrace16-merge-\(UUID().uuidString).sqlite")
        do {
            try? fm.removeItem(at: tempURL)
            try fm.copyItem(at: sourceURL, to: tempURL)
        } catch {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
            return (nil, [], [], "无法读取所选备份文件：\(error.localizedDescription)")
        }
        let fallbackModified = (try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if accessed { sourceURL.stopAccessingSecurityScopedResource() }

        defer {
            try? fm.removeItem(at: tempURL)
            try? fm.removeItem(atPath: tempURL.path + "-wal")
            try? fm.removeItem(atPath: tempURL.path + "-shm")
        }

        let willDeleteChunk: (TrackChunk) -> Bool = { chunk in
            guard overwriteSelectedScope, scope.contains(.tracks) else { return false }
            guard let range = dateRange else { return true }
            return chunk.endDate >= range.lowerBound && chunk.startDate <= range.upperBound
        }
        let willDeleteStay: (Stay) -> Bool = { stay in
            guard overwriteSelectedScope, scope.contains(.stays) else { return false }
            guard let range = dateRange else { return true }
            guard let dep = stay.departure else { return false }
            return dep >= range.lowerBound && stay.arrival <= range.upperBound
        }
        let willDeleteTrip: (Trip) -> Bool = { trip in
            guard overwriteSelectedScope, scope.contains(.trips) else { return false }
            guard let range = dateRange else { return true }
            return (trip.endDate ?? trip.startDate) >= range.lowerBound && trip.startDate <= range.upperBound
        }

        let remainingChunks = chunks.filter { !willDeleteChunk($0) }
        let remainingStays = stays.filter { !willDeleteStay($0) }
        let existingChunkIDs = Set(remainingChunks.map(\.id))
        let existingStayIDs = Set(remainingStays.map(\.id))
        let existingTripIDs = Set(trips.filter { !willDeleteTrip($0) }.map(\.id))
        let existingZoneIDs = (overwriteSelectedScope && scope.contains(.placesAndPrivacy)) ? Set<UUID>() : Set(privacyZones.map(\.id))
        let existingRuleIDs = (overwriteSelectedScope && scope.contains(.placesAndPrivacy)) ? Set<UUID>() : Set(placeRules.map(\.id))
        let localEventStarts: [Date] = remainingStays.map(\.arrival) + remainingChunks.map(\.startDate)
        let hasLocalOpenStay = remainingStays.contains(where: { $0.departure == nil })

        // 1. 后台线程校验并读取源 SQLite
        var payload: ParsedBackupPayload = await Task.detached(priority: .userInitiated) {
            Self.readBackupPayloadForMerge(
                tempURL: tempURL,
                fallbackModified: fallbackModified,
                existingChunkIDs: existingChunkIDs,
                existingStayIDs: existingStayIDs,
                existingTripIDs: existingTripIDs,
                existingZoneIDs: existingZoneIDs,
                existingRuleIDs: existingRuleIDs,
                localEventStarts: localEventStarts,
                hasLocalOpenStay: hasLocalOpenStay
            ) { prog, msg in
                Task { @MainActor in onProgress(prog, msg) }
            }
        }.value

        if let err = payload.errorMessage {
            return (nil, existingChunkIDs, existingStayIDs, err)
        }

        if !scope.contains(.tracks) {
            payload.chunks = []
        } else if let range = dateRange {
            payload.chunks = payload.chunks.filter { $0.endDate >= range.lowerBound && $0.startDate <= range.upperBound }
        }

        if !scope.contains(.stays) {
            payload.stays = []
        } else if let range = dateRange {
            payload.stays = payload.stays.filter { ($0.departure ?? $0.arrival) >= range.lowerBound && $0.arrival <= range.upperBound }
        }

        if !scope.contains(.trips) {
            payload.trips = []
        } else if let range = dateRange {
            payload.trips = payload.trips.filter { ($0.endDate ?? $0.startDate) >= range.lowerBound && $0.startDate <= range.upperBound }
        }

        if !scope.contains(.placesAndPrivacy) {
            payload.privacyZones = []
            payload.placeRules = []
        }

        if !scope.contains(.chinaRegions) {
            payload.auxBlobs.removeValue(forKey: "china_regions")
        }

        if !scope.contains(.passportAndExtras) {
            for key in ["visas", "border_overrides", "must_see", "blind_box", "place_category_prefs", "calendar_exported_ids", "anti_drift_config", "visit_rules", "deleted_photo_visits", "user_prefs"] {
                payload.auxBlobs.removeValue(forKey: key)
            }
        }

        return (payload, existingChunkIDs, existingStayIDs, nil)
    }

    private func applyBackupPayload(
        _ payload: ParsedBackupPayload,
        existingChunkIDs: Set<UUID>,
        existingStayIDs: Set<UUID>,
        mergeAuxState: Bool,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> (success: Bool, summary: String) {
        // 任何一批写库失败都必须如实上报，绝不能让上层在数据缺失时仍提示"恢复完成"。
        var writeFailed = false

        // 2. 分批写入轨迹切片
        if !payload.chunks.isEmpty {
            let totalChunks = payload.chunks.count
            let batchSize = 200
            var offset = 0
            while offset < totalChunks {
                let end = min(offset + batchSize, totalChunks)
                if !insertChunksBatch(Array(payload.chunks[offset..<end])) { writeFailed = true }
                offset = end
                let frac = 0.45 + 0.15 * (Double(offset) / Double(totalChunks))
                onProgress(frac, "正在合并轨迹切片（\(offset)/\(totalChunks)）…")
                await Task.yield()
            }
        }

        // 3. 分批写入停留记录。
        // 备份中原本未结束的停留先不写入：它们可能要与本机进行中的停留原子接续。
        // 提前入库会让接续事务失败后无法重试（下次合并会把它们当成已有记录跳过）。
        let backupOpenStays = payload.stays.filter { payload.backupOpenIDs.contains($0.id) }
        let regularStays = payload.stays.filter { !payload.backupOpenIDs.contains($0.id) }
        if !regularStays.isEmpty {
            let totalStays = regularStays.count
            let batchSize = 400
            var offset = 0
            while offset < totalStays {
                let end = min(offset + batchSize, totalStays)
                if !insertStaysBatch(Array(regularStays[offset..<end])) { writeFailed = true }
                offset = end
                let frac = 0.60 + 0.25 * (Double(offset) / Double(totalStays))
                onProgress(frac, "正在写入停留记录（\(offset)/\(totalStays)）…")
                await Task.yield()
            }
        }

        // 4. 合并旅程、隐私区域、地点规则
        onProgress(0.88, "正在合并旅程与地点规则…")
        await Task.yield()
        for trip in payload.trips {
            if !upsertTrip(trip) { writeFailed = true }
        }
        for zone in payload.privacyZones {
            if !upsertPrivacyZone(zone) { writeFailed = true }
        }
        for rule in payload.placeRules {
            if !upsertPlaceRule(rule) { writeFailed = true }
        }

        // 5. 补全本机未命名停留与接续正在进行的停留
        onProgress(0.92, "正在校验地点规则与状态…")
        await Task.yield()
        var retaggedLocal: [Stay] = []
        // 备份 open 候选尚未入库，但仍要参与补名：否则会丢掉旧逻辑里
        // 「候选的自定义名称给 80 米内未命名本地停留补名」这一层信息。
        let namedIndex = NamedPlaceIndex(stays: stays + backupOpenStays, placeRules: placeRules)
        // 用户手动选过类型或改过名的停留（isUserLabeled）一律跳过：合并恢复不能把手动校对过的类型改回规则里的类型
        for stay in stays where existingStayIDs.contains(stay.id) && stay.customName == nil && !stay.isUserLabeled {
            var copy = stay
            applyKnownName(to: &copy, namedIndex: namedIndex)
            if copy.customName != nil || copy.categoryRaw != stay.categoryRaw {
                retaggedLocal.append(copy)
            }
        }
        if !retaggedLocal.isEmpty, !updateStaysBatch(retaggedLocal) {
            writeFailed = true
        }

        // 「删本机 open + 写接续记录 + 清理漂移轨迹」在同一个 SQLite 事务内完成；
        // 失败时三者全部回滚，匹配候选也保持未入库，下一次合并可以重试。
        let continuation = resolveStayContinuation(
            backupOpenStays: backupOpenStays,
            existingStayIDs: existingStayIDs,
            existingChunkIDs: existingChunkIDs
        )
        let continuedStayID = continuation.continuedStayID
        if continuation.failed { writeFailed = true }
        if !continuation.remainingBackupOpenStays.isEmpty,
           !insertStaysBatch(continuation.remainingBackupOpenStays) {
            writeFailed = true
        }

        var staleIDs = payload.backupOpenIDs
        if let continuedStayID { staleIDs.remove(continuedStayID) }
        closeStaleRestoredOpenStays(exportedAt: payload.exportedAt, stayIDs: staleIDs)
        // 接续事务失败时不能再用全量清理补偿：它可能截断或删除本机 open，破坏“失败即保留”的语义。
        if !continuation.failed {
            sanitizeOverlappingStays()
        }
        Task { await StintPhotoFetcher.shared.invalidateCaches() }

        onProgress(0.96, "正在同步省市县与辅助数据…")
        await Task.yield()
        let extras = restoreAuxiliaryStateFromBlobs(payload.auxBlobs, merge: mergeAuxState)
        let extraText = extras.isEmpty ? "" : "，并恢复了 \(extras.joined(separator: "、"))"
        if writeFailed {
            onProgress(1.0, "写入未完全成功")
            if continuation.failed {
                return (false, "正在进行的停留接续写入失败，本机进行中停留已保留；其余恢复内容可能只写入了一部分。请到「设置 → 本地备份与恢复 → 本地快照」用恢复前自动生成的快照回退后重试。")
            }
            return (false, "恢复过程中有部分数据写入失败（常见原因：磁盘空间不足、数据库被占用或备份文件字段异常），所选范围可能只写入了一部分。请到「设置 → 本地备份与恢复 → 本地快照」用恢复前自动生成的快照回退后重试。")
        }
        onProgress(1.0, "合并恢复完成")
        return (true, "合并恢复完成：保留了本机已有记录，新增 \(payload.chunks.count) 段轨迹、\(payload.stays.count) 个地点、\(payload.trips.count) 段旅程\(extraText)。")
    }

    private func restoreAuxiliaryStateFromBlobs(_ blobs: [String: Data], merge: Bool) -> [String] {
        let decoder = JSONDecoder()
        var summary: [String] = []

        if let data = blobs["visas"],
           let visas = try? decoder.decode([VisaRecord].self, from: data) {
            if merge {
                VisaStore.shared.mergeFromBackup(visas)
            } else {
                VisaStore.shared.replaceAll(visas)
            }
            if !visas.isEmpty { summary.append("\(visas.count) 张签证/护照") }
        }
        if let data = blobs["border_overrides"],
           let overrides = try? decoder.decode(BorderStampOverridePayload.self, from: data) {
            if merge {
                BorderStampOverrides.merge(overrides)
            } else {
                BorderStampOverrides.save(overrides)
            }
            BorderStampOverrideStore.shared.bump()
            let count = overrides.hiddenAutoIDs.count + overrides.editedAuto.count + overrides.manualStamps.count
            if count > 0 { summary.append("\(count) 条护照印章调整") }
        }
        var restoredChina = false
        if let data = blobs["china_regions"],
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
        if !restoredChina && !stays.isEmpty {
            let staysSnap = stays
            Task {
                _ = await ChinaRegionsStore.shared.autoMatch(stays: staysSnap, includeDistricts: true)
            }
            summary.append("省市县（正在根据轨迹自动点亮）")
        }
        if let data = blobs["must_see"],
           let mustSee = try? decoder.decode(MustSeeUserStore.BackupSnapshot.self, from: data) {
            MustSeeUserStore.shared.restoreFromBackup(mustSee, merge: merge)
            summary.append("此生必去记录")
        }
        if let data = blobs["blind_box"],
           let passes = try? decoder.decode([BoardingPass].self, from: data) {
            if merge {
                BlindBoxStore.shared.mergeFromBackup(passes)
            } else {
                BlindBoxStore.shared.replaceAll(passes)
            }
        }
        var restoredCategoryPrefs = false
        if let data = blobs["place_category_prefs"],
           let catPayload = try? decoder.decode(PlaceCategoryBackupPayload.self, from: data) {
            PlaceCategoryPreferences.shared.restoreFromBackup(catPayload, merge: merge)
            restoredCategoryPrefs = true
            let customCount = catPayload.customCategories.count
            let overrideCount = catPayload.overrides.count
            if customCount > 0 || overrideCount > 0 {
                summary.append("地点类型配置（\(customCount) 个自定义）")
            }
        }
        if let data = blobs["calendar_exported_ids"],
           let calendarIDs = try? decoder.decode([String].self, from: data) {
            CalendarExportService.shared.restoreFromBackup(calendarIDs, merge: merge)
            if !calendarIDs.isEmpty { summary.append("日历导出标记（\(calendarIDs.count) 条）") }
        }
        if let data = blobs["anti_drift_config"],
           let antiDrift = try? decoder.decode(AntiDriftConfig.self, from: data) {
            antiDrift.save()
        }
        if let data = blobs["visit_rules"],
           let rulesMap = try? decoder.decode([String: Int].self, from: data) {
            for (mode, mins) in rulesMap {
                VisitRule.setMinutes(mins, forModeRaw: mode)
            }
        }
        if let data = blobs["deleted_photo_visits"],
           let rows = try? decoder.decode([[Double]].self, from: data) {
            DeletedPhotoVisits.restoreRawRows(rows, merge: merge)
        }
        if let data = blobs["user_prefs"],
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

    nonisolated private static func readBackupPayloadForMerge(
        tempURL: URL,
        fallbackModified: Date?,
        existingChunkIDs: Set<UUID>,
        existingStayIDs: Set<UUID>,
        existingTripIDs: Set<UUID>,
        existingZoneIDs: Set<UUID>,
        existingRuleIDs: Set<UUID>,
        localEventStarts: [Date],
        hasLocalOpenStay: Bool,
        report: @escaping (Double, String) -> Void
    ) -> ParsedBackupPayload {
        func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
            guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
            return String(cString: cStr)
        }

        report(0.08, "正在校验备份完整性（PRAGMA quick_check）…")
        if let validationError = Self.validateSQLiteBackup(at: tempURL) {
            return ParsedBackupPayload(chunks: [], stays: [], backupOpenIDs: [], trips: [], privacyZones: [], placeRules: [], exportedAt: nil, auxBlobs: [:], errorMessage: validationError)
        }

        var srcDB: OpaquePointer?
        guard sqlite3_open_v2(tempURL.path, &srcDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let srcDB else {
            if let srcDB { sqlite3_close(srcDB) }
            return ParsedBackupPayload(chunks: [], stays: [], backupOpenIDs: [], trips: [], privacyZones: [], placeRules: [], exportedAt: nil, auxBlobs: [:], errorMessage: "无法打开备份数据库文件。")
        }
        defer { sqlite3_close(srcDB) }
        sqlite3_exec(srcDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        report(0.12, "正在读取轨迹切片…")
        var addedChunks: [TrackChunk] = []
        var stmt: OpaquePointer?
        // 旧备份可能没有 source_raw 列（来源标记是后加的）：先补列再查，否则整段轨迹合并会被 prepare 失败整块跳过
        sqlite3_exec(srcDB, "ALTER TABLE track_chunks ADD COLUMN source_raw TEXT;", nil, nil, nil)
        if sqlite3_prepare_v2(srcDB, "SELECT id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, source_raw, points_data FROM track_chunks;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr), !existingChunkIDs.contains(id) else { continue }
                let bytes = sqlite3_column_blob(stmt, 12)
                let length = Int(sqlite3_column_bytes(stmt, 12))
                let data = bytes.map { Data(bytes: $0, count: length) } ?? Data()
                addedChunks.append(TrackChunk(
                    id: id,
                    startDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                    endDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    distance: columnFiniteDouble(stmt, 3),
                    pointCount: Int(sqlite3_column_int(stmt, 4)),
                    minLatitude: columnFiniteDouble(stmt, 5),
                    maxLatitude: columnFiniteDouble(stmt, 6),
                    minLongitude: columnFiniteDouble(stmt, 7),
                    maxLongitude: columnFiniteDouble(stmt, 8),
                    modeRaw: colText(stmt, 9) ?? MovementMode.unknown.rawValue,
                    tripID: colText(stmt, 10).flatMap(UUID.init),
                    pointsData: data,
                    // 来源标记必须一起带回来：漏读会让合并回来的轨迹全变成「来源未知」，不同来源不再互相隔离
                    sourceRaw: colText(stmt, 11)
                ))
            }
        }
        sqlite3_finalize(stmt)

        report(0.22, "正在读取停留记录…")
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN mood_raw TEXT;", nil, nil, nil)
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN district TEXT;", nil, nil, nil)
        sqlite3_exec(srcDB, "ALTER TABLE stays ADD COLUMN is_user_labeled INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)

        var addedStays: [Stay] = []
        var backupOpenIDs = Set<UUID>()
        stmt = nil
        let staySQL = "SELECT id, arrival, departure, latitude, longitude, sample_count, place_name, category_raw, street, city, region, country, country_code, is_landmark, tag_state_raw, custom_name, note, source_raw, time_zone_id, mood_raw, district, is_user_labeled FROM stays;"
        if sqlite3_prepare_v2(srcDB, staySQL, -1, &stmt, nil) == SQLITE_OK {
            var readCount = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                readCount += 1
                if readCount % 500 == 0 {
                    report(0.22 + min(0.15, Double(readCount) / 30000.0), "已读取 \(readCount) 条停留记录…")
                }
                guard let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr), !existingStayIDs.contains(id) else { continue }
                let arrival = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
                let wasOpenInBackup = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                if wasOpenInBackup { backupOpenIDs.insert(id) }
                var departure: Date? = wasOpenInBackup ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                if departure == nil {
                    if let nextEvent = localEventStarts.filter({ $0 > arrival }).min() {
                        departure = max(arrival.addingTimeInterval(300), nextEvent)
                    } else if hasLocalOpenStay {
                        departure = arrival.addingTimeInterval(300)
                    }
                }
                var stay = Stay(
                    id: id,
                    arrival: arrival,
                    departure: departure,
                    coordinate: CLLocationCoordinate2D(latitude: columnFiniteDouble(stmt, 3), longitude: columnFiniteDouble(stmt, 4)),
                    sampleCount: Int(sqlite3_column_int(stmt, 5))
                )
                stay.placeName = colText(stmt, 6)
                stay.categoryRaw = colText(stmt, 7)
                stay.street = colText(stmt, 8)
                stay.city = colText(stmt, 9)
                stay.region = colText(stmt, 10)
                stay.country = colText(stmt, 11)
                stay.countryCode = colText(stmt, 12)
                stay.isLandmark = sqlite3_column_int(stmt, 13) != 0
                stay.tagStateRaw = Int(sqlite3_column_int(stmt, 14))
                stay.customName = colText(stmt, 15)
                stay.note = colText(stmt, 16)
                stay.sourceRaw = colText(stmt, 17)
                stay.timeZoneID = colText(stmt, 18)
                stay.moodRaw = colText(stmt, 19)
                stay.district = colText(stmt, 20)
                stay.isUserLabeled = sqlite3_column_int(stmt, 21) != 0
                addedStays.append(stay)
            }
        }
        sqlite3_finalize(stmt)

        report(0.38, "正在读取旅程与辅助状态…")
        var addedTrips: [Trip] = []
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, title, start_date, end_date, notes, cover_emoji, activity_raw FROM trips;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr), !existingTripIDs.contains(id) else { continue }
                let endDate: Date? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                addedTrips.append(Trip(
                    id: id,
                    title: colText(stmt, 1) ?? "未命名旅程",
                    startDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    endDate: endDate,
                    notes: colText(stmt, 4) ?? "",
                    coverEmoji: colText(stmt, 5) ?? "🧭",
                    activityRaw: colText(stmt, 6)
                ))
            }
        }
        sqlite3_finalize(stmt)

        var addedZones: [PrivacyZone] = []
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, name, latitude, longitude, radius FROM privacy_zones;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr), !existingZoneIDs.contains(id) else { continue }
                addedZones.append(PrivacyZone(
                    id: id,
                    name: colText(stmt, 1) ?? "隐私区域",
                    latitude: columnFiniteDouble(stmt, 2),
                    longitude: columnFiniteDouble(stmt, 3),
                    radius: columnFiniteDouble(stmt, 4)
                ))
            }
        }
        sqlite3_finalize(stmt)

        var addedRules: [PlaceRule] = []
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes FROM place_rules;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr), !existingRuleIDs.contains(id) else { continue }
                addedRules.append(PlaceRule(
                    id: id,
                    name: colText(stmt, 1) ?? "常用地点",
                    categoryRaw: colText(stmt, 2),
                    latitude: columnFiniteDouble(stmt, 3),
                    longitude: columnFiniteDouble(stmt, 4),
                    isActive: sqlite3_column_int(stmt, 5) != 0,
                    radius: columnFiniteDouble(stmt, 6),
                    minDwellMinutes: Int(sqlite3_column_int(stmt, 7))
                ))
            }
        }
        sqlite3_finalize(stmt)

        var auxBlobs: [String: Data] = [:]
        stmt = nil
        if sqlite3_prepare_v2(srcDB, "SELECT key, payload FROM app_backup_state;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let k = colText(stmt, 0) else { continue }
                let bytes = sqlite3_column_blob(stmt, 1)
                let len = Int(sqlite3_column_bytes(stmt, 1))
                if let bytes { auxBlobs[k] = Data(bytes: bytes, count: len) }
            }
        }
        sqlite3_finalize(stmt)

        var exportedAt: Date?
        let now = Date()
        if let data = auxBlobs["backup_exported_at"],
           let interval = try? JSONDecoder().decode(TimeInterval.self, from: data),
           interval > 0 {
            let d = Date(timeIntervalSince1970: interval)
            if d <= now.addingTimeInterval(300) { exportedAt = d }
        }
        if exportedAt == nil, let fallbackModified, fallbackModified <= now.addingTimeInterval(300) {
            exportedAt = fallbackModified
        }

        return ParsedBackupPayload(
            chunks: addedChunks,
            stays: addedStays,
            backupOpenIDs: backupOpenIDs,
            trips: addedTrips,
            privacyZones: addedZones,
            placeRules: addedRules,
            exportedAt: exportedAt,
            auxBlobs: auxBlobs,
            errorMessage: nil
        )
    }

    // MARK: - TrackChunk CRUD

    func insertChunk(_ chunk: TrackChunk) {
        guard let db else { return }
        let sql = """
        INSERT OR REPLACE INTO track_chunks
        (id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, source_raw, points_data)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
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
        bindOptionalText(stmt, 12, chunk.sourceRaw)
        _ = chunk.pointsData.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 13, raw.baseAddress, Int32(chunk.pointsData.count), SQLITE_TRANSIENT)
        }
        // 写盘失败时绝不更新内存，避免 UI 显示"已保存"但重启后数据消失的静默分叉。
        guard sqlite3_step(stmt) == SQLITE_DONE else { return }

        if let idx = chunks.firstIndex(where: { $0.id == chunk.id }) {
            chunks[idx] = chunk
        } else {
            chunks.append(chunk)
            chunks.sort { $0.startDate < $1.startDate }
        }
    }

    @discardableResult
    func insertChunksBatch(_ newChunks: [TrackChunk]) -> Bool {
        guard !newChunks.isEmpty else { return true }
        let sql = """
        INSERT OR REPLACE INTO track_chunks
        (id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, source_raw, points_data)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let committed = runTransaction { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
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
                bindOptionalText(stmt, 12, chunk.sourceRaw)
                _ = chunk.pointsData.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 13, raw.baseAddress, Int32(chunk.pointsData.count), SQLITE_TRANSIENT)
                }
                if sqlite3_step(stmt) != SQLITE_DONE { return false }
            }
            return true
        }
        guard committed else { return false }

        var map = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0) })
        for chunk in newChunks { map[chunk.id] = chunk }
        chunks = map.values.sorted { $0.startDate < $1.startDate }
        return true
    }

    /// 在同一个 SQLite 事务内完成「删除旧切片 + 写入新切片」，并同步更新内存。
    /// 用于异步出行方式分类完成后替换切片，避免主流程在删与写之间读到缺这段时间线的 chunks。
    @discardableResult
    func replaceChunk(id: UUID, with newChunks: [TrackChunk]) -> Bool {
        guard !newChunks.isEmpty else { return deleteChunk(id: id) }
        let insertSQL = """
        INSERT OR REPLACE INTO track_chunks
        (id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, source_raw, points_data)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let committed = runTransaction { db in
            var delStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM track_chunks WHERE id = ?;", -1, &delStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(delStmt) }
            bindText(delStmt, 1, id.uuidString)
            guard sqlite3_step(delStmt) == SQLITE_DONE else { return false }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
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
                bindOptionalText(stmt, 12, chunk.sourceRaw)
                _ = chunk.pointsData.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 13, raw.baseAddress, Int32(chunk.pointsData.count), SQLITE_TRANSIENT)
                }
                if sqlite3_step(stmt) != SQLITE_DONE { return false }
            }
            return true
        }
        guard committed else { return false }

        var map = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0) })
        map[id] = nil
        for chunk in newChunks { map[chunk.id] = chunk }
        chunks = map.values.sorted { $0.startDate < $1.startDate }
        recordChunkSuccessors(of: id, with: newChunks.map(\.id))
        return true
    }

    /// 记录一次拆分产生的后继关系，并淘汰过早的映射。
    private func recordChunkSuccessors(of id: UUID, with successorIDs: [UUID]) {
        let ids = successorIDs.filter { $0 != id }
        guard !ids.isEmpty else { return }
        chunkSuccessors[id] = ids
        chunkSuccessorOrder.removeAll { $0 == id }
        chunkSuccessorOrder.append(id)
        // 上限只是防止长时间录制后无限增长；被淘汰的只会是很早以前的拆分，
        // 那时已经不可能还有视图拿着旧 ID 在等结果。
        let limit = 512
        guard chunkSuccessorOrder.count > limit else { return }
        let overflow = chunkSuccessorOrder.prefix(chunkSuccessorOrder.count - limit)
        for root in overflow { chunkSuccessors[root] = nil }
        chunkSuccessorOrder.removeFirst(overflow.count)
    }

    /// 作废全部拆分映射。轨迹被整体替换后旧 ID 可能在新数据里重新出现，
    /// 但那已经不是本机那次拆分的后继，继续沿用会把无关切片当成后继。
    private func invalidateChunkSuccessors() {
        chunkSuccessors.removeAll(keepingCapacity: true)
        chunkSuccessorOrder.removeAll(keepingCapacity: true)
    }

    /// 某个切片现在对应的、确实存在的切片。
    /// 沿拆分链一路走到末端，中间 ID 不存在也照样展开（它自己可能又被拆过）：
    /// - 没被拆过 → 它本身，不存在就是空数组；
    /// - 被拆过 → 返回后继链末端的现存切片；链上某个中间 ID 因撤销 / 导入重新出现时，
    ///   它自己已被再拆过，所以不能再把这个过时的中间段算进来；
    /// - 整条后继链一个都没找到 → 退回仍存在的本体（撤销把原切片写回、拆分段全部删除）；
    /// - 本体和后继都不存在 → 空数组。
    func successorChunks(of id: UUID, in current: [TrackChunk]) -> [TrackChunk] {
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var added: Set<UUID> = []
        var expanded: Set<UUID> = []

        func collect(_ node: UUID) -> [TrackChunk] {
            // 每个 ID 只展开一次，拆分关系成环时在这里停下。
            guard expanded.insert(node).inserted else { return [] }
            var found: [TrackChunk] = []
            for successor in chunkSuccessors[node] ?? [] {
                found.append(contentsOf: collect(successor))
            }
            // 后继链一个都没找到时才退回本体。
            if found.isEmpty, let hit = byID[node], added.insert(node).inserted {
                found.append(hit)
            }
            return found
        }

        return collect(id)
    }

    func updateChunkMode(id: UUID, mode: MovementMode) {
        guard var chunk = chunks.first(where: { $0.id == id }) else { return }
        chunk.modeRaw = mode.rawValue
        insertChunk(chunk)
    }

    @discardableResult
    func deleteChunk(id: UUID) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM track_chunks WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        chunks.removeAll { $0.id == id }
        return true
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
        let rebuilt = TrackChunk(id: chunk.id, points: pts, mode: chunk.mode, tripID: chunk.tripID, sourceRaw: chunk.sourceRaw)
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
                let rebuilt = TrackChunk(id: chunk.id, points: remaining, mode: chunk.mode, tripID: chunk.tripID, sourceRaw: chunk.sourceRaw)
                insertChunk(rebuilt)
            }
        }
    }

    // MARK: - Stay CRUD

    @discardableResult
    func upsertStay(_ stay: Stay, notify: Bool = true) -> Bool {
        guard let db else { return false }
        // 写盘失败时绝不更新内存，避免 UI 显示"已保存"但重启后数据消失的静默分叉。
        guard writeStayRow(stay, db: db) else { return false }
        if let idx = stays.firstIndex(where: { $0.id == stay.id }) {
            stays[idx] = stay
        } else if !notify {
            stays.append(stay)
        } else {
            let insertIdx = stays.firstIndex { $0.arrival <= stay.arrival } ?? stays.endIndex
            stays.insert(stay, at: insertIdx)
        }
        if notify {
            sanitizeOverlappingStays(around: stay.arrival)
            if stay.departure == nil { enforceSingleOpenStay() }
        }
        return true
    }

    @discardableResult
    func insertStaysBatch(_ newStays: [Stay]) -> Bool {
        guard !newStays.isEmpty else { return true }
        let committed = runTransaction { db in
            for stay in newStays {
                if !writeStayRow(stay, db: db) { return false }
            }
            return true
        }
        guard committed else { return false }
        stays.append(contentsOf: newStays)
        stays.sort { $0.arrival > $1.arrival }
        return true
    }

    @discardableResult
    func updateStaysBatch(_ updated: [Stay]) -> Bool {
        guard !updated.isEmpty else { return true }
        let committed = runTransaction { db in
            for stay in updated {
                if !writeStayRow(stay, db: db) { return false }
            }
            return true
        }
        guard committed else { return false }
        var map = Dictionary(uniqueKeysWithValues: stays.map { ($0.id, $0) })
        for stay in updated { map[stay.id] = stay }
        stays = map.values.sorted { $0.arrival > $1.arrival }
        if updated.contains(where: { $0.departure == nil }) { enforceSingleOpenStay() }
        return true
    }

    @discardableResult
    func deleteStay(id: UUID) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM stays WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        // 仅在真正删库成功后才登记相册黑名单，避免把仍在库中的记录误标为"已删除"。
        if let existing = stays.first(where: { $0.id == id }), existing.isFromPhotos {
            DeletedPhotoVisits.remember(existing)
        }
        stays.removeAll { $0.id == id }
        return true
    }

    @discardableResult
    func deleteStays(ids: Set<UUID>, createAutoBackup: Bool = true) -> Bool {
        guard !ids.isEmpty else { return true }
        if createAutoBackup && ids.count >= 2 {
            self.createAutoBackup(reason: .beforeBatchDelete, skipIfEmpty: true)
        }
        let committed = runTransaction { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM stays WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
            for id in ids {
                sqlite3_reset(stmt)
                bindText(stmt, 1, id.uuidString)
                if sqlite3_step(stmt) != SQLITE_DONE { return false }
            }
            return true
        }
        guard committed else { return false }
        DeletedPhotoVisits.remember(stays.filter { ids.contains($0.id) && $0.isFromPhotos })
        stays.removeAll { ids.contains($0.id) }
        return true
    }

    /// 手动合并多条停留记录（参考 Rond 合并到访记录）：
    /// 保留最早到达时间与最晚离开时间（若包含正在进行的停留则保持 nil），
    /// 使用选中的地点与类型，合并备注与采样数，并清理区间内极短漂移轨迹。
    @discardableResult
    func mergeStays(
        ids: Set<UUID>,
        preferredPlaceStayID: UUID,
        preferredCategoryRaw: String?,
        preferredIsLandmark: Bool
    ) -> (merged: Stay, removedIDs: Set<UUID>)? {
        let targets = stays.filter { ids.contains($0.id) }.sorted { $0.arrival < $1.arrival }
        guard targets.count >= 2 else { return nil }

        let placeSource = targets.first(where: { $0.id == preferredPlaceStayID }) ?? targets[0]
        let openTarget = targets.first(where: { $0.departure == nil })
        let survivorID = openTarget?.id ?? placeSource.id

        let mergedArrival = targets.map(\.arrival).min() ?? placeSource.arrival
        let mergedDeparture: Date? = openTarget != nil ? nil : targets.compactMap(\.departure).max()

        var merged = placeSource
        merged.id = survivorID
        merged.arrival = mergedArrival
        merged.departure = mergedDeparture
        merged.sampleCount = max(1, targets.reduce(0) { $0 + $1.sampleCount })
        merged.categoryRaw = preferredCategoryRaw
        merged.isLandmark = preferredIsLandmark
        if preferredCategoryRaw != nil {
            merged.isUserLabeled = true
        }
        // 只要合并来源里包含非相册记录（实时定位/导入轨迹），就清除相册来源标记，避免被当作纯相册停留误裁剪
        if targets.contains(where: { !$0.isFromPhotos }) {
            merged.sourceRaw = nil
        }
        if targets.contains(where: { $0.tagState == .tagged }) {
            merged.tagState = .tagged
        }

        let mergedNotes = targets
            .compactMap { $0.note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            .removingDuplicates()
        merged.note = mergedNotes.isEmpty ? nil : mergedNotes.joined(separator: "\n")

        if merged.moodRaw == nil {
            merged.moodRaw = targets.compactMap(\.moodRaw).first
        }

        let removeIDs = Set(targets.map(\.id).filter { $0 != survivorID })
        // 「删旧记录 + 写 merged」必须在一个事务里原子完成：分两步走时，一旦写 merged 失败
        // （磁盘满 / 库被锁），被合并的停留已经从库和内存里消失，合并结果又从未落地，
        // 而 UI 仍会提示合并成功 —— 用户数据净损失。这里失败就整步回滚，原始记录保持不变。
        // 事务内顺序仍是「先删后写」，最后才做重叠检查，防止 sanitizeOverlappingStays 把 merged 与待删旧记录冲突后双双删掉。
        let committed = runTransaction { db in
            if !removeIDs.isEmpty {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "DELETE FROM stays WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
                defer { sqlite3_finalize(stmt) }
                for id in removeIDs {
                    sqlite3_reset(stmt)
                    bindText(stmt, 1, id.uuidString)
                    if sqlite3_step(stmt) != SQLITE_DONE { return false }
                }
            }
            return writeStayRow(merged, db: db)
        }
        guard committed else { return nil }
        // 记入「已删除的照片停留」，否则这些照片会被重新导入成重复停留。
        DeletedPhotoVisits.remember(targets.filter { removeIDs.contains($0.id) && $0.isFromPhotos })
        stays.removeAll { removeIDs.contains($0.id) }
        if let idx = stays.firstIndex(where: { $0.id == merged.id }) {
            stays[idx] = merged
        } else {
            stays.append(merged)
        }
        stays.sort { $0.arrival > $1.arrival }
        sanitizeOverlappingStays(around: merged.arrival)

        // 清理完全夹在合并后停留区间内的极短（<150m）漂移轨迹
        let upperEnd = mergedDeparture ?? Date()
        let jitterChunkIDs = chunks.compactMap { chunk -> UUID? in
            guard chunk.distance < 150,
                  chunk.startDate >= mergedArrival.addingTimeInterval(-60),
                  chunk.endDate <= upperEnd.addingTimeInterval(60) else { return nil }
            return chunk.id
        }
        for cid in jitterChunkIDs {
            deleteChunk(id: cid)
        }

        return (merged, removeIDs)
    }

    // MARK: - Trip CRUD

    @discardableResult
    func upsertTrip(_ trip: Trip) -> Bool {
        guard let db else { return false }
        let sql = """
        INSERT OR REPLACE INTO trips (id, title, start_date, end_date, notes, cover_emoji, activity_raw)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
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
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }

        if let idx = trips.firstIndex(where: { $0.id == trip.id }) {
            trips[idx] = trip
        } else {
            trips.append(trip)
            trips.sort { $0.startDate > $1.startDate }
        }
        return true
    }

    @discardableResult
    func deleteTrip(id: UUID) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM trips WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        trips.removeAll { $0.id == id }
        return true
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

    @discardableResult
    func upsertPrivacyZone(_ zone: PrivacyZone) -> Bool {
        guard let db else { return false }
        let sql = "INSERT OR REPLACE INTO privacy_zones (id, name, latitude, longitude, radius) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, zone.id.uuidString)
        bindText(stmt, 2, zone.name)
        sqlite3_bind_double(stmt, 3, zone.latitude)
        sqlite3_bind_double(stmt, 4, zone.longitude)
        sqlite3_bind_double(stmt, 5, zone.radius)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }

        if let idx = privacyZones.firstIndex(where: { $0.id == zone.id }) {
            privacyZones[idx] = zone
        } else {
            privacyZones.append(zone)
        }
        return true
    }

    @discardableResult
    func deletePrivacyZone(id: UUID) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM privacy_zones WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        privacyZones.removeAll { $0.id == id }
        return true
    }

    func privacyZone(containing coord: CLLocationCoordinate2D) -> PrivacyZone? {
        privacyZones.first { $0.contains(coord) }
    }

    func isCoordinatePrivate(_ coord: CLLocationCoordinate2D) -> Bool {
        privacyZones.contains { $0.contains(coord) }
    }

    // MARK: - PlaceRule CRUD

    @discardableResult
    func upsertPlaceRule(_ rule: PlaceRule) -> Bool {
        guard let db else { return false }
        let sql = "INSERT OR REPLACE INTO place_rules (id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, rule.id.uuidString)
        bindText(stmt, 2, rule.name)
        bindOptionalText(stmt, 3, rule.categoryRaw)
        sqlite3_bind_double(stmt, 4, rule.latitude)
        sqlite3_bind_double(stmt, 5, rule.longitude)
        sqlite3_bind_int(stmt, 6, rule.isActive ? 1 : 0)
        sqlite3_bind_double(stmt, 7, rule.radius)
        sqlite3_bind_int(stmt, 8, Int32(rule.minDwellMinutes))
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }

        if let idx = placeRules.firstIndex(where: { $0.id == rule.id }) {
            placeRules[idx] = rule
        } else {
            placeRules.append(rule)
        }
        deduplicatePlaceRules(preferring: rule.id)
        return true
    }

    @discardableResult
    func deletePlaceRule(id: UUID) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM place_rules WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        placeRules.removeAll { $0.id == id }
        return true
    }

    func placeRule(for stay: Stay) -> PlaceRule? {
        // ⚠️ 原实现只按「距离最近 + 落在半径内」选规则，**完全不校验名称**：
        // 停留点落在多条规则半径内时（比如 35m 的「某某单位」旁边有个 150m 的「某某商务中心」，
        // 两个圈本来就重叠），纯距离最近者胜出，于是停留点被认到另一个地点的规则上。
        // 后果是详情页的蓝圈画在别人家、地点页点 A 打开的却是 B、
        // 以及用户报的「点某某场馆，调整跳出来的却是邻居地点，而邻居在地点页只有一条」。
        let containing = placeRules.filter { $0.location.distance(from: stay.location) <= $0.radius }
        let sameName = containing.filter { PlaceMatch.sameDisplayName(stay: stay, rule: $0) }
        if let hit = sameName.min(by: { $0.location.distance(from: stay.location) < $1.location.distance(from: stay.location) }) {
            return hit
        }
        // 半径内没有同名规则时，**只有这条停留还没有自己的地点身份**才退回纯距离：
        // 自动识别出的地名与规则名对不上，但它确实落在圈里，按距离认领是对的。
        //
        // ⚠️ 但这条停留已经**有名字**（用户手动命名过、或 PlaceTagger 识别出了 POI）时绝不能退回纯距离：
        // 那样「某某场馆」会因为离 150m 的「某某商务中心」只有 80m 而被它认领，
        // 用户点自己的停留点、弹出来的却是邻居地点的编辑器。半径重叠是常态，
        // 一个大圈本来就会盖住旁边一整片别的地点。
        //
        // 已命名的停留认不到同名规则 = 它不属于任何已有规则，交给调用方按「新建规则」处理，
        // 绝不能替它认一条邻居的规则。
        if PlaceMatch.displayName(of: stay) == nil,
           let hit = containing.min(by: { $0.location.distance(from: stay.location) < $1.location.distance(from: stay.location) }) {
            return hit
        }
        // 同一地点的第二次到访，停留质心可能落在活跃半径之外（园区较大、GPS 漂移）。
        // 按名字兜底认回原来的活跃点位，否则详情页会显示成"新点位 + 默认 150 米"。
        // 1 公里以外同名的不认，避免把异地同名地点错误吸附过来。
        guard let name = PlaceMatch.displayName(of: stay) else { return nil }
        return placeRules
            .filter {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
                    && $0.location.distance(from: stay.location) <= 1000
            }
            .min(by: { $0.location.distance(from: stay.location) < $1.location.distance(from: stay.location) })
    }

    func activePlaceRule(containing location: CLLocation, tolerance: CLLocationDistance = 0) -> PlaceRule? {
        placeRules
            .filter { $0.isActive && $0.location.distance(from: location) <= $0.radius + tolerance }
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

    @discardableResult
    func deleteAllData() -> Bool {
        createAutoBackup(reason: .beforeClearAll, skipIfEmpty: true)
        // 6 条 DELETE 必须原子执行：逐条自动提交时，中间某条失败会留下
        // 「库已半清空、内存与独立存储却全部保留」的分叉 —— UI 仍显示全部数据、
        // 重启后数据消失；用户重试时自动快照还会基于半清空的库再打一份，把可回退的旧快照挤掉。
        let cleared = runTransaction { _ in
            let r1 = execute("DELETE FROM track_chunks;")
            let r2 = execute("DELETE FROM stays;")
            let r3 = execute("DELETE FROM trips;")
            let r4 = execute("DELETE FROM privacy_zones;")
            let r5 = execute("DELETE FROM place_rules;")
            let r6 = execute("DELETE FROM app_backup_state;")
            return r1 && r2 && r3 && r4 && r5 && r6
        }
        // 任一 DELETE 失败都视为清空未完成：runTransaction 已自动 ROLLBACK，
        // 内存状态与独立存储保持不动，避免"UI 已清空但重启后数据复活"。
        guard cleared else { return false }
        DeletedPhotoVisits.clear()
        invalidateChunkSuccessors()
        chunks = []
        stays = []
        trips = []
        privacyZones = []
        placeRules = []

        // 同步彻底清空所有独立存储的足迹与个人数据
        VisaStore.shared.replaceAll([])
        ChinaRegionsStore.shared.clearAll()
        BorderStampOverrides.save(BorderStampOverridePayload())
        BorderStampOverrideStore.shared.bump()
        MustSeeUserStore.shared.clearAll()
        BlindBoxStore.shared.replaceAll([])
        CalendarExportService.shared.restoreFromBackup([], merge: false)
        PlaceCategoryPreferences.shared.resetAll()
        ProfileAvatarStore.shared.removeAvatar()

        let ud = UserDefaults.standard
        for key in [
            "wt16.profile.name",
            "wt16.profile.subtitle",
            "wt16.profile.nationality",
            "wt16.passport.theme",
            "wt16.trips.dismissedDiscovered",
            "wt16.journey.route"
        ] {
            ud.removeObject(forKey: key)
        }
        Task { await StintPhotoFetcher.shared.invalidateCaches() }
        return true
    }

    @discardableResult
    func deleteData(
        scope: BackupScope,
        dateRange: ClosedRange<Date>? = nil,
        skipAutoBackup: Bool = false
    ) -> (success: Bool, chunks: Int, stays: Int, trips: Int) {
        if scope == .all && dateRange == nil {
            let counts = (chunks.count, stays.count, trips.count)
            let ok = deleteAllData()
            return (ok, counts.0, counts.1, counts.2)
        }
        guard !scope.isEmpty else { return (true, 0, 0, 0) }
        if !skipAutoBackup {
            createAutoBackup(reason: .beforeBatchDelete, skipIfEmpty: true)
        }

        var sqlStatements: [String] = []

        if scope.contains(.tracks) {
            if let range = dateRange {
                let startTS = range.lowerBound.timeIntervalSince1970
                let endTS = range.upperBound.timeIntervalSince1970
                sqlStatements.append("DELETE FROM track_chunks WHERE end_date >= \(startTS) AND start_date <= \(endTS);")
            } else {
                sqlStatements.append("DELETE FROM track_chunks;")
            }
        }

        if scope.contains(.stays) {
            if let range = dateRange {
                let startTS = range.lowerBound.timeIntervalSince1970
                let endTS = range.upperBound.timeIntervalSince1970
                // 仅删除已结束的停留，保护正在进行中的 openStay（departure IS NULL）
                sqlStatements.append("DELETE FROM stays WHERE departure IS NOT NULL AND departure >= \(startTS) AND arrival <= \(endTS);")
            } else {
                sqlStatements.append("DELETE FROM stays;")
            }
        }

        if scope.contains(.trips) {
            if let range = dateRange {
                let startTS = range.lowerBound.timeIntervalSince1970
                let endTS = range.upperBound.timeIntervalSince1970
                sqlStatements.append("DELETE FROM trips WHERE COALESCE(end_date, start_date) >= \(startTS) AND start_date <= \(endTS);")
            } else {
                sqlStatements.append("DELETE FROM trips;")
            }
        }

        if scope.contains(.placesAndPrivacy) {
            sqlStatements.append("DELETE FROM place_rules;")
            sqlStatements.append("DELETE FROM privacy_zones;")
        }

        if scope.contains(.chinaRegions) {
            sqlStatements.append("DELETE FROM app_backup_state WHERE key = 'china_regions';")
        }

        if scope.contains(.passportAndExtras) {
            sqlStatements.append("DELETE FROM app_backup_state WHERE key IN ('visas','border_overrides','must_see','blind_box','place_category_prefs','calendar_exported_ids','anti_drift_config','visit_rules','deleted_photo_visits','user_prefs');")
        }

        let txCommitted = runTransaction { db in
            for sql in sqlStatements {
                if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                    return false
                }
            }
            return true
        }
        guard txCommitted else { return (false, 0, 0, 0) }

        var removedChunks = 0
        var removedStays = 0
        var removedTrips = 0

        if scope.contains(.tracks) {
            invalidateChunkSuccessors()
            if let range = dateRange {
                let before = chunks.count
                chunks.removeAll { $0.endDate >= range.lowerBound && $0.startDate <= range.upperBound }
                removedChunks = before - chunks.count
            } else {
                removedChunks = chunks.count
                chunks = []
            }
            cachedDayChunks.removeAll()
        }

        if scope.contains(.stays) {
            if let range = dateRange {
                let before = stays.count
                stays.removeAll {
                    guard let dep = $0.departure else { return false }
                    return dep >= range.lowerBound && $0.arrival <= range.upperBound
                }
                removedStays = before - stays.count
            } else {
                removedStays = stays.count
                DeletedPhotoVisits.clear()
                stays = []
            }
            cachedDayStays.removeAll()
        }

        if scope.contains(.trips) {
            if let range = dateRange {
                let before = trips.count
                trips.removeAll { ($0.endDate ?? $0.startDate) >= range.lowerBound && $0.startDate <= range.upperBound }
                removedTrips = before - trips.count
            } else {
                removedTrips = trips.count
                trips = []
            }
        }

        if scope.contains(.placesAndPrivacy) {
            placeRules = []
            privacyZones = []
        }

        if scope.contains(.chinaRegions) {
            ChinaRegionsStore.shared.clearAll()
        }

        if scope.contains(.passportAndExtras) {
            VisaStore.shared.replaceAll([])
            BorderStampOverrides.save(BorderStampOverridePayload())
            BorderStampOverrideStore.shared.bump()
            MustSeeUserStore.shared.clearAll()
            BlindBoxStore.shared.replaceAll([])
            CalendarExportService.shared.restoreFromBackup([], merge: false)
            PlaceCategoryPreferences.shared.resetAll()
            ProfileAvatarStore.shared.removeAvatar()
            let ud = UserDefaults.standard
            for key in [
                "wt16.profile.name",
                "wt16.profile.subtitle",
                "wt16.profile.nationality",
                "wt16.passport.theme",
                "wt16.trips.dismissedDiscovered",
                "wt16.journey.route"
            ] {
                ud.removeObject(forKey: key)
            }
        }

        if scope.contains(.stays) || scope.contains(.tracks) {
            Task { await StintPhotoFetcher.shared.invalidateCaches() }
        }
        return (true, removedChunks, removedStays, removedTrips)
    }

    // MARK: - Queries

    func chunks(on day: Date) -> [TrackChunk] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        if let hit = cachedDayChunks[start] { return hit }
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let result = chunks.filter { $0.endDate >= start && $0.startDate < end }
        if cachedDayChunks.count >= 64 { cachedDayChunks.removeAll(keepingCapacity: true) }
        cachedDayChunks[start] = result
        return result
    }

    func stays(on day: Date) -> [Stay] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        if let hit = cachedDayStays[start] { return hit }
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let now = Date()
        let result = stays.filter { stay in
            let dep = stay.departure ?? now
            return dep >= start && stay.arrival < end
        }.sorted { $0.arrival < $1.arrival }
        if cachedDayStays.count >= 64 { cachedDayStays.removeAll(keepingCapacity: true) }
        cachedDayStays[start] = result
        return result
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

    /// 批量调用 `applyKnownName` 前预计算一次「未受 PlaceRule 管辖的历史自定义地点」网格索引。
    /// 原实现每次调用都要全表扫描（stays × placeRules）再取最近点，批量恢复时是主线程 O(N²)；
    /// 预建索引后单次查询只扫 3×3 邻格，整体降到 O(N)。
    struct NamedPlaceIndex {
        private struct Cell: Hashable {
            let lat: Int
            let lon: Int
        }

        /// 纬度格宽 0.001° ≈ 111m；经度格宽按 cos(lat) 放大，保证高纬度地区格宽仍 ≥ 约 111m。
        /// 兜底匹配半径只有 80m，因此查询 3×3 邻格必然覆盖全部候选。
        private static let latCellSize: Double = 0.001

        private var buckets: [Cell: [Stay]] = [:]

        init(stays: [Stay], placeRules: [PlaceRule]) {
            for candidate in stays {
                guard candidate.customName != nil else { continue }
                let governed = placeRules.contains { rule in
                    rule.location.distance(from: candidate.location) <= max(rule.radius, 80)
                        || rule.name == candidate.customName
                }
                guard !governed else { continue }
                buckets[Self.cell(for: candidate), default: []].append(candidate)
            }
        }

        private static func cell(for stay: Stay) -> Cell {
            // ⚠️ `Int(Double)` 遇 NaN/±Infinity 是运行时陷阱。停留坐标来自用户/相册/导入，
            // 脏数据必须在这里就归零，不能让 NaN 走进格子号计算。
            let lat = stay.latitude.isFinite ? stay.latitude : 0
            let lon = stay.longitude.isFinite ? stay.longitude : 0
            let lonCellSize = latCellSize / max(0.2, cos(lat * .pi / 180.0))
            return Cell(
                lat: Int(floor(lat / latCellSize)),
                lon: Int(floor(lon / lonCellSize))
            )
        }

        /// 返回距离 `stay` 最近且不超过 `radius` 的候选，语义与原全表 `min(by:)` 后再判半径一致。
        func nearest(to stay: Stay, within radius: CLLocationDistance) -> Stay? {
            let origin = Self.cell(for: stay)
            var best: Stay?
            var bestDistance = CLLocationDistance.greatestFiniteMagnitude
            for dLat in -1...1 {
                for dLon in -1...1 {
                    guard let bucket = buckets[Cell(lat: origin.lat + dLat, lon: origin.lon + dLon)] else { continue }
                    for candidate in bucket {
                        let distance = candidate.location.distance(from: stay.location)
                        if distance <= radius, distance < bestDistance {
                            bestDistance = distance
                            best = candidate
                        }
                    }
                }
            }
            return best
        }
    }

    func applyKnownName(
        to stay: inout Stay,
        preferredRule: PlaceRule? = nil,
        tolerance: CLLocationDistance = 0,
        namedIndex: NamedPlaceIndex? = nil
    ) {
        if let rule = preferredRule ?? activePlaceRule(containing: stay.location, tolerance: tolerance) {
            stay.customName = rule.name
            if let raw = rule.categoryRaw {
                stay.categoryRaw = raw
                stay.isLandmark = (raw == "sight" || raw == "MKPOICategoryLandmark")
            }
            return
        }
        if inactivePlaceRule(containing: stay.location) != nil {
            return
        }
        // 兜底匹配未配置 PlaceRule 的历史自定义地点时，跳过已受 PlaceRule 管辖的地点，
        // 避免把某个已将活跃半径调小（如 40m）的地点在 100m 外又错误吸附回来。
        let fallbackRadius: CLLocationDistance = 80
        let match: Stay?
        if let namedIndex {
            match = namedIndex.nearest(to: stay, within: fallbackRadius)
        } else {
            let named = stays.filter { candidate in
                guard candidate.customName != nil else { return false }
                return !placeRules.contains { rule in
                    rule.location.distance(from: candidate.location) <= max(rule.radius, 80)
                        || rule.name == candidate.customName
                }
            }
            match = named
                .min(by: { $0.location.distance(from: stay.location) < $1.location.distance(from: stay.location) })
                .flatMap { $0.location.distance(from: stay.location) <= fallbackRadius ? $0 : nil }
        }
        if let match {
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

    /// 返回当前停留点附近（同一 PlaceRule 半径内或默认 80 米内）的「其他」历史停留条数
    func nearbyOtherStaysCount(for stay: Stay, radius overrideRadius: CLLocationDistance? = nil) -> Int {
        let radius: CLLocationDistance = overrideRadius ?? placeRule(for: stay)?.radius ?? 80
        return stays.reduce(0) { acc, other in
            guard other.id != stay.id else { return acc }
            return acc + (other.location.distance(from: stay.location) <= radius ? 1 : 0)
        }
    }

    /// 仅更新单条停留记录的名称、类型、位置与备注（不影响附近其他历史记录及已有 PlaceRule）
    func updateSingleStay(
        _ stay: Stay,
        to name: String?,
        categoryRaw: String?,
        updateCategory: Bool = true,
        note: String? = nil,
        coordinate: CLLocationCoordinate2D? = nil,
        street: String? = nil,
        placeName: String? = nil
    ) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        var updated = stays.first(where: { $0.id == stay.id }) ?? stay
        updated.customName = trimmed
        if let coordinate {
            updated.latitude = coordinate.latitude
            updated.longitude = coordinate.longitude
        }
        if let street, !street.isEmpty {
            updated.street = street
        }
        if let placeName, !placeName.isEmpty {
            updated.placeName = placeName
        }
        if updateCategory {
            updated.categoryRaw = categoryRaw
            updated.isLandmark = (categoryRaw == "sight" || categoryRaw == "MKPOICategoryLandmark")
            if categoryRaw != nil {
                updated.isUserLabeled = true
            } else if trimmed == nil {
                updated.isUserLabeled = false
            }
        }
        if trimmed != nil {
            updated.isUserLabeled = true
        }
        updated.note = trimmedNote
        upsertStay(updated)
    }

    func renameNearby(
        _ stay: Stay,
        to name: String?,
        categoryRaw: String?,
        updateCategory: Bool = true,
        note: String? = nil,
        coordinate: CLLocationCoordinate2D? = nil,
        street: String? = nil,
        placeName: String? = nil,
        radius overrideRadius: CLLocationDistance? = nil
    ) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let originalCustom = stay.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        // 改规则前先按**修改前**的坐标锁定它是谁：下面 `updateStaysBatch` 会把这批停留的坐标
        // 搬到 `coordinate`，之后再 `placeRule(for: stay)` 就可能认到别人家的规则上。
        let originalRule = placeRule(for: stay)
        let radius: CLLocationDistance = overrideRadius ?? originalRule?.radius ?? 80
        var changed: [Stay] = []
        for var other in stays where other.id == stay.id || other.location.distance(from: stay.location) <= radius {
            // 严禁按半径误覆盖附近已被用户明确命名为「不同自定义名称」的其他地点（如 60m 外的「家」或「公司」）
            if other.id != stay.id,
               let otherCustom = other.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               otherCustom != originalCustom {
                continue
            }
            other.customName = trimmed
            if let coordinate {
                other.latitude = coordinate.latitude
                other.longitude = coordinate.longitude
            }
            if let street, !street.isEmpty {
                other.street = street
            }
            if let placeName, !placeName.isEmpty {
                other.placeName = placeName
            }
            if updateCategory {
                other.categoryRaw = categoryRaw
                other.isLandmark = (categoryRaw == "sight" || categoryRaw == "MKPOICategoryLandmark")
                if categoryRaw != nil {
                    other.isUserLabeled = true
                } else if trimmed == nil {
                    other.isUserLabeled = false
                }
            }
            if trimmed != nil {
                other.isUserLabeled = true
            }
            if other.id == stay.id {
                other.note = trimmedNote
            }
            changed.append(other)
        }
        updateStaysBatch(changed)
        // ⚠️ 只能改**这批停留原本就属于的那条规则**（`originalRule`，按修改前坐标认定的）。
        // 原实现在 `updateStaysBatch` 之后才 `placeRule(for: stay)`：坐标已经搬到新位置，
        // 落在邻居规则半径内时就会把**邻居的规则**改名并搬走 —— A 地点的规则被搬到 B 的位置，
        // 之后两个地点的归属全部错乱。用户报的「点某某单位打开的却是某某商务中心」正是这条路径的后果。
        guard var existingRule = originalRule else { return }
        if let trimmed {
            existingRule.name = trimmed
        } else if let fallback = stay.placeName ?? stay.street ?? stay.city {
            existingRule.name = fallback
        }
        if let coordinate {
            existingRule.latitude = coordinate.latitude
            existingRule.longitude = coordinate.longitude
        }
        if updateCategory {
            existingRule.categoryRaw = categoryRaw
        }
        upsertPlaceRule(existingRule)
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

        // 清除范围内同地点的自定义名称与自定义类型，严格跳过附近已明确命名为「不同名称」的其他地点
        let targetCustom = stay.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? matchedRule?.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        var changed: [Stay] = []
        for var other in stays where other.id == stay.id || other.location.distance(from: center) <= radius {
            if other.id != stay.id,
               let otherCustom = other.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               let targetCustom, otherCustom != targetCustom {
                continue
            }
            let needsReset = other.customName != nil || other.categoryRaw != nil || other.isLandmark || other.isUserLabeled
            guard needsReset else { continue }
            other.customName = nil
            other.categoryRaw = nil
            other.isLandmark = false
            other.isUserLabeled = false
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

    @discardableResult
    private func writePlaceRuleDirect(_ rule: PlaceRule) -> Bool {
        guard let db else { return false }
        let sql = "INSERT OR REPLACE INTO place_rules (id, name, category_raw, latitude, longitude, is_active, radius, min_dwell_minutes) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, rule.id.uuidString)
        bindText(stmt, 2, rule.name)
        bindOptionalText(stmt, 3, rule.categoryRaw)
        sqlite3_bind_double(stmt, 4, rule.latitude)
        sqlite3_bind_double(stmt, 5, rule.longitude)
        sqlite3_bind_int(stmt, 6, rule.isActive ? 1 : 0)
        sqlite3_bind_double(stmt, 7, rule.radius)
        sqlite3_bind_int(stmt, 8, Int32(rule.minDwellMinutes))
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        if let idx = placeRules.firstIndex(where: { $0.id == rule.id }) {
            placeRules[idx] = rule
        }
        return true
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

        let sourceCustom = sourceStay.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? sourceRule?.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        var changed: [Stay] = []
        for var other in stays where other.id == sourceStay.id || other.location.distance(from: sourceCenter) <= sourceRadius {
            if other.id != sourceStay.id,
               let otherCustom = other.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               otherCustom != sourceCustom, otherCustom != target.name {
                continue
            }
            other.customName = target.name
            other.isUserLabeled = true
            other.latitude = target.latitude
            other.longitude = target.longitude
            if let cat = target.categoryRaw {
                other.categoryRaw = cat
                other.isLandmark = (cat == "sight" || cat == "MKPOICategoryLandmark")
            }
            changed.append(other)
        }
        updateStaysBatch(changed)
        deduplicatePlaceRules(preferring: target.ruleID)
        sanitizeOverlappingStays()
        Task { await StintPhotoFetcher.shared.invalidateCaches() }
    }

    // MARK: - SQLite Helpers

    @discardableResult
    private func writeStayRow(_ stay: Stay, db: OpaquePointer) -> Bool {
        let sql = """
        INSERT OR REPLACE INTO stays
        (id, arrival, departure, latitude, longitude, sample_count, place_name, category_raw,
         street, city, region, country, country_code, is_landmark, tag_state_raw,
         custom_name, note, source_raw, time_zone_id, mood_raw, district, is_user_labeled)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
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
        bindOptionalText(stmt, 21, stay.district)
        sqlite3_bind_int(stmt, 22, stay.isUserLabeled ? 1 : 0)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func fetchAllChunksFromDB() -> [TrackChunk] {
        guard let db else { return [] }
        var result: [TrackChunk] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, start_date, end_date, distance, point_count, min_lat, max_lat, min_lon, max_lon, mode_raw, trip_id, source_raw, points_data FROM track_chunks ORDER BY start_date ASC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let startDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let endDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let distance = columnFiniteDouble(stmt, 3)
            let pointCount = Int(sqlite3_column_int(stmt, 4))
            let minLat = columnFiniteDouble(stmt, 5)
            let maxLat = columnFiniteDouble(stmt, 6)
            let minLon = columnFiniteDouble(stmt, 7)
            let maxLon = columnFiniteDouble(stmt, 8)
            let modeRaw = columnText(stmt, 9) ?? MovementMode.unknown.rawValue
            let tripID = columnText(stmt, 10).flatMap(UUID.init)
            let sourceRaw = columnText(stmt, 11)
            let bytes = sqlite3_column_blob(stmt, 12)
            let length = Int(sqlite3_column_bytes(stmt, 12))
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
                pointsData: data,
                sourceRaw: sourceRaw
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
               custom_name, note, source_raw, time_zone_id, mood_raw, district, is_user_labeled
        FROM stays ORDER BY arrival DESC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
            let arrival = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let departure: Date? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let lat = columnFiniteDouble(stmt, 3)
            let lon = columnFiniteDouble(stmt, 4)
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
            stay.district = columnText(stmt, 20)
            stay.isUserLabeled = sqlite3_column_int(stmt, 21) != 0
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
            let lat = columnFiniteDouble(stmt, 2)
            let lon = columnFiniteDouble(stmt, 3)
            let radius = columnFiniteDouble(stmt, 4)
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
            let lat = columnFiniteDouble(stmt, 3)
            let lon = columnFiniteDouble(stmt, 4)
            let isActive = sqlite3_column_int(stmt, 5) != 0
            let radius = columnFiniteDouble(stmt, 6)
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
