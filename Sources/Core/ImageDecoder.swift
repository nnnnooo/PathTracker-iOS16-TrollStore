import Foundation
import ImageIO
import UIKit

/// 独立限流图片解码队列（最多 2 并发）。
/// 避免「第一次」或「此生必去」等列表一次触发几十张大图解码占满 Swift 共享线程池，
/// 导致 MapKit 销毁地图时阻塞主线程引发页面卡死。
enum ImageDecoder {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.waytrace.ios16.image-decoder"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.addOperation {
                continuation.resume(returning: work())
            }
        }
    }

    /// 零依赖 ImageIO 降采样解码：直接按目标最大边长解码位图，避免 48MP 原图瞬间占用 ~190MB 内存触发 iOS 16 OOM
    static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        guard maxPixelSize > 0, maxPixelSize.isFinite else { return UIImage(data: data) }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize.rounded())
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }
}
