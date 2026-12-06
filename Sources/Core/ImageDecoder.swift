import Foundation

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
}
