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

    /// 判断 PHAsset.location 是否具备系统「照片」手动补定位特征（无 GPS 精度/海拔/速度元数据）。
    static func isLikelyManuallyAssignedLocation(_ location: CLLocation) -> Bool {
        location.horizontalAccuracy <= 0
            || (location.verticalAccuracy < 0 && abs(location.altitude) < 0.001 && location.speed < 0 && location.course < 0)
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

    /// 将 PHAsset.location 归一化为 WGS-84 坐标：
    /// 结合「CLLocation 缺少 GPS 元数据 + 原图 EXIF 无 GPS（或拍摄后超过 1 小时才被修改）」双重确认，
    /// 仅对系统「照片」手动添加的中国大陆 GCJ-02 位置做反解，绝不误伤老款手机/相机/安卓自带 WGS-84 照片。
    static func normalizedGPSCoordinate(from asset: PHAsset, location: CLLocation) -> CLLocationCoordinate2D {
        let coord = location.coordinate
        guard isLikelyManuallyAssignedLocation(location) && ChinaCoordinates.isInMainland(coord) else {
            return coord
        }
        switch inspectLocalOriginalExifGPS(for: asset) {
        case .hasOriginalGPS:
            return coord
        case .missingOriginalGPS:
            return coord.asGPS
        case .unavailable:
            if let cDate = asset.creationDate, let mDate = asset.modificationDate,
               mDate.timeIntervalSince(cDate) > 3600 {
                return coord.asGPS
            }
            return coord
        }
    }

    private static let exifDateLock = NSLock()
    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    /// 修正中国西部（新疆/西藏等经度 < 103.5°）无 OffsetTimeOriginal 照片的拍摄时间：
    /// 其他手机按北京时间拍摄但未写 EXIF 时区偏移时，iPhone 相册会按 GPS 经度推断为东六区（UTC+6），导致时间线慢/快 2 小时。
    static func resolvedCreationDate(for asset: PHAsset, coordinate: CLLocationCoordinate2D, assetDate: Date) -> Date {
        guard asset.mediaType == .image,
              ChinaCoordinates.isInMainland(coordinate),
              coordinate.longitude < 103.5 else {
            return assetDate
        }
        return autoreleasepool {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .highQualityFormat
            options.version = .original

            var resolved = assetDate
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard let data,
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] else {
                    return
                }
                if let offset = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !offset.isEmpty {
                    return
                }
                if let offset = (exif[kCGImagePropertyExifOffsetTime] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !offset.isEmpty {
                    return
                }
                guard let rawDT = (exif[kCGImagePropertyExifDateTimeOriginal] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawDT.isEmpty else {
                    return
                }
                exifDateLock.lock()
                let shanghaiDate = exifDateFormatter.date(from: rawDT)
                exifDateLock.unlock()
                if let shanghaiDate, abs(shanghaiDate.timeIntervalSince(assetDate)) >= 1800 {
                    resolved = shanghaiDate
                }
            }
            return resolved
        }
    }

    /// 校准已导入的中国西部（如新疆/西藏）相册停留记录的北京时间偏移。
    static func calibrateChinaPhotoStayTimes(in stays: [Stay]) async -> [Stay] {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        let targets = stays.filter { $0.isFromPhotos && ChinaCoordinates.isInMainland($0.coordinate) && $0.coordinate.longitude < 103.5 }
        guard !targets.isEmpty else { return [] }

        return await Task.detached(priority: .userInitiated) { () -> [Stay] in
            var updated: [Stay] = []
            for stay in targets {
                let end = stay.departure ?? stay.arrival
                let opts = PHFetchOptions()
                opts.predicate = NSPredicate(
                    format: "mediaType == %d AND creationDate >= %@ AND creationDate <= %@",
                    PHAssetMediaType.image.rawValue,
                    stay.arrival.addingTimeInterval(-4 * 3600) as NSDate,
                    end.addingTimeInterval(4 * 3600) as NSDate
                )
                opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                let assets = PHAsset.fetchAssets(with: opts)
                let stayLoc = CLLocation(latitude: stay.latitude, longitude: stay.longitude)
                var deltas: [TimeInterval] = []
                for i in 0..<assets.count {
                    let asset = assets.object(at: i)
                    guard let loc = asset.location, let date = asset.creationDate, loc.distance(from: stayLoc) <= 500 else { continue }
                    let fixed = resolvedCreationDate(for: asset, coordinate: loc.coordinate, assetDate: date)
                    let delta = fixed.timeIntervalSince(date)
                    if abs(delta) >= 1800 {
                        deltas.append(delta)
                    }
                }
                guard !deltas.isEmpty else { continue }
                let sorted = deltas.sorted()
                let medianDelta = sorted[sorted.count / 2]
                var copy = stay
                copy.arrival = stay.arrival.addingTimeInterval(medianDelta)
                if let dep = stay.departure {
                    copy.departure = dep.addingTimeInterval(medianDelta)
                }
                updated.append(copy)
            }
            return updated
        }.value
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
                      let date = asset.creationDate,
                      CLLocationCoordinate2DIsValid(loc.coordinate),
                      loc.coordinate.latitude != 0 || loc.coordinate.longitude != 0,
                      ChinaCoordinates.isInMainland(loc.coordinate) else {
                    continue
                }
                let raw = loc.coordinate
                let fixed = raw.asGPS
                preShots.append(PreShot(
                    asset: asset,
                    date: date,
                    modDate: asset.modificationDate,
                    rawLat: raw.latitude,
                    rawLon: raw.longitude,
                    fixedLat: fixed.latitude,
                    fixedLon: fixed.longitude,
                    lacksGPSMeta: isLikelyManuallyAssignedLocation(loc)
                ))
            }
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

    static func shotsInLibrary(progress: @Sendable (Int, Int) -> Void) -> (shots: [Shot], scanned: Int) {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = PHAsset.fetchAssets(with: options)
        var shots: [Shot] = []
        shots.reserveCapacity(assets.count)
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else {
                if index % 400 == 0 { progress(index, assets.count) }
                continue
            }
            if let location = asset.location, let date = asset.creationDate,
               CLLocationCoordinate2DIsValid(location.coordinate),
               location.coordinate.latitude != 0 || location.coordinate.longitude != 0 {
                let normalized = normalizedGPSCoordinate(from: asset, location: location)
                let fixedDate = resolvedCreationDate(for: asset, coordinate: normalized, assetDate: date)
                shots.append(Shot(date: fixedDate, latitude: normalized.latitude, longitude: normalized.longitude))
            }
            if index % 400 == 0 { progress(index, assets.count) }
        }
        progress(assets.count, assets.count)
        return (shots, assets.count)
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
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> Summary {
        let snapshot = store.stays.map {
            (Known(arrival: $0.arrival, departure: max($0.departure ?? Date(), $0.arrival),
                   latitude: $0.latitude, longitude: $0.longitude), $0.isFromPhotos)
        }
        let recorded = snapshot.filter { !$0.1 }.map(\.0)
        let imported = snapshot.filter(\.1).map(\.0) + DeletedPhotoVisits.all
        let transitWindows = store.chunks.filter { $0.distance > 50 }.map { TransitWindow(start: $0.startDate, end: $0.endDate) }
        let trackAnchors = buildTrackAnchors(from: store.chunks, stays: store.stays)

        let found = await Task.detached(priority: .userInitiated) {
            let library = shotsInLibrary(progress: progress)
            let grouped = visits(from: library.shots)
            let result = newVisits(grouped, recorded: recorded, imported: imported, transitWindows: transitWindows, trackAnchors: trackAnchors)
            return (library.scanned, library.shots.count, result.new, result.skipped)
        }.value

        let newStays = found.2.map { visit in
            Stay(
                arrival: visit.start,
                departure: visit.shots <= 1 ? visit.start : visit.end,
                coordinate: visit.coordinate,
                sampleCount: visit.shots,
                sourceRaw: source
            )
        }
        store.insertStaysBatch(newStays)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAutoImportKey)
        return Summary(scanned: found.0, withLocation: found.1, visits: newStays.count, skippedAlreadyRecorded: found.3)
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

        let freshVisits = await Task.detached(priority: .utility) { () -> [Visit] in
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                since as NSDate
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(with: options)
            guard assets.count > 0 else { return [] }
            var shots: [Shot] = []
            shots.reserveCapacity(assets.count)
            for idx in 0..<assets.count {
                let asset = assets.object(at: idx)
                guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
                if let location = asset.location, let date = asset.creationDate,
                   CLLocationCoordinate2DIsValid(location.coordinate),
                   location.coordinate.latitude != 0 || location.coordinate.longitude != 0 {
                    let normalized = normalizedGPSCoordinate(from: asset, location: location)
                    let fixedDate = resolvedCreationDate(for: asset, coordinate: normalized, assetDate: date)
                    shots.append(Shot(date: fixedDate, latitude: normalized.latitude, longitude: normalized.longitude))
                }
            }
            guard !shots.isEmpty else { return [] }
            let grouped = visits(from: shots)
            return newVisits(grouped, recorded: recorded, imported: imported, transitWindows: transitWindows, trackAnchors: trackAnchors).new
        }.value

        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: lastAutoImportKey)
        guard !freshVisits.isEmpty else { return }

        let newStays = freshVisits.map { visit in
            Stay(
                arrival: visit.start,
                departure: visit.shots <= 1 ? visit.start : visit.end,
                coordinate: visit.coordinate,
                sampleCount: visit.shots,
                sourceRaw: source
            )
        }
        store.insertStaysBatch(newStays)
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
                    let sEnd = stayDep.addingTimeInterval(60)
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

        if !toDelete.isEmpty {
            store.deleteStays(ids: toDelete)
            store.insertStaysBatch(toInsert)
        }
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
        let row = [
            stay.arrival.timeIntervalSince1970,
            max(stay.departure ?? stay.arrival, stay.arrival).timeIntervalSince1970,
            stay.latitude,
            stay.longitude
        ]
        let rows = Array((stored + [row]).suffix(limit))
        UserDefaults.standard.set(rows, forKey: key)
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
