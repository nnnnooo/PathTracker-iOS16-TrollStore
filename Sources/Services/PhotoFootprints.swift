import Foundation
import CoreLocation
import Photos
import ImageIO

enum PhotoFootprints {
    static let source = "photos"

    struct Shot: Equatable, Sendable {
        var date: Date
        var latitude: Double
        var longitude: Double
        var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
    }

    struct Visit: Equatable, Sendable {
        var start: Date
        var end: Date
        var latitude: Double
        var longitude: Double
        var shots: Int
        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
    }

    struct Known: Sendable {
        var arrival: Date
        var departure: Date
        var latitude: Double
        var longitude: Double
    }

    struct TransitWindow: Sendable {
        var start: Date
        var end: Date
    }

    struct TrackAnchor: Sendable {
        var date: Date
        var latitude: Double
        var longitude: Double
    }

    static func buildTrackAnchors(from chunks: [TrackChunk], stays: [Stay]) -> [TrackAnchor] {
        var anchors: [TrackAnchor] = []
        for chunk in chunks where chunk.distance > 20 {
            let pts = chunk.points
            guard !pts.isEmpty else { continue }
            var lastTime = Date.distantPast
            for (idx, pt) in pts.enumerated() {
                if idx == 0 || idx == pts.count - 1 || pt.timestamp.timeIntervalSince(lastTime) >= 60 {
                    anchors.append(TrackAnchor(date: pt.timestamp, latitude: pt.latitude, longitude: pt.longitude))
                    lastTime = pt.timestamp
                }
            }
        }
        for stay in stays where !stay.isFromPhotos {
            anchors.append(TrackAnchor(date: stay.arrival, latitude: stay.latitude, longitude: stay.longitude))
            if let dep = stay.departure {
                anchors.append(TrackAnchor(date: dep, latitude: stay.latitude, longitude: stay.longitude))
            }
        }
        return anchors.sorted { $0.date < $1.date }
    }

    /// 判断短时照片停留（<= 3 分钟）是否与前后 ±5 分钟内的真实轨迹点/定位停留相距超过 3 km（典型为保存的异地图片/视频携带原 EXIF 坐标）
    static func isTeleportedShortVisit(start: Date, end: Date, coordinate: CLLocationCoordinate2D, anchors: [TrackAnchor]) -> Bool {
        guard end.timeIntervalSince(start) <= 180, !anchors.isEmpty else { return false }
        let from = start.addingTimeInterval(-300)
        let to = end.addingTimeInterval(300)
        var low = 0, high = anchors.count
        while low < high {
            let mid = (low + high) / 2
            if anchors[mid].date < from { low = mid + 1 } else { high = mid }
        }
        let place = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var i = low
        while i < anchors.count, anchors[i].date <= to {
            let anchor = anchors[i]
            let dist = CLLocation(latitude: anchor.latitude, longitude: anchor.longitude).distance(from: place)
            if dist > 3_000 { return true }
            i += 1
        }
        return false
    }

    struct Summary: Equatable, Sendable {
        var scanned = 0
        var withLocation = 0
        var visits = 0
        var skippedAlreadyRecorded = 0
    }

    static var authorization: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    static func visits(from shots: [Shot], radius: CLLocationDistance = 500, calendar: Calendar = .current) -> [Visit] {
        var result: [Visit] = []
        var current: (shots: [Shot], anchor: CLLocation)?
        func close() {
            guard let group = current?.shots, let first = group.first, let last = group.last else { return }
            let lat = group.map(\.latitude).reduce(0, +) / Double(group.count)
            let lon = group.map(\.longitude).reduce(0, +) / Double(group.count)
            result.append(Visit(start: first.date, end: last.date, latitude: lat, longitude: lon, shots: group.count))
            current = nil
        }
        for shot in shots.sorted(by: { $0.date < $1.date }) {
            if let c = current,
               let lastShot = c.shots.last,
               calendar.isDate(c.shots[0].date, inSameDayAs: shot.date),
               shot.date.timeIntervalSince(lastShot.date) <= 2 * 3600,
               shot.location.distance(from: c.anchor) <= radius {
                current?.shots.append(shot)
            } else {
                close()
                current = ([shot], shot.location)
            }
        }
        close()
        return result
    }

    /// 判断 PHAsset.location 是否具备系统「照片」手动补定位特征。
    ///
    /// 判据由「精度符号」改为「字段哨兵值 + 时间签名」：
    /// - `verticalAccuracy < 0`、`|altitude| ≈ 0`、`speed < 0`、`course < 0`：这条位置记录不带任何 GPS 元数据
    /// - `location.timestamp - creationDate > 1 小时`：位置是事后写进去的，而不是拍摄时由设备写入
    ///
    /// 旧实现的第一支 `horizontalAccuracy <= 0` 已整支删除：安卓机型（vivo）普遍把 `horizontalAccuracy`
    /// 写成 `-1`，于是整批命中，而它们写入的本来就是 WGS-84，反解等于凭空推走几百米。
    /// 实测样本：vivo 原拍 `vAcc/speed/course` 均为 `0`、时间差 +1 秒；手动补定位四项均为 `-1`、
    /// 时间差 +3 天 / +96.8 天；iPhone `vAcc = 0`、时间差恒定 +8 小时。
    static func isLikelyManuallyAssignedLocation(_ location: CLLocation, creationDate: Date?) -> Bool {
        guard location.verticalAccuracy < 0,
              abs(location.altitude) < 0.001,
              location.speed < 0,
              location.course < 0 else { return false }
        guard let creationDate else { return false }
        return location.timestamp.timeIntervalSince(creationDate) > 3600
    }

    enum ExifGPSStatus: Sendable {
        case hasOriginalGPS     // 原图 EXIF 自带 GPSLatitude/GPSLongitude（正常相机/设备 WGS-84，绝非手动补定位）
        case missingOriginalGPS // 原图 EXIF 无 GPS，但 PHAsset.location 有坐标（铁证：系统相册手动添加位置）
        case unavailable        // 视频或仅存 iCloud 未缓存本地，无法读取原图 EXIF
    }

    /// 零网络、不解码像素，仅读取本地原图文件头 EXIF 判断是否自带原始 GPS。
    static func inspectLocalOriginalExifGPS(for asset: PHAsset) -> ExifGPSStatus {
        guard asset.mediaType == .image else { return .unavailable }
        return autoreleasepool {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .highQualityFormat
            options.version = .original

            var status: ExifGPSStatus = .unavailable
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard let data,
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                    status = .unavailable
                    return
                }
                if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                   gps[kCGImagePropertyGPSLatitude] != nil,
                   gps[kCGImagePropertyGPSLongitude] != nil {
                    status = .hasOriginalGPS
                } else {
                    status = .missingOriginalGPS
                }
            }
            return status
        }
    }

    /// 导入时对这张照片的坐标做了什么。**只读相册元数据，不读原图、不联网。**
    ///
    /// 存在的意义：`normalizedGPSCoordinate` 会把「疑似相册手动补定位」的坐标当成 GCJ-02
    /// 反解成 WGS-84。判据一旦误伤，原拍 WGS-84 的照片就会被凭空推走几百米。
    /// 这个结构把每一步的结论摊开，供诊断统计核对影响面。
    struct GPSNormalizationReport: Sendable {
        let raw: CLLocationCoordinate2D
        let normalized: CLLocationCoordinate2D
        /// `isLikelyManuallyAssignedLocation` 的结论
        let judgedManuallyAssigned: Bool
        /// 命中判据后是否真的执行了 `asGPS` 反解
        let didReverseConvert: Bool
        /// 反解把坐标推了多远（米）；未反解时为 0
        let shiftMeters: Double
    }

    /// 与 `normalizedGPSCoordinate` 完全等价的判定，但把每一步的结论一并返回，供诊断统计使用。
    static func gpsNormalizationReport(from asset: PHAsset, location: CLLocation) -> GPSNormalizationReport {
        let coord = location.coordinate
        let manual = isLikelyManuallyAssignedLocation(location, creationDate: asset.creationDate)
        // 与旧实现保持同样的短路顺序：只有命中手动补定位特征时才去做境内判断（多边形测试不便宜）。
        guard manual, ChinaCoordinates.isInMainland(coord) else {
            return GPSNormalizationReport(raw: coord, normalized: coord,
                                          judgedManuallyAssigned: manual,
                                          didReverseConvert: false, shiftMeters: 0)
        }
        guard let cDate = asset.creationDate, let mDate = asset.modificationDate,
              mDate.timeIntervalSince(cDate) > 3600 else {
            return GPSNormalizationReport(raw: coord, normalized: coord,
                                          judgedManuallyAssigned: true,
                                          didReverseConvert: false, shiftMeters: 0)
        }
        let converted = coord.asGPS
        let shift = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            .distance(from: CLLocation(latitude: converted.latitude, longitude: converted.longitude))
        return GPSNormalizationReport(raw: coord, normalized: converted,
                                      judgedManuallyAssigned: true,
                                      didReverseConvert: true, shiftMeters: shift)
    }

    static func normalizedGPSCoordinate(from asset: PHAsset, location: CLLocation) -> CLLocationCoordinate2D {
        gpsNormalizationReport(from: asset, location: location).normalized
    }

    // MARK: - 存量坐标修复（判据变更引入的偏移）

    private static let repairStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss '+08:00'"
        return f
    }()

    /// 修复前判据下的归一化结果。**只用于存量数据修复时计算「判据变更引入了多少偏移」**，
    /// 导入路径不再调用它。保留原始实现是为了让修复只抵消判据差异，不掺杂其他变化。
    private static func legacyNormalizedCoordinate(from asset: PHAsset, location: CLLocation) -> CLLocationCoordinate2D {
        let coord = location.coordinate
        let legacyManual = location.horizontalAccuracy <= 0
            || (location.verticalAccuracy < 0 && abs(location.altitude) < 0.001 && location.speed < 0 && location.course < 0)
        guard legacyManual, ChinaCoordinates.isInMainland(coord) else { return coord }
        guard let cDate = asset.creationDate, let mDate = asset.modificationDate,
              mDate.timeIntervalSince(cDate) > 3600 else { return coord }
        return coord.asGPS
    }

    /// 一条待修复的相册停留点。
    struct PhotoStayCoordinateRepair: Identifiable, Sendable {
        let id: UUID
        let stay: Stay
        let oldCoordinate: CLLocationCoordinate2D
        let newCoordinate: CLLocationCoordinate2D
        /// 这次修复把停留点挪了多远（米）
        let shiftMeters: Double
        /// 落在该停留时间窗内的照片数
        let assetCount: Int
        /// 其中因判据收紧而不再反解的照片数
        let changedAssetCount: Int
    }

    struct PhotoStayCoordinateRepairResult: Sendable {
        let fixedCount: Int
        let failedCount: Int
        let queuedRetagCount: Int
        /// 扫描之后停留点已不存在或已被挪动，本次没有处理的条数
        let skippedCount: Int
    }

    /// 一次存量扫描的结论。`repairs` 之外的计数用来说明「为什么没有更多条」。
    struct PhotoStayRepairScan: Sendable {
        var repairs: [PhotoStayCoordinateRepair] = []
        /// 停留点已经落在新判据位置，无需修复
        var alreadyCorrectCount = 0
        /// 旧质心与新质心都和停留点对不上（时间窗混入别的停留的照片，或停留点被手动挪过），不修复
        var undeterminedCount = 0
        /// 时间窗内没有因判据变化而改变的照片
        var unchangedCount = 0
        /// 时间窗内已找不到带定位的照片
        var noPhotoCount = 0
    }

    /// 位置闸门容差（米）。停留点必须落在「旧判据质心」这么近的范围内，才认定它是旧判据导入的。
    /// 必须明显小于 GCJ-02 偏移（实测 92–613 米），否则分不清停留点到底在旧位置还是新位置。
    private static let repairPositionTolerance: CLLocationDistance = 30

    /// 扫描存量相册停留点，找出**确实被旧判据推歪**的那些，算出它们该落在哪里。
    ///
    /// 做法是按偏移量修正而不是重算绝对坐标：Stay 不记录来源资产 ID，无法逐张重聚类，
    /// 直接用时间窗内的照片重算质心会把相邻停留点的照片混进来。因此对时间窗内每张照片
    /// 分别求「旧判据坐标」与「新判据坐标」，取平均差值叠加到停留点上。
    ///
    /// **位置闸门**：这个差值只在「停留点当前就在旧判据位置」时才是修复。停留点如果已经在
    /// 新判据位置（用新包重新导入过），同一个差值会把正确的坐标朝 GCJ-02 方向推走；
    /// 时间窗里混进别的停留的照片时，旧质心与新质心都和停留点对不上，差值也没有意义
    /// （iPhone 照片差值为 0、vivo 约 200 米，混在一起会把平均差值摊薄）。
    /// 所以只有停留点落在旧质心 `repairPositionTolerance` 以内才提议修复。
    @MainActor
    static func findPhotoStayCoordinateRepairs(
        in store: DataStore,
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> PhotoStayRepairScan {
        let auth = authorization
        guard auth == .authorized || auth == .limited else { return PhotoStayRepairScan() }
        let targets = store.stays.filter { $0.isFromPhotos }
        guard !targets.isEmpty else { return PhotoStayRepairScan() }

        let arrivals = targets.map(\.arrival)
        let departures = targets.map { max($0.departure ?? $0.arrival, $0.arrival) }
        guard let minArrival = arrivals.min(), let maxDeparture = departures.max() else { return PhotoStayRepairScan() }
        let lower = minArrival.addingTimeInterval(-60)
        // 照片的有效时间可能比 creationDate 早最多 3 小时（Δ 规则），fetch 上界要放宽，否则这些照片取不到。
        let upper = maxDeparture.addingTimeInterval(60 + gpsTimestampAdoptWindow)

        let rows = await Task.detached(priority: .userInitiated) { () -> [(date: Date, old: CLLocationCoordinate2D, new: CLLocationCoordinate2D)] in
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate <= %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                lower as NSDate,
                upper as NSDate
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(with: options)
            var rows: [(date: Date, old: CLLocationCoordinate2D, new: CLLocationCoordinate2D)] = []
            rows.reserveCapacity(assets.count)
            for idx in 0..<assets.count {
                if idx % 500 == 0 { progress(idx, assets.count) }
                let asset = assets.object(at: idx)
                guard !asset.mediaSubtypes.contains(.photoScreenshot),
                      let loc = asset.location,
                      let rawDate = asset.creationDate,
                      CLLocationCoordinate2DIsValid(loc.coordinate),
                      loc.coordinate.latitude != 0 || loc.coordinate.longitude != 0 else { continue }
                rows.append((
                    date: resolvePhotoTime(for: asset, assetDate: rawDate),
                    old: legacyNormalizedCoordinate(from: asset, location: loc),
                    new: normalizedGPSCoordinate(from: asset, location: loc)
                ))
            }
            // 有效时间与 creationDate 的先后可能不同（Δ 规则），下面按停留时间窗二分查找，依赖按有效时间升序。
            rows.sort { $0.date < $1.date }
            progress(assets.count, assets.count)
            return rows
        }.value

        var scan = PhotoStayRepairScan()
        for stay in targets {
            let from = stay.arrival.addingTimeInterval(-60)
            let to = max(stay.departure ?? stay.arrival, stay.arrival).addingTimeInterval(60)
            var low = 0, high = rows.count
            while low < high {
                let mid = (low + high) / 2
                if rows[mid].date < from { low = mid + 1 } else { high = mid }
            }
            var oldLat = 0.0
            var oldLon = 0.0
            var newLat = 0.0
            var newLon = 0.0
            var count = 0
            var changed = 0
            var i = low
            while i < rows.count, rows[i].date <= to {
                let row = rows[i]
                oldLat += row.old.latitude
                oldLon += row.old.longitude
                newLat += row.new.latitude
                newLon += row.new.longitude
                let moved = CLLocation(latitude: row.old.latitude, longitude: row.old.longitude)
                    .distance(from: CLLocation(latitude: row.new.latitude, longitude: row.new.longitude))
                if moved > 0.5 { changed += 1 }
                count += 1
                i += 1
            }
            guard count > 0 else { scan.noPhotoCount += 1; continue }
            guard changed > 0 else { scan.unchangedCount += 1; continue }

            let oldCentroid = CLLocation(latitude: oldLat / Double(count), longitude: oldLon / Double(count))
            let newCentroid = CLLocation(latitude: newLat / Double(count), longitude: newLon / Double(count))
            let nearOld = stay.location.distance(from: oldCentroid) <= repairPositionTolerance
            let nearNew = stay.location.distance(from: newCentroid) <= repairPositionTolerance
            // 两边都近说明偏移本身比容差还小，分不清是哪种情况；只靠近新质心说明已经是新判据导入的。
            if nearOld && nearNew { scan.undeterminedCount += 1; continue }
            if nearNew { scan.alreadyCorrectCount += 1; continue }
            guard nearOld else { scan.undeterminedCount += 1; continue }

            let newCoordinate = CLLocationCoordinate2D(
                latitude: stay.latitude + (newCentroid.coordinate.latitude - oldCentroid.coordinate.latitude),
                longitude: stay.longitude + (newCentroid.coordinate.longitude - oldCentroid.coordinate.longitude)
            )
            guard CLLocationCoordinate2DIsValid(newCoordinate) else { scan.undeterminedCount += 1; continue }
            let shift = CLLocation(latitude: stay.latitude, longitude: stay.longitude)
                .distance(from: CLLocation(latitude: newCoordinate.latitude, longitude: newCoordinate.longitude))
            guard shift > 1 else { scan.unchangedCount += 1; continue }
            scan.repairs.append(PhotoStayCoordinateRepair(
                id: stay.id,
                stay: stay,
                oldCoordinate: stay.coordinate,
                newCoordinate: newCoordinate,
                shiftMeters: shift,
                assetCount: count,
                changedAssetCount: changed
            ))
        }
        scan.repairs.sort { $0.stay.arrival > $1.stay.arrival }
        return scan
    }

    /// 应用修复：只改经纬度，其余字段（自定义名称、备注、标签状态、城市等）原样保留。
    ///
    /// 应用时按 ID **重读**停留点：`updateStaysBatch` 是整行 `INSERT OR REPLACE`，用扫描时的快照
    /// 会把扫描之后识别任务写入的名称/城市/标签状态回退成旧值。扫描之后被挪动过的停留点
    /// （手动改过坐标、或已经修复过）不再套用旧提案。
    @MainActor
    static func applyPhotoStayCoordinateRepairs(
        _ repairs: [PhotoStayCoordinateRepair],
        retagUnlabeled: Bool,
        in store: DataStore
    ) -> PhotoStayCoordinateRepairResult {
        guard !repairs.isEmpty else {
            return PhotoStayCoordinateRepairResult(fixedCount: 0, failedCount: 0, queuedRetagCount: 0, skippedCount: 0)
        }
        let latestByID = Dictionary(store.stays.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var updated: [Stay] = []
        updated.reserveCapacity(repairs.count)
        var queuedRetagCount = 0
        var skippedCount = 0
        for item in repairs {
            guard var stay = latestByID[item.id] else { skippedCount += 1; continue }
            let scannedAt = CLLocation(latitude: item.oldCoordinate.latitude, longitude: item.oldCoordinate.longitude)
            guard stay.location.distance(from: scannedAt) <= 1 else { skippedCount += 1; continue }
            stay.latitude = item.newCoordinate.latitude
            stay.longitude = item.newCoordinate.longitude
            let hasCustomName = stay.customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if retagUnlabeled, !hasCustomName {
                stay.placeName = nil
                stay.street = nil
                stay.tagState = .pending
                queuedRetagCount += 1
            }
            updated.append(stay)
        }
        guard !updated.isEmpty else {
            return PhotoStayCoordinateRepairResult(fixedCount: 0, failedCount: 0, queuedRetagCount: 0, skippedCount: skippedCount)
        }
        let ok = store.updateStaysBatch(updated)
        return PhotoStayCoordinateRepairResult(
            fixedCount: ok ? updated.count : 0,
            failedCount: ok ? 0 : updated.count,
            queuedRetagCount: ok ? queuedRetagCount : 0,
            skippedCount: skippedCount
        )
    }

    /// 修复清单的可复制文本。含精确坐标，只有用户主动复制才会离开设备。
    static func exportRepairList(_ repairs: [PhotoStayCoordinateRepair]) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        var lines: [String] = [
            "=== 漫迹 · 相册停留点坐标重算清单 ===",
            "App：\(version) (\(build))",
            "导出时间：\(repairStamp.string(from: Date()))",
            "待修复停留点：\(repairs.count) 条",
            "规则：按停留时间窗反查照片，对每张分别求旧判据坐标与新判据坐标，取平均差值叠加到停留点",
            ""
        ]
        for (index, item) in repairs.enumerated() {
            lines.append("[\(index + 1)] \(item.stay.placeName ?? item.stay.customName ?? "（未命名）")")
            lines.append("到达：\(repairStamp.string(from: item.stay.arrival))")
            lines.append("照片：\(item.assetCount) 张，其中 \(item.changedAssetCount) 张因判据收紧不再反解")
            lines.append(String(format: "偏移：%.1f 米", item.shiftMeters))
            lines.append(String(format: "原坐标：%.6f, %.6f", item.oldCoordinate.latitude, item.oldCoordinate.longitude))
            lines.append(String(format: "新坐标：%.6f, %.6f", item.newCoordinate.latitude, item.newCoordinate.longitude))
            lines.append("停留ID：\(item.id.uuidString)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static let exifDateLock = NSLock()
    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    /// 系统相册在**不下载原图**的前提下能直接给出的全部元数据。
    ///
    /// 这份结构只负责「把相册给的数据摊开给人看」，**不参与任何时间判定**。
    /// 存在的意义是把「相册到底给了什么、没给什么」变成可见事实，
    /// 而不是让人靠猜 —— 尤其是时间：相册只给一个绝对瞬间，不给拍摄地时区，也不给 EXIF 原始串。
    struct AssetMetadata: Sendable, Codable {
        var localIdentifier = ""
        var mediaType = ""
        var mediaSubtypes: [String] = []
        var pixelWidth = 0
        var pixelHeight = 0
        var duration: Double = 0
        var creationDate: Date?
        var modificationDate: Date?
        var isFavorite = false
        var isHidden = false
        var burstIdentifier: String?
        var representsBurst = false

        var hasLocation = false
        var latitude: Double?
        var longitude: Double?
        var altitude: Double?
        var horizontalAccuracy: Double?
        var verticalAccuracy: Double?
        var speed: Double?
        var course: Double?
        var locationTimestamp: Date?

        var originalFilename: String?
        var uniformTypeIdentifier: String?
        var resourceTypes: [String] = []
    }

    /// 读取单张资产的全部免费元数据。**不下载、不解码原图**，只查相册数据库。
    static func metadata(of asset: PHAsset) -> AssetMetadata {
        var m = AssetMetadata()
        m.localIdentifier = asset.localIdentifier
        switch asset.mediaType {
        case .image: m.mediaType = "照片 (image)"
        case .video: m.mediaType = "视频 (video)"
        case .audio: m.mediaType = "音频 (audio)"
        default: m.mediaType = "未知 (unknown)"
        }
        var subtypes: [String] = []
        if asset.mediaSubtypes.contains(.photoScreenshot) { subtypes.append("截图") }
        if asset.mediaSubtypes.contains(.photoPanorama) { subtypes.append("全景") }
        if asset.mediaSubtypes.contains(.photoHDR) { subtypes.append("HDR") }
        if asset.mediaSubtypes.contains(.photoDepthEffect) { subtypes.append("景深效果") }
        if asset.mediaSubtypes.contains(.videoStreamed) { subtypes.append("流媒体视频") }
        if asset.mediaSubtypes.contains(.videoHighFrameRate) { subtypes.append("高帧率视频") }
        if asset.mediaSubtypes.contains(.videoTimelapse) { subtypes.append("延时视频") }
        m.mediaSubtypes = subtypes
        m.pixelWidth = asset.pixelWidth
        m.pixelHeight = asset.pixelHeight
        m.duration = asset.duration
        m.creationDate = asset.creationDate
        m.modificationDate = asset.modificationDate
        m.isFavorite = asset.isFavorite
        m.isHidden = asset.isHidden
        m.burstIdentifier = asset.burstIdentifier
        m.representsBurst = asset.representsBurst

        if let loc = asset.location {
            m.hasLocation = true
            m.latitude = loc.coordinate.latitude
            m.longitude = loc.coordinate.longitude
            m.altitude = loc.altitude
            m.horizontalAccuracy = loc.horizontalAccuracy
            m.verticalAccuracy = loc.verticalAccuracy
            m.speed = loc.speed
            m.course = loc.course
            m.locationTimestamp = loc.timestamp
        }

        let resources = PHAssetResource.assetResources(for: asset)
        m.originalFilename = resources.first?.originalFilename
        m.uniformTypeIdentifier = resources.first?.uniformTypeIdentifier
        m.resourceTypes = resources.map { describe($0.type) }
        return m
    }

    private static func describe(_ type: PHAssetResourceType) -> String {
        switch type {
        case .photo: return "photo"
        case .video: return "video"
        case .audio: return "audio"
        case .alternatePhoto: return "alternatePhoto"
        case .fullSizePhoto: return "fullSizePhoto"
        case .fullSizeVideo: return "fullSizeVideo"
        case .adjustmentBasePhoto: return "adjustmentBasePhoto"
        case .adjustmentBaseVideo: return "adjustmentBaseVideo"
        case .adjustmentData: return "adjustmentData"
        case .photoProxy: return "photoProxy"
        case .pairedVideo: return "pairedVideo"
        case .fullSizePairedVideo: return "fullSizePairedVideo"
        case .adjustmentBasePairedVideo: return "adjustmentBasePairedVideo"
        @unknown default: return "unknown"
        }
    }

    /// 原始文件名来自相册资源元数据，不会下载或读取原图数据。
    static func originalFileName(for asset: PHAsset) -> String? {
        PHAssetResource.assetResources(for: asset).first?.originalFilename
    }

    /// 只查相册数据库，拿到时间范围内最新的 `limit` 张资产元数据。**不下载、不解码原图**。
    static func fetchAssetMetadata(
        dateRange: ClosedRange<Date>?,
        limit: Int,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> (items: [AssetMetadata], total: Int) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return ([], 0) }
        return await Task.detached(priority: .userInitiated) { () -> ([AssetMetadata], Int) in
            let options = PHFetchOptions()
            if let dateRange {
                options.predicate = NSPredicate(
                    format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate <= %@",
                    PHAssetMediaType.image.rawValue,
                    PHAssetMediaType.video.rawValue,
                    dateRange.lowerBound as NSDate,
                    dateRange.upperBound as NSDate
                )
            } else {
                options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                                PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            }
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let assets = PHAsset.fetchAssets(with: options)
            let total = assets.count
            let cap = min(limit, total)
            var items: [AssetMetadata] = []
            items.reserveCapacity(cap)
            for index in 0..<cap {
                items.append(metadata(of: assets.object(at: index)))
                if index % 20 == 0 { progress(index, cap) }
            }
            progress(cap, cap)
            return (items, total)
        }.value
    }

    /// 把系统相册给的免费元数据摊成可读文本。
    static func dumpLines(_ m: AssetMetadata) -> [String] {
        func num(_ value: Double?) -> String {
            guard let value else { return "无" }
            return String(format: "%.6f", value)
        }
        func when(_ value: Date?) -> String {
            guard let value else { return "无" }
            return metadataStamp.string(from: value)
        }
        var lines: [String] = []
        lines.append("mediaType：\(m.mediaType)")
        lines.append("mediaSubtypes：\(m.mediaSubtypes.isEmpty ? "无" : m.mediaSubtypes.joined(separator: "、"))")
        lines.append("像素：\(m.pixelWidth) × \(m.pixelHeight)")
        lines.append("时长：\(m.duration > 0 ? String(format: "%.2f 秒", m.duration) : "无")")
        lines.append("creationDate：\(when(m.creationDate))")
        lines.append("modificationDate：\(when(m.modificationDate))")
        lines.append("isFavorite：\(m.isFavorite ? "是" : "否")　isHidden：\(m.isHidden ? "是" : "否")")
        lines.append("burstIdentifier：\(m.burstIdentifier ?? "无")　representsBurst：\(m.representsBurst ? "是" : "否")")
        if m.hasLocation {
            lines.append("location：\(num(m.latitude)), \(num(m.longitude))")
            lines.append("altitude：\(num(m.altitude))　horizontalAccuracy：\(num(m.horizontalAccuracy))　verticalAccuracy：\(num(m.verticalAccuracy))")
            lines.append("speed：\(num(m.speed))　course：\(num(m.course))")
            lines.append("location.timestamp：\(when(m.locationTimestamp))")
        } else {
            lines.append("location：无")
        }
        lines.append("originalFilename：\(m.originalFilename ?? "无")")
        lines.append("uniformTypeIdentifier：\(m.uniformTypeIdentifier ?? "无")")
        lines.append("resources：\(m.resourceTypes.isEmpty ? "无" : m.resourceTypes.joined(separator: "、"))")
        lines.append("localIdentifier：\(m.localIdentifier)")
        return lines
    }

    private static let metadataStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss '+08:00'"
        return f
    }()

    /// 单张原图的 EXIF 拍摄时间证据。
    struct EXIFCaptureTime: Sendable {
        let raw: String?            // EXIF 里的原始时间串，如 "2024:07:15 19:00:00"
        let offset: String?         // OffsetTimeOriginal / OffsetTime，如 "+08:00"；无则 nil
        let parsedAsShanghai: Date? // 把 raw 按北京时间解释后的绝对时刻
        let field: String           // 命中的是哪个字段，便于在详情页说明来源
        /// 原图属性是否成功读出。必须与「读到了、但没有任何时间字段」（`raw == nil`）区分开。
        let readable: Bool
        /// 文件头 / 整份原图 / 失败原因，供可复制的导入日志定位问题。
        var readDetail: String = "未读取"
    }

    // 「时间线显示方式」选项已移除：导入只按 `resolvePhotoTime` 的 Δ 规则选时间
    // （相册记录时间 vs 定位时间戳），不读原图、不解析文件名。EXIF 精确校准由用户主动发起。

    /// 从图像数据里解析 EXIF 拍摄时间。无法建立图像源时返回 nil（交给调用方决定是否回退）。
    ///
    /// ⚠️ 字段顺序即优先级：`DateTimeOriginal` → `DateTimeDigitized` → `TIFF DateTime`。
    /// 旧实现只读 `DateTimeOriginal`，而部分安卓机型（如 vivo）不写这个字段，
    /// 于是这些照片永远进不了校准逻辑 —— 这正是「vivo 拍的北京时间 19:00 在时间线上变成 21:00」
    /// 最可能的原因。回退顺序保证这类照片也能被识别出来。
    private static func parseEXIFCaptureTime(from data: Data) -> EXIFCaptureTime? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]

        func trimmed(_ value: Any?) -> String? {
            guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty else { return nil }
            return s
        }

        let offset = trimmed(exif?[kCGImagePropertyExifOffsetTimeOriginal])
            ?? trimmed(exif?[kCGImagePropertyExifOffsetTime])

        let candidates: [(String, String?)] = [
            ("DateTimeOriginal", trimmed(exif?[kCGImagePropertyExifDateTimeOriginal])),
            ("DateTimeDigitized", trimmed(exif?[kCGImagePropertyExifDateTimeDigitized])),
            ("TIFF DateTime", trimmed(tiff?[kCGImagePropertyTIFFDateTime]))
        ]
        guard let hit = candidates.first(where: { $0.1 != nil }), let raw = hit.1 else {
            return EXIFCaptureTime(raw: nil, offset: offset, parsedAsShanghai: nil, field: "无", readable: true)
        }
        exifDateLock.lock()
        let parsed = exifDateFormatter.date(from: raw)
        exifDateLock.unlock()
        return EXIFCaptureTime(raw: raw, offset: offset, parsedAsShanghai: parsed, field: hit.0, readable: true)
    }

    /// 只读原图文件头解析 EXIF 时间，读够就取消请求。
    ///
    /// JPEG 的 EXIF 位于文件开头的 APP1 段，前几百 KB 就够；旧实现用
    /// `requestImageDataAndOrientation` 把整份原图拉进内存，一千多张照片就是几个 GB 的 IO，
    /// 扫描因此要跑好几分钟。HEIC 的 meta box 位置不固定，不走这条路，返回 nil 交给整份读取。
    private static func readEXIFCaptureTimeFromHeader(for asset: PHAsset) -> EXIFCaptureTime? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .photo }) ?? resources.first else { return nil }
        guard resource.uniformTypeIdentifier == "public.jpeg" else { return nil }

        let options = PHAssetResourceRequestOptions()
        // ⚠️ 必须允许联网：用户的照片大量存在 iCloud、本机没有原图是常态而不是异常。
        // 旧实现一律 `isNetworkAccessAllowed = false`，实测 196 张里 185 张直接读不到，
        // 校准因此几乎全军覆没。开了联网之后靠「拿到 EXIF 就取消请求」控制流量，
        // 多数 JPEG 只需要下载开头几十 KB，不会把整份原图拽下来。
        options.isNetworkAccessAllowed = true

        let limit = 512 * 1024
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var buffer = Data()
        var settled = false
        var requestID: PHAssetResourceDataRequestID?

        // 只允许 signal 一次：读够数据主动结束，与 completionHandler 回调可能同时到达。
        func settle() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if settled { return false }
            settled = true
            return true
        }

        func finish() {
            if settle() {
                // 句柄要在锁内读：requestID 由主调线程写、回调线程读，裸读是数据竞争
                lock.lock()
                let id = requestID
                lock.unlock()
                if let id {
                    PHAssetResourceManager.default().cancelDataRequest(id)
                }
                semaphore.signal()
            }
        }

        let startedID = PHAssetResourceManager.default().requestData(
            for: resource,
            options: options,
            dataReceivedHandler: { chunk in
                lock.lock()
                buffer.append(chunk)
                let snapshot = buffer
                lock.unlock()

                // 攒够 64KB 就试着解析一次：JPEG 的 EXIF 在开头 APP1 段（单段上限约 64KB），
                // 多数照片第一个 chunk 就能拿到，不必为了一张照片把 512KB 全下完。
                var gotTime = false
                if snapshot.count >= 64 * 1024,
                   let parsed = parseEXIFCaptureTime(from: snapshot),
                   parsed.parsedAsShanghai != nil {
                    gotTime = true
                }
                // 读够或拿到时间就立刻收工，不能等 completionHandler：
                // 取消请求后它不保证回调，否则每张照片都要白等一次超时。
                if gotTime || snapshot.count >= limit { finish() }
            },
            completionHandler: { _ in finish() }
        )
        lock.lock()
        requestID = startedID
        let settledBeforeID = settled
        lock.unlock()
        // ⚠️ 本地资源的回调可能在 requestData 返回之前就已经收工：那时 finish() 还拿不到句柄，
        // 下面的兜底 finish() 也已被 settle() 挡掉，请求会继续把整份原图下完。这里补一次取消。
        if settledBeforeID {
            PHAssetResourceManager.default().cancelDataRequest(startedID)
        }

        // 兜底超时：极端情况下两个回调都不来也不能把导入/扫描线程永远挂住。
        // 超时同样要主动取消，否则请求会继续在后台把整份原图下完。
        _ = semaphore.wait(timeout: .now() + 20)
        finish()

        lock.lock()
        let data = buffer
        lock.unlock()
        guard !data.isEmpty else { return nil }
        // ⚠️ 截断的文件头可能「建得出图像源、却读不到 Exif 字典」。
        // 旧实现把这种假成功当成有效结果返回，上层 `if let header = ...` 就直接采信、
        // 永远不会回退整份读取，于是照片被静默判成「原图没有时间字段」而放弃校准。
        // 只有真的解析出时间才算成功，其余一律回退。
        guard var parsed = parseEXIFCaptureTime(from: data), parsed.parsedAsShanghai != nil else {
            return nil
        }
        parsed.readDetail = "文件头（已读 \(data.count) 字节）"
        return parsed
    }

    /// 整份读取原图（HEIC 等文件头不可靠的场景，以及文件头解析失败时的回退）。
    private static func readEXIFCaptureTimeFull(for asset: PHAsset) -> EXIFCaptureTime? {
        autoreleasepool {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            // 同上：iCloud 原图是常态，禁止联网等于直接放弃校准。
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.version = .original

            var result: EXIFCaptureTime?
            var failureDetail = "整份原图读取失败：系统未返回图像数据"
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if let error = info?[PHImageErrorKey] as? NSError {
                    failureDetail = "整份原图读取失败：\(error.domain) \(error.code) \(error.localizedDescription)"
                } else if info?[PHImageCancelledKey] as? Bool == true {
                    failureDetail = "整份原图读取被取消"
                }
                guard let data else { return }
                result = parseEXIFCaptureTime(from: data)
                if result != nil {
                    result?.readDetail = "整份原图（\(data.count) 字节）"
                } else {
                    failureDetail = "已下载 \(data.count) 字节，但无法建立图像源或读取属性"
                }
            }
            if result == nil {
                return EXIFCaptureTime(raw: nil, offset: nil, parsedAsShanghai: nil, field: "无", readable: false, readDetail: failureDetail)
            }
            return result
        }
    }

    /// 读取单张原图的 EXIF 拍摄时间。
    ///
    /// 先走文件头（快），失败或非 JPEG 时回退整份读取（稳），两条路径结果一致。
    /// 两条路径都允许联网取 iCloud 原图；文件头拿到 EXIF 就取消请求，
    /// 多数 JPEG 只需下载开头几十 KB。`fastHeader: false` 时跳过文件头直接整份读取。
    static func readEXIFCaptureTime(for asset: PHAsset, fastHeader: Bool = true) -> EXIFCaptureTime {
        let empty = EXIFCaptureTime(raw: nil, offset: nil, parsedAsShanghai: nil, field: "无", readable: false)
        guard asset.mediaType == .image else { return empty }
        if fastHeader, let header = readEXIFCaptureTimeFromHeader(for: asset) { return header }
        return readEXIFCaptureTimeFull(for: asset) ?? empty
    }

    /// 导入时这张照片最终采用了哪个时间来源。
    ///
    /// 旧 case 保留用于解码历史诊断；当前导入只可能产生下面四个新 case。
    enum PhotoTimeDecision: String, Sendable, CaseIterable {
        case metadataTime          // 直接使用 PHAsset.creationDate
        case video                 // 视频，同样直接使用 creationDate
        case gpsTimestamp          // 相册时间比定位时间戳晚 0–3 小时，改用定位时间戳
        case deltaTooLarge         // 相册时间比定位时间戳晚超过 3 小时，保留相册时间并标记异常
        case corrected             // 历史：已按 EXIF 北京时间修正
        case originalTime          // 历史：已采用 EXIF 原始时间
        case outsideMainland       // 历史：不在中国大陆境内
        case exifUnreadable        // 历史：读不到原图 EXIF
        case noExifDate            // 历史：原图没有时间字段
        case hasOffsetTag          // 历史：原图自带时区标签
        case deltaTooSmall         // 历史：与相册时间一致

        var title: String {
            switch self {
            case .metadataTime: return "直接使用相册记录时间（未读原图）"
            case .video: return "视频，直接使用相册记录时间"
            case .gpsTimestamp: return "采用定位时间戳（相册时间晚 0–3 小时）"
            case .deltaTooLarge: return "时间差异常：保留相册记录时间（比定位时间戳晚 3 小时以上）"
            case .corrected: return "历史：已按 EXIF 北京时间修正"
            case .originalTime: return "历史：已采用 EXIF 原始时间"
            case .outsideMainland: return "历史：不在中国大陆境内"
            case .exifUnreadable: return "历史：读不到原图 EXIF"
            case .noExifDate: return "历史：原图没有时间字段"
            case .hasOffsetTag: return "历史：原图自带时区标签"
            case .deltaTooSmall: return "历史：与相册时间一致"
            }
        }

        var isSuspicious: Bool { false }
    }

    /// 相册记录时间比定位时间戳晚 0–`gpsTimestampAdoptWindow` 时，改用定位时间戳。
    ///
    /// 实测：新疆的 vivo 照片 `creationDate` 比 `location.timestamp` 整晚 2 小时（定位时间戳与文件名
    /// 逐张一致），iPhone 反过来是定位时间戳晚 8 小时，甘肃/青海的 vivo 两者相同。阈值必须大于 2 小时，
    /// 3 小时留 1 小时余量；1.5 小时会把新疆那批排除在外。
    static let gpsTimestampAdoptWindow: TimeInterval = 3 * 3600

    /// 导入专用时间判定：**只读 PHAsset 元数据，不读 EXIF、不访问原图、不联网、不解析文件名**。
    ///
    /// 记 Δ = `creationDate` − `location.timestamp`：
    /// - Δ ≤ 0：直接用 `creationDate`（iPhone 的定位时间戳比真实拍摄晚 8 小时）
    /// - 0 < Δ ≤ `gpsTimestampAdoptWindow`：改用 `location.timestamp`
    /// - Δ > `gpsTimestampAdoptWindow`：差值异常，保留 `creationDate` 并标记
    /// - 没有定位：直接用 `creationDate`
    ///
    /// 手动补过定位的照片，`location.timestamp` 是补定位的时刻而不是拍摄时刻，Δ 会是很大的负数，
    /// 落在第一条，仍然用 `creationDate`。
    static func resolvePhotoTime(
        for asset: PHAsset,
        assetDate: Date,
        onDecision: ((PhotoTimeDecision, _ usedDate: Date, _ gpsDate: Date?) -> Void)? = nil
    ) -> Date {
        guard let gpsDate = asset.location?.timestamp else {
            onDecision?(asset.mediaType == .image ? .metadataTime : .video, assetDate, nil)
            return assetDate
        }
        let delta = assetDate.timeIntervalSince(gpsDate)
        if delta > 0, delta <= gpsTimestampAdoptWindow {
            onDecision?(.gpsTimestamp, gpsDate, gpsDate)
            return gpsDate
        }
        if delta > gpsTimestampAdoptWindow {
            onDecision?(.deltaTooLarge, assetDate, gpsDate)
            return assetDate
        }
        onDecision?(asset.mediaType == .image ? .metadataTime : .video, assetDate, gpsDate)
        return assetDate
    }

    /// 兼容重叠停留重建等既有调用点；同样严格禁止访问原图，规则与导入一致。
    static func resolvedCreationDate(for asset: PHAsset, coordinate: CLLocationCoordinate2D, assetDate: Date) -> Date {
        resolvePhotoTime(for: asset, assetDate: assetDate)
    }

    /// 一次导入的记录。只保留最近一次，最多 1000 条，避免 UserDefaults 无限增长。
    ///
    /// 导入不再做任何时间修正，所以这里只记录「导入了哪些照片、相册给了什么时间」。
    struct PhotoTimeDiagnostics: Sendable, Codable {
        struct Entry: Sendable, Codable {
            let fileName: String
            let assetID: String
            let mediaType: String
            let assetDate: Date
            /// 相册给出的定位时间戳（`PHAsset.location.timestamp`）
            let gpsDate: Date?
            /// 最终采用的时间：与 `assetDate` 相同，或改用 `gpsDate`
            let usedDate: Date?
            let latitude: Double
            let longitude: Double
        }

        /// 一张被做过 GCJ-02 → WGS-84 反解的照片及其被推开的距离。
        struct GPSShiftSample: Sendable, Codable {
            let fileName: String
            let assetID: String
            let rawLatitude: Double
            let rawLongitude: Double
            let normalizedLatitude: Double
            let normalizedLongitude: Double
            let shiftMeters: Double
        }

        var counts: [String: Int] = [:]
        var considered: Int = 0
        var finishedAt: Date = .distantPast
        var entries: [Entry] = []
        var omittedEntryCount: Int = 0

        // MARK: 坐标反解统计（只统计，不改变判定）
        /// 命中「疑似相册手动补定位」判据的照片数
        var gpsJudgedManualCount: Int = 0
        /// 其中真正执行了 GCJ-02 → WGS-84 反解的照片数
        var gpsReverseConvertedCount: Int = 0
        var gpsReverseConvertedTotalMeters: Double = 0
        var gpsReverseConvertedMaxMeters: Double = 0
        /// 最多保留 20 条样本，文件名查询只对样本做
        var gpsShiftSamples: [GPSShiftSample] = []

        init() {}

        private enum CodingKeys: String, CodingKey {
            case counts, considered, finishedAt, entries, omittedEntryCount
            case gpsJudgedManualCount, gpsReverseConvertedCount
            case gpsReverseConvertedTotalMeters, gpsReverseConvertedMaxMeters, gpsShiftSamples
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            counts = try c.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
            considered = try c.decodeIfPresent(Int.self, forKey: .considered) ?? 0
            finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt) ?? .distantPast
            entries = try c.decodeIfPresent([Entry].self, forKey: .entries) ?? []
            omittedEntryCount = try c.decodeIfPresent(Int.self, forKey: .omittedEntryCount) ?? 0
            gpsJudgedManualCount = try c.decodeIfPresent(Int.self, forKey: .gpsJudgedManualCount) ?? 0
            gpsReverseConvertedCount = try c.decodeIfPresent(Int.self, forKey: .gpsReverseConvertedCount) ?? 0
            gpsReverseConvertedTotalMeters = try c.decodeIfPresent(Double.self, forKey: .gpsReverseConvertedTotalMeters) ?? 0
            gpsReverseConvertedMaxMeters = try c.decodeIfPresent(Double.self, forKey: .gpsReverseConvertedMaxMeters) ?? 0
            gpsShiftSamples = try c.decodeIfPresent([GPSShiftSample].self, forKey: .gpsShiftSamples) ?? []
        }

        var gpsReverseConvertedAverageMeters: Double {
            gpsReverseConvertedCount > 0 ? gpsReverseConvertedTotalMeters / Double(gpsReverseConvertedCount) : 0
        }

        /// 只统计，不改变任何判定。文件名只对样本查询，避免几万张都去查相册资源表。
        mutating func recordGPSNormalization(_ report: GPSNormalizationReport, asset: PHAsset) {
            guard report.judgedManuallyAssigned else { return }
            gpsJudgedManualCount += 1
            guard report.didReverseConvert else { return }
            gpsReverseConvertedCount += 1
            gpsReverseConvertedTotalMeters += report.shiftMeters
            gpsReverseConvertedMaxMeters = max(gpsReverseConvertedMaxMeters, report.shiftMeters)
            guard gpsShiftSamples.count < 20 else { return }
            gpsShiftSamples.append(GPSShiftSample(
                fileName: PhotoFootprints.originalFileName(for: asset) ?? "（无文件名）",
                assetID: asset.localIdentifier,
                rawLatitude: report.raw.latitude,
                rawLongitude: report.raw.longitude,
                normalizedLatitude: report.normalized.latitude,
                normalizedLongitude: report.normalized.longitude,
                shiftMeters: report.shiftMeters
            ))
        }

        /// 文件名只对真正写进日志的前 1000 张查询，避免几万张都去查相册资源表拖慢导入。
        mutating func record(
            _ decision: PhotoTimeDecision,
            asset: PHAsset,
            assetDate: Date,
            usedDate: Date,
            gpsDate: Date?,
            coordinate: CLLocationCoordinate2D
        ) {
            considered += 1
            counts[decision.rawValue, default: 0] += 1
            guard entries.count < 1000 else {
                omittedEntryCount += 1
                return
            }
            entries.append(Entry(
                fileName: PhotoFootprints.originalFileName(for: asset) ?? "（无文件名）",
                assetID: asset.localIdentifier,
                mediaType: asset.mediaType == .video ? "视频" : "照片",
                assetDate: assetDate,
                gpsDate: gpsDate,
                usedDate: usedDate,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            ))
        }

        func count(of decision: PhotoTimeDecision) -> Int { counts[decision.rawValue] ?? 0 }

        /// 用户主动复制后才离开设备；包含精确时间和坐标，便于逐张定位问题。
        func exportLog() -> String {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
            var lines: [String] = [
                "=== 漫迹 · 照片导入记录 ===",
                "App：\(version) (\(build))",
                "导出时间：\(Self.logStamp.string(from: Date()))",
                "导入完成：\(Self.logStamp.string(from: finishedAt))",
                "时间规则：Δ = creationDate − location.timestamp；Δ ≤ 0 用 creationDate，0 < Δ ≤ 3 小时用 location.timestamp，Δ > 3 小时保留 creationDate 并标记异常。只读相册元数据，不读原图、不联网、不解析文件名",
                "带定位且已导入：\(considered) 张",
                "日志明细：\(entries.count) 条" + (omittedEntryCount > 0 ? "；另有 \(omittedEntryCount) 条因 1000 条上限未保存" : ""),
                "说明：时间按北京时间显示并附 UTC，避免显示时区歧义。",
                ""
            ]
            lines.append("【逐张明细】")
            for (index, entry) in entries.enumerated() {
                lines.append("[\(index + 1)] \(entry.fileName) · \(entry.mediaType)")
                lines.append("资产ID：\(entry.assetID)")
                lines.append("坐标：\(String(format: "%.6f, %.6f", entry.latitude, entry.longitude))")
                lines.append("相册记录时间：\(Self.logStamp.string(from: entry.assetDate)) / \(Self.isoStamp.string(from: entry.assetDate))")
                if let gpsDate = entry.gpsDate {
                    lines.append("定位时间戳：\(Self.logStamp.string(from: gpsDate)) / \(Self.isoStamp.string(from: gpsDate))")
                }
                if let usedDate = entry.usedDate {
                    let source = usedDate == entry.assetDate ? "（= 相册记录时间）" : "（= 定位时间戳）"
                    lines.append("最终采用时间：\(Self.logStamp.string(from: usedDate)) / \(Self.isoStamp.string(from: usedDate))\(source)")
                }
                lines.append("")
            }
            lines.append("【时间判定统计】")
            lines.append("采用定位时间戳：\(count(of: .gpsTimestamp)) 张")
            lines.append("时间差异常（保留相册记录时间）：\(count(of: .deltaTooLarge)) 张")
            lines.append("直接使用相册记录时间：\(count(of: .metadataTime) + count(of: .video)) 张")
            lines.append("")
            lines.append("【坐标反解统计】")
            lines.append("命中「疑似相册手动补定位」判据：\(gpsJudgedManualCount) 张")
            lines.append("其中实际执行 GCJ-02 → WGS-84 反解：\(gpsReverseConvertedCount) 张")
            if gpsReverseConvertedCount > 0 {
                lines.append(String(format: "反解推离距离：合计 %.1f 米，平均 %.1f 米，最大 %.1f 米",
                                   gpsReverseConvertedTotalMeters,
                                   gpsReverseConvertedAverageMeters,
                                   gpsReverseConvertedMaxMeters))
                lines.append("样本（最多 20 条）：")
                for (index, sample) in gpsShiftSamples.enumerated() {
                    lines.append(String(format: "[%d] %@ 推离 %.1f 米  原始 %.6f, %.6f → 反解后 %.6f, %.6f",
                                       index + 1, sample.fileName, sample.shiftMeters,
                                       sample.rawLatitude, sample.rawLongitude,
                                       sample.normalizedLatitude, sample.normalizedLongitude))
                }
            }
            lines.append("说明：以上只是统计，导入逻辑未因统计而改变。")
            return lines.joined(separator: "\n")
        }

        private static let logStamp: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.timeZone = TimeZone(identifier: "Asia/Shanghai")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss '+08:00'"
            return f
        }()

        private static let isoStamp: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.timeZone = TimeZone(secondsFromGMT: 0)
            return f
        }()
    }

    private static let diagnosticsKey = "wt16.photos.lastImportTimeDiagnostics"

    static func lastImportTimeDiagnostics() -> PhotoTimeDiagnostics? {
        guard let data = UserDefaults.standard.data(forKey: diagnosticsKey) else { return nil }
        return try? JSONDecoder().decode(PhotoTimeDiagnostics.self, from: data)
    }

    static func storeImportTimeDiagnostics(_ diagnostics: PhotoTimeDiagnostics) {
        guard diagnostics.considered > 0 else { return }
        var copy = diagnostics
        copy.finishedAt = Date()
        guard let data = try? JSONEncoder().encode(copy) else { return }
        UserDefaults.standard.set(data, forKey: diagnosticsKey)
    }

    /// 一条「可能需要校准时间」的停留记录及其证据。
    ///
    /// ⚠️ 判定基准是**停留当前时间**，不是相册时间。`PHAsset.creationDate` 本身就是被
    /// iOS 按东六区推断过的绝对时刻（按设备时区渲染就晚了 2 小时），拿它当基准会把
    /// 「导入时已被 `resolvedCreationDate` 修正过」的记录再修一遍 —— 14:39 会被改成 12:39。
    struct PhotoTimeCalibrationCandidate: Identifiable, Sendable {
        let id: UUID              // == stay.id
        let stay: Stay
        let proposedDelta: TimeInterval
        let shiftCount: Int          // 停留时间仍是相册原始时间、且按北京时间解释后相差 ≥30 分钟的照片数
        let matchCount: Int          // EXIF 与停留现状一致的照片数
        let offsetConflictCount: Int // 自带时区标签、却仍与现状相差 ≥30 分钟的照片数（需人工判断）
        let alreadyCorrectCount: Int // 停留时间段里已包含 EXIF 北京时间（导入时已修正过）的照片数
        let unmatchedCount: Int      // 两种时间都不在停留时间段内（证据对不上）的照片数
        let samples: [Sample]

        struct Sample: Identifiable, Sendable {
            let id: String
            let fileName: String?
            let exifRaw: String?
            let exifOffset: String?
            let exifField: String
            let assetDate: Date
            let delta: TimeInterval
        }

        /// 混有「已经正确」或「自带时区标签」的照片时，整体平移会让对的那批变错。
        /// 这类记录默认不勾选，必须用户自己判断。
        var isMixed: Bool {
            matchCount > 0 || offsetConflictCount > 0 || alreadyCorrectCount > 0
        }

        /// 有证据照片的时间既不是停留现状、也不是修正后的时间：这条停留多半不是由这些
        /// 照片生成的，或照片没被扫全（EXIF 读失败 / 超出 500 米）。整条平移风险很高。
        var isSpanMismatch: Bool { unmatchedCount > 0 }

        var shouldDefaultSelect: Bool { shiftCount > 0 && !isMixed && !isSpanMismatch }
    }

    /// 一次扫描的结果：候选 + **排除统计**。
    ///
    /// 旧实现只返回候选列表，被过滤掉的停留、读不到原图的照片全都静默消失，
    /// 用户看到「扫描里没有这条」也无从判断是为什么。现在把每一种排除原因都数出来。
    struct PhotoTimeScanResult: Sendable {
        var candidates: [PhotoTimeCalibrationCandidate] = []
        var photoStayCount: Int = 0        // 参与扫描的「相册」来源停留
        var locatedStayCount: Int = 0      // 被跳过的「定位」来源停留（照片挂在它们下面时时间不会跟着修）
        var outsideMainlandCount: Int = 0  // 被跳过的境外停留
        var matchedPhotos: Int = 0         // 落在某条停留窗口内、实际读了 EXIF 的照片
        var exifUnreadableCount: Int = 0   // 其中原图读不到的张数

        var summaryText: String {
            var lines: [String] = ["参与扫描的「相册」停留：\(photoStayCount) 条"]
            if locatedStayCount > 0 {
                lines.append("跳过的「定位」来源停留：\(locatedStayCount) 条（照片挂在这些停留下面时，时间不会随之修正）")
            }
            if outsideMainlandCount > 0 { lines.append("跳过的境外停留：\(outsideMainlandCount) 条") }
            lines.append("读取原图 EXIF 的照片：\(matchedPhotos) 张")
            if exifUnreadableCount > 0 {
                lines.append("其中原图 EXIF 读不到：\(exifUnreadableCount) 张（已允许联网取 iCloud 原图，仍失败的才会计入）")
            }
            lines.append("需要校准：\(candidates.count) 条")
            return lines.joined(separator: "\n")
        }
    }

    /// 扫描相册停留记录，找出时间可能被相册按拍摄地时区推断错的记录。
    /// 只读不写：返回候选与证据，由 UI 展示、用户确认后再调用 `applyChinaPhotoTimeCalibration`。
    static func scanChinaPhotoTimeCalibration(
        in stays: [Stay],
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> PhotoTimeScanResult {
        var result = PhotoTimeScanResult()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return result }

        let photoStays = stays.filter(\.isFromPhotos)
        let targets = photoStays.filter { ChinaCoordinates.isInMainland($0.coordinate) }
        result.photoStayCount = targets.count
        result.outsideMainlandCount = photoStays.count - targets.count
        result.locatedStayCount = stays.filter {
            !$0.isFromPhotos && ChinaCoordinates.isInMainland($0.coordinate)
        }.count
        guard !targets.isEmpty else { return result }
        let base = result

        return await Task.detached(priority: .userInitiated) { () -> PhotoTimeScanResult in
            // 第一遍：只读 PHAsset 元数据（不解码、不碰原图），收集每条停留窗口内的候选照片。
            //
            // 旧实现对每条停留各发一次全库 PHFetch，N 条停留就是 N 次全库查询，且每个 ±4 小时窗口
            // 捞出的资产会被相邻停留重复遍历。现在先把重叠窗口合并成互不相交的区间，
            // 区间数远小于停留数，每个区间只查一次、只遍历一遍。
            struct StayRef {
                let stay: Stay
                let start: Date
                let end: Date
                let location: CLLocation
            }

            let refs: [StayRef] = targets.map { stay in
                let end = stay.departure ?? stay.arrival
                return StayRef(
                    stay: stay,
                    start: stay.arrival.addingTimeInterval(-4 * 3600),
                    end: end.addingTimeInterval(4 * 3600),
                    location: CLLocation(latitude: stay.latitude, longitude: stay.longitude)
                )
            }.sorted { $0.start < $1.start }

            var intervals: [(start: Date, end: Date, refs: [StayRef])] = []
            for ref in refs {
                if let last = intervals.indices.last, ref.start <= intervals[last].end {
                    intervals[last].end = max(intervals[last].end, ref.end)
                    intervals[last].refs.append(ref)
                } else {
                    intervals.append((ref.start, ref.end, [ref]))
                }
            }

            // 先把每个区间的 fetch 做完并算出总量，才能给出有意义的进度分母。
            var fetches: [(result: PHFetchResult<PHAsset>, refs: [StayRef])] = []
            var totalAssets = 0
            for interval in intervals {
                let opts = PHFetchOptions()
                // 必须与导入（shotsInLibrary）和坐标修复的口径一致：图片 + 视频。
                // 只扫图片会让纯视频生成的停留永远进不了校准候选。
                opts.predicate = NSPredicate(
                    format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate <= %@",
                    PHAssetMediaType.image.rawValue,
                    PHAssetMediaType.video.rawValue,
                    interval.start as NSDate,
                    interval.end.addingTimeInterval(gpsTimestampAdoptWindow) as NSDate
                )
                opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                let result = PHAsset.fetchAssets(with: opts)
                fetches.append((result, interval.refs))
                totalAssets += result.count
            }

            var perStay: [UUID: [PHAsset]] = [:]
            var unique: [String: PHAsset] = [:]
            var order: [String] = []

            var processed = 0
            for (result, intervalRefs) in fetches {
                for j in 0..<result.count {
                    processed += 1
                    if processed % 200 == 0 { progress(processed, totalAssets) }
                    let asset = result.object(at: j)
                    guard !asset.mediaSubtypes.contains(.photoScreenshot),
                          let loc = asset.location, let rawDate = asset.creationDate else { continue }
                    let date = resolvePhotoTime(for: asset, assetDate: rawDate)
                    for ref in intervalRefs
                    where date >= ref.start && date <= ref.end
                        && loc.distance(from: ref.location) <= 500 {
                        perStay[ref.stay.id, default: []].append(asset)
                        if unique[asset.localIdentifier] == nil {
                            unique[asset.localIdentifier] = asset
                            order.append(asset.localIdentifier)
                        }
                    }
                }
            }
            progress(totalAssets, totalAssets)

            // 第二遍：每张原图只读一次 EXIF，进度按照片数上报。
            var scanResult = base
            var exifCache: [String: EXIFCaptureTime] = [:]
            for (i, id) in order.enumerated() {
                progress(i, order.count)
                guard let asset = unique[id] else { continue }
                let exif = readEXIFCaptureTime(for: asset, fastHeader: true)
                exifCache[id] = exif
                scanResult.matchedPhotos += 1
                if !exif.readable { scanResult.exifUnreadableCount += 1 }
            }
            progress(order.count, order.count)

            var out: [PhotoTimeCalibrationCandidate] = []
            for stay in targets {
                let assets = perStay[stay.id] ?? []
                let stayEnd = stay.departure ?? stay.arrival
                let spanStart = stay.arrival.addingTimeInterval(-120)
                let spanEnd = stayEnd.addingTimeInterval(120)
                var deltas: [TimeInterval] = []
                var matchCount = 0
                var offsetConflictCount = 0
                var alreadyCorrectCount = 0
                var unmatchedCount = 0
                var samples: [PhotoTimeCalibrationCandidate.Sample] = []

                func inSpan(_ d: Date) -> Bool { d >= spanStart && d <= spanEnd }

                for asset in assets {
                    guard let rawDate = asset.creationDate else { continue }
                    let date = resolvePhotoTime(for: asset, assetDate: rawDate)
                    let exif = exifCache[asset.localIdentifier]
                        ?? EXIFCaptureTime(raw: nil, offset: nil, parsedAsShanghai: nil, field: "无", readable: false)
                    guard let shanghai = exif.parsedAsShanghai else { continue }
                    let delta = shanghai.timeIntervalSince(date)

                    // 停留时间段里已经有 EXIF 北京时间 → 导入时 resolvedCreationDate 修过了，
                    // 再平移就是重复修正。必须跳过，否则 14:39 会被改成 12:39。
                    if inSpan(shanghai) {
                        alreadyCorrectCount += 1
                        continue
                    }
                    // 相册原始时间也不在停留时间段内 → 证据对不上这条停留，不参与平移。
                    guard inSpan(date) else {
                        unmatchedCount += 1
                        continue
                    }

                    guard abs(delta) >= 1800 else {
                        matchCount += 1
                        continue
                    }
                    if exif.offset != nil {
                        // 文件自带时区标签却仍对不上：不参与平移，但必须让用户看见。
                        offsetConflictCount += 1
                    } else {
                        deltas.append(delta)
                    }
                    if samples.count < 8 {
                        samples.append(.init(
                            id: asset.localIdentifier,
                            fileName: PHAssetResource.assetResources(for: asset).first?.originalFilename,
                            exifRaw: exif.raw,
                            exifOffset: exif.offset,
                            exifField: exif.field,
                            assetDate: date,
                            delta: delta
                        ))
                    }
                }

                guard !deltas.isEmpty else { continue }
                let sorted = deltas.sorted()
                out.append(PhotoTimeCalibrationCandidate(
                    id: stay.id,
                    stay: stay,
                    proposedDelta: sorted[sorted.count / 2],
                    shiftCount: deltas.count,
                    matchCount: matchCount,
                    offsetConflictCount: offsetConflictCount,
                    alreadyCorrectCount: alreadyCorrectCount,
                    unmatchedCount: unmatchedCount,
                    samples: samples
                ))
            }
            scanResult.candidates = out
            return scanResult
        }.value
    }

    struct PhotoTimeCalibrationApplyResult: Sendable {
        let fixedCount: Int
        let skippedCount: Int
        let failed: Bool
    }

    /// 把用户确认的候选真正写入（整体平移该停留的到达/离开时间）。
    ///
    /// 应用时按 ID **重读**停留点：`updateStaysBatch` 是整行 `INSERT OR REPLACE`，用扫描时的快照
    /// 会把扫描之后识别任务写入的名称/城市/标签状态回退成旧值。
    /// 扫描之后时间已被改动过（已被别的流程校准/合并）的停留点不再套用旧提案，避免重复平移。
    @MainActor
    static func applyChinaPhotoTimeCalibration(
        _ candidates: [PhotoTimeCalibrationCandidate],
        in store: DataStore
    ) -> PhotoTimeCalibrationApplyResult {
        guard !candidates.isEmpty else {
            return PhotoTimeCalibrationApplyResult(fixedCount: 0, skippedCount: 0, failed: false)
        }
        let latestByID = Dictionary(store.stays.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var updated: [Stay] = []
        updated.reserveCapacity(candidates.count)
        var skippedCount = 0
        for candidate in candidates {
            guard var stay = latestByID[candidate.id] else { skippedCount += 1; continue }
            // 扫描之后这条停留的到达/离开时间已经变了：旧提案不再可信，跳过。
            guard stay.arrival == candidate.stay.arrival, stay.departure == candidate.stay.departure else {
                skippedCount += 1
                continue
            }
            stay.arrival = stay.arrival.addingTimeInterval(candidate.proposedDelta)
            if let dep = stay.departure {
                stay.departure = dep.addingTimeInterval(candidate.proposedDelta)
            }
            updated.append(stay)
        }
        guard !updated.isEmpty else {
            return PhotoTimeCalibrationApplyResult(fixedCount: 0, skippedCount: skippedCount, failed: false)
        }
        let ok = store.updateStaysBatch(updated)
        // 整体平移可能让相邻停留的时间区间互相重叠，写入后统一清理一次。
        if ok { store.sanitizeOverlappingStays() }
        return PhotoTimeCalibrationApplyResult(
            fixedCount: ok ? updated.count : 0,
            skippedCount: skippedCount,
            failed: !ok
        )
    }

    enum ManualFixEvidence: String, Sendable {
        case confirmedNoExifGPS // 原图 EXIF 无 GPS，铁证为手动补定位（默认勾选）
        case iCloudUnverified   // 原图在 iCloud 未缓存本地且拍摄后被修改过（默认不勾选，供人工确认）
    }

    struct ManualLocationFixCandidate: Identifiable, Sendable {
        let id: UUID
        let stay: Stay
        let correctedCoordinate: CLLocationCoordinate2D
        let offsetMeters: Double
        let matchedPhotoCount: Int
        let sampleAssetIdentifier: String?
        let latestModificationDate: Date?
        let evidence: ManualFixEvidence
    }

    struct ManualLocationFixResult: Sendable {
        let fixedCount: Int
        let appliedRuleCount: Int
        let queuedRetagCount: Int
    }

    /// 扫描现有相册停留记录，结合「原图 EXIF 无 GPS 铁证 + 双重坐标幂等校验 + 照片修改时间」
    /// 精准定位系统相册手动补定位导致的 GCJ-02 偏移记录，彻底排除正常老设备/相机/微信原图。
    @MainActor
    static func findManualLocationFixCandidates(
        in store: DataStore,
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> [ManualLocationFixCandidate] {
        let auth = authorization
        guard auth == .authorized || auth == .limited else { return [] }

        let targetStays = store.stays.filter {
            $0.isFromPhotos && ChinaCoordinates.isInMainland($0.coordinate)
        }
        guard !targetStays.isEmpty else { return [] }

        struct PreShot {
            let asset: PHAsset
            let date: Date
            let modDate: Date?
            let rawLat: Double
            let rawLon: Double
            let fixedLat: Double
            let fixedLon: Double
            let lacksGPSMeta: Bool
        }

        return await Task.detached(priority: .userInitiated) { () -> [ManualLocationFixCandidate] in
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(with: options)
            let totalAssets = assets.count

            // 不再把 isLikelyManuallyAssignedLocation 当作硬过滤前提：
            // iOS 16 手动搜索 POI 添加位置时有时会写入 horizontalAccuracy > 0，改为先按时间+坐标匹配，再用原图 EXIF 无 GPS 做铁证裁决。
            var preShots: [PreShot] = []
            for idx in 0..<totalAssets {
                if idx % 500 == 0 { progress(idx, totalAssets) }
                let asset = assets.object(at: idx)
                guard !asset.mediaSubtypes.contains(.photoScreenshot),
                      let loc = asset.location,
                      let rawDate = asset.creationDate,
                      CLLocationCoordinate2DIsValid(loc.coordinate),
                      loc.coordinate.latitude != 0 || loc.coordinate.longitude != 0,
                      ChinaCoordinates.isInMainland(loc.coordinate) else {
                    continue
                }
                let raw = loc.coordinate
                let fixed = raw.asGPS
                preShots.append(PreShot(
                    asset: asset,
                    date: resolvePhotoTime(for: asset, assetDate: rawDate),
                    modDate: asset.modificationDate,
                    rawLat: raw.latitude,
                    rawLon: raw.longitude,
                    fixedLat: fixed.latitude,
                    fixedLon: fixed.longitude,
                    lacksGPSMeta: isLikelyManuallyAssignedLocation(loc, creationDate: rawDate)
                ))
            }
            // 有效时间与 creationDate 的先后可能不同（Δ 规则），下面按停留时间窗二分查找，依赖按有效时间升序。
            preShots.sort { $0.date < $1.date }
            progress(totalAssets, totalAssets)
            guard !preShots.isEmpty else { return [] }

            var candidates: [ManualLocationFixCandidate] = []
            for stay in targetStays {
                let from = stay.arrival.addingTimeInterval(-60)
                let to = max(stay.departure ?? stay.arrival, stay.arrival).addingTimeInterval(60)
                var low = 0
                var high = preShots.count
                while low < high {
                    let mid = (low + high) / 2
                    if preShots[mid].date < from { low = mid + 1 } else { high = mid }
                }

                let stayLoc = CLLocation(latitude: stay.latitude, longitude: stay.longitude)
                var matched: [PreShot] = []
                var i = low
                while i < preShots.count, preShots[i].date <= to {
                    let s = preShots[i]
                    let distToRaw = CLLocation(latitude: s.rawLat, longitude: s.rawLon).distance(from: stayLoc)
                    let distToFixed = CLLocation(latitude: s.fixedLat, longitude: s.fixedLon).distance(from: stayLoc)
                    // 兼容多张照片取质心/合并后的停留点：只要明显更贴近未纠偏的 rawGCJ 而非 fixedWGS 即可命中
                    if distToRaw <= 500 && distToFixed >= 200 && (distToFixed - distToRaw) >= 150 {
                        matched.append(s)
                    }
                    i += 1
                }
                guard !matched.isEmpty else { continue }

                // 第二重铁证：检查命中照片的本地原图 EXIF 是否真的没有原始 GPS（最多抽检 3 张）
                var hasAnyOriginalGPS = false
                var hasConfirmedMissingGPS = false
                for sample in matched.prefix(3) {
                    switch inspectLocalOriginalExifGPS(for: sample.asset) {
                    case .hasOriginalGPS:
                        hasAnyOriginalGPS = true
                    case .missingOriginalGPS:
                        hasConfirmedMissingGPS = true
                    case .unavailable:
                        break
                    }
                    if hasAnyOriginalGPS || hasConfirmedMissingGPS { break }
                }

                // 只要原图 EXIF 里有 GPS，就是正常带定位照片（老款手机/相机/安卓等），直接排除！
                if hasAnyOriginalGPS { continue }

                let latestMod = matched.compactMap(\.modDate).max()
                let evidence: ManualFixEvidence
                if hasConfirmedMissingGPS {
                    evidence = .confirmedNoExifGPS
                } else {
                    // 仅存 iCloud 无法读原图 EXIF 时，若无 GPS 精度元数据或拍摄后 >10 分钟被修改过，纳入待确认列表（默认不勾选）
                    let suspicious = matched.contains { s in
                        if s.lacksGPSMeta { return true }
                        if let m = s.modDate, m.timeIntervalSince(s.date) > 600 { return true }
                        return false
                    }
                    guard suspicious else { continue }
                    evidence = .iCloudUnverified
                }

                let sumLat = matched.reduce(0.0) { $0 + $1.fixedLat }
                let sumLon = matched.reduce(0.0) { $0 + $1.fixedLon }
                let corrected = CLLocationCoordinate2D(
                    latitude: sumLat / Double(matched.count),
                    longitude: sumLon / Double(matched.count)
                )
                let offset = stayLoc.distance(from: CLLocation(latitude: corrected.latitude, longitude: corrected.longitude))
                guard offset >= 150 && offset <= 1_200 else { continue }

                candidates.append(ManualLocationFixCandidate(
                    id: stay.id,
                    stay: stay,
                    correctedCoordinate: corrected,
                    offsetMeters: offset,
                    matchedPhotoCount: matched.count,
                    sampleAssetIdentifier: matched.first?.asset.localIdentifier,
                    latestModificationDate: latestMod,
                    evidence: evidence
                ))
            }
            return candidates.sorted {
                let m1 = $0.latestModificationDate ?? $0.stay.arrival
                let m2 = $1.latestModificationDate ?? $1.stay.arrival
                if m1 != m2 { return m1 > m2 }
                return $0.stay.arrival > $1.stay.arrival
            }
        }.value
    }

    /// 异步带进度原地修正命中的相册手动定位停留记录：
    /// 先创建防丢快照，再分批计算并写入经纬度，避免点击后主线程瞬间卡顿无反馈。
    @MainActor
    static func applyManualLocationFixesAsync(
        _ candidates: [ManualLocationFixCandidate],
        retagUnlabeled: Bool,
        in store: DataStore,
        onProgress: @escaping @MainActor (Double, String) -> Void
    ) async -> ManualLocationFixResult {
        guard !candidates.isEmpty else {
            return ManualLocationFixResult(fixedCount: 0, appliedRuleCount: 0, queuedRetagCount: 0)
        }

        onProgress(0.08, "正在创建防丢快照…")
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)

        store.createAutoBackup(reason: .beforePhotoFix, skipIfEmpty: true)
        onProgress(0.28, "快照已就绪，正在整理坐标…")
        await Task.yield()

        let stayByID = Dictionary(uniqueKeysWithValues: store.stays.map { ($0.id, $0) })
        var updatedStays: [Stay] = []
        updatedStays.reserveCapacity(candidates.count)
        var appliedRuleCount = 0
        var queuedRetagCount = 0
        let total = candidates.count

        for (idx, item) in candidates.enumerated() {
            guard var stay = stayByID[item.id] else { continue }
            stay.latitude = item.correctedCoordinate.latitude
            stay.longitude = item.correctedCoordinate.longitude

            let hasCustomName = stay.customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if !hasCustomName {
                if let rule = store.activePlaceRule(containing: stay.location) {
                    store.applyKnownName(to: &stay, preferredRule: rule)
                    appliedRuleCount += 1
                } else if retagUnlabeled {
                    stay.placeName = nil
                    stay.street = nil
                    stay.tagState = .pending
                    queuedRetagCount += 1
                }
            }
            updatedStays.append(stay)

            if idx % 20 == 19 || idx == total - 1 {
                let frac = 0.28 + 0.56 * (Double(idx + 1) / Double(total))
                onProgress(frac, "正在准备写入（\(idx + 1)/\(total)）…")
                await Task.yield()
            }
        }

        if !updatedStays.isEmpty {
            onProgress(0.88, "正在批量写入数据库（\(updatedStays.count) 条）…")
            await Task.yield()
            store.updateStaysBatch(updatedStays)
        }

        onProgress(1.0, "纠偏完成")
        return ManualLocationFixResult(
            fixedCount: updatedStays.count,
            appliedRuleCount: appliedRuleCount,
            queuedRetagCount: queuedRetagCount
        )
    }

    /// 原地修正命中的相册手动定位停留记录：先自动保存防丢快照，再仅更新经纬度（保留备注/心情/自定义名称），
    /// 并可选将无自定义名称的记录重置为待识别，其余数万条正常照片停留完全不动。
    @MainActor
    static func applyManualLocationFixes(
        _ candidates: [ManualLocationFixCandidate],
        retagUnlabeled: Bool,
        in store: DataStore
    ) -> ManualLocationFixResult {
        guard !candidates.isEmpty else {
            return ManualLocationFixResult(fixedCount: 0, appliedRuleCount: 0, queuedRetagCount: 0)
        }

        store.createAutoBackup(reason: .beforePhotoFix, skipIfEmpty: true)

        let stayByID = Dictionary(uniqueKeysWithValues: store.stays.map { ($0.id, $0) })
        var updatedStays: [Stay] = []
        updatedStays.reserveCapacity(candidates.count)
        var appliedRuleCount = 0
        var queuedRetagCount = 0

        for item in candidates {
            guard var stay = stayByID[item.id] else { continue }
            stay.latitude = item.correctedCoordinate.latitude
            stay.longitude = item.correctedCoordinate.longitude

            let hasCustomName = stay.customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if !hasCustomName {
                if let rule = store.activePlaceRule(containing: stay.location) {
                    store.applyKnownName(to: &stay, preferredRule: rule)
                    appliedRuleCount += 1
                } else if retagUnlabeled {
                    stay.placeName = nil
                    stay.street = nil
                    stay.tagState = .pending
                    queuedRetagCount += 1
                }
            }
            updatedStays.append(stay)
        }

        if !updatedStays.isEmpty {
            store.updateStaysBatch(updatedStays)
        }
        return ManualLocationFixResult(
            fixedCount: updatedStays.count,
            appliedRuleCount: appliedRuleCount,
            queuedRetagCount: queuedRetagCount
        )
    }

    static func shotsInLibrary(
        progress: @Sendable (Int, Int) -> Void,
        dateRange: ClosedRange<Date>? = nil
    ) -> (shots: [Shot], scanned: Int, diagnostics: PhotoTimeDiagnostics) {
        let options = PHFetchOptions()
        if let dateRange {
            // 时间范围直接下推到 PHFetchOptions，只取该区间内的资源；
            // 若先全量 fetch 再在循环里过滤，几万张照片的相册会白扫一遍。
            options.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate <= %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                dateRange.lowerBound as NSDate,
                dateRange.upperBound as NSDate
            )
        } else {
            options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        }
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = PHAsset.fetchAssets(with: options)
        var shots: [Shot] = []
        shots.reserveCapacity(assets.count)
        var diagnostics = PhotoTimeDiagnostics()
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else {
                if index % 400 == 0 { progress(index, assets.count) }
                continue
            }
            if let location = asset.location, let date = asset.creationDate,
               CLLocationCoordinate2DIsValid(location.coordinate),
               location.coordinate.latitude != 0 || location.coordinate.longitude != 0 {
                let report = gpsNormalizationReport(from: asset, location: location)
                let normalized = report.normalized
                diagnostics.recordGPSNormalization(report, asset: asset)
                // 导入阶段严格只读元数据：不读 EXIF、不访问原图、不联网、不解析文件名。
                let fixedDate = resolvePhotoTime(for: asset, assetDate: date) { decision, usedDate, gpsDate in
                    diagnostics.record(decision, asset: asset, assetDate: date, usedDate: usedDate, gpsDate: gpsDate, coordinate: normalized)
                }
                shots.append(Shot(date: fixedDate, latitude: normalized.latitude, longitude: normalized.longitude))
            }
            if index % 20 == 0 { progress(index, assets.count) }
        }
        progress(assets.count, assets.count)
        return (shots, assets.count, diagnostics)
    }

    static func newVisits(_ visits: [Visit], recorded: [Known], imported: [Known], transitWindows: [TransitWindow] = [], trackAnchors: [TrackAnchor] = []) -> (new: [Visit], skipped: Int) {
        let byArrival = recorded.sorted { $0.arrival < $1.arrival }
        let longest = byArrival.map { $0.departure.timeIntervalSince($0.arrival) }.max() ?? 0
        let sortedTransit = transitWindows.sorted { $0.start < $1.start }
        var importedStarts: [Int: [Known]] = [:]
        for known in imported { importedStarts[Int(known.arrival.timeIntervalSince1970), default: []].append(known) }
        let calendar = Calendar.current
        let importedByDay = Dictionary(grouping: imported) { calendar.startOfDay(for: $0.arrival) }

        var fresh: [Visit] = []
        var skipped = 0
        for visit in visits {
            // 过滤行进途中随手拍（跨度 < 3 分钟且严格落在真实移动轨迹段中途，不误杀轨迹终点到达后拍的照片）
            if visit.end.timeIntervalSince(visit.start) < 180, !sortedTransit.isEmpty {
                let inTransit = sortedTransit.contains { w in
                    w.end.timeIntervalSince(w.start) > 120
                        && visit.start >= w.start.addingTimeInterval(30)
                        && visit.end <= w.end.addingTimeInterval(-30)
                }
                if inTransit { skipped += 1; continue }
            }
            // 过滤瞬移型 1~3 分钟异地照片（例如保存的微信/社交图片带异地 EXIF 坐标，与前后 5 分钟实测轨迹相距 > 3km）
            if isTeleportedShortVisit(start: visit.start, end: visit.end, coordinate: visit.coordinate, anchors: trackAnchors) {
                skipped += 1
                continue
            }
            let place = CLLocation(latitude: visit.latitude, longitude: visit.longitude)
            let from = visit.start.addingTimeInterval(-1800 - longest)
            let to = visit.end.addingTimeInterval(1800)
            var low = 0, high = byArrival.count
            while low < high {
                let mid = (low + high) / 2
                if byArrival[mid].arrival < from { low = mid + 1 } else { high = mid }
            }
            var covered = false
            var i = low
            let visitEnd = max(visit.end, visit.start.addingTimeInterval(60))
            let visitDur = max(1, visitEnd.timeIntervalSince(visit.start))
            while i < byArrival.count, byArrival[i].arrival <= to {
                let stay = byArrival[i]
                let dist = CLLocation(latitude: stay.latitude, longitude: stay.longitude).distance(from: place)
                if stay.departure >= visit.start.addingTimeInterval(-1800), dist < 400 {
                    covered = true
                    break
                }
                // 若照片拍摄时间落在既有定位/轨迹停留的时间区间内（重叠 >= 50%），且在 2km 同景区/商圈范围内，不再重复拆出重叠的照片停留
                let overlap = max(0, min(stay.departure, visitEnd).timeIntervalSince(max(stay.arrival, visit.start)))
                if overlap / visitDur >= 0.5 && dist < 2_000 {
                    covered = true
                    break
                }
                i += 1
            }
            if covered { skipped += 1; continue }
            let second = Int(visit.start.timeIntervalSince1970)
            let seen = (second - 2...second + 2).contains { key in
                importedStarts[key]?.contains {
                    CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: place) < 500
                } ?? false
            }
            // Match consolidate's 2 km spatial merge radius so distinct scenic spots in the same city are never dropped.
            let merged = !seen && importedByDay[calendar.startOfDay(for: visit.start)]?.contains { known in
                known.arrival.addingTimeInterval(-300) <= visit.end && visit.start <= known.departure.addingTimeInterval(300)
                    && CLLocation(latitude: known.latitude, longitude: known.longitude).distance(from: place) < 2_000
            } == true
            if !seen && !merged { fresh.append(visit) }
            else { skipped += 1 }
        }
        return (fresh, skipped)
    }

    @MainActor
    static func importLibrary(
        into store: DataStore,
        progress: @escaping @Sendable (Int, Int) -> Void,
        dateRange: ClosedRange<Date>? = nil
    ) async -> Summary {
        let snapshot = store.stays.map {
            (Known(arrival: $0.arrival, departure: max($0.departure ?? Date(), $0.arrival),
                   latitude: $0.latitude, longitude: $0.longitude), $0.isFromPhotos)
        }
        let recorded = snapshot.filter { !$0.1 }.map(\.0)
        let imported = snapshot.filter(\.1).map(\.0) + DeletedPhotoVisits.all
        let transitWindows = store.chunks.filter { $0.distance > 50 }.map { TransitWindow(start: $0.startDate, end: $0.endDate) }
        let trackAnchors = buildTrackAnchors(from: store.chunks, stays: store.stays)

        #if DEBUG
        let tScan = CFAbsoluteTimeGetCurrent()
        #endif
        let found = await Task.detached(priority: .userInitiated) {
            let library = shotsInLibrary(progress: progress, dateRange: dateRange)
            let grouped = visits(from: library.shots)
            let result = newVisits(grouped, recorded: recorded, imported: imported, transitWindows: transitWindows, trackAnchors: trackAnchors)
            return (library.scanned, library.shots.count, result.new, result.skipped, library.diagnostics)
        }.value
        #if DEBUG
        wtPerfTiming(
            "照片全量扫描",
            (CFAbsoluteTimeGetCurrent() - tScan) * 1000.0,
            "扫描 \(found.0) 张 · 有定位 \(found.1) 张 · 新增 \(found.2.count) 个停留",
            thresholdMs: 800
        )
        #endif

        let newStays = found.2.map { visit in
            Stay(
                arrival: visit.start,
                departure: visit.shots <= 1 ? visit.start : visit.end,
                coordinate: visit.coordinate,
                sampleCount: visit.shots,
                sourceRaw: source
            )
        }
        // 写库失败（磁盘满 / 库被锁）时不能推进水位：水位一旦越过这批照片，它们就永远不会再被扫描到，
        // 而 UI 还会提示「新增 N 个停留」。所以写失败时保留原水位并按 0 个新增上报。
        let committed = store.insertStaysBatch(newStays)
        storeImportTimeDiagnostics(found.4)
        if committed {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAutoImportKey)
        }
        return Summary(scanned: found.0, withLocation: found.1, visits: committed ? newStays.count : 0, skippedAlreadyRecorded: found.3)
    }

    static let autoImportEnabledKey = "wt16.photos.autoImport"
    private static let lastAutoImportKey = "wt16.photos.lastAutoImportTS"
    private static var lastCheckDate: Date = .distantPast
    private static var isAutoImporting = false

    /// 增量导入自上次检查以来新增的照片足迹（仅查询 creationDate >= since 的元数据，耗时毫秒级、几乎零耗电）
    @MainActor
    static func importNewPhotosIfEnabled(into store: DataStore, tagger: PlaceTagger, force: Bool = false) async {
        guard UserDefaults.standard.bool(forKey: autoImportEnabledKey) else { return }
        let auth = authorization
        guard auth == .authorized || auth == .limited else { return }
        guard !isAutoImporting else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastCheckDate) < 300 { return }

        isAutoImporting = true
        lastCheckDate = now
        defer { isAutoImporting = false }

        let storedTS = UserDefaults.standard.double(forKey: lastAutoImportKey)
        // 首次开启默认只回溯最近 24 小时的新增照片，避免全量扫库卡顿；之后带 5 分钟重叠窗口防边界漏扫
        let since = storedTS > 0
            ? Date(timeIntervalSince1970: storedTS - 300)
            : now.addingTimeInterval(-86_400)

        let snapshot = store.stays.map {
            (Known(arrival: $0.arrival, departure: max($0.departure ?? Date(), $0.arrival),
                   latitude: $0.latitude, longitude: $0.longitude), $0.isFromPhotos)
        }
        let recorded = snapshot.filter { !$0.1 }.map(\.0)
        let imported = snapshot.filter(\.1).map(\.0) + DeletedPhotoVisits.all
        let transitWindows = store.chunks.filter { $0.distance > 50 }.map { TransitWindow(start: $0.startDate, end: $0.endDate) }
        let trackAnchors = buildTrackAnchors(from: store.chunks, stays: store.stays)

        #if DEBUG
        let tIncremental = CFAbsoluteTimeGetCurrent()
        #endif
        let outcome = await Task.detached(priority: .utility) { () -> ([Visit], PhotoTimeDiagnostics) in
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                since as NSDate
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(with: options)
            var diagnostics = PhotoTimeDiagnostics()
            guard assets.count > 0 else { return ([], diagnostics) }
            var shots: [Shot] = []
            shots.reserveCapacity(assets.count)
            for idx in 0..<assets.count {
                let asset = assets.object(at: idx)
                guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
                if let location = asset.location, let date = asset.creationDate,
                   CLLocationCoordinate2DIsValid(location.coordinate),
                   location.coordinate.latitude != 0 || location.coordinate.longitude != 0 {
                    let report = gpsNormalizationReport(from: asset, location: location)
                    let normalized = report.normalized
                    diagnostics.recordGPSNormalization(report, asset: asset)
                    let fixedDate = resolvePhotoTime(for: asset, assetDate: date) { decision, usedDate, gpsDate in
                        diagnostics.record(decision, asset: asset, assetDate: date, usedDate: usedDate, gpsDate: gpsDate, coordinate: normalized)
                    }
                    shots.append(Shot(date: fixedDate, latitude: normalized.latitude, longitude: normalized.longitude))
                }
            }
            guard !shots.isEmpty else { return ([], diagnostics) }
            let grouped = visits(from: shots)
            let fresh = newVisits(grouped, recorded: recorded, imported: imported, transitWindows: transitWindows, trackAnchors: trackAnchors).new
            return (fresh, diagnostics)
        }.value

        let freshVisits = outcome.0
        #if DEBUG
        wtPerfTiming(
            "照片增量扫描",
            (CFAbsoluteTimeGetCurrent() - tIncremental) * 1000.0,
            "新增 \(freshVisits.count) 个停留",
            thresholdMs: 500
        )
        #endif
        storeImportTimeDiagnostics(outcome.1)
        guard !freshVisits.isEmpty else {
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: lastAutoImportKey)
            return
        }

        let newStays = freshVisits.map { visit in
            Stay(
                arrival: visit.start,
                departure: visit.shots <= 1 ? visit.start : visit.end,
                coordinate: visit.coordinate,
                sampleCount: visit.shots,
                sourceRaw: source
            )
        }
        // 同上：只有真正写进库才推进水位，否则这批照片会被永久跳过。
        guard store.insertStaysBatch(newStays) else { return }
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: lastAutoImportKey)
        tagger.enqueue()
    }

    /// Merges same-day photo stays ONLY when they are strictly consecutive in the day's timeline
    /// AND physically within 2 km of each other, so returning to the same city/service area later in the day
    /// (after visiting another city in between) never merges across the intervening stay.
    @MainActor
    static func consolidate(in store: DataStore) async -> Int {
        _ = await repairOverlappingPhotoStays(in: store)
        let dedupRemoved = deduplicateOverlappingStays(in: store)
        let calendar = Calendar.current
        let byDayAll = Dictionary(grouping: store.stays) { calendar.startOfDay(for: $0.arrival) }

        var updated: [Stay] = []
        var removedIDs = Set<UUID>()

        for dayStays in byDayAll.values where dayStays.count > 1 {
            let sorted = dayStays.sorted { $0.arrival < $1.arrival }
            var i = 0
            while i < sorted.count {
                let first = sorted[i]
                let firstEditable = first.isFromPhotos && first.tagState == .tagged
                    && first.customName == nil && (first.note ?? "").isEmpty && first.city != nil
                guard firstEditable else {
                    i += 1
                    continue
                }
                var group = [first]
                var j = i + 1
                while j < sorted.count {
                    let next = sorted[j]
                    let nextEditable = next.isFromPhotos && next.tagState == .tagged
                        && next.customName == nil && (next.note ?? "").isEmpty
                        && next.countryCode == first.countryCode && next.city == first.city
                    // 仅合并时间线上紧邻且距离 <= 2 km 的同城照片停留，绝不跨越中间其他停留
                    if nextEditable && first.location.distance(from: next.location) <= 2_000 {
                        group.append(next)
                        j += 1
                    } else {
                        break
                    }
                }
                if group.count > 1 {
                    var keep = group[0]
                    keep.departure = group.compactMap(\.departure).max() ?? keep.departure
                    keep.sampleCount = group.reduce(0) { $0 + max($1.sampleCount, 1) }
                    updated.append(keep)
                    for extra in group.dropFirst() { removedIDs.insert(extra.id) }
                }
                i = j
            }
        }
        if !updated.isEmpty { store.updateStaysBatch(updated) }
        if !removedIDs.isEmpty { store.deleteStays(ids: removedIDs) }
        return dedupRemoved + removedIDs.count
    }

    /// 扫描两类冗余照片停留（只读不修改数据，供预检与清理共用；严格保留带用户备注的停留）：
    /// 1) 时间重叠或被其他更长停留包含的同区域照片停留；
    /// 2) 落在真实移动轨迹段内的 1~2 分钟沿途随手拍短停留；
    /// 3) <= 3 分钟的瞬移异地照片停留。
    @MainActor
    static func findOverlappingStaysToRemove(in store: DataStore) -> [(stay: Stay, reason: String)] {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: store.stays) { calendar.startOfDay(for: $0.arrival) }
        let transitChunks = store.chunks.filter { $0.distance > 50 }
        let trackAnchors = buildTrackAnchors(from: store.chunks, stays: store.stays)

        var candidates: [(stay: Stay, reason: String)] = []

        for dayStays in byDay.values {
            let sorted = dayStays.sorted { lhs, rhs in
                let lDur = (lhs.departure ?? lhs.arrival).timeIntervalSince(lhs.arrival)
                let rDur = (rhs.departure ?? rhs.arrival).timeIntervalSince(rhs.arrival)
                // 非照片停留优先保留；同来源时更长的优先保留
                if lhs.isFromPhotos != rhs.isFromPhotos { return !lhs.isFromPhotos }
                return lDur > rDur
            }

            var kept: [Stay] = []
            for stay in sorted {
                let hasNoNote = (stay.note ?? "").isEmpty
                guard stay.isFromPhotos && hasNoNote else {
                    kept.append(stay)
                    continue
                }
                let stayEnd = max(stay.departure ?? stay.arrival, stay.arrival.addingTimeInterval(60))
                let stayDur = max(1, stayEnd.timeIntervalSince(stay.arrival))

                // 规则 A：与已保留停留重叠
                let overlappedWith = kept.first { other in
                    if other.isFromPhotos && stay.customName != nil { return false }
                    let otherEnd = max(other.departure ?? other.arrival, other.arrival.addingTimeInterval(60))
                    let overlap = max(0, min(otherEnd, stayEnd).timeIntervalSince(max(other.arrival, stay.arrival)))
                    guard overlap > 0 || (stay.arrival >= other.arrival.addingTimeInterval(-60) && stayEnd <= otherEnd.addingTimeInterval(60)) else { return false }
                    let dist = stay.location.distance(from: other.location)
                    if !other.isFromPhotos && dist <= 500 && (overlap / stayDur >= 0.2 || overlap >= 600) {
                        return true
                    }
                    let contained = stay.arrival >= other.arrival.addingTimeInterval(-60)
                        && stayEnd <= otherEnd.addingTimeInterval(60)
                    guard contained || (overlap / stayDur >= 0.5) else { return false }
                    if dist <= 2_000 { return true }
                    if stayDur <= 300, let c1 = stay.city, let c2 = other.city, !c1.isEmpty, c1 == c2 {
                        return true
                    }
                    return false
                }
                if let other = overlappedWith {
                    let reason = other.isFromPhotos
                        ? "与「\(other.displayName)」时间重叠"
                        : "与实测停留「\(other.displayName)」重叠"
                    candidates.append((stay, reason))
                    continue
                }

                // 规则 B：<= 2 分钟的沿途随手拍且完全落在真实移动轨迹段内
                if stayDur <= 120 && !transitChunks.isEmpty {
                    let inTransit = transitChunks.contains { chunk in
                        stay.arrival >= chunk.startDate.addingTimeInterval(-60)
                            && stayEnd <= chunk.endDate.addingTimeInterval(60)
                    }
                    if inTransit {
                        candidates.append((stay, "落在移动轨迹段内的沿途随手拍短停留"))
                        continue
                    }
                }

                // 规则 C：<= 3 分钟的瞬移异地照片停留（与 ±5 分钟内的实测轨迹点/定位停留相距 > 3km）
                if stayDur <= 180 && isTeleportedShortVisit(start: stay.arrival, end: stayEnd, coordinate: stay.coordinate, anchors: trackAnchors) {
                    candidates.append((stay, "与附近实测轨迹相距超过 3km 的瞬移短停留"))
                    continue
                }

                kept.append(stay)
            }
        }

        return candidates.sorted { $0.stay.arrival > $1.stay.arrival }
    }

    @MainActor
    @discardableResult
    static func deduplicateOverlappingStays(in store: DataStore) -> Int {
        let toDelete = Set(findOverlappingStaysToRemove(in: store).map(\.stay.id))
        if !toDelete.isEmpty {
            store.deleteStays(ids: toDelete)
        }
        return toDelete.count
    }

    /// 自动修复历史遗留的“跨城包裹型”错误合并照片停留（例如去程与返程两次经过绍兴中间夹着杭州，
    /// 却被旧版 consolidate 误合并为跨越杭州的 6 小时单条绍兴停留）。
    @MainActor
    @discardableResult
    static func repairOverlappingPhotoStays(in store: DataStore) async -> Int {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: store.stays) { calendar.startOfDay(for: $0.arrival) }

        var toDelete = Set<UUID>()
        var toInsert: [Stay] = []

        for dayStays in byDay.values where dayStays.count >= 2 {
            for stay in dayStays {
                guard stay.isFromPhotos,
                      (stay.note ?? "").isEmpty,
                      let stayDep = stay.departure,
                      stayDep.timeIntervalSince(stay.arrival) >= 180 else { continue }

                // 查找完全夹在当前照片停留起止时间内部的其它停留
                let intervening = dayStays.filter { other in
                    guard other.id != stay.id else { return false }
                    let otherEnd = other.departure ?? other.arrival
                    return other.arrival > stay.arrival.addingTimeInterval(60)
                        && otherEnd < stayDep.addingTimeInterval(-60)
                }.sorted { $0.arrival < $1.arrival }

                guard !intervening.isEmpty else { continue }

                // 用中间停留把时间轴切成若干互不重叠的时段，再按实际带定位的照片时间戳重建每段停留
                let windows: [(start: Date, end: Date)] = {
                    var res: [(Date, Date)] = []
                    var cursor = stay.arrival
                    for mid in intervening {
                        let midEnd = max(mid.departure ?? mid.arrival, mid.arrival)
                        if mid.arrival > cursor {
                            res.append((cursor, mid.arrival))
                        }
                        if midEnd > cursor {
                            cursor = midEnd
                        }
                    }
                    if stayDep > cursor {
                        res.append((cursor, stayDep))
                    }
                    return res
                }()
                guard windows.count >= 2 else { continue }

                let auth = authorization
                var matchingShots: [Shot] = []
                if auth == .authorized || auth == .limited {
                    let sStart = stay.arrival.addingTimeInterval(-60)
                    let sEnd = stayDep.addingTimeInterval(60 + gpsTimestampAdoptWindow)
                    let center = stay.location
                    matchingShots = await Task.detached(priority: .utility) { () -> [Shot] in
                        let opts = PHFetchOptions()
                        opts.predicate = NSPredicate(
                            format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate <= %@",
                            PHAssetMediaType.image.rawValue,
                            PHAssetMediaType.video.rawValue,
                            sStart as NSDate,
                            sEnd as NSDate
                        )
                        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                        let assets = PHAsset.fetchAssets(with: opts)
                        var shots: [Shot] = []
                        for idx in 0..<assets.count {
                            let asset = assets.object(at: idx)
                            if let loc = asset.location, let date = asset.creationDate,
                               CLLocationCoordinate2DIsValid(loc.coordinate),
                               (loc.coordinate.latitude != 0 || loc.coordinate.longitude != 0),
                               loc.distance(from: center) <= 2_500 {
                                let fixedDate = resolvedCreationDate(for: asset, coordinate: loc.coordinate, assetDate: date)
                                shots.append(Shot(date: fixedDate, latitude: loc.coordinate.latitude, longitude: loc.coordinate.longitude))
                            }
                        }
                        return shots
                    }.value
                }

                func makePiece(arrival: Date, departure: Date, lat: Double, lon: Double, count: Int) -> Stay {
                    var copy = Stay(
                        arrival: arrival,
                        departure: max(departure, arrival.addingTimeInterval(60)),
                        coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                        sampleCount: max(1, count),
                        sourceRaw: source
                    )
                    copy.placeName = stay.placeName
                    copy.customName = stay.customName
                    copy.categoryRaw = stay.categoryRaw
                    copy.street = stay.street
                    copy.city = stay.city
                    copy.district = stay.district
                    copy.region = stay.region
                    copy.country = stay.country
                    copy.countryCode = stay.countryCode
                    copy.isLandmark = stay.isLandmark
                    copy.tagState = stay.tagState
                    copy.timeZoneID = stay.timeZoneID
                    return copy
                }

                var pieces: [Stay] = []
                for w in windows {
                    let wShots = matchingShots.filter {
                        $0.date >= w.start.addingTimeInterval(-60) && $0.date <= w.end.addingTimeInterval(60)
                    }
                    if let firstShot = wShots.first, let lastShot = wShots.last {
                        let lat = wShots.map(\.latitude).reduce(0, +) / Double(wShots.count)
                        let lon = wShots.map(\.longitude).reduce(0, +) / Double(wShots.count)
                        pieces.append(makePiece(arrival: firstShot.date, departure: lastShot.date, lat: lat, lon: lon, count: wShots.count))
                    }
                }

                if pieces.count < 2 {
                    // 相册无权限或原图已被删除时，按首尾时间点拆成两段独立 1 分钟停留，避免继续错误包裹中间城市
                    pieces = [
                        makePiece(arrival: stay.arrival, departure: stay.arrival.addingTimeInterval(60), lat: stay.latitude, lon: stay.longitude, count: 1),
                        makePiece(arrival: stayDep, departure: stayDep.addingTimeInterval(60), lat: stay.latitude, lon: stay.longitude, count: 1)
                    ]
                }

                toDelete.insert(stay.id)
                toInsert.append(contentsOf: pieces)
            }
        }

        guard !toDelete.isEmpty else { return 0 }
        // 必须先插后删：反过来在插入失败（磁盘满 / 库被锁）时，原停留已删、新段没写进去，
        // 用户数据净损失，而返回值还会让调用方以为修复成功。插入失败就整步放弃，原始数据保持不变。
        // `makePiece` 生成的是全新 UUID，与 toDelete 不冲突，顺序反转是安全的。
        guard store.insertStaysBatch(toInsert) else { return 0 }
        store.deleteStays(ids: toDelete)
        return toDelete.count
    }
}

enum DeletedPhotoVisits {
    private static let key = "wt16.photoImport.deleted"
    private static let limit = 3000

    static var all: [PhotoFootprints.Known] {
        stored.compactMap { row in
            guard row.count == 4 else { return nil }
            return PhotoFootprints.Known(
                arrival: Date(timeIntervalSince1970: row[0]),
                departure: Date(timeIntervalSince1970: row[1]),
                latitude: row[2],
                longitude: row[3]
            )
        }
    }

    static func remember(_ stay: Stay) {
        guard stay.isFromPhotos else { return }
        remember([stay])
    }

    /// 批量记录：一次读 UserDefaults、一次写回。
    /// 逐条调用 `remember(_:)` 时每条都要把整个上限 3000 行的数组反序列化再序列化一遍，
    /// 批量删除 N 条就是 O(N × 3000) 的同步主线程开销（整理照片停留时实测会卡数秒）。
    static func remember(_ stays: [Stay]) {
        let rows = stays.filter(\.isFromPhotos).map { stay in
            [
                stay.arrival.timeIntervalSince1970,
                max(stay.departure ?? stay.arrival, stay.arrival).timeIntervalSince1970,
                stay.latitude,
                stay.longitude
            ]
        }
        guard !rows.isEmpty else { return }
        let merged = Array((stored + rows).suffix(limit))
        UserDefaults.standard.set(merged, forKey: key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func exportRawRows() -> [[Double]] {
        stored
    }

    static func restoreRawRows(_ incoming: [[Double]], merge: Bool) {
        func isValidRow(_ row: [Double]) -> Bool {
            guard row.count == 4, row.allSatisfy(\.isFinite) else { return false }
            return abs(row[0]) < 1e13 && abs(row[1]) < 1e13 && abs(row[2]) <= 90 && abs(row[3]) <= 180
        }
        func signature(_ row: [Double]) -> String {
            "\(Int(row[0]))|\(Int(row[1]))|\(Int((row[2] * 10_000).rounded()))|\(Int((row[3] * 10_000).rounded()))"
        }
        let valid = incoming.filter(isValidRow)
        if !merge {
            UserDefaults.standard.set(Array(valid.suffix(limit)), forKey: key)
            return
        }
        guard !valid.isEmpty else { return }
        var combined = stored.filter(isValidRow)
        var seen = Set(combined.map(signature))
        for row in valid {
            if seen.insert(signature(row)).inserted {
                combined.append(row)
            }
        }
        UserDefaults.standard.set(Array(combined.suffix(limit)), forKey: key)
    }

    private static var stored: [[Double]] {
        UserDefaults.standard.array(forKey: key) as? [[Double]] ?? []
    }
}
