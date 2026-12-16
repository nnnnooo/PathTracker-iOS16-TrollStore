import Foundation
import CoreLocation
import MapKit
import UIKit

/// iOS 16 compatible place tagger using CLGeocoder + MKLocalPointsOfInterestRequest.
/// Uses ~10 km grid bucketing for photo-imported stays so thousands of photos only need
/// one reverse-geocode request per city/area instead of thousands of requests.
@MainActor
final class PlaceTagger: ObservableObject {
    @Published private(set) var isTagging = false
    @Published private(set) var pendingCount = 0
    @Published private(set) var progressText: String?
    @Published private(set) var isAmapBatchRefreshing = false
    @Published private(set) var amapBatchProgress: (done: Int, total: Int)?

    private let store: DataStore
    private let geocoder = CLGeocoder()
    private var needsAnotherPass = false
    private var cancelAmapBatchRequested = false
    private var cancelRequested = false
    private var activeTask: Task<Void, Never>?

    init(store: DataStore) {
        self.store = store
        self.pendingCount = store.stays.filter { $0.tagState == .pending }.count
    }

    /// 立即停止所有正在进行的地点/区域/高德批量识别任务（例如用户点击「删除所有数据」时）
    func cancelAll() {
        cancelRequested = true
        needsAnotherPass = false
        cancelAmapBatchRequested = true
        activeTask?.cancel()
        activeTask = nil
        geocoder.cancelGeocode()
        isTagging = false
        isAmapBatchRefreshing = false
        amapBatchProgress = nil
        progressText = nil
        pendingCount = 0
    }

    func enqueue() {
        guard !store.stays.isEmpty else {
            pendingCount = 0
            return
        }
        pendingCount = store.stays.filter { $0.tagState == .pending }.count
        guard !isTagging else { needsAnotherPass = true; return }
        cancelRequested = false
        isTagging = true
        activeTask = Task {
            repeat {
                needsAnotherPass = false
                await processPending()
            } while needsAnotherPass && !cancelRequested && !Task.isCancelled
            if !cancelRequested {
                isTagging = false
                progressText = nil
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
                activeTask = nil
            }
        }
    }

    /// 判断地名是否属于有效海域/水体（如「南海」「东海」「台湾海峡」「太平洋」等），这类海上/航拍照片不应被判定为识别失败
    nonisolated static func isWaterBodyName(_ raw: String?) -> Bool {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
        let cnSuffixes = ["海", "洋", "海峡", "海湾", "海域"]
        if cnSuffixes.contains(where: { name.hasSuffix($0) }) && name.count >= 2 && name.count <= 12 {
            return true
        }
        let lower = name.lowercased()
        let enTokens = ["sea", "ocean", "strait", "bay", "gulf", "channel"]
        return enTokens.contains(where: { lower.contains($0) })
    }

    func retryFailed() {
        let failed = store.stays.filter {
            if Self.isWaterBodyName($0.placeName ?? $0.street) { return false }
            return $0.tagState == .failed
                || ($0.customName == nil && ($0.countryCode == nil || ($0.city == nil && $0.placeName == nil)))
                || ($0.isFromTracks && $0.customName == nil && $0.placeName == nil && $0.street == nil)
        }.map { stay -> Stay in
            var copy = stay
            copy.tagState = .pending
            return copy
        }
        guard !failed.isEmpty else { return }
        store.updateStaysBatch(failed)
        enqueue()
    }

    /// 按需对单个停留点执行完整逆地理编码 + 商户 POI 识别（支持相册导入点与已标记点重新识别）
    @discardableResult
    func retagWithPOI(stayID: UUID) async -> Bool {
        guard var stay = store.stays.first(where: { $0.id == stayID }) else { return false }
        let prevTagging = isTagging
        if !prevTagging { isTagging = true }
        progressText = "正在识别此地点…"
        defer {
            if !prevTagging {
                isTagging = false
                progressText = nil
            }
        }
        let outcome = await tagSingle(&stay, lookupPOI: true, customGeocoder: CLGeocoder())
        guard outcome == .done else { return false }
        if var latest = store.stays.first(where: { $0.id == stayID }) {
            latest.countryCode = stay.countryCode ?? latest.countryCode
            latest.country = stay.country ?? latest.country
            latest.region = stay.region ?? latest.region
            latest.city = stay.city ?? latest.city
            latest.district = stay.district ?? latest.district
            latest.street = stay.street ?? latest.street
            latest.timeZoneID = stay.timeZoneID ?? latest.timeZoneID
            if let newPlace = stay.placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !newPlace.isEmpty {
                // Rond 导入的点一律保护原名：识别结果只补缺失的省市区/街道，不覆盖导入时带来的地点名
                let keepsImportedName = latest.sourceRaw == "rond_import"
                    && !(latest.placeName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                if !keepsImportedName {
                    latest.placeName = newPlace
                }
            }
            if !PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "") {
                latest.categoryRaw = stay.categoryRaw ?? latest.categoryRaw
                latest.isLandmark = stay.isLandmark
            }
            latest.tagState = stay.tagState
            store.upsertStay(latest)
        }
        pendingCount = store.stays.filter { $0.tagState == .pending }.count
        return true
    }

    /// 旅程「补全具体地点名」的统一准入条件。
    /// ⚠️ 必须与 TripsView 按钮上显示的待补全数量用同一个判断，否则数字和实际处理条数对不上。
    ///
    /// 旧实现只查 `customName == nil`，漏掉了另外两类手动标记，于是「手动改过类型的」「手动归类为
    /// 家/公司/学校的」停留点会被自动识别结果覆盖 —— 这正是「已经手动标记修改过的不要再识别」要堵的洞。
    nonisolated static func needsTripPOIEnrichment(_ stay: Stay) -> Bool {
        guard !stay.isManuallyLabeled else { return false }
        let name = stay.placeName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty
    }

    /// 按需对单段旅程中仅有城市名、缺少具体商户名的停留点（含相册点）补全具体 POI 名称
    @discardableResult
    func retagTripStaysWithPOI(stayIDs: [UUID]) async -> Int {
        // id → stay 索引：旧实现每处理一条都 `store.stays.first(where:)` 线性扫一遍，
        // 目标一多就是 O(n²)，这是识别时页面卡顿的来源之一。
        var index = Dictionary(store.stays.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let targets = stayIDs.compactMap { id -> Stay? in
            guard let stay = index[id], Self.needsTripPOIEnrichment(stay) else { return nil }
            return stay
        }
        guard !targets.isEmpty else { return 0 }
        let prevTagging = isTagging
        if !prevTagging { isTagging = true }
        defer {
            if !prevTagging {
                isTagging = false
                progressText = nil
            }
        }

        // 复用池按 ~50m 网格分桶：旧实现每条目标都全量线性扫 namedCache，同样是 O(n²)。
        // 判定条件（0.0006° 约 66m + 实际距离 ≤ 50m）不变，只是先按桶把候选集缩小到 9 格。
        // ⚠️ 桶号走 SafeNumber：停留坐标万一是 NaN，`Int(Double)` 会直接崩（SIGTRAP）
        func bucketKey(_ lat: Double, _ lon: Double) -> String {
            "\(SafeNumber.int(lat * 200, rounding: .towardZero))|\(SafeNumber.int(lon * 200, rounding: .towardZero))"
        }
        var namedBuckets: [String: [Stay]] = [:]
        for stay in store.stays where stay.tagState == .tagged && (stay.placeName?.isEmpty == false) {
            namedBuckets[bucketKey(stay.latitude, stay.longitude), default: []].append(stay)
        }
        func reuseCandidate(for stay: Stay) -> Stay? {
            let latBucket = SafeNumber.int(stay.latitude * 200, rounding: .towardZero)
            let lonBucket = SafeNumber.int(stay.longitude * 200, rounding: .towardZero)
            for dLat in -1...1 {
                for dLon in -1...1 {
                    guard let bucket = namedBuckets["\(latBucket + dLat)|\(lonBucket + dLon)"] else { continue }
                    if let hit = bucket.first(where: {
                        abs($0.latitude - stay.latitude) < 0.0006
                            && abs($0.longitude - stay.longitude) < 0.0006
                            && $0.location.distance(from: stay.location) <= 50
                    }) { return hit }
                }
            }
            return nil
        }

        // 逐条 `store.upsertStay` 会让 DataStore 每条都发一次 @Published，
        // 旅程详情页整页重绘 —— 这是「识别时页面非常卡」最直接的原因。
        // 改成攒批写入：一个事务 + 一次发布。tagSingle 只改传入的 stay、不读 store，攒批是安全的。
        var pendingUpserts: [Stay] = []
        func flush() {
            guard !pendingUpserts.isEmpty else { return }
            let batch = pendingUpserts
            pendingUpserts.removeAll(keepingCapacity: true)
            if store.updateStaysBatch(batch) {
                // 批量写完后整体重建索引，避免长循环期间外部改动造成脏读。
                index = Dictionary(store.stays.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            }
        }

        var updatedCount = 0
        let total = targets.count
        for (idx, var stay) in targets.enumerated() {
            if isInBackground { break }
            progressText = "补全旅程地点 \(idx + 1)/\(total)"
            if let reused = reuseCandidate(for: stay) {
                if var latest = index[stay.id] {
                    latest.placeName = reused.placeName
                    latest.street = latest.street ?? reused.street
                    if latest.categoryRaw == nil && !PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "") {
                        latest.categoryRaw = reused.categoryRaw
                        latest.isLandmark = reused.isLandmark
                    }
                    latest.tagState = .tagged
                    pendingUpserts.append(latest)
                    updatedCount += 1
                    if pendingUpserts.count >= 8 { flush() }
                }
                continue
            }
            var outcome = await tagSingle(&stay, lookupPOI: true, customGeocoder: CLGeocoder())
            if outcome == .rateLimited {
                if isInBackground { break }
                progressText = "触发苹果频率限制，等待 60 秒继续 (\(idx)/\(total))"
                try? await Task.sleep(nanoseconds: 62_000_000_000)
                if isInBackground { break }
                outcome = await tagSingle(&stay, lookupPOI: true)
            }
            if outcome != .done { break }
            if var latest = index[stay.id] {
                latest.countryCode = stay.countryCode ?? latest.countryCode
                latest.country = stay.country ?? latest.country
                latest.region = stay.region ?? latest.region
                latest.city = stay.city ?? latest.city
                latest.district = stay.district ?? latest.district
                latest.street = stay.street ?? latest.street
                latest.timeZoneID = stay.timeZoneID ?? latest.timeZoneID
                if let newPlace = stay.placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !newPlace.isEmpty {
                    latest.placeName = newPlace
                    updatedCount += 1
                }
                if latest.categoryRaw == nil && !PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "") {
                    latest.categoryRaw = stay.categoryRaw
                    latest.isLandmark = stay.isLandmark
                }
                latest.tagState = stay.tagState
                pendingUpserts.append(latest)
                if latest.placeName?.isEmpty == false {
                    namedBuckets[bucketKey(latest.latitude, latest.longitude), default: []].append(latest)
                }
                if pendingUpserts.count >= 8 { flush() }
            }
            if idx + 1 < total {
                try? await Task.sleep(nanoseconds: 1_300_000_000)
            }
        }
        // 无论正常结束还是中途 break（例如退到后台），已识别到的结果都不能丢。
        flush()
        pendingCount = store.stays.filter { $0.tagState == .pending }.count
        return updatedCount
    }

    // MARK: - 高德批量重刷历史国内地点（纯高德接口，不触发苹果 50 次/分限速）

    struct AmapBatchRefreshResult: Sendable {
        let total: Int
        let processed: Int
        let updated: Int
        let apiCalls: Int
        let reusedFromCache: Int
        let skippedNoMatch: Int
        let stoppedReason: String?
    }

    /// 判断停留点是否属于可由高德 Web 服务识别的中国大陆历史记录
    nonisolated static func isMainlandChinaCandidate(_ stay: Stay) -> Bool {
        if stay.isManual { return false }
        if let custom = stay.customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return false
        }
        if stay.sourceRaw == "rond_import",
           let place = stay.placeName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !place.isEmpty {
            return false
        }
        if Self.isWaterBodyName(stay.placeName ?? stay.street) {
            return false
        }
        if let code = stay.countryCode?.uppercased(), !code.isEmpty {
            if code == "HK" || code == "MO" || code == "TW" { return false }
            if code != "CN" { return false }
            return stay.latitude >= 18.0 && stay.latitude <= 54.0
                && stay.longitude >= 73.0 && stay.longitude <= 136.0
        }
        if let country = stay.country?.trimmingCharacters(in: .whitespacesAndNewlines), !country.isEmpty {
            if country != "中国" && country != "China" { return false }
            return stay.latitude >= 18.0 && stay.latitude <= 54.0
                && stay.longitude >= 73.0 && stay.longitude <= 136.0
        }
        // 尚无国家信息的记录，按大陆经纬度范围粗筛
        return stay.latitude >= 18.0 && stay.latitude <= 54.0
            && stay.longitude >= 73.0 && stay.longitude <= 136.0
    }

    /// 返回按时间从近到远排序的候选列表，供设置页预览条数与批量重刷共用
    func amapRefreshCandidates(includePhotoStays: Bool, onlyMissingPlaceName: Bool, onlySystemFailed: Bool = false) -> [Stay] {
        store.stays
            .filter { stay in
                guard Self.isMainlandChinaCandidate(stay) else { return false }
                if !includePhotoStays && stay.isFromPhotos { return false }
                let hasPlaceName = !(stay.placeName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                if onlyMissingPlaceName && hasPlaceName {
                    return false
                }
                if onlySystemFailed {
                    let hasCity = !(stay.city?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    let isFailedOrUnresolved = stay.tagState == .failed
                        || stay.tagState == .pending
                        || stay.countryCode == nil
                        || (!hasCity && !hasPlaceName)
                    if !isFailedOrUnresolved { return false }
                }
                return true
            }
            .sorted { $0.arrival > $1.arrival }
    }

    func cancelAmapBatchRefresh() {
        cancelAmapBatchRequested = true
    }

    /// 批量使用高德 Web 服务逆地理编码重刷历史中国大陆地点：
    /// - 仅走高德接口，不调用 CLGeocoder（绕开苹果 50 次/分频率限制）；
    /// - 35 米内同位置自动复用本次缓存，避免重复到访消耗配额；
    /// - 严格保护用户手动改名（customName）与个人/自定义地点类型；
    /// - 匀速 ~2.5 QPS 限流，遇到 Key 错误、额度用尽、切后台或用户取消时立即落盘并安全中止。
    @discardableResult
    func batchRefreshChinaStaysWithAmap(
        includePhotoStays: Bool,
        onlyMissingPlaceName: Bool,
        onlySystemFailed: Bool = false
    ) async -> AmapBatchRefreshResult {
        guard AmapPOIService.isConfigured else {
            return AmapBatchRefreshResult(
                total: 0, processed: 0, updated: 0, apiCalls: 0, reusedFromCache: 0, skippedNoMatch: 0,
                stoppedReason: "未配置或未启用高德 Web 服务 Key。"
            )
        }
        guard !isTagging && !isAmapBatchRefreshing else {
            return AmapBatchRefreshResult(
                total: 0, processed: 0, updated: 0, apiCalls: 0, reusedFromCache: 0, skippedNoMatch: 0,
                stoppedReason: "当前正在执行其他地点识别任务，请稍后再试。"
            )
        }

        let targets = amapRefreshCandidates(
            includePhotoStays: includePhotoStays,
            onlyMissingPlaceName: onlyMissingPlaceName,
            onlySystemFailed: onlySystemFailed
        )
        let total = targets.count
        guard total > 0 else {
            return AmapBatchRefreshResult(
                total: 0, processed: 0, updated: 0, apiCalls: 0, reusedFromCache: 0, skippedNoMatch: 0,
                stoppedReason: nil
            )
        }

        isTagging = true
        isAmapBatchRefreshing = true
        cancelAmapBatchRequested = false
        amapBatchProgress = (0, total)
        progressText = "准备高德批量重刷 0/\(total)"

        defer {
            isTagging = false
            isAmapBatchRefreshing = false
            cancelAmapBatchRequested = false
            amapBatchProgress = nil
            progressText = nil
            pendingCount = store.stays.filter { $0.tagState == .pending }.count
        }

        var spatialCache: [(location: CLLocation, result: AmapPOIService.RegeoResult)] = []
        var stagedUpdates: [Stay] = []
        var processed = 0
        var updated = 0
        var apiCalls = 0
        var reusedFromCache = 0
        var skippedNoMatch = 0
        var consecutiveErrors = 0
        var stoppedReason: String?
        var lastProgressPublishAt: Date = .distantPast

        func flushStaged() {
            guard !stagedUpdates.isEmpty else { return }
            store.updateStaysBatch(stagedUpdates)
            stagedUpdates.removeAll()
        }

        for stay in targets {
            if cancelAmapBatchRequested {
                stoppedReason = "已手动停止（已完成 \(processed)/\(total) 条）。"
                break
            }
            if isInBackground {
                stoppedReason = "应用已切入后台，已保存当前进度（\(processed)/\(total) 条）。"
                break
            }

            let now = Date()
            if processed == 0 || processed + 1 == total || now.timeIntervalSince(lastProgressPublishAt) >= 0.15 {
                lastProgressPublishAt = now
                amapBatchProgress = (processed, total)
                progressText = "高德重刷中 \(processed + 1)/\(total)（已更新 \(updated)）"
            }

            let stayLoc = stay.location
            let amapRes: AmapPOIService.RegeoResult
            var madeNetworkCall = false

            if let cached = spatialCache.first(where: {
                abs($0.location.coordinate.latitude - stay.latitude) < 0.0004
                    && abs($0.location.coordinate.longitude - stay.longitude) < 0.0004
                    && $0.location.distance(from: stayLoc) <= 35
            }) {
                amapRes = cached.result
                reusedFromCache += 1
            } else {
                madeNetworkCall = true
                apiCalls += 1
                var res = await AmapPOIService.reverseGeocode(gcj02: stay.coordinate.onMap, radius: 120)
                // 遇到 QPS 瞬时超限（10021），稍等 1.2 秒重试一次
                if let err = res.errorMessage, err.contains("10021") {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if cancelAmapBatchRequested || isInBackground {
                        stoppedReason = cancelAmapBatchRequested
                            ? "已手动停止（已完成 \(processed)/\(total) 条）。"
                            : "应用已切入后台，已保存当前进度（\(processed)/\(total) 条）。"
                        break
                    }
                    apiCalls += 1
                    res = await AmapPOIService.reverseGeocode(gcj02: stay.coordinate.onMap, radius: 120)
                }

                if let err = res.errorMessage {
                    if err.contains("10001") || err.contains("10009") || err.contains("10003") || err.contains("10044") {
                        stoppedReason = err
                        break
                    }
                    consecutiveErrors += 1
                    if consecutiveErrors >= 3 {
                        stoppedReason = "连续多次请求失败，已自动暂停：\(err)"
                        break
                    }
                    processed += 1
                    skippedNoMatch += 1
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }

                consecutiveErrors = 0
                amapRes = res
                spatialCache.append((stayLoc, res))
            }

            // 回写前重新读取最新记录，避免覆盖并发修改或手动改名
            if var latest = store.stays.first(where: { $0.id == stay.id }),
               (latest.customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                var changed = false
                if let amapName = amapRes.bestPlaceName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    latest.placeName = amapName
                    changed = true

                    let isPersonal = PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "")
                    let isCustomCat = latest.categoryRaw.map { PlaceCategoryPreferences.resolvedCustom(for: $0) != nil } ?? false
                    let overnight = latest.departure.map { $0.timeIntervalSince(latest.arrival) > 6 * 3600 } ?? false
                    if !isPersonal && !isCustomCat {
                        if let amapCat = amapRes.bestCategoryRaw {
                            latest.categoryRaw = amapCat
                        }
                        if !overnight {
                            latest.isLandmark = amapRes.isLandmark
                        }
                    }
                }
                if latest.countryCode == nil {
                    latest.countryCode = "CN"
                    latest.country = latest.country ?? "中国"
                    changed = true
                }
                if latest.region == nil, let prov = amapRes.province {
                    latest.region = prov
                    changed = true
                }
                if latest.city == nil, let city = amapRes.city {
                    latest.city = city
                    changed = true
                }
                if latest.district == nil, let dist = amapRes.district {
                    latest.district = dist
                    changed = true
                }
                if latest.street == nil, let street = amapRes.street {
                    latest.street = street
                    changed = true
                }

                if changed {
                    latest.tagState = .tagged
                    stagedUpdates.append(latest)
                    updated += 1
                    if stagedUpdates.count >= 15 {
                        flushStaged()
                    }
                } else {
                    skippedNoMatch += 1
                }
            } else {
                skippedNoMatch += 1
            }

            processed += 1
            amapBatchProgress = (processed, total)

            // 仅对真实网络请求做节流（~2.6 QPS，稳妥低于个人版 3 QPS 上限）
            if madeNetworkCall && processed < total {
                try? await Task.sleep(nanoseconds: 380_000_000)
            }
        }

        flushStaged()
        return AmapBatchRefreshResult(
            total: total,
            processed: processed,
            updated: updated,
            apiCalls: apiCalls,
            reusedFromCache: reusedFromCache,
            skippedNoMatch: skippedNoMatch,
            stoppedReason: stoppedReason
        )
    }

    /// [第三轮修复] 动态读取当前前后台状态，防止前台启动大批量相册逆地理编码后切到后台仍在后台持续循环请求与耗电
    private var isInBackground: Bool {
        UIApplication.shared.applicationState == .background
    }

    private func processPending() async {
        guard !cancelRequested && !Task.isCancelled && !store.stays.isEmpty else { return }
        let isBackground = isInBackground

        // 0. Instant offline recovery for ANY stay missing a countryCode (foreground only to avoid background CPU spikes)
        let missingCountry = isBackground ? [] : store.stays.filter { $0.countryCode == nil && $0.tagState != .pending }
        if !missingCountry.isEmpty {
            let recovered = await Task.detached(priority: .userInitiated) { () -> [Stay] in
                missingCountry.compactMap { stay -> Stay? in
                    // 海域/航拍照片（如南海、东海）已有有效水体名时直接标为已识别，不再归入失败列表
                    if let water = (stay.placeName ?? stay.street)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       Self.isWaterBodyName(water) {
                        var copy = stay
                        copy.placeName = copy.placeName ?? water
                        copy.tagState = .tagged
                        return copy
                    }
                    guard let code = CountryBorders.countryCode(containing: stay.coordinate) else { return nil }
                    var copy = stay
                    copy.countryCode = code
                    copy.country = CountryText.localizedName(code: code)
                    if copy.city == nil {
                        copy.city = OfflineOverseasCities.match(countryCode: code, location: stay.location)
                    }
                    copy.tagState = copy.city != nil ? .tagged : .pending
                    return copy
                }
            }.value
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            if !recovered.isEmpty {
                store.updateStaysBatch(recovered)
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
            }
        }

        // 0.5 Instant offline city recovery for overseas stays (foreground only)
        let missingCity = isInBackground ? [] : store.stays.filter { $0.countryCode != nil && $0.city == nil && $0.placeName == nil }
        if !missingCity.isEmpty {
            let fixed = await Task.detached(priority: .userInitiated) { () -> [Stay] in
                missingCity.compactMap { stay -> Stay? in
                    guard let code = stay.countryCode else { return nil }
                    if let matchedCity = OfflineOverseasCities.match(countryCode: code, location: stay.location) {
                        var copy = stay
                        copy.city = matchedCity
                        copy.tagState = .tagged
                        return copy
                    }
                    return nil
                }
            }.value
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            if !fixed.isEmpty {
                store.updateStaysBatch(fixed)
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
            }
        }

        // 0.6 Instant offline district backfill for China stays missing district (foreground only)
        let missingChinaDistrict = isInBackground ? [] : store.stays.filter {
            ($0.district == nil || $0.district?.isEmpty == true)
                && ($0.countryCode == "CN" || $0.country == "中国")
                && $0.latitude >= 3.0 && $0.latitude <= 54.0
                && $0.longitude >= 73.0 && $0.longitude <= 136.0
        }
        if !missingChinaDistrict.isEmpty {
            let fixedDistricts = await Task.detached(priority: .utility) { () -> [Stay] in
                let districts = ChinaGeoLoader.loadDistricts()
                guard !districts.isEmpty else { return [] }
                return missingChinaDistrict.compactMap { stay -> Stay? in
                    let pt = stay.coordinate.onMap
                    guard let matched = districts.first(where: { $0.contains(gcj02: pt) }) else { return nil }
                    var copy = stay
                    copy.district = matched.name
                    return copy
                }
            }.value
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            if !fixedDistricts.isEmpty {
                store.updateStaysBatch(fixedDistricts)
            }
        }

        // 0.7 Repair any legacy overlapping photo stays (e.g., round-trip same-city stays merged across an intervening city)
        if !isInBackground {
            _ = await PhotoFootprints.repairOverlappingPhotoStays(in: store)
        }

        // 1. Prioritize live-recorded & GPX/track-imported stays with individual POI/street lookup
        // In background, cap to 3 stays and avoid 62s rate-limit sleep so iOS can suspend quickly.
        let recordedPending = store.stays.filter { $0.tagState == .pending && !$0.isFromPhotos }
        let liveBatch = isInBackground ? Array(recordedPending.prefix(3)) : recordedPending
        let totalLive = liveBatch.count
        var processedLiveCount = 0

        // 50 米内已命名停留点缓存：同一地点多次导入到访直接复用名称/街道/类型，免去重复网络请求与频率限制等待
        var namedNearbyCache: [Stay] = store.stays.filter {
            $0.tagState == .tagged && $0.countryCode != nil && ($0.placeName != nil || $0.street != nil)
        }

        for var stay in liveBatch {
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            // [第三轮修复] 若中途切入后台且已处理满 3 条实时停留，立即中止本轮并交由前台恢复时继续
            if isInBackground && processedLiveCount >= 3 { return }
            let shouldLookupPOI = !stay.isManual
            if !isInBackground && totalLive > 0 {
                progressText = stay.isFromTracks
                    ? "识别导入地点 \(processedLiveCount + 1)/\(totalLive)"
                    : "识别地点 \(processedLiveCount + 1)/\(totalLive)"
            }

            // 导入轨迹停留点优先尝试 50 米空间复用，避免同一家/公司/车站重复消耗苹果 50 次/分限额
            if stay.isFromTracks,
               let reused = namedNearbyCache.first(where: {
                   abs($0.latitude - stay.latitude) < 0.0006
                       && abs($0.longitude - stay.longitude) < 0.0006
                       && $0.location.distance(from: stay.location) <= 50
               }) {
                if var latest = store.stays.first(where: { $0.id == stay.id }) {
                    latest.countryCode = reused.countryCode ?? latest.countryCode
                    latest.country = reused.country ?? latest.country
                    latest.region = reused.region ?? latest.region
                    latest.city = reused.city ?? latest.city
                    latest.district = reused.district ?? latest.district
                    latest.street = reused.street ?? latest.street
                    latest.timeZoneID = reused.timeZoneID ?? latest.timeZoneID
                    latest.placeName = reused.placeName ?? latest.placeName
                    if latest.categoryRaw == nil && !PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "") {
                        latest.categoryRaw = reused.categoryRaw
                        latest.isLandmark = reused.isLandmark
                    }
                    latest.tagState = .tagged
                    store.upsertStay(latest)
                }
                processedLiveCount += 1
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
                continue
            }

            let outcome = await tagSingle(&stay, lookupPOI: shouldLookupPOI)
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            if outcome == .rateLimited {
                if isInBackground { return }
                progressText = "触发苹果频率限制，等待 60 秒继续 (\(processedLiveCount)/\(totalLive))"
                try? await Task.sleep(nanoseconds: 62_000_000_000)
                if cancelRequested || Task.isCancelled || isInBackground || store.stays.isEmpty { return }
                let retry = await tagSingle(&stay, lookupPOI: shouldLookupPOI)
                if cancelRequested || Task.isCancelled || retry != .done { return }
            } else if outcome == .offline {
                return
            }
            // 回写前重新拉取最新记录，避免异步网络等待期间覆盖用户手动编辑或定位引擎写入的离开时间
            if var latest = store.stays.first(where: { $0.id == stay.id }) {
                latest.countryCode = stay.countryCode ?? latest.countryCode
                latest.country = stay.country ?? latest.country
                latest.region = stay.region ?? latest.region
                latest.city = stay.city ?? latest.city
                latest.district = stay.district ?? latest.district
                latest.street = stay.street ?? latest.street
                latest.timeZoneID = stay.timeZoneID ?? latest.timeZoneID
                latest.placeName = stay.placeName ?? latest.placeName
                if latest.categoryRaw == nil && !PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "") {
                    latest.categoryRaw = stay.categoryRaw
                    latest.isLandmark = stay.isLandmark
                }
                latest.tagState = stay.tagState
                store.upsertStay(latest)
                if latest.tagState == .tagged && latest.countryCode != nil && (latest.placeName != nil || latest.street != nil) {
                    namedNearbyCache.append(latest)
                }
            }
            processedLiveCount += 1
            pendingCount = store.stays.filter { $0.tagState == .pending }.count
            if !isInBackground {
                try? await Task.sleep(nanoseconds: 1_300_000_000)
                if cancelRequested || Task.isCancelled { return }
            }
        }

        // 2. Fast area-bucketed tagging for photo-imported stays (foreground only to prevent background drain)
        guard !isInBackground else { return }
        let photoPending = store.stays.filter { $0.tagState == .pending && $0.isFromPhotos }
        guard !photoPending.isEmpty else { return }

        let taggedSnapshot = store.stays.filter { $0.tagState == .tagged && $0.countryCode != nil }

        // Group pending photo stays into ~10 km cells off the main thread
        let plan = await Task.detached(priority: .userInitiated) { () -> (copied: [Stay], buckets: [[Stay]]) in
            var grid = AreaGrid(cellDegrees: 0.09) // ~10 km
            for stay in taggedSnapshot { grid.add(stay) }

            var copied: [Stay] = []
            var pendingBuckets: [Int64: [Stay]] = [:]

            for var stay in photoPending {
                if let neighbour = grid.nearest(to: stay, within: 10_000) {
                    stay.country = neighbour.country
                    stay.countryCode = neighbour.countryCode
                    stay.city = neighbour.city
                    stay.district = neighbour.district
                    stay.region = neighbour.region
                    stay.timeZoneID = neighbour.timeZoneID
                    stay.tagState = .tagged
                    copied.append(stay)
                } else {
                    let k = grid.bucketKey(lat: stay.latitude, lon: stay.longitude)
                    pendingBuckets[k, default: []].append(stay)
                }
            }
            // Largest buckets first so the most stays get named immediately
            let sortedBuckets = pendingBuckets.values.sorted { $0.count > $1.count }
            return (copied, sortedBuckets)
        }.value

        if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
        if !plan.copied.isEmpty {
            store.updateStaysBatch(plan.copied)
            pendingCount = store.stays.filter { $0.tagState == .pending }.count
        }

        let totalBuckets = plan.buckets.count
        guard totalBuckets > 0 else {
            _ = await PhotoFootprints.consolidate(in: store)
            return
        }

        var completedBuckets = 0
        var stagedUpdates: [Stay] = []

        for bucket in plan.buckets {
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            // [第三轮修复] 每轮网格桶请求前动态检测是否已切到后台，若切后台立即落盘已完成批次并退出，彻底杜绝后台持续唤醒网络
            if isInBackground {
                if !stagedUpdates.isEmpty {
                    store.updateStaysBatch(stagedUpdates)
                    stagedUpdates.removeAll()
                }
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
                return
            }
            guard var representative = bucket.first else { continue }
            progressText = "识别区域 \(completedBuckets + 1)/\(totalBuckets)"

            var outcome = await tagSingle(&representative, lookupPOI: false)
            if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            if outcome == .rateLimited {
                // Flush what we already have, wait out Apple's 1-minute geocoder window, and continue
                if !stagedUpdates.isEmpty {
                    store.updateStaysBatch(stagedUpdates)
                    stagedUpdates.removeAll()
                    pendingCount = store.stays.filter { $0.tagState == .pending }.count
                }
                if cancelRequested || Task.isCancelled || isInBackground || store.stays.isEmpty { return }
                progressText = "触发苹果频率限制，等待 60 秒继续 (\(completedBuckets)/\(totalBuckets))"
                try? await Task.sleep(nanoseconds: 62_000_000_000)
                if cancelRequested || Task.isCancelled || isInBackground || store.stays.isEmpty { return }
                outcome = await tagSingle(&representative, lookupPOI: false)
                if cancelRequested || Task.isCancelled || store.stays.isEmpty { return }
            }

            if outcome != .done {
                if !stagedUpdates.isEmpty {
                    store.updateStaysBatch(stagedUpdates)
                    stagedUpdates.removeAll()
                }
                break
            }

            // Apply the geocoded country/region/city/timezone to ALL stays in this ~10 km bucket
            for var item in bucket {
                item.country = representative.country
                item.countryCode = representative.countryCode
                item.region = representative.region
                item.city = representative.city
                item.district = representative.district
                item.street = item.street ?? representative.street
                item.timeZoneID = representative.timeZoneID
                item.tagState = representative.tagState
                stagedUpdates.append(item)
            }

            completedBuckets += 1
            if completedBuckets % 25 == 0 || stagedUpdates.count >= 400 {
                store.updateStaysBatch(stagedUpdates)
                stagedUpdates.removeAll()
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
            }

            // Stay just under Apple's 50 requests/minute limit (~46 req/min)
            try? await Task.sleep(nanoseconds: 1_300_000_000)
        }

        if !stagedUpdates.isEmpty {
            store.updateStaysBatch(stagedUpdates)
            stagedUpdates.removeAll()
        }
        _ = await PhotoFootprints.consolidate(in: store)
        pendingCount = store.stays.filter { $0.tagState == .pending }.count
    }

    private enum TagOutcome { case done, rateLimited, offline }

    /// 判断 CLPlacemark.name 是否为具体商户/地标名（例如「优衣库(宝龙城店)」），
    /// 而非纯道路/门牌号/行政区划名（例如「某某路」「某某路某号」「某某市」）。
    nonisolated static func isConcreteGeocodePlaceName(
        _ raw: String?,
        thoroughfare: String?,
        subThoroughfare: String?,
        subLocality: String?,
        locality: String?,
        administrativeArea: String?,
        country: String?
    ) -> Bool {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return false
        }
        let streetFull = [thoroughfare, subThoroughfare]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined()
        let exactNonPlaces = [thoroughfare, subThoroughfare, streetFull, subLocality, locality, administrativeArea, country]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if exactNonPlaces.contains(name) {
            return false
        }
        if name.contains("(") || name.contains("（") || name.hasSuffix("店") {
            return true
        }
        let nonPlaceSuffixes = ["路", "街", "道", "巷", "弄", "胡同", "大道", "公路", "高速", "号", "号楼", "幢", "单元", "区", "县", "市", "省", "镇", "乡", "村"]
        if nonPlaceSuffixes.contains(where: { name.hasSuffix($0) }) {
            return false
        }
        if let street = thoroughfare?.trimmingCharacters(in: .whitespacesAndNewlines),
           !street.isEmpty,
           name.hasPrefix(street) {
            let remainder = name.dropFirst(street.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty && remainder.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "号" || $0 == "弄" }) {
                return false
            }
        }
        return true
    }

    private func tagSingle(_ stay: inout Stay, lookupPOI: Bool, customGeocoder: CLGeocoder? = nil) async -> TagOutcome {
        let activeGeocoder = customGeocoder ?? geocoder
        let location = stay.location
        let geocodeCoord = stay.coordinate.onMap
        let geocodeLocation = CLLocation(latitude: geocodeCoord.latitude, longitude: geocodeCoord.longitude)
        var geocodeAOI: String?
        var geocodeName: String?
        var isConcreteGeoName = false
        var geocodeWater: String?
        do {
            let placemarks = try await activeGeocoder.reverseGeocodeLocation(geocodeLocation, preferredLocale: Locale(identifier: "zh_CN"))
            if let p = placemarks.first {
                stay.countryCode = p.isoCountryCode
                stay.country = p.country
                stay.region = p.administrativeArea
                stay.city = normalizeCity(placemark: p)
                stay.district = p.subLocality?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                if stay.district == nil && (stay.countryCode == "CN" || stay.country == "中国") {
                    let matchedDistrict: String? = await Task.detached(priority: .utility) {
                        let districts = ChinaGeoLoader.loadDistricts()
                        return districts.first(where: { $0.contains(gcj02: geocodeCoord) })?.name
                    }.value
                    if let matchedDistrict {
                        stay.district = matchedDistrict
                    }
                }
                stay.street = [p.thoroughfare, p.subThoroughfare].compactMap { $0 }.joined().nilIfEmpty ?? p.name
                stay.timeZoneID = p.timeZone?.identifier
                geocodeAOI = p.areasOfInterest?.first?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                geocodeName = p.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                isConcreteGeoName = Self.isConcreteGeocodePlaceName(
                    geocodeName,
                    thoroughfare: p.thoroughfare,
                    subThoroughfare: p.subThoroughfare,
                    subLocality: p.subLocality,
                    locality: p.locality,
                    administrativeArea: p.administrativeArea,
                    country: p.country
                )
                geocodeWater = (p.ocean ?? p.inlandWater)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            }
        } catch let error as CLError {
            if error.code == .network {
                return .rateLimited
            }
            await applyOfflineCountryFallback(&stay)
            return .done
        } catch let error as NSError where error.domain == NSURLErrorDomain {
            return .offline
        } catch {
            await applyOfflineCountryFallback(&stay)
            return .done
        }

        if stay.countryCode == nil {
            await applyOfflineCountryFallback(&stay)
        }

        if lookupPOI {
            let personal = PlaceCategory.chosenRawValues.contains(stay.categoryRaw ?? "")
            let overnight = stay.departure.map { $0.timeIntervalSince(stay.arrival) > 6 * 3600 } ?? false
            let isChina = (stay.countryCode == "CN" || stay.country == "中国")

            // 0) 若用户已在设置中配置高德 Web 服务 Key 且位于中国大陆，优先用高德逆地理编码拿 120m 精准底商列表
            if isChina && AmapPOIService.isConfigured {
                let amap = await AmapPOIService.reverseGeocode(gcj02: geocodeCoord, radius: 120)
                if let amapName = amap.bestPlaceName {
                    stay.placeName = amapName
                    if !personal, let amapCat = amap.bestCategoryRaw {
                        stay.categoryRaw = amapCat
                    }
                    if !personal && !overnight && amap.isLandmark {
                        stay.isLandmark = true
                    }
                    if stay.street == nil, let amapStreet = amap.street {
                        stay.street = amapStreet
                    }
                    if stay.district == nil, let amapDist = amap.district {
                        stay.district = amapDist
                    }
                }
            }

            // 中国大陆高德底图下苹果服务端禁用 MKLocalPointsOfInterestRequest（必报 MKErrorDomain 5 / GEOError -10），
            // 直接跳过 3 次必败网络请求，省流提速约 3 倍；海外地区仍完整走 45m/地标/120m 周边 POI 链路。
            if !isChina && stay.placeName == nil {
                // 1) 优先 45 米内严格按真实距离命中的具体商户/建筑
                if let precisePOI = await nearestPOI(around: location,
                                                     radius: 45,
                                                     filter: nil,
                                                     excluding: PlaceCategory.utilityCategories,
                                                     preferNearest: true) {
                    applyPOI(precisePOI, to: &stay, personal: personal, overnight: overnight)
                } else if !personal, !overnight, let landmark = await nearestLandmark(around: location) {
                    // 2) 45 米内没有具体商户时，再匹配 120m/220m 范围内的景点/公园地标
                    stay.placeName = landmark.name
                    stay.categoryRaw = landmark.pointOfInterestCategory?.rawValue
                    stay.isLandmark = true
                } else if let fallbackPOI = await nearestPOI(around: location,
                                                             radius: 120,
                                                             filter: nil,
                                                             excluding: PlaceCategory.utilityCategories) {
                    // 3) 120 米内常规商户兜底
                    applyPOI(fallbackPOI, to: &stay, personal: personal, overnight: overnight)
                }
            }

            if stay.placeName == nil {
                if isConcreteGeoName, let gName = geocodeName {
                    // 4) 若 CLPlacemark.name 已返回具体商户/地标名（如「优衣库(宝龙城店)」），优先使用它
                    stay.placeName = gName
                } else if let aoi = geocodeAOI {
                    // 5) name 仅为道路/门牌号时，回退使用 CLPlacemark 自带的兴趣区名称
                    stay.placeName = aoi
                }
            }

            // 6) 尚无类型但已拿到具体地点名时，用 MKLocalSearch.Request(query: placeName) 补查苹果原生分类（医院/商店/餐厅/公园等）
            if !personal, stay.categoryRaw == nil, let queryName = stay.placeName {
                if let matched = await lookupCategoryViaLocalSearch(name: queryName, around: geocodeCoord) {
                    let nativeRaw = matched.pointOfInterestCategory?.rawValue
                    if let nativeRaw, nativeRaw != "MKPOICategoryStore" {
                        stay.categoryRaw = nativeRaw
                    } else if let keywordRaw = PlaceCategory.keywordRawValue(forMerchantName: queryName) {
                        stay.categoryRaw = keywordRaw
                    } else if let nativeRaw {
                        stay.categoryRaw = nativeRaw
                    }
                    if !overnight && PlaceCategory.isSight(matched.pointOfInterestCategory) {
                        stay.isLandmark = true
                    }
                }
            }

            // 兜底关键词推断：无论名称来自 POI、areasOfInterest 还是逆地理编码街道名（如「某某市中医院」），
            // 只要尚无类型就按商户名关键词自动归类
            if stay.categoryRaw == nil && !PlaceCategory.chosenRawValues.contains(stay.categoryRaw ?? "") {
                let candidates = [stay.placeName, geocodeAOI, geocodeName, stay.street]
                for text in candidates {
                    if let keywordRaw = PlaceCategory.keywordRawValue(forMerchantName: text) {
                        stay.categoryRaw = keywordRaw
                        break
                    }
                }
            }
        }

        // 海上/航拍照片（南海、东海等）：逆地理编码已拿到海域或水体名时写入 placeName 并视为识别成功
        if stay.country == nil && stay.city == nil {
            if let water = geocodeWater ?? (Self.isWaterBodyName(geocodeName) ? geocodeName : nil) ?? (Self.isWaterBodyName(stay.street) ? stay.street : nil) {
                stay.placeName = stay.placeName ?? water
            }
        }
        let hasWaterName = Self.isWaterBodyName(stay.placeName ?? stay.street)
        stay.tagState = (stay.country == nil && stay.city == nil && !hasWaterName) ? .failed : .tagged
        return .done
    }

    private func applyPOI(_ poi: MKMapItem, to stay: inout Stay, personal: Bool, overnight: Bool) {
        stay.placeName = poi.name
        if !personal {
            let nativeRaw = poi.pointOfInterestCategory?.rawValue
            if let nativeRaw, nativeRaw != "MKPOICategoryStore" {
                stay.categoryRaw = nativeRaw
            } else if let keywordRaw = PlaceCategory.keywordRawValue(forMerchantName: poi.name) {
                stay.categoryRaw = keywordRaw
            } else if let nativeRaw {
                stay.categoryRaw = nativeRaw
            }
            if !overnight && PlaceCategory.isSight(poi.pointOfInterestCategory) {
                stay.isLandmark = true
            }
        }
    }

    private func applyOfflineCountryFallback(_ stay: inout Stay) async {
        let coord = stay.coordinate
        let code = await Task.detached(priority: .utility) {
            CountryBorders.countryCode(containing: coord)
        }.value
        guard let code else {
            stay.tagState = (stay.country == nil && stay.city == nil) ? .failed : .tagged
            return
        }
        stay.countryCode = code
        stay.country = CountryText.localizedName(code: code)
        if stay.city == nil {
            stay.city = OfflineOverseasCities.match(countryCode: code, location: stay.location)
        }
        stay.tagState = .tagged
    }

    private func normalizeCity(placemark p: CLPlacemark) -> String? {
        if p.isoCountryCode == "HK" { return "香港" }
        if p.isoCountryCode == "MO" { return "澳门" }
        if let city = p.locality, !city.isEmpty { return city }
        if let admin = p.administrativeArea, !admin.isEmpty { return admin }
        return p.subAdministrativeArea
    }

    private func nearestLandmark(around location: CLLocation) async -> MKMapItem? {
        // Convert WGS-84 to GCJ-02 onMap inside China so MapKit POI distances are not skewed by ~300–600m offset
        let mapCoord = location.coordinate.onMap
        let mapLoc = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude)

        if let item = await nearestPOI(around: location, radius: 120,
                                       filter: MKPointOfInterestFilter(including: PlaceCategory.landmarkCategories)) {
            return item
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = "景点"
        request.resultTypes = .pointOfInterest
        request.region = MKCoordinateRegion(center: mapCoord, latitudinalMeters: 600, longitudinalMeters: 600)
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }
        return response.mapItems
            .filter { PlaceCategory.isSight($0.pointOfInterestCategory) }
            .map { ($0, $0.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude) }
            .filter { $0.1 <= 220 }
            .min { PlaceCategory.rankingScore($0.0.pointOfInterestCategory, distance: $0.1)
                    < PlaceCategory.rankingScore($1.0.pointOfInterestCategory, distance: $1.1) }?.0
    }

    private func nearestPOI(
        around location: CLLocation,
        radius: CLLocationDistance,
        filter: MKPointOfInterestFilter?,
        excluding excluded: Set<MKPointOfInterestCategory> = [],
        preferNearest: Bool = false
    ) async -> MKMapItem? {
        let mapCoord = location.coordinate.onMap
        let mapLoc = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude)
        let request = MKLocalPointsOfInterestRequest(center: mapCoord, radius: radius)
        if let filter {
            request.pointOfInterestFilter = filter
        }
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }
        let ranked = response.mapItems
            .filter { item in
                guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
                return item.pointOfInterestCategory.map { !excluded.contains($0) } ?? true
            }
            .map { ($0, $0.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude) }
            .filter { $0.1 <= radius }
        if preferNearest {
            // 45 米精准命中阶段：优先具体有分类的商户（如餐厅/便利店/医院），对小区/楼栋/出入口等通用建筑名加 25 米距离惩罚，避免在小区底商用餐时被小区名抢占
            return ranked.min { lhs, rhs in
                let lPenalty = Self.isResidentialOrGenericBuilding(lhs.0) ? 25.0 : 0.0
                let rPenalty = Self.isResidentialOrGenericBuilding(rhs.0) ? 25.0 : 0.0
                return (lhs.1 + lPenalty) < (rhs.1 + rPenalty)
            }?.0
        }
        return ranked.min { PlaceCategory.rankingScore($0.0.pointOfInterestCategory, distance: $0.1)
                            < PlaceCategory.rankingScore($1.0.pointOfInterestCategory, distance: $1.1) }?.0
    }

    /// 按具体地点名调用 MKLocalSearch.Request 补查苹果原生 POI 分类（在大陆 MKLocalPointsOfInterestRequest 被禁用时依然可用）
    private func lookupCategoryViaLocalSearch(name: String, around mapCoord: CLLocationCoordinate2D) async -> MKMapItem? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        req.resultTypes = .pointOfInterest
        req.region = MKCoordinateRegion(center: mapCoord, latitudinalMeters: 260, longitudinalMeters: 260)
        guard let res = try? await MKLocalSearch(request: req).start() else { return nil }
        let mapLoc = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude)
        return res.mapItems
            .compactMap { item -> (MKMapItem, Double)? in
                guard item.pointOfInterestCategory != nil else { return nil }
                let dist = item.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude
                guard dist <= 350 else { return nil }
                return (item, dist)
            }
            .min { $0.1 < $1.1 }?.0
    }

    private static func isResidentialOrGenericBuilding(_ item: MKMapItem) -> Bool {
        let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { return true }
        let suffixes = ["小区", "公寓", "花苑", "家园", "公馆", "华府", "御府", "天下", "锦苑", "名邸", "名城", "幢", "号楼", "单元", "东门", "西门", "南门", "北门", "出入口", "地下车库"]
        if suffixes.contains(where: { name.hasSuffix($0) }) {
            return true
        }
        // 无原生分类且名称也不含任何商户关键词的通用地点，排在明确商户之后
        return item.pointOfInterestCategory == nil && PlaceCategory.keywordRawValue(forMerchantName: name) == nil
    }

    #if DEBUG
    struct DebugRawPOIItem: Identifiable {
        let id = UUID()
        let name: String
        let categoryRaw: String?
        let categoryTitle: String
        let distanceMeters: Double
        let effectiveScore: Double
        let isExcludedUtility: Bool
        let isResidentialPenalized: Bool
        let isSelected: Bool
        let address: String?
    }

    struct DebugAppleRawInspection {
        let wgs84: CLLocationCoordinate2D
        let gcj02: CLLocationCoordinate2D
        let finalPickedName: String
        let finalDecisionReason: String
        let amapConfigured: Bool
        let amapPOIs: [DebugRawPOIItem]
        let amapError: String?
        let poi45: [DebugRawPOIItem]
        let poi120: [DebugRawPOIItem]
        let poi120FilterAll: [DebugRawPOIItem]
        let searchByStreetQuery: String
        let searchByStreet: [DebugRawPOIItem]
        let searchByStore: [DebugRawPOIItem]
        let geocodeFields: [(key: String, value: String)]
        let geocodeError: String?
        let poi45Error: String?
        let poi120Error: String?
        let poi120FilterAllError: String?
        let searchByStreetError: String?
        let searchByStoreError: String?

        private func appendPOIList(_ items: [DebugRawPOIItem], to lines: inout [String], limit: Int = 20, scoreTitle: String = "加权") {
            if items.isEmpty {
                lines.append("(无返回)")
                return
            }
            for (i, item) in items.prefix(limit).enumerated() {
                var tags: [String] = []
                if item.isSelected { tags.append("✓最终选中") }
                if item.isExcludedUtility { tags.append("过滤:公共设施") }
                if item.isResidentialPenalized { tags.append("小区/建筑降权") }
                let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"
                lines.append("\(i + 1). \(item.name) | 实距 \(Int(item.distanceMeters.rounded()))m (\(scoreTitle) \(Int(item.effectiveScore.rounded()))) | 分类: \(item.categoryRaw ?? "nil")(\(item.categoryTitle))\(tagStr)")
            }
        }

        func formattedText() -> String {
            var lines: [String] = []
            lines.append("=== 定位/POI 接口原始返回透视 ===")
            lines.append(String(format: "WGS-84: %.6f, %.6f", wgs84.latitude, wgs84.longitude))
            lines.append(String(format: "GCJ-02 (onMap): %.6f, %.6f", gcj02.latitude, gcj02.longitude))
            lines.append("最终判定: \(finalPickedName)")
            lines.append("判定逻辑: \(finalDecisionReason)")
            lines.append("")
            lines.append("--- 接口0: 高德 Web 服务 regeo (120m, \(amapConfigured ? "已启用" : "未配置"), 共 \(amapPOIs.count) 条) ---")
            if let err = amapError { lines.append("状态: \(err)") }
            appendPOIList(amapPOIs, to: &lines, limit: 20, scoreTitle: "加权m")
            lines.append("")
            lines.append("--- 接口1A: MKLocalPointsOfInterestRequest (45m, 无filter, 共 \(poi45.count) 条) ---")
            if let err = poi45Error { lines.append("错误: \(err)") }
            appendPOIList(poi45, to: &lines, limit: 20, scoreTitle: "加权m")
            lines.append("")
            lines.append("--- 接口1B: MKLocalPointsOfInterestRequest (120m, 无filter, 共 \(poi120.count) 条) ---")
            if let err = poi120Error { lines.append("错误: \(err)") }
            appendPOIList(poi120, to: &lines, limit: 20, scoreTitle: "评分")
            lines.append("")
            lines.append("--- 接口1C(对照): MKLocalPointsOfInterestRequest (120m, filter=.includingAll, 共 \(poi120FilterAll.count) 条) ---")
            if let err = poi120FilterAllError { lines.append("错误: \(err)") }
            appendPOIList(poi120FilterAll, to: &lines, limit: 15, scoreTitle: "实距m")
            lines.append("")
            lines.append("--- 接口1D(对照): MKLocalSearch.Request(query=\"\(searchByStreetQuery)\", 160m, 共 \(searchByStreet.count) 条) ---")
            if let err = searchByStreetError { lines.append("错误: \(err)") }
            appendPOIList(searchByStreet, to: &lines, limit: 15, scoreTitle: "实距m")
            lines.append("")
            lines.append("--- 接口1E(对照): MKLocalSearch.Request(query=\"店\", 160m, 共 \(searchByStore.count) 条) ---")
            if let err = searchByStoreError { lines.append("错误: \(err)") }
            appendPOIList(searchByStore, to: &lines, limit: 15, scoreTitle: "实距m")
            lines.append("")
            lines.append("--- 接口2: CLGeocoder.reverseGeocodeLocation (zh_CN) ---")
            if let err = geocodeError { lines.append("错误: \(err)") }
            for row in geocodeFields {
                lines.append("\(row.key): \(row.value)")
            }
            return lines.joined(separator: "\n")
        }
    }

    private static func formatDebugError(_ error: Error) -> String {
        let ns = error as NSError
        var parts = ["\(ns.domain) code=\(ns.code) (\(ns.localizedDescription))"]
        if let geoErr = ns.userInfo["MKErrorGEOError"] {
            parts.append("MKErrorGEOError=\(geoErr)")
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying=\(underlying.domain):\(underlying.code)")
        }
        return parts.joined(separator: " | ")
    }

    func debugInspectRawAppleData(for stay: Stay) async -> DebugAppleRawInspection {
        let wgs = stay.coordinate
        let mapCoord = wgs.onMap
        let mapLoc = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude)
        let excluded = PlaceCategory.utilityCategories

        // 0. 高德 Web 服务逆地理编码（若用户已配置 Key）
        let amapConfigured = AmapPOIService.isConfigured
        var amapResult: AmapPOIService.RegeoResult?
        var amapError: String? = amapConfigured ? nil : "未配置高德 Key（可在「设置 → 高德精准商户识别」填入）"
        if amapConfigured {
            let res = await AmapPOIService.reverseGeocode(gcj02: mapCoord, radius: 120)
            amapResult = res
            amapError = res.errorMessage
        }

        // 1. CLGeocoder 原始字段
        var geocodeFields: [(String, String)] = []
        var geocodeError: String?
        var geocodeAOI: String?
        var geocodeName: String?
        var geocodeStreet: String?
        var geocodeLocality: String?
        var isConcreteGeoName = false
        do {
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(mapLoc, preferredLocale: Locale(identifier: "zh_CN"))
            if let p = placemarks.first {
                geocodeName = p.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                geocodeAOI = p.areasOfInterest?.first?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                geocodeStreet = p.thoroughfare?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                geocodeLocality = p.locality?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                isConcreteGeoName = Self.isConcreteGeocodePlaceName(
                    geocodeName,
                    thoroughfare: p.thoroughfare,
                    subThoroughfare: p.subThoroughfare,
                    subLocality: p.subLocality,
                    locality: p.locality,
                    administrativeArea: p.administrativeArea,
                    country: p.country
                )
                geocodeFields = [
                    ("name (主地名)", p.name ?? "nil"),
                    ("name 是否具体商户", isConcreteGeoName ? "是（优先于兴趣区）" : "否（纯道路/门牌/行政区）"),
                    ("areasOfInterest (兴趣区)", p.areasOfInterest?.joined(separator: " / ") ?? "nil"),
                    ("thoroughfare (街道)", p.thoroughfare ?? "nil"),
                    ("subThoroughfare (门牌)", p.subThoroughfare ?? "nil"),
                    ("subLocality (区县)", p.subLocality ?? "nil"),
                    ("locality (城市)", p.locality ?? "nil"),
                    ("administrativeArea (省份)", p.administrativeArea ?? "nil"),
                    ("country (国家)", "\(p.country ?? "nil") (\(p.isoCountryCode ?? "-"))"),
                    ("ocean / inlandWater", "\(p.ocean ?? "nil") / \(p.inlandWater ?? "nil")"),
                    ("timeZone", p.timeZone?.identifier ?? "nil"),
                ]
            } else {
                geocodeFields = [("placemarks", "空数组")]
            }
        } catch {
            geocodeError = Self.formatDebugError(error)
        }

        // 2. MKLocalPointsOfInterestRequest (45m)
        var poi45Raw: [MKMapItem] = []
        var poi45Error: String?
        do {
            let req = MKLocalPointsOfInterestRequest(center: mapCoord, radius: 45)
            let res = try await MKLocalSearch(request: req).start()
            poi45Raw = res.mapItems
        } catch {
            poi45Error = Self.formatDebugError(error)
        }

        // 3. MKLocalPointsOfInterestRequest (120m)
        var poi120Raw: [MKMapItem] = []
        var poi120Error: String?
        do {
            let req = MKLocalPointsOfInterestRequest(center: mapCoord, radius: 120)
            let res = try await MKLocalSearch(request: req).start()
            poi120Raw = res.mapItems
        } catch {
            poi120Error = Self.formatDebugError(error)
        }

        // 4. 对照 1C：带 .includingAll 过滤器的 MKLocalPointsOfInterestRequest (120m)
        var poi120FilterAllRaw: [MKMapItem] = []
        var poi120FilterAllError: String?
        do {
            let req = MKLocalPointsOfInterestRequest(center: mapCoord, radius: 120)
            req.pointOfInterestFilter = .includingAll
            let res = try await MKLocalSearch(request: req).start()
            poi120FilterAllRaw = res.mapItems
        } catch {
            poi120FilterAllError = Self.formatDebugError(error)
        }

        // 5. 对照 1D：MKLocalSearch.Request 按当前商圈/街道名搜索 160m 范围 POI
        let streetQuery = geocodeAOI ?? geocodeStreet ?? geocodeLocality ?? "广场"
        var searchByStreetRaw: [MKMapItem] = []
        var searchByStreetError: String?
        do {
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = streetQuery
            req.resultTypes = .pointOfInterest
            req.region = MKCoordinateRegion(center: mapCoord, latitudinalMeters: 160, longitudinalMeters: 160)
            let res = try await MKLocalSearch(request: req).start()
            searchByStreetRaw = res.mapItems
        } catch {
            searchByStreetError = Self.formatDebugError(error)
        }

        // 6. 对照 1E：MKLocalSearch.Request 用通用词「店」搜索 160m 范围 POI
        var searchByStoreRaw: [MKMapItem] = []
        var searchByStoreError: String?
        do {
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = "店"
            req.resultTypes = .pointOfInterest
            req.region = MKCoordinateRegion(center: mapCoord, latitudinalMeters: 160, longitudinalMeters: 160)
            let res = try await MKLocalSearch(request: req).start()
            searchByStoreRaw = res.mapItems
        } catch {
            searchByStoreError = Self.formatDebugError(error)
        }

        // 按真实逻辑计算 45m 候选
        let valid45 = poi45Raw.compactMap { item -> (MKMapItem, Double, Double, Bool, Bool)? in
            guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let dist = item.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude
            let isUtil = item.pointOfInterestCategory.map { excluded.contains($0) } ?? false
            let isRes = Self.isResidentialOrGenericBuilding(item)
            let score = dist + (isRes ? 25.0 : 0.0)
            return (item, dist, score, isUtil, isRes)
        }.sorted { $0.1 < $1.1 }

        let winner45 = valid45.filter { !$0.3 && $0.1 <= 45 }.min { $0.2 < $1.2 }

        // 按真实逻辑计算 120m 候选
        let valid120 = poi120Raw.compactMap { item -> (MKMapItem, Double, Double, Bool, Bool)? in
            guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let dist = item.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude
            let isUtil = item.pointOfInterestCategory.map { excluded.contains($0) } ?? false
            let isRes = Self.isResidentialOrGenericBuilding(item)
            let score = PlaceCategory.rankingScore(item.pointOfInterestCategory, distance: dist)
            return (item, dist, score, isUtil, isRes)
        }.sorted { $0.1 < $1.1 }

        let winner120 = valid120.filter { !$0.3 && $0.1 <= 120 }.min { $0.2 < $1.2 }

        let finalPickedName: String
        let finalReason: String
        var selected45Name: String?
        var selected120Name: String?
        let selectedAmapID = amapResult?.selectedPOI?.id

        if let amapBest = amapResult?.bestPlaceName {
            finalPickedName = amapBest
            if let p = amapResult?.selectedPOI {
                finalReason = "命中高德 120m 精准商户（实距 \(Int(p.distanceMeters.rounded()))m，类型：\(p.type)）"
            } else {
                finalReason = "命中高德兴趣区 AOI（周边无更近商户）"
            }
        } else if let w = winner45 {
            selected45Name = w.0.name
            finalPickedName = w.0.name ?? "未知"
            finalReason = w.4
                ? "命中 45m 精准搜索（周边无更近商户，使用建筑/小区名，实距 \(Int(w.1.rounded()))m）"
                : "命中 45m 精准商户（实距 \(Int(w.1.rounded()))m，小区类已 +25m 降权）"
        } else if let w = winner120 {
            selected120Name = w.0.name
            finalPickedName = w.0.name ?? "未知"
            finalReason = "45m 内无有效商户，命中 120m 兜底 POI（实距 \(Int(w.1.rounded()))m）"
        } else if isConcreteGeoName, let gName = geocodeName {
            finalPickedName = gName
            finalReason = "45m/120m 周边 POI 不可用，优先使用具体商户名 CLGeocoder.name"
        } else if let aoi = geocodeAOI {
            finalPickedName = aoi
            finalReason = "45m/120m 周边 POI 不可用且 name 仅为道路/门牌，回退使用 CLGeocoder.areasOfInterest"
        } else if let gName = geocodeName {
            finalPickedName = gName
            finalReason = "周边 POI 与兴趣区均为空，回退使用 CLGeocoder.name"
        } else {
            finalPickedName = stay.displayName
            finalReason = "所有接口均未返回具体地点名"
        }

        let amapDebugItems: [DebugRawPOIItem] = (amapResult?.pois ?? []).map { p in
            DebugRawPOIItem(
                name: p.name,
                categoryRaw: p.type,
                categoryTitle: PlaceCategory.displayTitle(forRawValue: p.mappedCategoryRaw),
                distanceMeters: p.distanceMeters,
                effectiveScore: p.effectiveScore,
                isExcludedUtility: p.isExcludedUtility,
                isResidentialPenalized: p.isResidentialPenalized,
                isSelected: selectedAmapID != nil && p.id == selectedAmapID,
                address: p.address
            )
        }

        let poi45Items = valid45.map { tuple in
            let catRaw = tuple.0.pointOfInterestCategory?.rawValue
            return DebugRawPOIItem(
                name: tuple.0.name ?? "",
                categoryRaw: catRaw,
                categoryTitle: PlaceCategory.displayTitle(forRawValue: catRaw),
                distanceMeters: tuple.1,
                effectiveScore: tuple.2,
                isExcludedUtility: tuple.3,
                isResidentialPenalized: tuple.4,
                isSelected: selected45Name != nil && tuple.0.name == selected45Name && abs(tuple.1 - (winner45?.1 ?? -1)) < 0.1,
                address: tuple.0.placemark.thoroughfare
            )
        }

        let poi120Items = valid120.map { tuple in
            let catRaw = tuple.0.pointOfInterestCategory?.rawValue
            return DebugRawPOIItem(
                name: tuple.0.name ?? "",
                categoryRaw: catRaw,
                categoryTitle: PlaceCategory.displayTitle(forRawValue: catRaw),
                distanceMeters: tuple.1,
                effectiveScore: tuple.2,
                isExcludedUtility: tuple.3,
                isResidentialPenalized: tuple.4,
                isSelected: selected120Name != nil && tuple.0.name == selected120Name && abs(tuple.1 - (winner120?.1 ?? -1)) < 0.1,
                address: tuple.0.placemark.thoroughfare
            )
        }

        func mapProbeItems(_ raw: [MKMapItem]) -> [DebugRawPOIItem] {
            raw.compactMap { item -> DebugRawPOIItem? in
                guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
                let dist = item.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude
                let catRaw = item.pointOfInterestCategory?.rawValue
                let isUtil = item.pointOfInterestCategory.map { excluded.contains($0) } ?? false
                let isRes = Self.isResidentialOrGenericBuilding(item)
                return DebugRawPOIItem(
                    name: name,
                    categoryRaw: catRaw,
                    categoryTitle: PlaceCategory.displayTitle(forRawValue: catRaw),
                    distanceMeters: dist,
                    effectiveScore: dist,
                    isExcludedUtility: isUtil,
                    isResidentialPenalized: isRes,
                    isSelected: false,
                    address: item.placemark.thoroughfare
                )
            }.sorted { $0.distanceMeters < $1.distanceMeters }
        }

        return DebugAppleRawInspection(
            wgs84: wgs,
            gcj02: mapCoord,
            finalPickedName: finalPickedName,
            finalDecisionReason: finalReason,
            amapConfigured: amapConfigured,
            amapPOIs: amapDebugItems,
            amapError: amapError,
            poi45: poi45Items,
            poi120: poi120Items,
            poi120FilterAll: mapProbeItems(poi120FilterAllRaw),
            searchByStreetQuery: streetQuery,
            searchByStreet: mapProbeItems(searchByStreetRaw),
            searchByStore: mapProbeItems(searchByStoreRaw),
            geocodeFields: geocodeFields,
            geocodeError: geocodeError,
            poi45Error: poi45Error,
            poi120Error: poi120Error,
            poi120FilterAllError: poi120FilterAllError,
            searchByStreetError: searchByStreetError,
            searchByStoreError: searchByStoreError
        )
    }
    #endif
}

private struct AreaGrid {
    private var cells: [Int64: [Stay]] = [:]
    let cellDegrees: Double

    init(cellDegrees: Double) {
        self.cellDegrees = cellDegrees
    }

    private func cell(_ lat: Double, _ lon: Double) -> (Int64, Int64) {
        (Int64((lat / cellDegrees).rounded(.down)), Int64((lon / cellDegrees).rounded(.down)))
    }

    func bucketKey(lat: Double, lon: Double) -> Int64 {
        let c = cell(lat, lon)
        return c.0 &* 100_000 &+ c.1
    }

    mutating func add(_ stay: Stay) {
        cells[bucketKey(lat: stay.latitude, lon: stay.longitude), default: []].append(stay)
    }

    func nearest(to stay: Stay, within radius: CLLocationDistance) -> Stay? {
        let c = cell(stay.latitude, stay.longitude)
        var best: (Stay, CLLocationDistance)?
        var countries = Set<String>()
        for dy in -1...1 {
            for dx in -1...1 {
                let k = (c.0 + Int64(dy)) &* 100_000 &+ (c.1 + Int64(dx))
                for other in cells[k] ?? [] {
                    let d = other.location.distance(from: stay.location)
                    guard d <= radius else { continue }
                    if let code = other.countryCode { countries.insert(code) }
                    if d < (best?.1 ?? .infinity) { best = (other, d) }
                }
            }
        }
        return countries.count > 1 ? nil : best?.0
    }
}
