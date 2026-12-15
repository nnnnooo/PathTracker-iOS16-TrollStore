import SwiftUI
import UIKit
import SceneKit

// MARK: - Cached Formatters (Zero Per-Frame Allocation)

private enum WayMilestoneFormatters {
    static let zhDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    static let decimal: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    static func string(from date: Date) -> String {
        zhDate.string(from: date)
    }

    static func decimalString(_ value: Int) -> String {
        decimal.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

// MARK: - NaN / Infinity 防护（SIGTRAP 修复）

/// `Int(Double)` 在遇到 NaN 或 ±Infinity 时会**直接触发 Swift 运行时陷阱**（SIGTRAP），
/// 不是返回 0、也不是抛异常 —— 进程当场死掉，且崩溃栈里看不到任何有用信息。
///
/// 里程碑页有四处这样的转换（`remaining` / `soFarText` / 纹理缓存键 / 统计页摘要卡），
/// 而 `current` 的来源是 `chunk.distance` 的累加，`distance` 又是从 SQLite 用
/// `sqlite3_column_double` 直接读出来的，**全程没有任何有限性校验**。
/// 只要库里有一条脏轨迹（例如坐标非法导致 `CLLocation.distance` 返回 NaN），
/// 里程碑页一渲染就必崩 —— 这正是 15:57 与 17:07 两次 SIGTRAP 栈地址完全一致的原因。
///
/// 修法有两层：**源头过滤**（`WayMilestoneProgress.build` 只累加有限值），
/// 以及**出口兜底**（所有 `Int(Double)` 都走这里）。
enum SafeNumber {
    /// 有限值原样返回，NaN / ±Infinity 一律归零。
    static func finite(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }

    /// 安全的 `Int(Double)`：非有限值归零，超出 Int 可表示范围时钳制。
    /// `rounding` 决定取整方向，语义与 `.rounded(.down)` / `.rounded(.up)` 一致。
    static func int(_ value: Double, rounding rule: FloatingPointRoundingRule = .down) -> Int {
        guard value.isFinite else { return 0 }
        let rounded = value.rounded(rule)
        // Int 的表示范围约 ±9.2e18；Double 超出后转换同样会陷阱，必须先钳制
        if rounded >= 9.0e18 { return Int.max }
        if rounded <= -9.0e18 { return Int.min }
        return Int(rounded)
    }

    /// 有限值且落在 [0, 1] 区间（用于进度比例，NaN 会让 `Circle().trim` 画出非法路径）。
    static func unit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
}

// MARK: - 1:1 Original PathTracker Milestones Engine (23 Badges across 5 Categories)

struct WayMilestone: Identifiable, Hashable {
    enum Kind: String, CaseIterable {
        case distance, countries, provinces, cities, days

        var thresholds: [Int] {
            switch self {
            case .distance: return [100, 500, 1_000, 5_000, 10_000, 40_075]
            case .countries: return [3, 5, 10, 20, 50]
            case .provinces: return [5, 10, 20, 34]
            case .cities: return [10, 25, 50, 100]
            case .days: return [30, 100, 365, 1_000]
            }
        }

        var symbol: String {
            switch self {
            case .distance: return "point.topleft.down.curvedto.point.bottomright.up"
            case .countries: return "flag.fill"
            case .provinces: return "square.grid.3x3.fill"
            case .cities: return "building.2.fill"
            case .days: return "calendar"
            }
        }

        var title: String {
            switch self {
            case .distance: return "移动距离"
            case .countries: return "国家和地区"
            case .provinces: return "省份"
            case .cities: return "城市"
            case .days: return "记录天数"
            }
        }

        var colors: [Color] {
            switch self {
            case .distance: return [Color(red: 0.35, green: 0.68, blue: 1.0), Color(red: 0.10, green: 0.36, blue: 0.85)]
            case .countries: return [Color(red: 1.0, green: 0.47, blue: 0.45), Color(red: 0.80, green: 0.12, blue: 0.24)]
            case .provinces: return [Color(red: 1.0, green: 0.74, blue: 0.30), Color(red: 0.93, green: 0.42, blue: 0.08)]
            case .cities: return [Color(red: 0.62, green: 0.55, blue: 1.0), Color(red: 0.36, green: 0.24, blue: 0.86)]
            case .days: return [Color(red: 0.32, green: 0.86, blue: 0.80), Color(red: 0.05, green: 0.55, blue: 0.58)]
            }
        }

        var uiColors: (light: UIColor, dark: UIColor) {
            switch self {
            case .distance: return (UIColor(red: 0.35, green: 0.68, blue: 1.0, alpha: 1), UIColor(red: 0.10, green: 0.36, blue: 0.85, alpha: 1))
            case .countries: return (UIColor(red: 1.0, green: 0.47, blue: 0.45, alpha: 1), UIColor(red: 0.80, green: 0.12, blue: 0.24, alpha: 1))
            case .provinces: return (UIColor(red: 1.0, green: 0.74, blue: 0.30, alpha: 1), UIColor(red: 0.93, green: 0.42, blue: 0.08, alpha: 1))
            case .cities: return (UIColor(red: 0.62, green: 0.55, blue: 1.0, alpha: 1), UIColor(red: 0.36, green: 0.24, blue: 0.86, alpha: 1))
            case .days: return (UIColor(red: 0.32, green: 0.86, blue: 0.80, alpha: 1), UIColor(red: 0.05, green: 0.55, blue: 0.58, alpha: 1))
            }
        }

        var badgeUnit: String {
            switch self {
            case .distance: return "公里"
            case .countries: return "国家"
            case .provinces: return "省份"
            case .cities: return "城市"
            case .days: return "天"
            }
        }
    }

    let kind: Kind
    let threshold: Int

    var id: String { "\(kind.rawValue).\(threshold)" }
    var tier: Int { kind.thresholds.firstIndex(of: threshold) ?? 0 }

    var metal: [Color] {
        switch tier {
        case 0: return [Color(red: 0.93, green: 0.72, blue: 0.52), Color(red: 0.62, green: 0.38, blue: 0.20)]
        case 1: return [Color(white: 0.96), Color(white: 0.62)]
        case 2: return [Color(red: 1.0, green: 0.90, blue: 0.55), Color(red: 0.82, green: 0.60, blue: 0.10)]
        default: return [Color(red: 0.92, green: 0.95, blue: 1.0), Color(red: 0.55, green: 0.62, blue: 0.80)]
        }
    }

    var uiMetal: (light: UIColor, mid: UIColor, dark: UIColor) {
        switch tier {
        case 0: // Bronze
            return (
                UIColor(red: 0.95, green: 0.74, blue: 0.54, alpha: 1),
                UIColor(red: 0.80, green: 0.54, blue: 0.33, alpha: 1),
                UIColor(red: 0.56, green: 0.33, blue: 0.16, alpha: 1)
            )
        case 1: // Sterling Silver
            return (
                UIColor(red: 0.97, green: 0.98, blue: 0.99, alpha: 1),
                UIColor(red: 0.82, green: 0.84, blue: 0.88, alpha: 1),
                UIColor(red: 0.56, green: 0.59, blue: 0.64, alpha: 1)
            )
        case 2: // 24K Gold
            return (
                UIColor(red: 1.00, green: 0.92, blue: 0.58, alpha: 1),
                UIColor(red: 0.94, green: 0.76, blue: 0.24, alpha: 1),
                UIColor(red: 0.74, green: 0.51, blue: 0.08, alpha: 1)
            )
        default: // Platinum Titanium
            return (
                UIColor(red: 0.93, green: 0.96, blue: 1.00, alpha: 1),
                UIColor(red: 0.74, green: 0.80, blue: 0.92, alpha: 1),
                UIColor(red: 0.48, green: 0.55, blue: 0.74, alpha: 1)
            )
        }
    }

    var badgeNumber: String {
        if threshold >= 1000 {
            return (threshold % 1000 == 0 || threshold >= 10_000)
                ? "\(threshold / 1000)K"
                : String(format: "%.1fK", Double(threshold) / 1000.0)
        }
        return "\(threshold)"
    }

    var scale: String? {
        guard kind == .distance else { return nil }
        switch threshold {
        case 100: return "差不多是两个半马拉松"
        case 500: return "比北京到青岛的直线距离还远"
        case 1_000: return "大约是北京到上海的直线距离"
        case 5_000: return "比北京到新加坡的直线距离还远"
        case 10_000: return "从北极到赤道的距离"
        case 40_075: return "赤道一圈的长度"
        default: return nil
        }
    }

    var title: String {
        let num = WayMilestoneFormatters.decimalString(threshold)
        switch kind {
        case .distance where threshold == 40_075: return "绕地球一圈"
        case .distance: return "移动 \(num) 公里"
        case .countries: return "去过 \(num) 个国家和地区"
        case .provinces where threshold == 34: return "走遍全国省级行政区"
        case .provinces: return "点亮 \(num) 个省份"
        case .cities: return "去过 \(num) 座城市"
        case .days: return "记录 \(num) 天"
        }
    }
}

struct WayMilestoneProgress {
    struct Status: Identifiable {
        let milestone: WayMilestone
        let date: Date?
        let current: Double
        var subject: String? = nil
        var isNext: Bool = false

        var id: String { milestone.id }
        var isReached: Bool { date != nil }
        var fraction: Double { SafeNumber.unit(current / Double(max(milestone.threshold, 1))) }

        var remaining: String {
            let left = max(0, Double(milestone.threshold) - SafeNumber.finite(current))
            let v = milestone.kind == .distance ? SafeNumber.int(left, rounding: .up) : SafeNumber.int(left)
            let num = WayMilestoneFormatters.decimalString(v)
            switch milestone.kind {
            case .distance: return "还差 \(num) 公里"
            case .countries: return "还差 \(num) 个国家和地区"
            case .provinces: return "还差 \(num) 个省份"
            case .cities: return "还差 \(num) 座城市"
            case .days: return "还差 \(num) 天"
            }
        }

        var subjectLine: String? {
            guard let subject else { return nil }
            switch milestone.kind {
            case .countries: return "第 \(milestone.threshold) 个国家和地区：\(subject)"
            case .provinces: return "第 \(milestone.threshold) 个省份：\(subject)"
            case .cities: return "第 \(milestone.threshold) 座城市：\(subject)"
            default: return nil
            }
        }
    }

    var reached: [Status] = []
    var next: [Status] = []
    var all: [Status] = []

    static func build(stays: [Stay], chunks: [TrackChunk]) -> WayMilestoneProgress {
        let cal = Calendar.current
        var countryFirst: [String: Date] = [:]
        var provinceFirst: [String: Date] = [:]
        var provinceNames: [String: String] = [:]
        var cityFirst: [String: Date] = [:]
        var cityNames: [String: String] = [:]
        var daySet = Set<Date>()

        for stay in stays {
            let startDay = cal.startOfDay(for: stay.arrival)
            daySet.insert(startDay)
            if let dep = stay.departure, dep > stay.arrival {
                let endDay = cal.startOfDay(for: min(dep, Date()))
                var cur = startDay
                var guardCount = 0
                while cur <= endDay && guardCount < 60 {
                    daySet.insert(cur)
                    guard let nxt = cal.date(byAdding: .day, value: 1, to: cur) else { break }
                    cur = nxt
                    guardCount += 1
                }
            }
            if let code = stay.countryCode, !code.isEmpty {
                countryFirst[code] = min(countryFirst[code] ?? .distantFuture, stay.arrival)
            }
            if let prov = ChinaProvince.containing(countryCode: stay.countryCode, region: stay.region, city: stay.city) {
                provinceFirst[prov.id] = min(provinceFirst[prov.id] ?? .distantFuture, stay.arrival)
                provinceNames[prov.id] = prov.name
            }
            if let city = stay.city, !city.isEmpty {
                let key = "\(stay.countryCode ?? "")|\(city)"
                cityFirst[key] = min(cityFirst[key] ?? .distantFuture, stay.arrival)
                cityNames[key] = city
            }
        }
        for chunk in chunks {
            daySet.insert(cal.startOfDay(for: chunk.startDate))
        }

        let orderedCountries = countryFirst.sorted { $0.value < $1.value }
            .map { (date: $0.value, name: Optional(CountryText.localizedName(code: $0.key))) }
        let orderedProvinces = provinceFirst.sorted { $0.value < $1.value }
            .map { (date: $0.value, name: provinceNames[$0.key]) }
        let orderedCities = cityFirst.sorted { $0.value < $1.value }
            .map { (date: $0.value, name: cityNames[$0.key]) }
        let orderedDays = daySet.filter { $0 <= Date() }.sorted()
            .map { (date: $0, name: Optional<String>.none) }

        let firstsByKind: [WayMilestone.Kind: [(date: Date, name: String?)]] = [
            .countries: orderedCountries,
            .provinces: orderedProvinces,
            .cities: orderedCities,
            .days: orderedDays
        ]

        let groundChunks = chunks.filter { $0.mode != .flying }.sorted { $0.startDate < $1.startDate }

        var progress = WayMilestoneProgress()
        for kind in WayMilestone.Kind.allCases {
            let current: Double
            var reachedDates: [Int: Date] = [:]
            var subjects: [Int: String] = [:]

            if kind == .distance {
                var totalKm = 0.0
                for chunk in groundChunks {
                    // ⚠️ 脏数据防护：distance 从 SQLite 直接读出，可能是 NaN / Infinity
                    // （非法坐标会让 CLLocation.distance 返回 NaN）。一旦混进累加，
                    // totalKm 永远是 NaN，后面每一处 Int(Double) 都会触发运行时陷阱（SIGTRAP）。
                    let km = chunk.distance / 1000.0
                    guard km.isFinite else { continue }
                    totalKm += km
                    for threshold in kind.thresholds where reachedDates[threshold] == nil && totalKm >= Double(threshold) {
                        reachedDates[threshold] = chunk.startDate
                    }
                }
                current = totalKm
            } else {
                let list = firstsByKind[kind] ?? []
                for threshold in kind.thresholds where list.count >= threshold {
                    reachedDates[threshold] = list[threshold - 1].date
                    subjects[threshold] = list[threshold - 1].name
                }
                current = Double(list.count)
            }

            let upcoming = kind.thresholds.first { reachedDates[$0] == nil }
            var addedNext = false
            for threshold in kind.thresholds {
                let ms = WayMilestone(kind: kind, threshold: threshold)
                let status = Status(
                    milestone: ms,
                    date: reachedDates[threshold],
                    current: current,
                    subject: subjects[threshold],
                    isNext: threshold == upcoming
                )
                progress.all.append(status)
                if status.isReached {
                    progress.reached.append(status)
                } else if !addedNext {
                    progress.next.append(status)
                    addedNext = true
                }
            }
        }

        progress.reached.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        progress.next.sort { $0.fraction > $1.fraction }
        // 面包屑：若后续渲染触发陷阱（SIGTRAP），这里能证明数据本身是否已经含非有限值
        let badCount = progress.all.filter { !$0.current.isFinite }.count
        CrashBlackbox.shared.crumb("milestone.build all=\(progress.all.count) nonFinite=\(badCount)")
        return progress
    }
}

// MARK: - CoreGraphics Cached Metallic MilestoneBadge (Crash-Free & 60/120fps Scrolling)

final class WayMilestoneBadgeImageCache {
    static let shared = WayMilestoneBadgeImageCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 80
        // 按像素字节数封顶，避免统计页/里程碑页把几十枚 3x 徽章位图全留在内存里
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()
    /// 预热队列。⚠️ 旧实现是 `attributes: .concurrent` 且无上限：里程碑页 onAppear 会一次性
    /// 提交全部徽章（几十枚 3x 位图），并发队列会瞬间拉起十几条线程同时做 CoreGraphics 渲染 ——
    /// 日志里的「内存骤增 +86MB / 线程=17」和滑动时的卡顿都来自这里。
    /// 现在用串行队列 + 信号量限并发，渲染峰值内存与线程数都可控。
    private let prewarmQueue = DispatchQueue(label: "wt16.badge.prewarm", qos: .userInitiated)
    private let renderGate = DispatchSemaphore(value: 2)
    private let prewarmLock = NSLock()
    private var prewarming = Set<String>()
    /// 同一 key 的异步取图请求合并成一次后台渲染
    private var inflight: [String: [CheckedContinuation<UIImage, Never>]] = [:]

    private func key(for milestone: WayMilestone, isReached: Bool, progress: Double, size: CGFloat) -> NSString {
        let pct = Int((min(1, max(0, progress)) * 100).rounded())
        return "\(milestone.id)_\(isReached ? 1 : 0)_\(pct)_\(SafeNumber.int(size.rounded()))" as NSString
    }

    func image(for milestone: WayMilestone, isReached: Bool, progress: Double, size: CGFloat) -> UIImage {
        let key = key(for: milestone, isReached: isReached, progress: progress, size: size)
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let img = Self.render(milestone: milestone, isReached: isReached, progress: progress, size: size, scale: UIScreen.main.scale)
        cache.setObject(img, forKey: key, cost: Self.cost(of: img))
        return img
    }

    /// 只读缓存，不渲染。视图用它做首帧初值：命中就是「一出现就有图」。
    func cachedImage(for milestone: WayMilestone, isReached: Bool, progress: Double, size: CGFloat) -> UIImage? {
        cache.object(forKey: key(for: milestone, isReached: isReached, progress: progress, size: size))
    }

    /// 异步取图：命中缓存直接返回；未命中一律在后台线程渲染，**绝不在主线程同步画**。
    /// ⚠️ 旧实现只有同步的 `image(for:)`，视图 body 里直接调它 —— 缓存没命中时
    /// 首屏十几枚 3x 徽章（渐变+阴影+绶带，纯 CoreGraphics）在主线程连着画，
    /// 就是「第一次打开里程碑卡一下（主线程阻塞 ~200ms）」的来源。
    /// 同一 key 的并发请求会合并成一次渲染。
    func imageAsync(for milestone: WayMilestone, isReached: Bool, progress: Double, size: CGFloat) async -> UIImage {
        let key = key(for: milestone, isReached: isReached, progress: progress, size: size)
        if let cached = cache.object(forKey: key) { return cached }
        let scale = await MainActor.run { UIScreen.main.scale }
        let keyString = key as String
        return await withCheckedContinuation { cont in
            prewarmLock.lock()
            if inflight[keyString] != nil {
                inflight[keyString]?.append(cont)
                prewarmLock.unlock()
                return
            }
            inflight[keyString] = [cont]
            prewarmLock.unlock()
            prewarmQueue.async { [weak self] in
                guard let self else {
                    // 缓存对象被释放也不能让等待者永远挂着（continuation 泄漏 = 视图永久空白）
                    cont.resume(returning: UIImage())
                    return
                }
                self.renderGate.wait()
                let t0 = CFAbsoluteTimeGetCurrent()
                let img = Self.render(milestone: milestone, isReached: isReached, progress: progress, size: size, scale: scale)
                self.cache.setObject(img, forKey: key, cost: Self.cost(of: img))
                self.renderGate.signal()
                self.prewarmLock.lock()
                let waiters = self.inflight.removeValue(forKey: keyString) ?? []
                self.prewarmLock.unlock()
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                if ms > 40 {
                    // 预热没赶上、视图已经在等图了 —— 说明 prewarm 触发得太晚
                    wtPerfLog("徽章补渲染", String(format: "%.0fms · %@ %@ %dpt · %d个等待者", ms, milestone.id, isReached ? "已获得" : "未获得", SafeNumber.int(size), waiters.count))
                }
                for waiter in waiters { waiter.resume(returning: img) }
            }
        }
    }

    private static func cost(of img: UIImage) -> Int {
        guard let cg = img.cgImage else { return 1 }
        return cg.bytesPerRow * cg.height
    }

    /// 在后台线程预先烘好一批徽章位图，让首帧直接命中缓存。
    /// 徽章渲染是纯 CoreGraphics（无 UIKit 视图依赖），放后台是安全的；scale 必须在主线程取好传进去。
    func prewarm(requests: [(milestone: WayMilestone, isReached: Bool, progress: Double)], size: CGFloat) {
        guard !requests.isEmpty else { return }
        let scale = UIScreen.main.scale
        let jobs = requests.map { (key: key(for: $0.milestone, isReached: $0.isReached, progress: $0.progress, size: size),
                                    milestone: $0.milestone, isReached: $0.isReached, progress: $0.progress) }
        prewarmQueue.async { [weak self] in
            guard let self else { return }
            for job in jobs {
                if self.cache.object(forKey: job.key) != nil { continue }
                self.prewarmLock.lock()
                let already = !self.prewarming.insert(job.key as String).inserted
                self.prewarmLock.unlock()
                if already { continue }
                self.renderGate.wait()
                let img = Self.render(milestone: job.milestone, isReached: job.isReached, progress: job.progress, size: size, scale: scale)
                self.cache.setObject(img, forKey: job.key, cost: Self.cost(of: img))
                self.renderGate.signal()
                self.prewarmLock.lock()
                self.prewarming.remove(job.key as String)
                self.prewarmLock.unlock()
            }
        }
    }

    /// 内存告警时整体丢弃徽章位图缓存（48MB 上限的 3x 位图）。
    func purge() {
        cache.removeAllObjects()
    }

    /// **同步**预热：直接在当前线程把徽章烘进缓存。
    /// 调用方必须保证自己不在主线程（渲染是纯 CoreGraphics，后台安全）；`scale` 需提前在主线程取好。
    ///
    /// ⚠️ 统计页原先用的是异步 `prewarm`：它先让卡片出现、再在后台补图，
    /// 于是徽章总是「等一下才一个个冒出来」。现在改为**在数据落地之前就同步烘好**，
    /// 卡片首帧就能直接命中缓存。
    func prewarmNow(requests: [(milestone: WayMilestone, isReached: Bool, progress: Double)], size: CGFloat, scale: CGFloat) {
        for r in requests {
            let key = key(for: r.milestone, isReached: r.isReached, progress: r.progress, size: size)
            if cache.object(forKey: key) != nil { continue }
            let img = Self.render(milestone: r.milestone, isReached: r.isReached, progress: r.progress, size: size, scale: scale)
            cache.setObject(img, forKey: key, cost: Self.cost(of: img))
        }
    }

    private static func render(milestone: WayMilestone, isReached: Bool, progress: Double, size: CGFloat, scale: CGFloat) -> UIImage {
        let totalH = size * (isReached ? 1.16 : 1.0)
        let canvasSize = CGSize(width: size, height: totalH)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false

        return UIGraphicsImageRenderer(size: canvasSize, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            let palette = milestone.uiMetal
            let center = CGPoint(x: size / 2, y: size / 2)
            let outerR = size * 0.485
            let faceInset = size * 0.12
            let sceneR = max(1, size / 2 - faceInset)
            let strokeW = max(0.75, size * 0.01)

            // 1. Satin Ribbon Tails behind badge
            if isReached {
                let ribbonColors = milestone.kind.uiColors
                let rw = size * 0.21
                let rh = size * 0.50
                let topY = size * 0.60
                let notch = rw * 0.55
                for side in [-1.0, 1.0] as [CGFloat] {
                    cg.saveGState()
                    cg.translateBy(x: center.x + side * size * 0.135, y: topY)
                    cg.rotate(by: -side * 14.0 * .pi / 180.0)
                    let rp = UIBezierPath()
                    rp.move(to: CGPoint(x: -rw / 2, y: 0))
                    rp.addLine(to: CGPoint(x: rw / 2, y: 0))
                    rp.addLine(to: CGPoint(x: rw / 2, y: rh))
                    rp.addLine(to: CGPoint(x: 0, y: rh - notch))
                    rp.addLine(to: CGPoint(x: -rw / 2, y: rh))
                    rp.close()
                    cg.saveGState()
                    cg.setShadow(offset: CGSize(width: 0, height: 1), blur: 2, color: UIColor.black.withAlphaComponent(0.16).cgColor)
                    ribbonColors.dark.setFill()
                    rp.fill()
                    cg.restoreGState()
                    cg.saveGState()
                    rp.addClip()
                    let rColors = (side < 0 ? [ribbonColors.dark.cgColor, ribbonColors.light.cgColor] : [ribbonColors.light.cgColor, ribbonColors.dark.cgColor]) as CFArray
                    if let g = CGGradient(colorsSpace: space, colors: rColors, locations: [0, 1]) {
                        cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: rh), options: [])
                    }
                    cg.restoreGState()
                    cg.restoreGState()
                }
            }

            // 2. 20-Scallop Metallic Rosette Rim
            let rosette = UIBezierPath()
            let pts = 20
            let steps = pts * 4
            for i in 0...steps {
                let a = Double(i) / Double(steps) * 2.0 * Double.pi
                let wave = 1.0 - cos(Double(pts) * a)
                let r = outerR * (1.0 - 0.04 * CGFloat(wave) / 2.0)
                let pt = CGPoint(x: center.x + r * CGFloat(cos(a)), y: center.y + r * CGFloat(sin(a)))
                if i == 0 { rosette.move(to: pt) } else { rosette.addLine(to: pt) }
            }
            rosette.close()

            cg.saveGState()
            rosette.addClip()
            if isReached {
                let rimColors = [palette.light.cgColor, palette.mid.cgColor, UIColor.white.withAlphaComponent(0.92).cgColor, palette.dark.cgColor, palette.light.cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: rimColors, locations: [0, 0.25, 0.5, 0.78, 1]) {
                    cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: size, y: size), options: [])
                }
            } else {
                UIColor.secondaryLabel.withAlphaComponent(0.14).setFill()
                cg.fill(CGRect(x: 0, y: 0, width: size, height: size))
            }
            cg.restoreGState()

            (isReached ? UIColor.white.withAlphaComponent(0.65) : UIColor.secondaryLabel.withAlphaComponent(0.20)).setStroke()
            rosette.lineWidth = strokeW * 1.15
            rosette.stroke()

            if isReached {
                let innerBezelR = sceneR + size * 0.032
                let bezelRect = CGRect(x: center.x - innerBezelR, y: center.y - innerBezelR, width: innerBezelR * 2, height: innerBezelR * 2)
                let bezelPath = UIBezierPath(ovalIn: bezelRect)
                cg.saveGState()
                bezelPath.addClip()
                let bColors = [palette.dark.cgColor, palette.light.cgColor, palette.dark.withAlphaComponent(0.85).cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: bColors, locations: [0, 0.5, 1]) {
                    cg.drawLinearGradient(g, start: bezelRect.origin, end: CGPoint(x: bezelRect.maxX, y: bezelRect.maxY), options: [])
                }
                cg.restoreGState()
            }

            // 3. Painted Enamel Center Scene
            let sceneRect = CGRect(x: center.x - sceneR, y: center.y - sceneR, width: sceneR * 2, height: sceneR * 2)
            cg.saveGState()
            UIBezierPath(ovalIn: sceneRect).addClip()
            if !isReached { cg.setAlpha(0.45) }
            WayMedal3DSceneView.drawCGMedalScene(in: cg, rect: sceneRect, kind: milestone.kind, tier: milestone.tier, isReached: isReached)
            if milestone.kind == .countries {
                let cfg = UIImage.SymbolConfiguration(pointSize: sceneRect.width * 0.14, weight: .bold)
                if let plane = UIImage(systemName: "airplane", withConfiguration: cfg)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                    cg.saveGState()
                    cg.translateBy(x: sceneRect.minX + sceneRect.width * 0.74, y: sceneRect.minY + sceneRect.height * 0.30)
                    cg.rotate(by: -20.0 * .pi / 180.0)
                    plane.draw(at: CGPoint(x: -plane.size.width / 2, y: -plane.size.height / 2))
                    cg.restoreGState()
                }
            }
            let glossColors = [UIColor.white.withAlphaComponent(0.36).cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: glossColors, locations: [0, 1]) {
                cg.drawLinearGradient(g, start: CGPoint(x: sceneRect.midX, y: sceneRect.minY), end: CGPoint(x: sceneRect.midX, y: sceneRect.midY), options: [])
            }
            cg.restoreGState()

            UIColor.black.withAlphaComponent(0.16).setStroke()
            let sceneBorder = UIBezierPath(ovalIn: sceneRect)
            sceneBorder.lineWidth = strokeW
            sceneBorder.stroke()

            // 4. Progress Ring (unreached next badge)
            if !isReached && progress > 0 {
                let arc = UIBezierPath(
                    arcCenter: center,
                    radius: sceneR + size * 0.01,
                    startAngle: -.pi / 2,
                    endAngle: -.pi / 2 + CGFloat(min(1, progress)) * .pi * 2,
                    clockwise: true
                )
                arc.lineWidth = size * 0.045
                arc.lineCapStyle = .round
                milestone.kind.uiColors.dark.setStroke()
                arc.stroke()
            }

            // 5. Top Tier Stars
            let starCount = min(milestone.tier + 1, 5)
            let starSpacing = size * 0.082
            let startX = center.x - CGFloat(starCount - 1) * starSpacing / 2
            for idx in 0..<starCount {
                let isMid = (idx == starCount / 2)
                let starR = size * (isMid ? 0.044 : 0.035)
                let sy = center.y - size * 0.325 + abs(CGFloat(idx) - CGFloat(starCount - 1) / 2) * size * 0.018
                let starPath = WayMedal3DSceneView.makeStarBezierPath(center: CGPoint(x: startX + CGFloat(idx) * starSpacing, y: sy), outerRadius: starR, innerRadius: starR * 0.46)
                cg.saveGState()
                if isReached {
                    cg.setShadow(offset: CGSize(width: 0, height: size * 0.008), blur: size * 0.015, color: UIColor.black.withAlphaComponent(0.35).cgColor)
                    UIColor.white.setFill()
                } else {
                    UIColor.secondaryLabel.withAlphaComponent(0.5).setFill()
                }
                starPath.fill()
                cg.restoreGState()
            }

            // 6. Scroll Banner + Number & Unit
            let bw = size * 0.94
            let bh = size * 0.22
            let bRect = CGRect(x: center.x - bw / 2, y: center.y + size * 0.27 - bh / 2, width: bw, height: bh)
            let tail = bw * 0.12
            let bNotch = tail * 0.45
            let lift = bh * 0.18
            let bp = UIBezierPath()
            bp.move(to: CGPoint(x: bRect.minX + tail, y: bRect.minY + lift))
            bp.addQuadCurve(to: CGPoint(x: bRect.maxX - tail, y: bRect.minY + lift), controlPoint: CGPoint(x: bRect.midX, y: bRect.minY - lift * 0.6))
            bp.addLine(to: CGPoint(x: bRect.maxX - tail, y: bRect.maxY - lift))
            bp.addQuadCurve(to: CGPoint(x: bRect.minX + tail, y: bRect.maxY - lift), controlPoint: CGPoint(x: bRect.midX, y: bRect.maxY - lift * 1.9))
            bp.close()
            for side in [0, 1] {
                let x0: CGFloat = side == 0 ? bRect.minX : bRect.maxX
                let x1: CGFloat = side == 0 ? bRect.minX + tail * 1.2 : bRect.maxX - tail * 1.2
                let xn: CGFloat = side == 0 ? bRect.minX + bNotch : bRect.maxX - bNotch
                bp.move(to: CGPoint(x: x1, y: bRect.minY + lift * 1.8))
                bp.addLine(to: CGPoint(x: x0, y: bRect.minY + lift * 1.8))
                bp.addLine(to: CGPoint(x: xn, y: bRect.minY + (bh + lift * 0.8) / 2 + lift * 0.5))
                bp.addLine(to: CGPoint(x: x0, y: bRect.maxY - lift * 0.2))
                bp.addLine(to: CGPoint(x: x1, y: bRect.maxY - lift * 0.2))
                bp.close()
            }

            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: size * 0.015), blur: size * 0.025, color: UIColor.black.withAlphaComponent(isReached ? 0.25 : 0.08).cgColor)
            (isReached ? palette.mid : UIColor.systemGray5).setFill()
            bp.fill()
            cg.restoreGState()

            if isReached {
                cg.saveGState()
                bp.addClip()
                let bgColors = [UIColor.white.withAlphaComponent(0.88).cgColor, palette.light.cgColor, palette.dark.cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: bgColors, locations: [0, 0.45, 1]) {
                    cg.drawLinearGradient(g, start: CGPoint(x: bRect.midX, y: bRect.minY), end: CGPoint(x: bRect.midX, y: bRect.maxY), options: [])
                }
                cg.restoreGState()
            }
            UIColor.white.withAlphaComponent(isReached ? 0.65 : 0.2).setStroke()
            bp.lineWidth = strokeW
            bp.stroke()

            let numFont = UIFont.systemFont(ofSize: size * 0.15, weight: .black)
            let unitFont = UIFont.systemFont(ofSize: size * 0.065, weight: .heavy)
            let textColor = isReached ? UIColor.black.withAlphaComponent(0.78) : UIColor.secondaryLabel
            let attr = NSMutableAttributedString(string: milestone.badgeNumber, attributes: [.font: numFont, .foregroundColor: textColor])
            if size >= 56 {
                attr.append(NSAttributedString(string: " " + milestone.kind.badgeUnit, attributes: [.font: unitFont, .foregroundColor: textColor.withAlphaComponent(0.82)]))
            }
            let tSize = attr.size()
            let fitScale = min(1.0, (size * 0.62) / max(1, tSize.width))
            cg.saveGState()
            cg.translateBy(x: bRect.midX, y: bRect.midY - size * 0.022)
            cg.scaleBy(x: fitScale, y: fitScale)
            attr.draw(at: CGPoint(x: -tSize.width / 2, y: -tSize.height / 2))
            cg.restoreGState()
        }
    }
}

struct WayMilestoneBadge: View {
    let milestone: WayMilestone
    var isReached: Bool = true
    var progress: Double = 0
    var size: CGFloat = 72
    var shimmers: Bool = false

    @State private var sweepOffset: CGFloat = -1.2
    /// 徽章位图。首帧直接吃缓存（预热命中就是「一出现就有图」）；
    /// 没命中时在后台渲染，绝不在 body 里同步画 —— 那是「第一次打开里程碑卡一下」的来源。
    @State private var badgeImage: UIImage?
    /// `badgeImage` 对应的 badgeKey。
    /// ⚠️ 不能用「badgeImage != nil 就跳过」判重：@State 跨 body 重建保留旧值，
    /// 进度变化后 badgeKey 变了但旧图还在，旧实现会一直 return，进度环永久冻结。
    @State private var loadedBadgeKey: String?

    private var faceInset: CGFloat { size * 0.12 }
    private var strokeWidth: CGFloat { max(0.75, size * 0.01) }

    private static func makeBadgeKey(milestone: WayMilestone, isReached: Bool, progress: Double, size: CGFloat) -> String {
        // ⚠️ 取整规则必须与 `WayMilestoneBadgeImageCache.key(for:)` 完全一致（四舍五入）：
        // 旧实现这里用 `SafeNumber.int` 的默认 `.down`，progress = 0.999 时视图算 99、缓存算 100，
        // 缓存必然 miss、同一枚徽章重复渲染，`.task(id:)` 的重触发时机也与缓存键变化不对齐。
        let pct = SafeNumber.int(min(1, max(0, progress)) * 100, rounding: .toNearestOrAwayFromZero)
        return "\(milestone.id)_\(isReached ? 1 : 0)_\(pct)_\(SafeNumber.int(size.rounded()))"
    }

    private var badgeKey: String {
        Self.makeBadgeKey(milestone: milestone, isReached: isReached, progress: progress, size: size)
    }

    init(
        milestone: WayMilestone,
        isReached: Bool = true,
        progress: Double = 0,
        size: CGFloat = 72,
        shimmers: Bool = false
    ) {
        self.milestone = milestone
        self.isReached = isReached
        self.progress = progress
        self.size = size
        self.shimmers = shimmers
        let cached = WayMilestoneBadgeImageCache.shared.cachedImage(
            for: milestone, isReached: isReached, progress: progress, size: size
        )
        _badgeImage = State(initialValue: cached)
        _loadedBadgeKey = State(
            initialValue: cached == nil
                ? nil
                : Self.makeBadgeKey(milestone: milestone, isReached: isReached, progress: progress, size: size)
        )
    }

    var body: some View {
        Group {
            if let badgeImage {
                Image(uiImage: badgeImage)
                    .resizable()
                    .interpolation(.high)
            } else {
                // 占位保持同样的尺寸，出图时不会引起布局跳动
                Color.clear
            }
        }
            .frame(width: size, height: size * (isReached ? 1.16 : 1.0), alignment: .top)
            .shadow(
                color: isReached ? milestone.kind.colors[1].opacity(0.28) : .clear,
                radius: size * 0.08,
                y: size * 0.05
            )
            .overlay(alignment: .top) {
                if shimmers && isReached {
                    // 使用静态柔和高光代替 withAnimation(.repeatForever)，避免 iOS 16 动画事务泄漏到导航栏与拖慢滚动帧率
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.24), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: size * 0.45, height: size * 1.4)
                    .rotationEffect(.degrees(22))
                    .offset(x: -size * 0.14)
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .allowsHitTesting(false)
                }
            }
            .task(id: badgeKey) {
                // 只在「当前图已经对应当前 key」时跳过；key 变了（进度/尺寸变化）必须重新取图。
                guard loadedBadgeKey != badgeKey else { return }
                let img = await WayMilestoneBadgeImageCache.shared.imageAsync(
                    for: milestone, isReached: isReached, progress: progress, size: size
                )
                // ⚠️ 滚动中必须查取消：`imageAsync` 走 `withCheckedContinuation`，
                // 后台渲染完**一定**会 resume，而取消**不会**阻止它。滑到底再往回滑时
                // LazyVGrid 会销毁离屏格子并取消本 task —— 不加这道闸就会往一个已销毁的
                // 视图写 @State，正好落在主队列的 SwiftUI 更新事务里（18:11 那次 SIGTRAP 的栈）。
                guard !Task.isCancelled else { return }
                badgeImage = img
                loadedBadgeKey = badgeKey
            }
    }

    @ViewBuilder
    private var rim: some View {
        if isReached {
            let light = milestone.metal[0]
            let dark = milestone.metal[1]
            let rimShine: [Color] = [light, dark, .white.opacity(0.92), light, dark, light, .white.opacity(0.85), dark, light]
            WayRosetteShape(points: 20, depth: 0.04)
                .fill(AngularGradient(colors: rimShine, center: .center, angle: .degrees(-35)))
            WayRosetteShape(points: 20, depth: 0.04)
                .stroke(
                    LinearGradient(colors: [.white.opacity(0.75), dark.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: strokeWidth * 1.2
                )
            Circle()
                .fill(LinearGradient(colors: [dark, light, dark.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .padding(faceInset - size * 0.032)
        } else {
            WayRosetteShape(points: 20, depth: 0.04)
                .fill(Color.secondary.opacity(0.12))
            WayRosetteShape(points: 20, depth: 0.04)
                .stroke(Color.secondary.opacity(0.18), lineWidth: strokeWidth)
        }
    }

    private var scene: some View {
        WayMedalSceneView(kind: milestone.kind, tier: milestone.tier)
            .clipShape(Circle())
            .overlay {
                Circle()
                    .fill(LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0)], startPoint: .top, endPoint: .center))
                    .mask(Ellipse().scale(x: 0.9, y: 0.55, anchor: .top))
            }
            .overlay(Circle().strokeBorder(Color.black.opacity(0.16), lineWidth: strokeWidth))
            .grayscale(isReached ? 0 : 1)
            .opacity(isReached ? 1 : 0.4)
            .padding(faceInset)
    }

    private var progressRing: some View {
        Circle()
            .trim(from: 0, to: CGFloat(min(1, progress)))
            .stroke(
                LinearGradient(colors: milestone.kind.colors, startPoint: .top, endPoint: .bottom),
                style: StrokeStyle(lineWidth: size * 0.045, lineCap: .round)
            )
            .rotationEffect(.degrees(-90))
            .padding(faceInset - size * 0.01)
    }

    private var stars: some View {
        let count = min(milestone.tier + 1, 5)
        return HStack(spacing: size * 0.008) {
            ForEach(0..<count, id: \.self) { index in
                Image(systemName: "star.fill")
                    .font(.system(size: size * (index == count / 2 ? 0.085 : 0.068), weight: .black))
                    .offset(y: abs(CGFloat(index) - CGFloat(count - 1) / 2.0) * size * 0.018)
            }
        }
        .foregroundStyle(
            isReached
            ? AnyShapeStyle(LinearGradient(colors: [.white, milestone.metal[0]], startPoint: .top, endPoint: .bottom))
            : AnyShapeStyle(Color.secondary.opacity(0.5))
        )
        .shadow(color: .black.opacity(isReached ? 0.35 : 0), radius: size * 0.01, y: size * 0.008)
    }

    private var banner: some View {
        ZStack {
            WayScrollBannerShape()
                .fill(
                    isReached
                    ? AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.85), milestone.metal[0], milestone.metal[1]], startPoint: .top, endPoint: .bottom))
                    : AnyShapeStyle(Color(.systemGray5))
                )
                .shadow(color: .black.opacity(isReached ? 0.25 : 0.08), radius: size * 0.02, y: size * 0.015)
            WayScrollBannerShape()
                .stroke(Color.white.opacity(isReached ? 0.65 : 0.2), lineWidth: strokeWidth)
            HStack(alignment: .firstTextBaseline, spacing: size * 0.02) {
                Text(milestone.badgeNumber)
                    .font(.system(size: size * 0.15, weight: .black, design: .rounded))
                if size >= 56 {
                    Text(milestone.kind.badgeUnit)
                        .font(.system(size: size * 0.065, weight: .heavy, design: .rounded))
                        .opacity(0.8)
                }
            }
            .foregroundColor(isReached ? Color.black.opacity(0.75) : .secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(width: size * 0.62)
            .offset(y: -size * 0.022)
        }
        .frame(width: size * 0.94, height: size * 0.22)
    }

    private var ribbon: some View {
        HStack(spacing: size * 0.06) {
            WayRibbonTailShape()
                .fill(LinearGradient(colors: [milestone.kind.colors[1], milestone.kind.colors[0]], startPoint: .top, endPoint: .bottom))
                .rotationEffect(.degrees(14), anchor: .top)
            WayRibbonTailShape()
                .fill(LinearGradient(colors: [milestone.kind.colors[0], milestone.kind.colors[1]], startPoint: .top, endPoint: .bottom))
                .rotationEffect(.degrees(-14), anchor: .top)
        }
        .frame(width: size * 0.5, height: size * 0.5)
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
    }
}

private struct WayRosetteShape: Shape {
    var points: Int = 20
    var depth: CGFloat = 0.04

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2.0
        var path = Path()
        let steps = points * 4
        for i in 0...steps {
            let angle = Double(i) / Double(steps) * 2.0 * Double.pi
            let wave = 1.0 - cos(Double(points) * angle)
            let r = radius * (1.0 - depth * CGFloat(wave) / 2.0)
            let pt = CGPoint(x: center.x + r * CGFloat(cos(angle)), y: center.y + r * CGFloat(sin(angle)))
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }
}

private struct WayScrollBannerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let tail = w * 0.12
        let notch = tail * 0.45
        let lift = h * 0.18
        var path = Path()

        path.move(to: CGPoint(x: tail, y: lift))
        path.addQuadCurve(to: CGPoint(x: w - tail, y: lift), control: CGPoint(x: w / 2.0, y: -lift * 0.6))
        path.addLine(to: CGPoint(x: w - tail, y: h - lift))
        path.addQuadCurve(to: CGPoint(x: tail, y: h - lift), control: CGPoint(x: w / 2.0, y: h - lift * 1.9))
        path.closeSubpath()

        for side in [0, 1] {
            let x0: CGFloat = side == 0 ? 0 : w
            let x1: CGFloat = side == 0 ? tail * 1.2 : w - tail * 1.2
            let xn: CGFloat = side == 0 ? notch : w - notch
            path.move(to: CGPoint(x: x1, y: lift * 1.8))
            path.addLine(to: CGPoint(x: x0, y: lift * 1.8))
            path.addLine(to: CGPoint(x: xn, y: (h + lift * 0.8) / 2.0 + lift * 0.5))
            path.addLine(to: CGPoint(x: x0, y: h - lift * 0.2))
            path.addLine(to: CGPoint(x: x1, y: h - lift * 0.2))
            path.closeSubpath()
        }
        return path
    }
}

private struct WayRibbonTailShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width * 0.42
        path.move(to: CGPoint(x: rect.midX - w / 2.0, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX + w / 2.0, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX + w / 2.0, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - w * 0.55))
        path.addLine(to: CGPoint(x: rect.midX - w / 2.0, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct WayFlightArcShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.width * 0.2, y: rect.height * 0.58))
        path.addQuadCurve(to: CGPoint(x: rect.width * 0.68, y: rect.height * 0.33),
                          control: CGPoint(x: rect.width * 0.3, y: rect.height * 0.2))
        return path
    }
}

// MARK: - Medal Painted Scene (Split Helpers for Fast Release Compilation)

private struct WayMedalSceneView: View {
    let kind: WayMilestone.Kind
    let tier: Int

    var body: some View {
        Canvas { context, size in
            drawScene(in: context, size: size)
        }
        .overlay {
            if kind == .countries {
                WayFlightArcShape()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [3, 3]))
            }
        }
        .overlay {
            if kind == .countries {
                GeometryReader { geo in
                    Image(systemName: "airplane")
                        .font(.system(size: geo.size.width * 0.14, weight: .bold))
                        .foregroundColor(.white)
                        .rotationEffect(.degrees(-20))
                        .position(x: geo.size.width * 0.74, y: geo.size.height * 0.30)
                        .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                }
            }
        }
    }

    private func drawScene(in context: GraphicsContext, size: CGSize) {
        let s = size.width
        let skyColors = Self.sky(kind, tier: tier)
        context.fill(
            Path(CGRect(origin: .zero, size: size)),
            with: .linearGradient(Gradient(colors: skyColors), startPoint: .zero, endPoint: CGPoint(x: 0, y: s))
        )
        if tier >= 3 && kind != .cities {
            let pts: [(CGFloat, CGFloat)] = [(0.15, 0.14), (0.3, 0.26), (0.48, 0.1), (0.86, 0.3), (0.38, 0.06)]
            for (x, y) in pts {
                context.fill(Path(ellipseIn: CGRect(x: x * s, y: y * s, width: 0.016 * s, height: 0.016 * s)), with: .color(.white.opacity(0.8)))
            }
        }

        switch kind {
        case .distance: drawDistance(in: context, s: s)
        case .countries: drawCountries(in: context, s: s)
        case .provinces: drawProvinces(in: context, s: s)
        case .cities: drawCities(in: context, s: s)
        case .days: drawDays(in: context, s: s)
        }
    }

    private func drawDistance(in context: GraphicsContext, s: CGFloat) {
        context.fill(Path(ellipseIn: CGRect(x: 0.62 * s, y: 0.2 * s, width: 0.18 * s, height: 0.18 * s)), with: .color(.white.opacity(0.9)))
        var far = Path()
        far.move(to: CGPoint(x: 0, y: 0.56 * s))
        far.addQuadCurve(to: CGPoint(x: 0.55 * s, y: 0.52 * s), control: CGPoint(x: 0.25 * s, y: 0.4 * s))
        far.addQuadCurve(to: CGPoint(x: s, y: 0.5 * s), control: CGPoint(x: 0.8 * s, y: 0.42 * s))
        far.addLine(to: CGPoint(x: s, y: s))
        far.addLine(to: CGPoint(x: 0, y: s))
        far.closeSubpath()
        context.fill(far, with: .color(Color(red: 0.45, green: 0.78, blue: 0.55)))

        var near = Path()
        near.move(to: CGPoint(x: 0, y: 0.66 * s))
        near.addQuadCurve(to: CGPoint(x: s, y: 0.62 * s), control: CGPoint(x: 0.5 * s, y: 0.54 * s))
        near.addLine(to: CGPoint(x: s, y: s))
        near.addLine(to: CGPoint(x: 0, y: s))
        near.closeSubpath()
        context.fill(near, with: .color(Color(red: 0.24, green: 0.6, blue: 0.4)))

        var road = Path()
        road.move(to: CGPoint(x: 0.47 * s, y: 0.56 * s))
        road.addLine(to: CGPoint(x: 0.53 * s, y: 0.56 * s))
        road.addQuadCurve(to: CGPoint(x: 0.78 * s, y: s), control: CGPoint(x: 0.5 * s, y: 0.78 * s))
        road.addLine(to: CGPoint(x: 0.22 * s, y: s))
        road.addQuadCurve(to: CGPoint(x: 0.47 * s, y: 0.56 * s), control: CGPoint(x: 0.42 * s, y: 0.78 * s))
        context.fill(road, with: .color(Color(white: 0.28)))

        var line = Path()
        line.move(to: CGPoint(x: 0.5 * s, y: 0.58 * s))
        line.addQuadCurve(to: CGPoint(x: 0.5 * s, y: s), control: CGPoint(x: 0.47 * s, y: 0.8 * s))
        context.stroke(line, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: s * 0.018, dash: [s * 0.04, s * 0.035]))
    }

    private func drawCountries(in context: GraphicsContext, s: CGFloat) {
        let globeRect = CGRect(x: 0.12 * s, y: 0.5 * s, width: 0.76 * s, height: 0.76 * s)
        let globePath = Path(ellipseIn: globeRect)
        context.fill(
            globePath,
            with: .linearGradient(
                Gradient(colors: [Color(red: 0.4, green: 0.75, blue: 1), Color(red: 0.1, green: 0.4, blue: 0.8)]),
                startPoint: CGPoint(x: 0.5 * s, y: 0.5 * s),
                endPoint: CGPoint(x: 0.5 * s, y: s)
            )
        )
        var clipped = context
        clipped.clip(to: globePath)
        var land = Path()
        land.addEllipse(in: CGRect(x: 0.25 * s, y: 0.6 * s, width: 0.22 * s, height: 0.12 * s))
        land.addEllipse(in: CGRect(x: 0.52 * s, y: 0.66 * s, width: 0.20 * s, height: 0.16 * s))
        land.addEllipse(in: CGRect(x: 0.36 * s, y: 0.78 * s, width: 0.14 * s, height: 0.10 * s))
        clipped.fill(land, with: .color(Color(red: 0.4, green: 0.8, blue: 0.5)))
        for i in 1...3 {
            let inset = CGFloat(i) * 0.1
            clipped.stroke(
                Path(ellipseIn: CGRect(x: (0.12 + inset) * s, y: 0.5 * s, width: (0.76 - inset * 2) * s, height: 0.76 * s)),
                with: .color(.white.opacity(0.25)),
                lineWidth: s * 0.008
            )
        }
        clipped.stroke(
            Path(ellipseIn: CGRect(x: 0.12 * s, y: 0.66 * s, width: 0.76 * s, height: 0.14 * s)),
            with: .color(.white.opacity(0.25)),
            lineWidth: s * 0.008
        )
    }

    private func drawProvinces(in context: GraphicsContext, s: CGFloat) {
        context.fill(Path(ellipseIn: CGRect(x: 0.18 * s, y: 0.2 * s, width: 0.16 * s, height: 0.16 * s)), with: .color(.white.opacity(0.85)))
        func drawRange(_ peaks: [(CGFloat, CGFloat)], base: CGFloat, color: Color) {
            var path = Path()
            path.move(to: CGPoint(x: 0, y: base * s))
            for pk in peaks { path.addLine(to: CGPoint(x: pk.0 * s, y: pk.1 * s)) }
            path.addLine(to: CGPoint(x: s, y: base * s))
            path.addLine(to: CGPoint(x: s, y: s))
            path.addLine(to: CGPoint(x: 0, y: s))
            path.closeSubpath()
            context.fill(path, with: .color(color))
        }
        drawRange([(0.2, 0.5), (0.35, 0.58), (0.6, 0.42), (0.85, 0.55)], base: 0.6, color: Color(red: 0.98, green: 0.72, blue: 0.55))
        drawRange([(0.15, 0.62), (0.42, 0.34), (0.58, 0.52), (0.78, 0.46)], base: 0.7, color: Color(red: 0.75, green: 0.35, blue: 0.3))
        var snow = Path()
        snow.move(to: CGPoint(x: 0.42 * s, y: 0.34 * s))
        snow.addLine(to: CGPoint(x: 0.50 * s, y: 0.43 * s))
        snow.addLine(to: CGPoint(x: 0.45 * s, y: 0.41 * s))
        snow.addLine(to: CGPoint(x: 0.41 * s, y: 0.45 * s))
        snow.addLine(to: CGPoint(x: 0.37 * s, y: 0.41 * s))
        snow.addLine(to: CGPoint(x: 0.35 * s, y: 0.42 * s))
        snow.closeSubpath()
        context.fill(snow, with: .color(.white))
        drawRange([(0.3, 0.7), (0.55, 0.78), (0.8, 0.66)], base: 0.82, color: Color(red: 0.45, green: 0.18, blue: 0.25))
    }

    private func drawCities(in context: GraphicsContext, s: CGFloat) {
        let starPts: [(CGFloat, CGFloat)] = [(0.2, 0.2), (0.35, 0.32), (0.55, 0.18), (0.8, 0.36), (0.28, 0.42), (0.7, 0.26)]
        for (x, y) in starPts {
            context.fill(Path(ellipseIn: CGRect(x: x * s, y: y * s, width: 0.02 * s, height: 0.02 * s)), with: .color(.white.opacity(0.85)))
        }
        let moonColor = Color(red: 1, green: 0.92, blue: 0.6)
        context.fill(Path(ellipseIn: CGRect(x: 0.6 * s, y: 0.12 * s, width: 0.2 * s, height: 0.2 * s)), with: .color(moonColor))
        let skyCut = Color(red: 0.18, green: 0.13, blue: 0.43)
        context.fill(Path(ellipseIn: CGRect(x: 0.66 * s, y: 0.09 * s, width: 0.2 * s, height: 0.2 * s)), with: .color(skyCut))

        let buildings: [(CGFloat, CGFloat, CGFloat)] = [
            (0.0, 0.62, 0.16), (0.14, 0.48, 0.14), (0.27, 0.56, 0.12), (0.38, 0.36, 0.13),
            (0.5, 0.52, 0.12), (0.61, 0.42, 0.15), (0.75, 0.58, 0.12), (0.86, 0.5, 0.14)
        ]
        let bColor = Color(red: 0.16, green: 0.12, blue: 0.38)
        let wColor = Color(red: 1, green: 0.85, blue: 0.45).opacity(0.9)
        for (x, top, w) in buildings {
            context.fill(Path(CGRect(x: x * s, y: top * s, width: w * s, height: (1 - top) * s)), with: .color(bColor))
            var row = top + 0.06
            while row < 0.95 {
                var col = x + 0.025
                while col < x + w - 0.03 {
                    if Int((col + row) * 100) % 3 != 0 {
                        context.fill(Path(CGRect(x: col * s, y: row * s, width: 0.025 * s, height: 0.03 * s)), with: .color(wColor))
                    }
                    col += 0.045
                }
                row += 0.065
            }
        }
        var spire = Path()
        spire.move(to: CGPoint(x: 0.445 * s, y: 0.36 * s))
        spire.addLine(to: CGPoint(x: 0.445 * s, y: 0.24 * s))
        context.stroke(spire, with: .color(bColor), lineWidth: s * 0.015)
    }

    private func drawDays(in context: GraphicsContext, s: CGFloat) {
        let center = CGPoint(x: 0.5 * s, y: 0.62 * s)
        for i in 0..<12 {
            let angle = Double(i) / 12.0 * Double.pi * 2.0
            var ray = Path()
            ray.move(to: center)
            ray.addLine(to: CGPoint(x: center.x + CGFloat(cos(angle - 0.08)) * s, y: center.y + CGFloat(sin(angle - 0.08)) * s))
            ray.addLine(to: CGPoint(x: center.x + CGFloat(cos(angle + 0.08)) * s, y: center.y + CGFloat(sin(angle + 0.08)) * s))
            ray.closeSubpath()
            context.fill(ray, with: .color(.white.opacity(0.14)))
        }
        context.fill(
            Path(ellipseIn: CGRect(x: 0.27 * s, y: 0.39 * s, width: 0.46 * s, height: 0.46 * s)),
            with: .linearGradient(
                Gradient(colors: [Color(red: 1, green: 0.95, blue: 0.6), Color(red: 1, green: 0.65, blue: 0.3)]),
                startPoint: CGPoint(x: 0.5 * s, y: 0.39 * s),
                endPoint: CGPoint(x: 0.5 * s, y: 0.75 * s)
            )
        )
        context.fill(
            Path(CGRect(x: 0, y: 0.64 * s, width: s, height: 0.36 * s)),
            with: .linearGradient(
                Gradient(colors: [Color(red: 0.1, green: 0.55, blue: 0.62), Color(red: 0.03, green: 0.32, blue: 0.42)]),
                startPoint: CGPoint(x: 0, y: 0.64 * s),
                endPoint: CGPoint(x: 0, y: s)
            )
        )
        let reflections: [(CGFloat, CGFloat)] = [(0.69, 0.40), (0.75, 0.28), (0.81, 0.18)]
        for (y, w) in reflections {
            context.fill(
                Path(roundedRect: CGRect(x: (0.5 - w / 2.0) * s, y: y * s, width: w * s, height: 0.018 * s), cornerRadius: s * 0.01),
                with: .color(Color(red: 1, green: 0.85, blue: 0.5).opacity(0.7))
            )
        }
    }

    static func sky(_ kind: WayMilestone.Kind, tier: Int) -> [Color] {
        if kind != .cities {
            switch tier {
            case 1: return [Color(red: 0.25, green: 0.6, blue: 1), Color(red: 0.6, green: 0.85, blue: 1)]
            case 2: return [Color(red: 1, green: 0.55, blue: 0.35), Color(red: 1, green: 0.85, blue: 0.5)]
            case 3...: return [Color(red: 0.2, green: 0.15, blue: 0.45), Color(red: 0.9, green: 0.45, blue: 0.5)]
            default: break
            }
        }
        switch kind {
        case .distance: return [Color(red: 0.45, green: 0.75, blue: 1), Color(red: 0.75, green: 0.9, blue: 1)]
        case .countries: return [Color(red: 1, green: 0.55, blue: 0.5), Color(red: 1, green: 0.8, blue: 0.65)]
        case .provinces: return [Color(red: 1, green: 0.62, blue: 0.3), Color(red: 1, green: 0.85, blue: 0.55)]
        case .cities: return [Color(red: 0.12, green: 0.08, blue: 0.32), Color(red: 0.42, green: 0.32, blue: 0.85)]
        case .days: return [Color(red: 0.2, green: 0.7, blue: 0.75), Color(red: 1, green: 0.78, blue: 0.55)]
        }
    }

    nonisolated static func uiSky(_ kind: WayMilestone.Kind, tier: Int) -> (UIColor, UIColor) {
        if kind != .cities {
            switch tier {
            case 1: return (UIColor(red: 0.25, green: 0.60, blue: 1.0, alpha: 1), UIColor(red: 0.60, green: 0.85, blue: 1.0, alpha: 1))
            case 2: return (UIColor(red: 1.0, green: 0.55, blue: 0.35, alpha: 1), UIColor(red: 1.0, green: 0.85, blue: 0.50, alpha: 1))
            case 3...: return (UIColor(red: 0.20, green: 0.15, blue: 0.45, alpha: 1), UIColor(red: 0.90, green: 0.45, blue: 0.50, alpha: 1))
            default: break
            }
        }
        switch kind {
        case .distance: return (UIColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 1), UIColor(red: 0.75, green: 0.90, blue: 1.0, alpha: 1))
        case .countries: return (UIColor(red: 1.0, green: 0.55, blue: 0.50, alpha: 1), UIColor(red: 1.0, green: 0.80, blue: 0.65, alpha: 1))
        case .provinces: return (UIColor(red: 1.0, green: 0.62, blue: 0.30, alpha: 1), UIColor(red: 1.0, green: 0.85, blue: 0.55, alpha: 1))
        case .cities: return (UIColor(red: 0.12, green: 0.08, blue: 0.32, alpha: 1), UIColor(red: 0.42, green: 0.32, blue: 0.85, alpha: 1))
        case .days: return (UIColor(red: 0.20, green: 0.70, blue: 0.75, alpha: 1), UIColor(red: 1.0, green: 0.78, blue: 0.55, alpha: 1))
        }
    }
}

// MARK: - 1:1 Original MilestonesView (Pre-grouped & GPU-Rasterized)

private struct PreparedMedalSelection: Identifiable {
    let status: WayMilestoneProgress.Status
    let scene: SCNScene
    let medalRoot: SCNNode
    var id: String { status.id }
}

struct WayMilestonesDetailView: View {
    /// ⚠️ 必须是 @State 冻结快照，不能是 `let progress`。
    ///
    /// 18:32 那次 SIGTRAP 的面包屑里，最新一条是 `milestone.build` —— 说明**滚动途中**
    /// 统计页又重算了一遍（引擎在跑 → `statsSignature` 变 → `.task(id:)` 重跑 → build）。
    /// 于是父视图 body 重求值，把**已经推入导航栈**的本页整个重建：
    /// `appeared` / `selected` 全部重置为初值，`withAnimation` 重新触发，
    /// hero 徽章的 `scaleEffect`/`opacity` 在 LazyVGrid 正在回收格子时跳变 → 主队列更新事务里陷阱。
    /// 冻结成 @State 后，父视图再变也只是传参，本页内容不受影响。
    @State private var progress: WayMilestoneProgress
    @State private var selected: PreparedMedalSelection?
    @State private var isPreparingMedal = false
    @State private var appeared = false

    private var earnedCount: Int { progress.all.filter(\.isReached).count }

    private var lead: WayMilestoneProgress.Status? {
        if let latest = progress.reached.first {
            return progress.all.first { $0.id == latest.id }
        }
        return progress.all.filter(\.isNext).max { $0.fraction < $1.fraction }
    }

    private var itemsByKind: [WayMilestone.Kind: [WayMilestoneProgress.Status]] {
        Dictionary(grouping: progress.all, by: { $0.milestone.kind })
    }

    init(progress: WayMilestoneProgress) {
        _progress = State(initialValue: progress)
    }

    private func openMedal(_ status: WayMilestoneProgress.Status) {
        guard !isPreparingMedal else { return }
        isPreparingMedal = true
        Haptics.selection()
        CrashBlackbox.shared.crumb("openMedal \(status.id) fin=\(status.current.isFinite)")
        Task { @MainActor in
            let built = await Medal3DViewPool.shared.obtainPreparedScene(for: status)
            isPreparingMedal = false
            selected = PreparedMedalSelection(status: status, scene: built.scene, medalRoot: built.medalRoot)
        }
    }
    var body: some View {
        ScrollView {
            // ⚠️ 刻意用**非惰性** VStack（原来是 LazyVStack）。
            // 里程碑总共只有 23 枚徽章（6+5+4+4+4），惰性容器在这里不省任何东西，
            // 却引入了「滑到底再往回滑时离屏格子被销毁重建」这条路径 —— 前三轮修复
            // （奖牌 continuation、格子 .task 取消闸、父视图重建）**全部**发生在这条路径上，
            // 且三次 SIGTRAP 的栈帧 2-20 偏移逐一相同，说明是同一个确定性陷阱。
            // 与其继续逐个堵竞态，不如把整类「视图已销毁仍有异步写回」的可能性直接消掉。
            VStack(alignment: .leading, spacing: 30) {
                heroSection
                ForEach(WayMilestone.Kind.allCases, id: \.self) { kind in
                    categorySection(kind)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("里程碑")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        #if DEBUG
        .debugPerfTrackPage("里程碑")
        #endif
        // 崩溃黑匣子的子页面记录不受 DEBUG 限制：正式包崩溃时同样需要知道
        // 到底是「统计首页」还是「统计>里程碑」出的事（15:57 那次 SIGTRAP 就卡在这里定位不了）。
        .onAppear { CrashBlackbox.shared.setCurrentSubpage("里程碑") }
        .onDisappear { CrashBlackbox.shared.setCurrentSubpage(nil) }
        .sheet(item: $selected) { item in
            WayMilestoneDetailSheet(status: item.status, prebuiltScene: item.scene, prebuiltRoot: item.medalRoot)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .onAppear {
            guard !appeared else { return }
            withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) {
                appeared = true
            }
            // 徽章位图（82pt 网格 + 128pt 主奖牌）全部丢到后台烘，避免首屏在主线程同步渲染十几枚 3x 位图。
            // 预热队列已改为串行 + 并发上限 2，不会再瞬间拉起十几条线程把内存顶爆。
            let requests: [(milestone: WayMilestone, isReached: Bool, progress: Double)] = progress.all.map {
                ($0.milestone, $0.isReached, $0.isNext ? $0.fraction : 0)
            }
            WayMilestoneBadgeImageCache.shared.prewarm(requests: requests, size: 82)
            if let lead {
                WayMilestoneBadgeImageCache.shared.prewarm(
                    requests: [(lead.milestone, lead.isReached, lead.fraction)],
                    size: 128
                )
            }
            // 进入里程碑页后在空闲时预热 Metal/SceneKit 渲染管线（用真实奖牌场景强制离屏渲染一帧），点开即秒出真 3D。
            // 统计页算完里程碑后已经预热过一次，这里只是兜底；已预热过会直接 return。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                await Medal3DViewPool.shared.warmUp(with: lead)
            }
        }
    }

    private var heroSection: some View {
        VStack(spacing: 14) {
            if let lead {
                Button { openMedal(lead) } label: {
                    ZStack {
                        WayHeroGlow(color: lead.milestone.kind.colors[0], isLit: lead.isReached)
                            .frame(width: 260, height: 260)
                        WayMilestoneBadge(
                            milestone: lead.milestone,
                            isReached: lead.isReached,
                            progress: lead.fraction,
                            size: 128,
                            shimmers: lead.isReached
                        )
                        .scaleEffect(appeared ? 1 : 0.82)
                        .opacity(appeared ? 1 : 0)
                    }
                    .frame(height: 190)
                }
                .buttonStyle(PressableStyle())

                VStack(spacing: 4) {
                    Text(lead.isReached ? "最近获得" : "第一枚奖章就在前面")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                    Text(lead.milestone.title)
                        .font(.title3.bold())
                    if let date = lead.date {
                        Text(WayMilestoneFormatters.string(from: date))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        Text(lead.remaining)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(earnedCount)")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                Text("/ \(progress.all.count) 枚")
                    .font(.headline)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 4)

            HStack(spacing: 3) {
                ForEach(progress.all) { item in
                    Capsule()
                        .fill(
                            item.isReached
                            ? AnyShapeStyle(LinearGradient(colors: item.milestone.kind.colors, startPoint: .top, endPoint: .bottom))
                            : AnyShapeStyle(Color.secondary.opacity(0.16))
                        )
                        .frame(height: 6)
                }
            }
            .frame(maxWidth: 300)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func categorySection(_ kind: WayMilestone.Kind) -> some View {
        let items = itemsByKind[kind] ?? []
        let reachedInKind = items.filter(\.isReached).count
        let currentVal = items.first?.current ?? 0

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: kind.symbol)
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(LinearGradient(colors: kind.colors, startPoint: .top, endPoint: .bottom)))

                VStack(alignment: .leading, spacing: 1) {
                    Text(kind.title).font(.title3.bold())
                    Text(soFarText(kind, current: currentVal))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Text("\(reachedInKind) / \(items.count)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }

            // ⚠️ 同上：非惰性网格。LazyVGrid 是「滑到底再往回滑必崩」的直接载体
            // （回收离屏格子 → 取消 .task → continuation 仍 resume → 往已销毁视图写 @State）。
            // 23 枚徽章全部铺开毫无压力，换来的是整类竞态不复存在。
            Grid(alignment: .top, horizontalSpacing: 12, verticalSpacing: 22) {
                ForEach(Array(rowsOfThree(items).enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(row) { item in
                            Button { openMedal(item) } label: {
                        VStack(spacing: 4) {
                            WayMilestoneBadge(
                                milestone: item.milestone,
                                isReached: item.isReached,
                                progress: item.isNext ? item.fraction : 0,
                                size: 82
                            )
                            .opacity(item.isReached || item.isNext ? 1 : 0.55)
                            .padding(.bottom, 4)

                            Text(item.milestone.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(item.isReached ? .primary : .secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)

                            if let date = item.date {
                                Text(WayMilestoneFormatters.string(from: date))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(Color(.tertiaryLabel))
                                    .lineLimit(1)
                            } else {
                                Text(item.remaining)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(item.isNext ? item.milestone.kind.colors[1] : Color(.tertiaryLabel))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                    .buttonStyle(PressableStyle())
                        }
                    }
                }
            }
        }
        // ⚠️ 面包屑必须挂在 onAppear 上，不能写在返回 some View 的函数体里：
        // 那是 body 求值期的副作用，SwiftUI 会重复求值（上一份报告里每个 section 都出现两次就是证据），
        // 既污染环形缓冲，又让「崩在哪个分类」这条线索失真。
        .onAppear {
            CrashBlackbox.shared.crumb("section \(kind.rawValue) n=\(items.count) cur=\(currentVal.isFinite ? "ok" : "BAD")")
        }
    }

    /// 把一组徽章按每行 3 枚切成行，供非惰性 `Grid` 使用。
    /// 行本身用下标当身份（`Status` 只保证 `Identifiable`，不是 `Hashable`，不能用 `\.self`）。
    private func rowsOfThree(_ items: [WayMilestoneProgress.Status]) -> [[WayMilestoneProgress.Status]] {
        stride(from: 0, to: items.count, by: 3).map { start in
            Array(items[start..<min(start + 3, items.count)])
        }
    }

    private func soFarText(_ kind: WayMilestone.Kind, current: Double) -> String {
        let num = WayMilestoneFormatters.decimalString(SafeNumber.int(current))
        switch kind {
        case .distance: return "已走 \(num) 公里，不含飞行"
        case .countries: return "已去过 \(num) 个国家和地区"
        case .provinces: return "已点亮 \(num) 个省份"
        case .cities: return "已去过 \(num) 座城市"
        case .days: return "已记录 \(num) 天"
        }
    }
}

private struct WayHeroGlow: View {
    let color: Color
    let isLit: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [color.opacity(isLit ? 0.40 : 0.14), color.opacity(0)], center: .center, startRadius: 10, endRadius: 130))
            if isLit {
                WayRaysShape(count: 14)
                    .fill(RadialGradient(colors: [color.opacity(0.24), color.opacity(0)], center: .center, startRadius: 30, endRadius: 130))
            }
        }
        .allowsHitTesting(false)
        // ⚠️ 这里原本有 `.animation(.linear(duration: 60).repeatForever(autoreverses: false), value: turn)`。
        // 一个 60 秒的无限循环动画会让 SwiftUI 在**整个页面存续期间**每帧都提交一次渲染事务，
        // 滑动列表时主线程被它持续占用，是「滑着滑着就卡住」的主要推手之一。
        // 光晕是纯装饰，静止完全看不出来，直接去掉。
    }
}

private struct WayRaysShape: Shape {
    let count: Int

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2.0
        var path = Path()
        for idx in 0..<count {
            let angle = Double(idx) / Double(count) * 2.0 * Double.pi
            let half = Double.pi / Double(count) * 0.35
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + radius * CGFloat(cos(angle - half)), y: center.y + radius * CGFloat(sin(angle - half))))
            path.addLine(to: CGPoint(x: center.x + radius * CGFloat(cos(angle + half)), y: center.y + radius * CGFloat(sin(angle + half))))
            path.closeSubpath()
        }
        return path
    }
}

// MARK: - iOS 16 Half-Sheet Detent Enforcer (Prevents Occasional Full-Screen Sheet Bug)

/// 真正的毛玻璃背景。iOS 16.0/16.1 没有 `.presentationBackground`，SwiftUI 的 `.thinMaterial`
/// 在 sheet 里经常被系统实色底盖住看不出来，所以直接塞一个 `UIVisualEffectView`。
private struct WayFrostedSheetBackground: UIViewRepresentable {
    var style: UIBlurEffect.Style = .systemThinMaterial

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        if context.coordinator.style != style {
            context.coordinator.style = style
            uiView.effect = UIBlurEffect(style: style)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(style: style) }

    final class Coordinator {
        var style: UIBlurEffect.Style
        init(style: UIBlurEffect.Style) { self.style = style }
    }
}

private struct WaySheetMediumEnforcer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EnforcerVC {
        EnforcerVC()
    }

    func updateUIViewController(_ uiViewController: EnforcerVC, context: Context) {
        uiViewController.enforceMediumDetent()
    }

    final class EnforcerVC: UIViewController {
        private var hasConfiguredSheet = false

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enforceMediumDetent()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            enforceMediumDetent()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enforceMediumDetent()
        }

        func enforceMediumDetent() {
            var current: UIViewController? = self
            while let vc = current {
                // 背景要每次布局都清：sheet 容器在转场和旋转时会重建实色底，
                // 只在首次清一次的话毛玻璃会时有时无。
                vc.view.backgroundColor = .clear
                if let sheet = vc.sheetPresentationController {
                    if sheet.selectedDetentIdentifier != .medium {
                        sheet.detents = [.medium()]
                        sheet.selectedDetentIdentifier = .medium
                    }
                    if !hasConfiguredSheet {
                        hasConfiguredSheet = true
                        if !sheet.prefersGrabberVisible {
                            sheet.prefersGrabberVisible = true
                        }
                        if sheet.prefersScrollingExpandsWhenScrolledToEdge {
                            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
                        }
                    }
                    // iOS 16.0/16.1 没有 .presentationBackground，只能手动清空 sheet 容器实色背景，
                    // 让自己的 UIVisualEffectView 能透出下方页面
                    sheet.presentedView?.backgroundColor = .clear
                    sheet.presentedViewController.view.backgroundColor = .clear
                    break
                }
                current = vc.parent
            }
        }
    }
}

// MARK: - Hardware-Accelerated 3D PBR Metallic Medal (SceneKit)

private final class MedalTexturePack: NSObject {
    let diffuse: UIImage
    let metalness: UIImage
    let roughness: UIImage
    let back: UIImage

    init(diffuse: UIImage, metalness: UIImage, roughness: UIImage, back: UIImage) {
        self.diffuse = diffuse
        self.metalness = metalness
        self.roughness = roughness
        self.back = back
    }
}

/// 复用单个已预热的 SCNView，避免每次弹窗都销毁/重建 Metal 上下文并同步编译 PBR 着色器
///
/// ⚠️ 2026-12-10 主线程死锁修复：
/// 旧实现在 `obtainView()` 里**无条件** `removeFromSuperview()` + 摘掉全部手势，
/// 而 `prepareScene()` 也走 `obtainView()`。于是「弹窗正开着奖牌（view.isPlaying = true，
/// SceneKit 渲染线程在跑）」的同时，只要后台再触发一次 prepare，就会把**正在展示的那个
/// SCNView** 从视图树里硬摘下来并塞进另一个 scene。SceneKit 的渲染线程与主线程互相等锁，
/// 主线程永久卡死 —— 表现就是「滑动里程碑页时整个 App 冻住，连性能面板的 CPU 数字都不再刷新」。
///
/// 现在拆成两个互不干扰的视图：
/// - `displayView`：只给弹窗显示用，只在真正需要时才被取出，且**绝不在有 superview 时被抢**；
/// - `prepareView`：永不加入视图树、永不 `isPlaying`，只用来做 `prepare` 与离屏首帧编译。
@MainActor
final class Medal3DViewPool {
    static let shared = Medal3DViewPool()

    private var displayView: SCNView?
    /// 被替换下来但可能仍在视图树里的旧显示视图（等 SwiftUI 回收），purge 时统一清空。
    private var retiredViews: [SCNView] = []
    /// 专用于 prepare / 离屏预热。**永不 addSubview、永不 isPlaying**，因此不会与展示中的视图抢 Metal 资源。
    private var prepareView: SCNView?
    private var didWarmUp = false
    private var sceneCache: [String: (scene: SCNScene, medalRoot: SCNNode)] = [:]
    private var sceneCacheOrder: [String] = []

    private func makeView() -> SCNView {
        let view = SCNView(frame: CGRect(x: 0, y: 0, width: 230, height: 230))
        view.backgroundColor = .clear
        view.isOpaque = false
        view.antialiasingMode = .none
        view.preferredFramesPerSecond = 60
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        return view
    }

    /// 弹窗取显示视图。
    /// 若上一个弹窗的视图还没被 SwiftUI 回收（仍有 superview），**直接新建一个**，绝不硬摘 ——
    /// 硬摘会让 SceneKit 渲染线程与主线程互等，正是主线程死锁的来源。
    func obtainView() -> SCNView {
        if let existing = displayView, existing.superview == nil {
            return existing
        }
        let view = makeView()
        // ⚠️ 上一版这里直接覆盖 displayView，会让仍在视图树里的旧视图变成孤儿：
        // 内存告警时 purge() 拿不到它，它持有的 scene 与 GPU 资源永远不释放。
        // 现在把被替换下来的旧视图挂进 retired，purge() 时一并清空。
        if let old = displayView, old !== view {
            retiredViews.append(old)
            if retiredViews.count > 3 { retiredViews.removeFirst() }
        }
        displayView = view
        return view
    }

    /// 预热专用视图：与展示视图彻底隔离。
    ///
    /// ⚠️ 2026-12-10 二次修复：这个视图原先被 `warmUp()`（会 `scene = ...; snapshot(); scene = nil`）
    /// 和 `prepareScene()`（会 `view.prepare([scene])`）**共用**。两者内部都有 `await` 挂起点，
    /// 挂起期间另一个调用就能进来操作同一个 SCNView —— 一次在 prepare、另一次在换 scene 并强制快照，
    /// SceneKit 内部状态被并发改写。日志里「奖牌3D准备」每 2.5 秒触发一次时尤其危险。
    /// 现在所有对 prepareView 的使用都串行排在 `prepareChain` 上，互不交叠。
    private func obtainPrepareView() -> SCNView {
        if let existing = prepareView { return existing }
        let view = makeView()
        view.isPlaying = false
        prepareView = view
        return view
    }

    /// 串行化对 `prepareView` 的所有操作。`@MainActor` 只保证「同一时刻只有一个任务在跑」，
    /// **不保证一个 async 调用从头到尾不被打断** —— 中间任何 `await` 都会让出主线程。
    /// 这里用任务链把「取视图 → prepare → 换 scene → 快照」整段锁成原子段。
    private var prepareChain: Task<Void, Never>?

    private func runSerially(_ op: @escaping @MainActor () async -> Void) async {
        let previous = prepareChain
        let task = Task { @MainActor in
            await previous?.value
            await op()
        }
        prepareChain = task
        await task.value
    }

    /// 预热 Metal/SceneKit 渲染管线。
    /// 之前只用一个最小 PBR 球预热是不够的：真实奖牌用的是 `SCNShape` 挤出 + 倒角 + 贴图 + 环境光照，
    /// 着色器变体、几何体上传、纹理上传都跟球不一样，第一次真正 draw 时仍然要现编译，这就是「第一开卡一下」。
    /// 这里直接拿一枚真实奖牌场景 prepare 之后**强制离屏渲染一帧**，把编译/上传全部前置到空闲期。
    @MainActor
    func warmUp(with status: WayMilestoneProgress.Status?) async {
        guard !didWarmUp else { return }
        didWarmUp = true
        let t0 = CFAbsoluteTimeGetCurrent()
        CrashBlackbox.shared.crumb("warmUp.begin \(status?.id ?? "nil")")

        // 整段「建场景 → prepare → 换 scene → 强制首帧」串行化：
        // 中间有多个 await 挂起点，不串行就会与 obtainPreparedScene 交叠操作同一个 prepareView。
        await runSerially { [self] in
            // 预热视图与展示视图隔离：这里拿到的 view 永不 addSubview、永不 isPlaying，
            // 所以即使此刻用户正开着某个奖牌弹窗，也不会去动它（旧的强抢逻辑就是死锁来源）。
            let view = self.obtainPrepareView()
            guard let status else {
                // 拿不到任何里程碑状态时退回最小场景，至少把基础管线编译掉
                let dummy = SCNScene()
                let mat = SCNMaterial()
                mat.lightingModel = .physicallyBased
                mat.metalness.contents = 0.9
                mat.roughness.contents = 0.2
                let geo = SCNSphere(radius: 0.1)
                geo.materials = [mat]
                dummy.rootNode.addChildNode(SCNNode(geometry: geo))
                view.prepare([dummy], completionHandler: nil)
                return
            }

            let built = await Task.detached(priority: .utility) {
                WayMedal3DSceneView.buildSceneOffMain(for: status)
            }.value
            let tBuild = CFAbsoluteTimeGetCurrent()
            await self.prepareScene(built.scene)
            let tPrepare = CFAbsoluteTimeGetCurrent()
            // prepare 只做资源准备，着色器真正编译发生在首次 draw —— 强制渲染一帧把这一步也吃掉
            view.scene = built.scene
            _ = view.snapshot()
            view.scene = nil
            self.store(built, for: status)
            let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            // 强制离屏渲染那一帧在主线程同步做着色器编译，是这里唯一会阻塞主线程的一步
            wtPerfLog(
                "奖牌3D预热",
                String(format: "共%.0fms · 建场景%.0fms · prepare%.0fms · 强制首帧(主线程)%.0fms",
                       totalMs, (tBuild - t0) * 1000, (tPrepare - tBuild) * 1000,
                       (CFAbsoluteTimeGetCurrent() - tPrepare) * 1000)
            )
        }
    }

    private final class PrepareOnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    func prepareScene(_ scene: SCNScene) async {
        // ⚠️ 必须用预热专用视图。旧代码走 obtainView()，会把正在展示的 SCNView 硬摘下来重新 prepare，
        // 渲染线程与主线程互等 → 主线程死锁。
        let view = obtainPrepareView()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let flag = PrepareOnceFlag()
            view.prepare([scene]) { _ in
                if flag.claim() { cont.resume() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                if flag.claim() { cont.resume() }
            }
        }
    }

    /// 每个 SCNScene 都带全套 PBR 材质与几何体，缓存太多枚会明显抬高常驻内存。
    /// 降到 3 枚：里程碑页来回滑动时不再累积 GPU 资源，是「滑动中闪退」的主要来源。
    private func store(_ built: (scene: SCNScene, medalRoot: SCNNode), for status: WayMilestoneProgress.Status) {
        let cacheKey = "\(status.id)-\(status.isReached)"
        if sceneCache[cacheKey] != nil {
            sceneCacheOrder.removeAll { $0 == cacheKey }
        } else if sceneCacheOrder.count >= 3, let oldest = sceneCacheOrder.first {
            sceneCacheOrder.removeFirst()
            sceneCache.removeValue(forKey: oldest)
        }
        sceneCache[cacheKey] = built
        sceneCacheOrder.append(cacheKey)
    }

    /// 内存告警时整体丢弃 3D 缓存，把 GPU 资源还给系统。
    /// ⚠️ 上一版这里无条件 `displayView?.scene = nil` —— 若此刻奖牌弹窗正开着，
    /// 会把**用户正在看的奖牌**直接清成空白。改为只清不在视图树里的视图。
    func purge() {
        prepareView?.scene = nil
        if displayView?.superview == nil { displayView?.scene = nil }
        for view in retiredViews where view.superview == nil { view.scene = nil }
        retiredViews.removeAll { $0.superview == nil }
        sceneCache.removeAll()
        sceneCacheOrder.removeAll()
        WayMedal3DSceneView.purgeTextures()
    }

    /// 后台预构建并提前上传 GPU 材质，同时缓存最近查看过的 3D 奖牌场景，确保弹窗首帧即为满帧真 3D
    func obtainPreparedScene(for status: WayMilestoneProgress.Status) async -> (scene: SCNScene, medalRoot: SCNNode) {
        let cacheKey = "\(status.id)-\(status.isReached)"
        if let cached = sceneCache[cacheKey] {
            cached.medalRoot.removeAllActions()
            cached.medalRoot.eulerAngles = SCNVector3(0.04, 0, 0)
            return cached
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        CrashBlackbox.shared.crumb("prepare.begin \(status.id)")
        let built = await Task.detached(priority: .userInitiated) {
            WayMedal3DSceneView.buildSceneOffMain(for: status)
        }.value
        let tBuild = CFAbsoluteTimeGetCurrent()
        // ⚠️ prepare 必须串行：它与 warmUp 共用同一个 prepareView，
        // 而 warmUp 会「换 scene + 强制快照」。并发交叠会让 SceneKit 内部状态被同时改写。
        await runSerially { [self] in
            await self.prepareScene(built.scene)
        }
        store(built, for: status)
        wtPerfLog(
            "奖牌3D准备",
            String(format: "共%.0fms · 建场景%.0fms · prepare%.0fms",
                   (CFAbsoluteTimeGetCurrent() - t0) * 1000,
                   (tBuild - t0) * 1000,
                   (CFAbsoluteTimeGetCurrent() - tBuild) * 1000)
        )
        return built
    }
}

private struct WayMedal3DSceneView: UIViewRepresentable {
    let status: WayMilestoneProgress.Status
    let prebuiltScene: SCNScene
    let prebuiltRoot: SCNNode

    private nonisolated(unsafe) static let textureCache: NSCache<NSString, MedalTexturePack> = {
        let c = NSCache<NSString, MedalTexturePack>()
        c.countLimit = 24
        return c
    }()

    /// 内存告警时清空 384px×4 的 PBR 纹理包（每枚约 2.4MB 位图 + GPU 副本）。
    static func purgeTextures() {
        textureCache.removeAllObjects()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SCNView {
        // ⚠️ 不能再摘手势/摘 superview：视图池已保证只在「无 superview」时才复用，
        // 剩下的手势由 dismantleUIView 负责清理。旧代码在这里二次摘手势，
        // 与正在渲染的 SceneKit 线程竞争，是主线程死锁的另一半。
        let view = Medal3DViewPool.shared.obtainView()
        view.scene = prebuiltScene
        view.isPlaying = true
        context.coordinator.medalRoot = prebuiltRoot
        context.coordinator.currentMedalID = status.id
        context.coordinator.playEntranceSpin()

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        view.addGestureRecognizer(pan)

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        context.coordinator.attachedGestures = [pan, doubleTap]

        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        guard context.coordinator.currentMedalID != status.id else { return }
        uiView.scene = prebuiltScene
        context.coordinator.medalRoot = prebuiltRoot
        context.coordinator.currentMedalID = status.id
        context.coordinator.playEntranceSpin()
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        uiView.isPlaying = false
        uiView.scene = nil
        for gesture in coordinator.attachedGestures {
            uiView.removeGestureRecognizer(gesture)
        }
        coordinator.attachedGestures.removeAll()
        coordinator.medalRoot = nil
    }

    // MARK: - Coordinator (60fps Gesture + Inertia + Snap)

    final class Coordinator: NSObject {
        weak var medalRoot: SCNNode?
        var currentMedalID: String = ""
        var attachedGestures: [UIGestureRecognizer] = []
        private var baseYaw: Float = 0
        private var basePitch: Float = 0

        func playEntranceSpin() {
            guard let node = medalRoot else { return }
            node.removeAllActions()
            baseYaw = 0
            basePitch = 0
            node.eulerAngles = SCNVector3(0.06, -0.48, 0)
            let spin = SCNAction.rotateTo(x: 0.04, y: 0, z: 0, duration: 0.65, usesShortestUnitArc: true)
            spin.timingMode = .easeOut
            node.runAction(spin)
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let node = medalRoot else { return }
            let translation = gesture.translation(in: gesture.view)
            switch gesture.state {
            case .began:
                node.removeAllActions()
                baseYaw = node.eulerAngles.y
                basePitch = node.eulerAngles.x
            case .changed:
                let yaw = baseYaw + Float(translation.x) * 0.015
                let rawPitch = basePitch + Float(translation.y) * 0.010
                let clampedPitch = max(-0.55, min(0.55, rawPitch))
                node.eulerAngles = SCNVector3(clampedPitch, yaw, 0)
            case .ended, .cancelled:
                let velocity = gesture.velocity(in: gesture.view)
                let projectedYaw = node.eulerAngles.y + Float(velocity.x) * 0.00035
                // Snap cleanly to front (0) or engraved back (pi) so user can inspect both sides
                let halfTurn = Float.pi
                let snappedYaw = (projectedYaw / halfTurn).rounded() * halfTurn
                let snap = SCNAction.rotateTo(x: 0.04, y: CGFloat(snappedYaw), z: 0, duration: 0.48, usesShortestUnitArc: false)
                snap.timingMode = .easeOut
                node.runAction(snap)
            default:
                break
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let node = medalRoot else { return }
            node.removeAllActions()
            let targetY = CGFloat(node.eulerAngles.y) + .pi * 2
            let spin = SCNAction.rotateTo(x: 0.04, y: targetY, z: 0, duration: 0.9, usesShortestUnitArc: false)
            spin.timingMode = .easeInEaseOut
            node.runAction(spin)
        }
    }

    // MARK: - Scene Construction

    private nonisolated static let sharedStudioEnv: UIImage = makeStudioEnvironmentMap()

    nonisolated static func buildSceneOffMain(for status: WayMilestoneProgress.Status) -> (scene: SCNScene, medalRoot: SCNNode) {
        let scene = SCNScene()
        scene.background.contents = UIColor.clear
        scene.lightingEnvironment.contents = sharedStudioEnv
        scene.lightingEnvironment.intensity = status.isReached ? 1.75 : 1.15

        // Camera
        let cameraNode = SCNNode()
        let camera = SCNCamera()
        camera.fieldOfView = 34
        camera.zNear = 0.1
        camera.zFar = 20
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, -0.06, 4.35)
        scene.rootNode.addChildNode(cameraNode)

        // Studio Key Light (warm crisp specular)
        let keyLight = SCNLight()
        keyLight.type = .directional
        keyLight.intensity = status.isReached ? 1150 : 700
        keyLight.color = UIColor(red: 1.0, green: 0.98, blue: 0.94, alpha: 1)
        let keyNode = SCNNode()
        keyNode.light = keyLight
        keyNode.eulerAngles = SCNVector3(-0.55, 0.45, 0)
        scene.rootNode.addChildNode(keyNode)

        // Cool Rim / Fill Light (highlights beveled edge when turning)
        let rimLight = SCNLight()
        rimLight.type = .directional
        rimLight.intensity = 650
        rimLight.color = UIColor(red: 0.85, green: 0.93, blue: 1.0, alpha: 1)
        let rimNode = SCNNode()
        rimNode.light = rimLight
        rimNode.eulerAngles = SCNVector3(0.35, -2.3, 0)
        scene.rootNode.addChildNode(rimNode)

        // Root pivot node for the 3D medal
        let medalRoot = SCNNode()
        medalRoot.position = SCNVector3(0, status.isReached ? 0.08 : 0.0, 0)
        scene.rootNode.addChildNode(medalRoot)

        let metalPalette = status.milestone.uiMetal
        let depth: CGFloat = 0.16
        let halfDepth = Float(depth / 2.0)

        // 1. Solid Extruded 20-Scallop Rosette Body with Beveled Chamfers
        let rosettePath = makeRosetteBezierPath(radius: 1.0, points: 20, depthRatio: 0.042)
        let bodyGeo = SCNShape(path: rosettePath, extrusionDepth: depth)
        bodyGeo.chamferRadius = 0.032
        bodyGeo.chamferMode = .both

        let metalMat = SCNMaterial()
        metalMat.lightingModel = .physicallyBased
        if status.isReached {
            metalMat.diffuse.contents = metalPalette.mid
            metalMat.metalness.contents = 0.94
            metalMat.roughness.contents = 0.20
        } else {
            metalMat.diffuse.contents = UIColor(white: 0.68, alpha: 1)
            metalMat.metalness.contents = 0.45
            metalMat.roughness.contents = 0.55
        }

        let rimEdgeMat = SCNMaterial()
        rimEdgeMat.lightingModel = .physicallyBased
        if status.isReached {
            rimEdgeMat.diffuse.contents = metalPalette.dark
            rimEdgeMat.metalness.contents = 0.96
            rimEdgeMat.roughness.contents = 0.26
        } else {
            rimEdgeMat.diffuse.contents = UIColor(white: 0.56, alpha: 1)
            rimEdgeMat.metalness.contents = 0.40
            rimEdgeMat.roughness.contents = 0.60
        }
        bodyGeo.materials = [metalMat, metalMat, rimEdgeMat, metalMat, metalMat]

        let bodyNode = SCNNode(geometry: bodyGeo)
        medalRoot.addChildNode(bodyNode)

        // 2. Raised 3D Metallic Inner Bezel Rings (front & back physical relief)
        let bezelGeo = SCNTorus(ringRadius: 0.745, pipeRadius: 0.026)
        bezelGeo.ringSegmentCount = 48
        bezelGeo.pipeSegmentCount = 12
        let bezelMat = SCNMaterial()
        bezelMat.lightingModel = .physicallyBased
        bezelMat.diffuse.contents = status.isReached ? metalPalette.light : UIColor(white: 0.72, alpha: 1)
        bezelMat.metalness.contents = status.isReached ? 0.96 : 0.45
        bezelMat.roughness.contents = status.isReached ? 0.16 : 0.52
        bezelGeo.materials = [bezelMat]

        let frontBezel = SCNNode(geometry: bezelGeo)
        frontBezel.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
        frontBezel.position = SCNVector3(0, 0, halfDepth + 0.002)
        medalRoot.addChildNode(frontBezel)

        let backBezel = SCNNode(geometry: bezelGeo)
        backBezel.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
        backBezel.position = SCNVector3(0, 0, -halfDepth - 0.002)
        medalRoot.addChildNode(backBezel)

        // 3 & 4. Cached 384px PBR Front & Engraved Back Textures (built off main thread)
        let cacheKey = "\(status.id)_\(status.isReached)_\(SafeNumber.int(status.fraction * 100))" as NSString
        let pack: MedalTexturePack
        if let cached = textureCache.object(forKey: cacheKey) {
            pack = cached
        } else {
            let front = makeFrontTextures(for: status, resolution: 384)
            let back = makeBackEngravedTexture(for: status, resolution: 384)
            let created = MedalTexturePack(diffuse: front.diffuse, metalness: front.metalness, roughness: front.roughness, back: back)
            textureCache.setObject(created, forKey: cacheKey)
            pack = created
        }

        let frontPlane = SCNPlane(width: 2.0, height: 2.0)
        let frontMat = SCNMaterial()
        frontMat.lightingModel = .physicallyBased
        frontMat.diffuse.contents = pack.diffuse
        frontMat.metalness.contents = pack.metalness
        frontMat.roughness.contents = pack.roughness
        frontMat.isDoubleSided = false
        frontMat.transparencyMode = .aOne
        frontPlane.materials = [frontMat]

        let frontNode = SCNNode(geometry: frontPlane)
        frontNode.position = SCNVector3(0, 0, halfDepth + 0.004)
        medalRoot.addChildNode(frontNode)

        let backPlane = SCNPlane(width: 2.0, height: 2.0)
        let backMat = SCNMaterial()
        backMat.lightingModel = .physicallyBased
        backMat.diffuse.contents = pack.back
        backMat.metalness.contents = status.isReached ? 0.90 : 0.42
        backMat.roughness.contents = status.isReached ? 0.25 : 0.55
        backMat.isDoubleSided = false
        backMat.transparencyMode = .aOne
        backPlane.materials = [backMat]

        let backNode = SCNNode(geometry: backPlane)
        backNode.position = SCNVector3(0, 0, -halfDepth - 0.004)
        backNode.eulerAngles = SCNVector3(0, Float.pi, 0)
        medalRoot.addChildNode(backNode)

        // 5. 3D Satin Ribbons Hanging Behind the Medal (real Z-depth parallax)
        if status.isReached {
            let ribbonColors = status.milestone.kind.uiColors
            let ribbonPath = makeRibbonTailBezierPath(width: 0.34, height: 0.85)
            let ribbonGeo = SCNShape(path: ribbonPath, extrusionDepth: 0.018)
            ribbonGeo.chamferRadius = 0.004
            let ribbonMat = SCNMaterial()
            ribbonMat.lightingModel = .physicallyBased
            ribbonMat.diffuse.contents = makeRibbonGradientTexture(top: ribbonColors.dark, bottom: ribbonColors.light)
            ribbonMat.metalness.contents = 0.12
            ribbonMat.roughness.contents = 0.48
            ribbonGeo.materials = [ribbonMat]

            let leftRibbon = SCNNode(geometry: ribbonGeo)
            leftRibbon.position = SCNVector3(-0.28, -0.78, -halfDepth - 0.035)
            leftRibbon.eulerAngles = SCNVector3(0, 0, -0.22)
            medalRoot.addChildNode(leftRibbon)

            let rightRibbon = SCNNode(geometry: ribbonGeo)
            rightRibbon.position = SCNVector3(0.28, -0.78, -halfDepth - 0.035)
            rightRibbon.eulerAngles = SCNVector3(0, 0, 0.22)
            medalRoot.addChildNode(rightRibbon)
        }

        return (scene, medalRoot)
    }

    // MARK: - Procedural 3D Geometries

    private nonisolated static func makeRosetteBezierPath(radius: CGFloat, points: Int, depthRatio: CGFloat) -> UIBezierPath {
        let path = UIBezierPath()
        let steps = points * 3
        for i in 0...steps {
            let angle = Double(i) / Double(steps) * 2.0 * Double.pi
            let wave = 1.0 - cos(Double(points) * angle)
            let r = radius * (1.0 - depthRatio * CGFloat(wave) / 2.0)
            let pt = CGPoint(x: r * CGFloat(cos(angle)), y: r * CGFloat(sin(angle)))
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.close()
        return path
    }

    private nonisolated static func makeRibbonTailBezierPath(width: CGFloat, height: CGFloat) -> UIBezierPath {
        let hw = width / 2.0
        let hh = height / 2.0
        let notch = width * 0.48
        let path = UIBezierPath()
        path.move(to: CGPoint(x: -hw, y: hh))
        path.addLine(to: CGPoint(x: hw, y: hh))
        path.addLine(to: CGPoint(x: hw, y: -hh))
        path.addLine(to: CGPoint(x: 0, y: -hh + notch))
        path.addLine(to: CGPoint(x: -hw, y: -hh))
        path.close()
        return path
    }

    // MARK: - Studio Softbox Environment Reflection Map (Makes PBR Metal Gleam!)

    private nonisolated static func makeStudioEnvironmentMap() -> UIImage {
        let size = CGSize(width: 256, height: 128)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()

            // Base studio gradient: bright ceiling -> soft mid horizon -> cool shadow floor
            let bgColors = [
                UIColor(white: 0.96, alpha: 1).cgColor,
                UIColor(white: 0.72, alpha: 1).cgColor,
                UIColor(white: 0.28, alpha: 1).cgColor,
                UIColor(white: 0.55, alpha: 1).cgColor
            ] as CFArray
            let locs: [CGFloat] = [0.0, 0.42, 0.54, 1.0]
            if let grad = CGGradient(colorsSpace: space, colors: bgColors, locations: locs) {
                cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }

            // Crisp bright softbox strips for realistic metallic specular bands
            UIColor(white: 1.0, alpha: 0.95).setFill()
            UIBezierPath(roundedRect: CGRect(x: 22, y: 12, width: 76, height: 34), cornerRadius: 10).fill()
            UIBezierPath(roundedRect: CGRect(x: 152, y: 16, width: 68, height: 28), cornerRadius: 8).fill()

            // Warm accent bounce
            UIColor(red: 1.0, green: 0.94, blue: 0.84, alpha: 0.75).setFill()
            UIBezierPath(ovalIn: CGRect(x: 92, y: 54, width: 52, height: 18)).fill()

            // Cool horizon reflection band
            UIColor(red: 0.82, green: 0.92, blue: 1.0, alpha: 0.65).setFill()
            UIBezierPath(roundedRect: CGRect(x: 10, y: 66, width: 236, height: 10), cornerRadius: 5).fill()
        }
    }

    private nonisolated static func makeRibbonGradientTexture(top: UIColor, bottom: UIColor) -> UIImage {
        let size = CGSize(width: 64, height: 128)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let colors = [top.cgColor, bottom.cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
        }
    }

    // MARK: - High-Res Front Artwork & PBR Metalness/Roughness Maps

    private nonisolated static func makeFrontTextures(for status: WayMilestoneProgress.Status, resolution: CGFloat) -> (diffuse: UIImage, metalness: UIImage, roughness: UIImage) {
        let size = CGSize(width: resolution, height: resolution)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1

        let ms = status.milestone
        let isReached = status.isReached
        let palette = ms.uiMetal
        let center = CGPoint(x: resolution / 2, y: resolution / 2)
        let outerR = resolution * 0.486
        let sceneR = resolution * 0.372

        // Helper for centered rosette path in UIKit coordinates
        func uiRosette(r: CGFloat) -> UIBezierPath {
            let p = UIBezierPath()
            let pts = 20
            let steps = pts * 6
            for i in 0...steps {
                let a = Double(i) / Double(steps) * 2.0 * Double.pi
                let wave = 1.0 - cos(Double(pts) * a)
                let rr = r * (1.0 - 0.042 * CGFloat(wave) / 2.0)
                let pt = CGPoint(x: center.x + rr * CGFloat(cos(a)), y: center.y + rr * CGFloat(sin(a)))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.close()
            return p
        }

        func uiBanner(in rect: CGRect) -> UIBezierPath {
            let w = rect.width
            let h = rect.height
            let ox = rect.minX
            let oy = rect.minY
            let tail = w * 0.12
            let notch = tail * 0.45
            let lift = h * 0.18
            let p = UIBezierPath()

            p.move(to: CGPoint(x: ox + tail, y: oy + lift))
            p.addQuadCurve(to: CGPoint(x: ox + w - tail, y: oy + lift), controlPoint: CGPoint(x: ox + w / 2, y: oy - lift * 0.6))
            p.addLine(to: CGPoint(x: ox + w - tail, y: oy + h - lift))
            p.addQuadCurve(to: CGPoint(x: ox + tail, y: oy + h - lift), controlPoint: CGPoint(x: ox + w / 2, y: oy + h - lift * 1.9))
            p.close()

            for side in [0, 1] {
                let x0: CGFloat = side == 0 ? ox : ox + w
                let x1: CGFloat = side == 0 ? ox + tail * 1.2 : ox + w - tail * 1.2
                let xn: CGFloat = side == 0 ? ox + notch : ox + w - notch
                p.move(to: CGPoint(x: x1, y: oy + lift * 1.8))
                p.addLine(to: CGPoint(x: x0, y: oy + lift * 1.8))
                p.addLine(to: CGPoint(x: xn, y: oy + (h + lift * 0.8) / 2 + lift * 0.5))
                p.addLine(to: CGPoint(x: x0, y: oy + h - lift * 0.2))
                p.addLine(to: CGPoint(x: x1, y: oy + h - lift * 0.2))
                p.close()
            }
            return p
        }

        let bannerRect = CGRect(
            x: center.x - resolution * 0.45,
            y: center.y + resolution * 0.145,
            width: resolution * 0.90,
            height: resolution * 0.21
        )
        let rosettePath = uiRosette(r: outerR)
        let sceneRect = CGRect(x: center.x - sceneR, y: center.y - sceneR, width: sceneR * 2, height: sceneR * 2)
        let bannerPath = uiBanner(in: bannerRect)

        // 1) Diffuse Artwork
        let diffuse = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()

            // Outer metallic rosette
            cg.saveGState()
            rosettePath.addClip()
            if isReached {
                let rimColors = [palette.light.cgColor, palette.mid.cgColor, palette.dark.cgColor, palette.light.cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: rimColors, locations: [0, 0.35, 0.72, 1]) {
                    cg.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: resolution, y: resolution), options: [])
                }
            } else {
                UIColor(white: 0.76, alpha: 1).setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            }
            cg.restoreGState()

            // Subtle radial brushed lines on rim
            cg.saveGState()
            rosettePath.addClip()
            cg.setStrokeColor(UIColor.white.withAlphaComponent(isReached ? 0.16 : 0.08).cgColor)
            cg.setLineWidth(1.0)
            for i in 0..<72 {
                let a = CGFloat(i) / 72.0 * .pi * 2
                cg.move(to: CGPoint(x: center.x + sceneR * cos(a), y: center.y + sceneR * sin(a)))
                cg.addLine(to: CGPoint(x: center.x + outerR * cos(a), y: center.y + outerR * sin(a)))
            }
            cg.strokePath()
            cg.restoreGState()

            // Painted Enamel Center Scene
            cg.saveGState()
            let sceneClip = UIBezierPath(ovalIn: sceneRect)
            sceneClip.addClip()
            drawCGMedalScene(in: cg, rect: sceneRect, kind: ms.kind, tier: ms.tier, isReached: isReached)
            // Glossy enamel dome highlight
            let glossColors = [UIColor.white.withAlphaComponent(0.32).cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: glossColors, locations: [0, 1]) {
                cg.drawLinearGradient(
                    g,
                    start: CGPoint(x: sceneRect.midX, y: sceneRect.minY),
                    end: CGPoint(x: sceneRect.midX, y: sceneRect.midY + sceneR * 0.15),
                    options: []
                )
            }
            cg.restoreGState()

            // Progress arc if unreached
            if !isReached && status.fraction > 0 {
                let arc = UIBezierPath(
                    arcCenter: center,
                    radius: sceneR + resolution * 0.012,
                    startAngle: -.pi / 2,
                    endAngle: -.pi / 2 + CGFloat(min(1, status.fraction)) * .pi * 2,
                    clockwise: true
                )
                arc.lineWidth = resolution * 0.042
                arc.lineCapStyle = .round
                ms.kind.uiColors.dark.setStroke()
                arc.stroke()
            }

            // Embossed Stars at top of enamel face
            let starCount = min(ms.tier + 1, 5)
            let starSpacing = resolution * 0.068
            let startX = center.x - CGFloat(starCount - 1) * starSpacing / 2
            for idx in 0..<starCount {
                let isMid = (idx == starCount / 2)
                let starR = resolution * (isMid ? 0.036 : 0.028)
                let sy = center.y - sceneR * 0.78 + abs(CGFloat(idx) - CGFloat(starCount - 1) / 2) * resolution * 0.016
                let starPt = CGPoint(x: startX + CGFloat(idx) * starSpacing, y: sy)
                let starPath = makeStarBezierPath(center: starPt, outerRadius: starR, innerRadius: starR * 0.46)
                cg.saveGState()
                cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 4, color: UIColor.black.withAlphaComponent(0.35).cgColor)
                (isReached ? UIColor.white : UIColor(white: 0.75, alpha: 0.7)).setFill()
                starPath.fill()
                cg.restoreGState()
            }

            // Metallic Scroll Banner
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 5), blur: 8, color: UIColor.black.withAlphaComponent(0.30).cgColor)
            (isReached ? palette.mid : UIColor(white: 0.85, alpha: 1)).setFill()
            bannerPath.fill()
            cg.restoreGState()

            cg.saveGState()
            bannerPath.addClip()
            if isReached {
                let bColors = [UIColor.white.withAlphaComponent(0.92).cgColor, palette.light.cgColor, palette.mid.cgColor, palette.dark.cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: bColors, locations: [0, 0.28, 0.7, 1]) {
                    cg.drawLinearGradient(g, start: CGPoint(x: bannerRect.midX, y: bannerRect.minY), end: CGPoint(x: bannerRect.midX, y: bannerRect.maxY), options: [])
                }
            }
            cg.restoreGState()

            UIColor.white.withAlphaComponent(isReached ? 0.75 : 0.3).setStroke()
            bannerPath.lineWidth = 2.0
            bannerPath.stroke()

            // Engraved Banner Number + Unit
            let numFont = UIFont.systemFont(ofSize: resolution * 0.135, weight: .black)
            let unitFont = UIFont.systemFont(ofSize: resolution * 0.058, weight: .heavy)
            let textColor = isReached ? UIColor(white: 0.16, alpha: 0.90) : UIColor(white: 0.45, alpha: 1)

            let attr = NSMutableAttributedString(
                string: ms.badgeNumber,
                attributes: [.font: numFont, .foregroundColor: textColor]
            )
            attr.append(NSAttributedString(
                string: " " + ms.kind.badgeUnit,
                attributes: [.font: unitFont, .foregroundColor: textColor.withAlphaComponent(0.82)]
            ))
            let textSize = attr.size()
            let maxW = bannerRect.width * 0.64
            let scale = min(1.0, maxW / max(1, textSize.width))
            cg.saveGState()
            cg.translateBy(x: bannerRect.midX, y: bannerRect.midY - resolution * 0.015)
            cg.scaleBy(x: scale, y: scale)
            attr.draw(at: CGPoint(x: -textSize.width / 2, y: -textSize.height / 2))
            cg.restoreGState()
        }

        // 2) PBR Metalness Map (White = pure metal, Dark = enamel glass)
        let metalness = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor(white: isReached ? 0.92 : 0.40, alpha: 1).setFill()
            rosettePath.fill()
            UIColor(white: 0.08, alpha: 1).setFill()
            UIBezierPath(ovalIn: sceneRect).fill()
            UIColor(white: isReached ? 0.90 : 0.35, alpha: 1).setFill()
            bannerPath.fill()
        }

        // 3) PBR Roughness Map (Darker = glossier specular reflection)
        let roughness = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor(white: isReached ? 0.22 : 0.55, alpha: 1).setFill()
            rosettePath.fill()
            UIColor(white: isReached ? 0.12 : 0.50, alpha: 1).setFill()
            UIBezierPath(ovalIn: sceneRect).fill()
            UIColor(white: isReached ? 0.20 : 0.55, alpha: 1).setFill()
            bannerPath.fill()
        }

        return (diffuse, metalness, roughness)
    }

    // MARK: - Engraved Brushed-Metal Coin Back Texture

    private nonisolated static func makeBackEngravedTexture(for status: WayMilestoneProgress.Status, resolution: CGFloat) -> UIImage {
        let size = CGSize(width: resolution, height: resolution)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let ms = status.milestone
        let isReached = status.isReached
        let palette = ms.uiMetal
        let center = CGPoint(x: resolution / 2, y: resolution / 2)
        let outerR = resolution * 0.486

        let rosette = UIBezierPath()
        let pts = 20
        let steps = pts * 6
        for i in 0...steps {
            let a = Double(i) / Double(steps) * 2.0 * Double.pi
            let wave = 1.0 - cos(Double(pts) * a)
            let rr = outerR * (1.0 - 0.042 * CGFloat(wave) / 2.0)
            let pt = CGPoint(x: center.x + rr * CGFloat(cos(a)), y: center.y + rr * CGFloat(sin(a)))
            if i == 0 { rosette.move(to: pt) } else { rosette.addLine(to: pt) }
        }
        rosette.close()

        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()

            cg.saveGState()
            rosette.addClip()
            if isReached {
                let colors = [palette.light.cgColor, palette.mid.cgColor, palette.dark.cgColor, palette.mid.cgColor] as CFArray
                if let g = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.35, 0.78, 1]) {
                    cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: resolution, y: resolution), options: [])
                }
            } else {
                UIColor(white: 0.70, alpha: 1).setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            }

            // Concentric brushed-metal lathe circles
            for r in stride(from: resolution * 0.08, through: outerR, by: 6) {
                let ring = UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                UIColor.white.withAlphaComponent(0.06).setStroke()
                ring.lineWidth = 1.0
                ring.stroke()
            }

            // Engraved inner decorative rings
            let engraveColor = isReached ? palette.dark.withAlphaComponent(0.85) : UIColor(white: 0.38, alpha: 0.8)
            for ringR in [resolution * 0.34, resolution * 0.31] {
                let ring = UIBezierPath(ovalIn: CGRect(x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2))
                engraveColor.setStroke()
                ring.lineWidth = ringR > resolution * 0.32 ? 2.5 : 1.2
                ring.stroke()
            }

            // Top brand engraving
            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = .center

            let brandAttr = NSAttributedString(
                string: "漫迹 · 里程碑",
                attributes: [
                    .font: UIFont.systemFont(ofSize: resolution * 0.044, weight: .bold),
                    .foregroundColor: engraveColor,
                    .paragraphStyle: pStyle
                ]
            )
            brandAttr.draw(in: CGRect(x: center.x - 160, y: center.y - resolution * 0.20, width: 320, height: 34))

            // Center engraved milestone number
            let bigAttr = NSAttributedString(
                string: "\(ms.badgeNumber) \(ms.kind.badgeUnit)",
                attributes: [
                    .font: UIFont.systemFont(ofSize: resolution * 0.11, weight: .black),
                    .foregroundColor: isReached ? UIColor(white: 0.16, alpha: 0.85) : UIColor(white: 0.35, alpha: 0.9),
                    .paragraphStyle: pStyle
                ]
            )
            bigAttr.draw(in: CGRect(x: center.x - 180, y: center.y - resolution * 0.065, width: 360, height: 80))

            // Bottom engraved date or remaining
            let subText = status.date.map { WayMilestoneFormatters.string(from: $0) + " 达成" } ?? status.remaining
            let subAttr = NSAttributedString(
                string: subText,
                attributes: [
                    .font: UIFont.systemFont(ofSize: resolution * 0.044, weight: .semibold),
                    .foregroundColor: engraveColor,
                    .paragraphStyle: pStyle
                ]
            )
            subAttr.draw(in: CGRect(x: center.x - 160, y: center.y + resolution * 0.11, width: 320, height: 36))

            cg.restoreGState()
        }
    }

    fileprivate nonisolated static func makeStarBezierPath(center: CGPoint, outerRadius: CGFloat, innerRadius: CGFloat) -> UIBezierPath {
        let p = UIBezierPath()
        for i in 0..<10 {
            let r = (i % 2 == 0) ? outerRadius : innerRadius
            let a = -CGFloat.pi / 2 + CGFloat(i) * .pi / 5
            let pt = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.close()
        return p
    }

    // CoreGraphics mirror of WayMedalSceneView for crisp 512px PBR front texture
    fileprivate nonisolated static func drawCGMedalScene(in cg: CGContext, rect: CGRect, kind: WayMilestone.Kind, tier: Int, isReached: Bool) {
        let s = rect.width
        let ox = rect.minX
        let oy = rect.minY
        let space = CGColorSpaceCreateDeviceRGB()

        let skyPair = WayMedalSceneView.uiSky(kind, tier: tier)
        let skyColors = isReached
            ? [skyPair.0.cgColor, skyPair.1.cgColor] as CFArray
            : [UIColor(white: 0.72, alpha: 1).cgColor, UIColor(white: 0.86, alpha: 1).cgColor] as CFArray
        if let g = CGGradient(colorsSpace: space, colors: skyColors, locations: [0, 1]) {
            cg.drawLinearGradient(g, start: CGPoint(x: ox, y: oy), end: CGPoint(x: ox, y: oy + s), options: [])
        }

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> UIColor {
            if isReached { return UIColor(red: r, green: g, blue: b, alpha: a) }
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            return UIColor(white: luma * 0.75 + 0.2, alpha: a * 0.75)
        }

        switch kind {
        case .distance:
            UIColor.white.withAlphaComponent(0.9).setFill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.62 * s, y: oy + 0.20 * s, width: 0.18 * s, height: 0.18 * s)).fill()

            let far = UIBezierPath()
            far.move(to: pt(0, 0.56))
            far.addQuadCurve(to: pt(0.55, 0.52), controlPoint: pt(0.25, 0.40))
            far.addQuadCurve(to: pt(1, 0.50), controlPoint: pt(0.80, 0.42))
            far.addLine(to: pt(1, 1))
            far.addLine(to: pt(0, 1))
            far.close()
            color(0.45, 0.78, 0.55).setFill()
            far.fill()

            let near = UIBezierPath()
            near.move(to: pt(0, 0.66))
            near.addQuadCurve(to: pt(1, 0.62), controlPoint: pt(0.50, 0.54))
            near.addLine(to: pt(1, 1))
            near.addLine(to: pt(0, 1))
            near.close()
            color(0.24, 0.60, 0.40).setFill()
            near.fill()

            let road = UIBezierPath()
            road.move(to: pt(0.47, 0.56))
            road.addLine(to: pt(0.53, 0.56))
            road.addQuadCurve(to: pt(0.78, 1), controlPoint: pt(0.50, 0.78))
            road.addLine(to: pt(0.22, 1))
            road.addQuadCurve(to: pt(0.47, 0.56), controlPoint: pt(0.42, 0.78))
            road.close()
            color(0.28, 0.28, 0.28).setFill()
            road.fill()

            let dash = UIBezierPath()
            dash.move(to: pt(0.50, 0.58))
            dash.addQuadCurve(to: pt(0.50, 1), controlPoint: pt(0.47, 0.80))
            dash.lineWidth = s * 0.018
            dash.setLineDash([s * 0.04, s * 0.035], count: 2, phase: 0)
            UIColor.white.withAlphaComponent(0.9).setStroke()
            dash.stroke()

        case .countries:
            let gRect = CGRect(x: ox + 0.12 * s, y: oy + 0.50 * s, width: 0.76 * s, height: 0.76 * s)
            let gPath = UIBezierPath(ovalIn: gRect)
            cg.saveGState()
            gPath.addClip()
            let gColors = [color(0.40, 0.75, 1.0).cgColor, color(0.10, 0.40, 0.80).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: gColors, locations: [0, 1]) {
                cg.drawLinearGradient(g, start: pt(0.5, 0.5), end: pt(0.5, 1.0), options: [])
            }
            color(0.40, 0.80, 0.50).setFill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.25 * s, y: oy + 0.60 * s, width: 0.22 * s, height: 0.12 * s)).fill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.52 * s, y: oy + 0.66 * s, width: 0.20 * s, height: 0.16 * s)).fill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.36 * s, y: oy + 0.78 * s, width: 0.14 * s, height: 0.10 * s)).fill()
            cg.restoreGState()

            let arc = UIBezierPath()
            arc.move(to: pt(0.20, 0.58))
            arc.addQuadCurve(to: pt(0.68, 0.33), controlPoint: pt(0.30, 0.20))
            arc.lineWidth = s * 0.014
            arc.setLineDash([s * 0.025, s * 0.025], count: 2, phase: 0)
            UIColor.white.setStroke()
            arc.stroke()

        case .provinces:
            UIColor.white.withAlphaComponent(0.85).setFill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.18 * s, y: oy + 0.20 * s, width: 0.16 * s, height: 0.16 * s)).fill()
            func range(_ peaks: [(CGFloat, CGFloat)], base: CGFloat, c: UIColor) {
                let p = UIBezierPath()
                p.move(to: pt(0, base))
                for pk in peaks { p.addLine(to: pt(pk.0, pk.1)) }
                p.addLine(to: pt(1, base))
                p.addLine(to: pt(1, 1))
                p.addLine(to: pt(0, 1))
                p.close()
                c.setFill()
                p.fill()
            }
            range([(0.20, 0.50), (0.35, 0.58), (0.60, 0.42), (0.85, 0.55)], base: 0.60, c: color(0.98, 0.72, 0.55))
            range([(0.15, 0.62), (0.42, 0.34), (0.58, 0.52), (0.78, 0.46)], base: 0.70, c: color(0.75, 0.35, 0.30))
            let snow = UIBezierPath()
            snow.move(to: pt(0.42, 0.34))
            snow.addLine(to: pt(0.50, 0.43))
            snow.addLine(to: pt(0.45, 0.41))
            snow.addLine(to: pt(0.41, 0.45))
            snow.addLine(to: pt(0.37, 0.41))
            snow.addLine(to: pt(0.35, 0.42))
            snow.close()
            UIColor.white.setFill()
            snow.fill()
            range([(0.30, 0.70), (0.55, 0.78), (0.80, 0.66)], base: 0.82, c: color(0.45, 0.18, 0.25))

        case .cities:
            color(1.0, 0.92, 0.60).setFill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.60 * s, y: oy + 0.12 * s, width: 0.20 * s, height: 0.20 * s)).fill()
            color(0.18, 0.13, 0.43).setFill()
            UIBezierPath(ovalIn: CGRect(x: ox + 0.66 * s, y: oy + 0.09 * s, width: 0.20 * s, height: 0.20 * s)).fill()

            let buildings: [(CGFloat, CGFloat, CGFloat)] = [
                (0.0, 0.62, 0.16), (0.14, 0.48, 0.14), (0.27, 0.56, 0.12), (0.38, 0.36, 0.13),
                (0.50, 0.52, 0.12), (0.61, 0.42, 0.15), (0.75, 0.58, 0.12), (0.86, 0.50, 0.14)
            ]
            let bColor = color(0.16, 0.12, 0.38)
            let wColor = color(1.0, 0.85, 0.45, 0.9)
            for (bx, top, bw) in buildings {
                bColor.setFill()
                cg.fill(CGRect(x: ox + bx * s, y: oy + top * s, width: bw * s, height: (1 - top) * s))
                wColor.setFill()
                var row = top + 0.06
                while row < 0.95 {
                    var col = bx + 0.025
                    while col < bx + bw - 0.03 {
                        if Int((col + row) * 100) % 3 != 0 {
                            cg.fill(CGRect(x: ox + col * s, y: oy + row * s, width: 0.025 * s, height: 0.03 * s))
                        }
                        col += 0.045
                    }
                    row += 0.065
                }
            }

        case .days:
            let sunRect = CGRect(x: ox + 0.27 * s, y: oy + 0.39 * s, width: 0.46 * s, height: 0.46 * s)
            cg.saveGState()
            UIBezierPath(ovalIn: sunRect).addClip()
            let sColors = [color(1.0, 0.95, 0.60).cgColor, color(1.0, 0.65, 0.30).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: sColors, locations: [0, 1]) {
                cg.drawLinearGradient(g, start: pt(0.5, 0.39), end: pt(0.5, 0.75), options: [])
            }
            cg.restoreGState()

            let seaRect = CGRect(x: ox, y: oy + 0.64 * s, width: s, height: 0.36 * s)
            cg.saveGState()
            cg.clip(to: seaRect)
            let seaColors = [color(0.10, 0.55, 0.62).cgColor, color(0.03, 0.32, 0.42).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: seaColors, locations: [0, 1]) {
                cg.drawLinearGradient(g, start: pt(0, 0.64), end: pt(0, 1), options: [])
            }
            cg.restoreGState()

            color(1.0, 0.85, 0.50, 0.75).setFill()
            for (ry, rw) in [(0.69, 0.40), (0.75, 0.28), (0.81, 0.18)] as [(CGFloat, CGFloat)] {
                UIBezierPath(roundedRect: CGRect(x: ox + (0.5 - rw / 2) * s, y: oy + ry * s, width: rw * s, height: 0.018 * s), cornerRadius: s * 0.01).fill()
            }
        }
    }
}

// MARK: - Medal Detail Half-Sheet (Locked Half-Screen + 60fps 3D Metallic Medal)

struct WayMilestoneDetailSheet: View {
    let status: WayMilestoneProgress.Status
    let prebuiltScene: SCNScene
    let prebuiltRoot: SCNNode
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                if status.isReached {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [status.milestone.kind.colors[0].opacity(0.24), .clear],
                                center: .center,
                                startRadius: 16,
                                endRadius: 112
                            )
                        )
                        .frame(width: 224, height: 224)
                        .allowsHitTesting(false)
                }

                WayMedal3DSceneView(
                    status: status,
                    prebuiltScene: prebuiltScene,
                    prebuiltRoot: prebuiltRoot
                )
                .frame(width: 230, height: 230)
            }
            .padding(.top, 14)

            VStack(spacing: 6) {
                Text(status.milestone.title)
                    .font(.title2.bold())
                Text(status.milestone.scale ?? status.subjectLine ?? status.milestone.kind.title)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)

            if let date = status.date {
                Label("\(WayMilestoneFormatters.string(from: date)) 达成", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(status.milestone.kind.colors[1])
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(status.milestone.kind.colors[1].opacity(0.12), in: Capsule())
            } else {
                VStack(spacing: 8) {
                    ProgressView(value: status.fraction)
                        .tint(status.milestone.kind.colors[1])
                        .frame(width: 220)
                    Text(status.remaining)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            WayFrostedSheetBackground()
                .ignoresSafeArea()
            WaySheetMediumEnforcer().allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.primary)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(16)
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}
