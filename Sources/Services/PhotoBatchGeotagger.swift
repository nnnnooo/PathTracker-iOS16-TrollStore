import Foundation
import CoreLocation
import Photos
import ImageIO
import UniformTypeIdentifiers

/// 原生无第三方依赖的无定位照片筛选 + 批量写入标准 WGS-84 EXIF GPS 与相册位置引擎（支持一键撤销复原原片）。
enum PhotoBatchGeotagger {
    static let adjustmentFormatID = "com.waytrace.ios16.geotag"
    static let adjustmentFormatVersion = "1.0"
    static let noCameraSentinel = ""
    static let iCloudSentinel = "__icloud__"

    private static let undoHistoryKey = "wt16.photos.geotag.undoHistory.v1"
    private static let maxUndoBatches = 10

    struct UnlocatedPhotoItem: Identifiable, Hashable, Codable, Sendable {
        let id: String // PHAsset.localIdentifier
        let creationDate: Date
        let isScreenshot: Bool
        var cameraModel: String? // nil=未扫描, ""=无相机信息, "__icloud__"=iCloud未下载, 其余=相机型号
    }

    struct ScanCache: Codable, Sendable {
        let excludeScreenshots: Bool
        let updatedAt: Date
        let items: [UnlocatedPhotoItem]
        let cameraModels: [String: String]
    }

    private static func cacheFileURL(excludeScreenshots: Bool) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let suffix = excludeScreenshots ? "noshot" : "all"
        return dir.appendingPathComponent("wt16_unlocated_geotag_cache_\(suffix)_v1.json")
    }

    static func loadScanCache(excludeScreenshots: Bool) -> ScanCache? {
        let url = cacheFileURL(excludeScreenshots: excludeScreenshots)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ScanCache.self, from: data) else {
            return nil
        }
        return decoded
    }

    static func saveScanCache(excludeScreenshots: Bool, items: [UnlocatedPhotoItem], cameraModels: [String: String]) {
        let payload = ScanCache(
            excludeScreenshots: excludeScreenshots,
            updatedAt: Date(),
            items: items,
            cameraModels: cameraModels
        )
        let url = cacheFileURL(excludeScreenshots: excludeScreenshots)
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    enum CameraFilter: Hashable, Identifiable {
        case all
        case model(String)
        case noCameraInfo
        case iCloudOnly

        var id: String {
            switch self {
            case .all: return "all"
            case .model(let m): return "model:\(m)"
            case .noCameraInfo: return "noCamera"
            case .iCloudOnly: return "iCloud"
            }
        }

        var title: String {
            switch self {
            case .all: return "全部"
            case .model(let m): return m
            case .noCameraInfo: return "无相机信息"
            case .iCloudOnly: return "iCloud 未下载"
            }
        }
    }

    struct GeotagUndoBatch: Codable, Identifiable, Sendable {
        let id: UUID
        let createdAt: Date
        let placeName: String
        let latitude: Double
        let longitude: Double
        let assetIdentifiers: [String]
        let exifWrittenIdentifiers: [String]
        let wroteEXIF: Bool
    }

    struct WriteResult: Sendable {
        let totalSelected: Int
        let succeeded: Int
        let exifWritten: Int
        let metadataOnlyFallback: Int
        let failed: Int
        let batch: GeotagUndoBatch?
        let errorMessage: String?
    }

    struct UndoResult: Sendable {
        let revertedCount: Int
        let errorMessage: String?
    }

    private struct AdjustmentPayload: Codable {
        let latitude: Double
        let longitude: Double
        let placeName: String
        let writtenAt: Date
    }

    // MARK: - 1. 快速获取所有无定位照片

    static func fetchUnlocatedPhotos(excludeScreenshots: Bool) async -> [UnlocatedPhotoItem] {
        await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let fetched = PHAsset.fetchAssets(with: options)
            let totalCount = fetched.count

            var items: [UnlocatedPhotoItem] = []
            items.reserveCapacity(min(totalCount, 4096))

            // 每 500 张释放一次 autoreleasepool，避免 5 万张大相册遍历产生临时 Obj-C 对象峰值
            let strideSize = 500
            var start = 0
            while start < totalCount {
                if Task.isCancelled { return items }
                let end = min(start + strideSize, totalCount)
                autoreleasepool {
                    for idx in start..<end {
                        let asset = fetched.object(at: idx)
                        let isShot = asset.mediaSubtypes.contains(.photoScreenshot)
                        if excludeScreenshots && isShot { continue }

                        if let loc = asset.location,
                           CLLocationCoordinate2DIsValid(loc.coordinate),
                           (abs(loc.coordinate.latitude) > 0.0001 || abs(loc.coordinate.longitude) > 0.0001) {
                            continue
                        }

                        items.append(UnlocatedPhotoItem(
                            id: asset.localIdentifier,
                            creationDate: asset.creationDate ?? asset.modificationDate ?? Date.distantPast,
                            isScreenshot: isShot,
                            cameraModel: nil
                        ))
                    }
                }
                start = end
            }
            return items
        }.value
    }

    // MARK: - 2. 仅对无定位照片读取 EXIF 相机型号（节流 + 严格背压，避免主线程拥堵）

    static func scanCameraModels(
        assetIDs: [String],
        allowNetwork: Bool,
        onBatchUpdate: @escaping @Sendable (_ done: Int, _ total: Int, _ partial: [String: String]) async -> Void
    ) async {
        guard !assetIDs.isEmpty else {
            await onBatchUpdate(0, 0, [:])
            return
        }

        let innerTask = Task.detached(priority: .utility) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
            var assetByID: [String: PHAsset] = [:]
            assetByID.reserveCapacity(fetched.count)
            for idx in 0..<fetched.count {
                let a = fetched.object(at: idx)
                assetByID[a.localIdentifier] = a
            }

            let total = assetIDs.count
            var partial: [String: String] = [:]
            partial.reserveCapacity(64)
            var lastEmitUptime = ProcessInfo.processInfo.systemUptime

            for (index, id) in assetIDs.enumerated() {
                if Task.isCancelled { return }
                if let asset = assetByID[id] {
                    partial[id] = readCameraModel(for: asset, allowNetwork: allowNetwork)
                } else {
                    partial[id] = noCameraSentinel
                }

                // 每 20 张礼让 5ms，避免后台全量读盘把系统 assetsd 缩略图加载通道堵死
                if index > 0 && index % 20 == 0 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                if Task.isCancelled { return }

                let now = ProcessInfo.processInfo.systemUptime
                let isLast = (index == total - 1)
                if isLast || (partial.count >= 40 && (now - lastEmitUptime) >= 0.4) {
                    let snapshot = partial
                    partial.removeAll(keepingCapacity: true)
                    lastEmitUptime = now
                    await onBatchUpdate(index + 1, total, snapshot)
                }
            }
        }
        await withTaskCancellationHandler {
            await innerTask.value
        } onCancel: {
            innerTask.cancel()
        }
    }

    private static func extractCameraModel(from data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return noCameraSentinel
        }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let rawMake = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawModel = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if rawModel.isEmpty && rawMake.isEmpty {
            return noCameraSentinel
        } else if rawModel.isEmpty {
            return rawMake
        } else if rawMake.isEmpty
                    || rawMake.caseInsensitiveCompare("Apple") == .orderedSame
                    || rawModel.lowercased().hasPrefix(rawMake.lowercased()) {
            return rawModel
        } else {
            return "\(rawMake) \(rawModel)"
        }
    }

    private static func readCameraModel(for asset: PHAsset, allowNetwork: Bool) -> String {
        autoreleasepool {
            // 1. 优先读取本地已有的优化副本（version = .current, deliveryMode = .fastFormat），
            //    开启「优化 iPhone 储存空间」时也能零下载直接读到 EXIF 机型
            let fastOpts = PHImageRequestOptions()
            fastOpts.isSynchronous = true
            fastOpts.isNetworkAccessAllowed = false
            fastOpts.deliveryMode = .fastFormat
            fastOpts.version = .current

            var foundData: Data?
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: fastOpts) { data, _, _, _ in
                foundData = data
            }
            if let data = foundData {
                return extractCameraModel(from: data)
            }

            // 2. 本地无优化副本时，若允许联网再从 iCloud 拉取；否则回退检查本地原图
            let origOpts = PHImageRequestOptions()
            origOpts.isSynchronous = true
            origOpts.isNetworkAccessAllowed = allowNetwork
            origOpts.deliveryMode = .fastFormat
            origOpts.version = .original

            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: origOpts) { data, _, _, _ in
                foundData = data
            }
            if let data = foundData {
                return extractCameraModel(from: data)
            }
            return iCloudSentinel
        }
    }

    // MARK: - 3. 批量写入标准 WGS-84 坐标（可选直接写入照片文件 EXIF，支持一键撤销）

    private static let commitBatchSize = 25
    private static let editingInputTimeoutSeconds: TimeInterval = 15

    private final class EditingInputOnceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<PHContentEditingInput?, Never>?
        private var requestID: PHContentEditingInputRequestID = 0
        private var finished = false

        init(continuation: CheckedContinuation<PHContentEditingInput?, Never>) {
            self.continuation = continuation
        }

        func setRequestID(_ id: PHContentEditingInputRequestID, on asset: PHAsset) {
            lock.lock()
            let alreadyFinished = finished
            requestID = id
            lock.unlock()
            if alreadyFinished && id != 0 {
                asset.cancelContentEditingInputRequest(id)
            }
        }

        func resumeOnce(_ value: PHContentEditingInput?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: value)
        }

        func timeoutAndCancel(on asset: PHAsset) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let id = requestID
            let cont = continuation
            continuation = nil
            lock.unlock()
            if id != 0 {
                asset.cancelContentEditingInputRequest(id)
            }
            cont?.resume(returning: nil)
        }
    }

    static func makeEXIFGPSDictionary(coordinate: CLLocationCoordinate2D, timestamp: Date) -> [CFString: Any] {
        let latRef = coordinate.latitude >= 0 ? "N" : "S"
        let lonRef = coordinate.longitude >= 0 ? "E" : "W"

        let utc = TimeZone(secondsFromGMT: 0) ?? .current
        let dateFmt = DateFormatter()
        dateFmt.timeZone = utc
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.dateFormat = "yyyy:MM:dd"

        let timeFmt = DateFormatter()
        timeFmt.timeZone = utc
        timeFmt.locale = Locale(identifier: "en_US_POSIX")
        timeFmt.dateFormat = "HH:mm:ss"

        return [
            kCGImagePropertyGPSLatitude: abs(coordinate.latitude),
            kCGImagePropertyGPSLatitudeRef: latRef,
            kCGImagePropertyGPSLongitude: abs(coordinate.longitude),
            kCGImagePropertyGPSLongitudeRef: lonRef,
            kCGImagePropertyGPSMapDatum: "WGS-84",
            kCGImagePropertyGPSDateStamp: dateFmt.string(from: timestamp),
            kCGImagePropertyGPSTimeStamp: timeFmt.string(from: timestamp),
            kCGImagePropertyGPSVersion: [2, 3, 0, 0]
        ]
    }

    static func applyLocation(
        assetIDs: [String],
        wgs84Coordinate: CLLocationCoordinate2D,
        placeName: String,
        writeToEXIF: Bool,
        onProgress: @escaping @Sendable (_ progress: Double, _ detail: String) -> Void
    ) async -> WriteResult {
        guard !assetIDs.isEmpty,
              CLLocationCoordinate2DIsValid(wgs84Coordinate),
              wgs84Coordinate.latitude.isFinite,
              wgs84Coordinate.longitude.isFinite else {
            return WriteResult(
                totalSelected: 0,
                succeeded: 0,
                exifWritten: 0,
                metadataOnlyFallback: 0,
                failed: 0,
                batch: nil,
                errorMessage: "未选择有效照片或坐标无效。"
            )
        }

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        var assets: [PHAsset] = []
        assets.reserveCapacity(fetched.count)
        for idx in 0..<fetched.count {
            assets.append(fetched.object(at: idx))
        }
        guard !assets.isEmpty else {
            return WriteResult(
                totalSelected: assetIDs.count,
                succeeded: 0,
                exifWritten: 0,
                metadataOnlyFallback: 0,
                failed: assetIDs.count,
                batch: nil,
                errorMessage: "未能从系统相册找到所选照片。"
            )
        }

        struct PreparedAsset {
            let asset: PHAsset
            let editingOutput: PHContentEditingOutput?
        }

        let total = assets.count
        let chunkSize = commitBatchSize
        let totalChunks = (total + chunkSize - 1) / chunkSize

        var succeededIDs: [String] = []
        succeededIDs.reserveCapacity(total)
        var exifIDs: [String] = []
        var fallbackCount = 0
        var firstErrorMessage: String?

        for chunkIndex in 0..<totalChunks {
            let start = chunkIndex * chunkSize
            let end = min(start + chunkSize, total)
            let slice = Array(assets[start..<end])

            var prepared: [PreparedAsset] = []
            prepared.reserveCapacity(slice.count)
            var chunkExifIDs: [String] = []
            var chunkFallback = 0

            if writeToEXIF {
                for (offset, asset) in slice.enumerated() {
                    let globalIdx = start + offset
                    let frac = 0.05 + 0.85 * (Double(globalIdx) / Double(max(1, total)))
                    onProgress(frac, "正在写入照片 EXIF（\(globalIdx + 1)/\(total)）…")

                    if let output = await prepareEXIFEditingOutput(
                        for: asset,
                        wgs84Coordinate: wgs84Coordinate,
                        placeName: placeName
                    ) {
                        prepared.append(PreparedAsset(asset: asset, editingOutput: output))
                        chunkExifIDs.append(asset.localIdentifier)
                    } else {
                        prepared.append(PreparedAsset(asset: asset, editingOutput: nil))
                        chunkFallback += 1
                    }
                }
            } else {
                prepared = slice.map { PreparedAsset(asset: $0, editingOutput: nil) }
            }

            let commitFrac = 0.05 + 0.90 * (Double(end) / Double(max(1, total)))
            let commitLabel = totalChunks > 1
                ? "正在保存第 \(chunkIndex + 1)/\(totalChunks) 批（\(end)/\(total) 张）…"
                : "正在保存到系统相册（\(prepared.count) 张）…"
            onProgress(commitFrac, commitLabel)

            do {
                let batchToCommit = prepared
                try await PHPhotoLibrary.shared().performChanges {
                    for item in batchToCommit {
                        let req = PHAssetChangeRequest(for: item.asset)
                        if let output = item.editingOutput {
                            req.contentEditingOutput = output
                        }
                        req.location = CLLocation(
                            coordinate: wgs84Coordinate,
                            altitude: 0,
                            horizontalAccuracy: 5,
                            verticalAccuracy: -1,
                            timestamp: item.asset.creationDate ?? Date()
                        )
                    }
                }
                succeededIDs.append(contentsOf: slice.map(\.localIdentifier))
                exifIDs.append(contentsOf: chunkExifIDs)
                fallbackCount += chunkFallback
            } catch {
                // 若含 EXIF 的整批提交被系统相册拒绝（例如特殊格式触发 PHPhotosError 3302），自动降级为仅写入相册位置属性重试，确保定位写入成功
                if writeToEXIF && !chunkExifIDs.isEmpty {
                    do {
                        try await PHPhotoLibrary.shared().performChanges {
                            for asset in slice {
                                let req = PHAssetChangeRequest(for: asset)
                                req.location = CLLocation(
                                    coordinate: wgs84Coordinate,
                                    altitude: 0,
                                    horizontalAccuracy: 5,
                                    verticalAccuracy: -1,
                                    timestamp: asset.creationDate ?? Date()
                                )
                            }
                        }
                        succeededIDs.append(contentsOf: slice.map(\.localIdentifier))
                        fallbackCount += slice.count
                    } catch let retryErr {
                        if firstErrorMessage == nil {
                            firstErrorMessage = "写入系统相册失败：\(retryErr.localizedDescription)"
                        }
                        break
                    }
                } else {
                    if firstErrorMessage == nil {
                        firstErrorMessage = "写入系统相册失败：\(error.localizedDescription)"
                    }
                    break
                }
            }
            // 本批提交后立即释放临时 PHContentEditingOutput 引用，避免大批量占满临时磁盘
            prepared.removeAll(keepingCapacity: false)
        }

        if succeededIDs.isEmpty {
            return WriteResult(
                totalSelected: assetIDs.count,
                succeeded: 0,
                exifWritten: 0,
                metadataOnlyFallback: 0,
                failed: assetIDs.count,
                batch: nil,
                errorMessage: firstErrorMessage ?? "写入系统相册失败。"
            )
        }

        let batch = GeotagUndoBatch(
            id: UUID(),
            createdAt: Date(),
            placeName: placeName,
            latitude: wgs84Coordinate.latitude,
            longitude: wgs84Coordinate.longitude,
            assetIdentifiers: succeededIDs,
            exifWrittenIdentifiers: exifIDs,
            wroteEXIF: !exifIDs.isEmpty
        )
        saveUndoBatch(batch)
        onProgress(1.0, "写入完成")

        return WriteResult(
            totalSelected: assetIDs.count,
            succeeded: succeededIDs.count,
            exifWritten: exifIDs.count,
            metadataOnlyFallback: writeToEXIF ? fallbackCount : 0,
            failed: max(0, assetIDs.count - succeededIDs.count),
            batch: batch,
            errorMessage: firstErrorMessage
        )
    }

    private static func prepareEXIFEditingOutput(
        for asset: PHAsset,
        wgs84Coordinate: CLLocationCoordinate2D,
        placeName: String
    ) async -> PHContentEditingOutput? {
        // 对实况照片（Live Photo）谨慎处理：避免静态图重写丢失动态视频成分，自动降级为仅更新相册位置属性
        guard asset.mediaType == .image,
              !asset.mediaSubtypes.contains(.photoLive),
              asset.canPerform(.content) else {
            return nil
        }

        let input: PHContentEditingInput? = await withCheckedContinuation { continuation in
            let box = EditingInputOnceBox(continuation: continuation)
            let opts = PHContentEditingInputRequestOptions()
            opts.isNetworkAccessAllowed = true
            opts.canHandleAdjustmentData = { data in
                data.formatIdentifier == Self.adjustmentFormatID
            }
            let reqID = asset.requestContentEditingInput(with: opts) { editingInput, _ in
                box.resumeOnce(editingInput)
            }
            box.setRequestID(reqID, on: asset)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + editingInputTimeoutSeconds) {
                box.timeoutAndCancel(on: asset)
            }
        }

        guard let input, let sourceURL = input.fullSizeImageURL else { return nil }

        let output = PHContentEditingOutput(contentEditingInput: input)
        let timestamp = asset.creationDate ?? Date()
        let gpsDict = makeEXIFGPSDictionary(coordinate: wgs84Coordinate, timestamp: timestamp)

        let wroteFile = await Task.detached(priority: .userInitiated) { () -> Bool in
            autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return false }

                // iOS 16 的 PHContentEditingOutput.renderedContentURL 固定要求 JPEG 格式，
                // 写入 HEIC/PNG 字节流会被 PhotoKit 校验直接拒绝并报 PHPhotosErrorDomain 3302
                let jpegType = UTType.jpeg.identifier as CFString
                guard let dest = CGImageDestinationCreateWithURL(output.renderedContentURL as CFURL, jpegType, 1, nil) else {
                    return false
                }

                var mergedProps = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
                mergedProps[kCGImagePropertyGPSDictionary] = gpsDict
                mergedProps[kCGImageDestinationLossyCompressionQuality] = 0.95

                let sourceTypeStr = CGImageSourceGetType(source) as String?
                if sourceTypeStr == UTType.jpeg.identifier {
                    // 源图本身是 JPEG 时直接无损拷贝码流并注入 GPS EXIF
                    CGImageDestinationAddImageFromSource(dest, source, 0, mergedProps as CFDictionary)
                } else if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    // 源图是 HEIC/PNG 等非 JPEG 格式时转为标准 JPEG 写入 renderedContentURL
                    CGImageDestinationAddImage(dest, cgImage, mergedProps as CFDictionary)
                } else {
                    return false
                }
                return CGImageDestinationFinalize(dest)
            }
        }.value

        guard wroteFile else { return nil }

        let payload = AdjustmentPayload(
            latitude: wgs84Coordinate.latitude,
            longitude: wgs84Coordinate.longitude,
            placeName: placeName,
            writtenAt: Date()
        )
        let payloadData = (try? JSONEncoder().encode(payload)) ?? Data()
        output.adjustmentData = PHAdjustmentData(
            formatIdentifier: adjustmentFormatID,
            formatVersion: adjustmentFormatVersion,
            data: payloadData
        )
        return output
    }

    // MARK: - 4. 撤销历史管理与一键复原原片

    static func loadUndoHistory() -> [GeotagUndoBatch] {
        guard let data = UserDefaults.standard.data(forKey: undoHistoryKey),
              let decoded = try? JSONDecoder().decode([GeotagUndoBatch].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveUndoBatch(_ batch: GeotagUndoBatch) {
        var list = loadUndoHistory()
        list.insert(batch, at: 0)
        if list.count > maxUndoBatches {
            list = Array(list.prefix(maxUndoBatches))
        }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: undoHistoryKey)
        }
    }

    private static func removeUndoBatch(id: UUID) {
        var list = loadUndoHistory()
        list.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: undoHistoryKey)
        }
    }

    static func undoBatch(_ batch: GeotagUndoBatch) async -> UndoResult {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: batch.assetIdentifiers, options: nil)
        var assets: [PHAsset] = []
        assets.reserveCapacity(fetched.count)
        for idx in 0..<fetched.count {
            assets.append(fetched.object(at: idx))
        }
        guard !assets.isEmpty else {
            removeUndoBatch(id: batch.id)
            return UndoResult(revertedCount: 0, errorMessage: "所选批次的照片已不存在于相册中。")
        }

        let exifSet = Set(batch.exifWrittenIdentifiers)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for asset in assets {
                    let req = PHAssetChangeRequest(for: asset)
                    if exifSet.contains(asset.localIdentifier) {
                        req.revertAssetContentToOriginal()
                    }
                    req.location = nil
                }
            }
            removeUndoBatch(id: batch.id)
            return UndoResult(revertedCount: assets.count, errorMessage: nil)
        } catch {
            return UndoResult(revertedCount: 0, errorMessage: "撤销失败：\(error.localizedDescription)")
        }
    }
}
