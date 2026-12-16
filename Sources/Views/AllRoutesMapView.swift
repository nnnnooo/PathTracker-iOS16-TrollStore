import SwiftUI
import MapKit
import UIKit

/// A country, province, or city that AllRoutesMapScreen can narrow down to.
struct RoutePlace: Identifiable, Hashable {
    enum Level: Int, CaseIterable {
        case country, province, city

        var title: String {
            switch self {
            case .country: return "国家 / 地区"
            case .province: return "省份 / 州"
            case .city: return "城市"
            }
        }
    }

    let level: Level
    let id: String
    let name: String
    /// Consecutive visit intervals, oldest first; each ends at midnight after its last day.
    let visits: [DateInterval]
    let minLat: Double
    let maxLat: Double
    let minLon: Double
    let maxLon: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.visits == rhs.visits
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var days: Int {
        visits.reduce(0) { $0 + max(1, Int(($1.duration / 86_400).rounded())) }
    }

    func visit(at date: Date) -> DateInterval? {
        var low = 0, high = visits.count
        while low < high {
            let mid = (low + high) / 2
            if visits[mid].end <= date { low = mid + 1 } else { high = mid }
        }
        return low < visits.count && visits[low].start <= date ? visits[low] : nil
    }

    func contains(_ line: AllRoutesMapScreen.AtlasLine) -> Bool {
        guard line.mode != .flying, visit(at: line.start) != nil else { return false }
        return line.maxLat >= minLat && line.minLat <= maxLat && line.maxLon >= minLon && line.minLon <= maxLon
    }

    private static func reach(_ level: Level) -> Double {
        switch level {
        case .country: return 0.6
        case .province: return 0.35
        case .city: return 0.2
        }
    }

    static func all(from stays: [Stay], now: Date = Date(), calendar: Calendar = .current) -> [RoutePlace] {
        struct Draft {
            var level: Level
            var name: String
            var days: Set<Date> = []
            var minLat: Double = .infinity
            var maxLat: Double = -.infinity
            var minLon: Double = .infinity
            var maxLon: Double = -.infinity
        }

        var drafts: [String: Draft] = [:]
        for stay in stays {
            guard let code = stay.countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { continue }
            var days: [Date] = []
            var day = calendar.startOfDay(for: stay.arrival)
            let last = max(stay.departure ?? now, stay.arrival)
            while day <= last, days.count < 3_660 {
                days.append(day)
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }

            let coord = stay.coordinate.onMap
            let countryName = CountryText.localizedName(code: code)
            var keys: [(String, Level, String)] = [("country|\(code)", .country, countryName)]

            if let region = stay.region?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                keys.append(("province|\(code)|\(region)", .province, region))
            }
            if let city = stay.city?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty, city != "未知地点" {
                keys.append(("city|\(code)|\(city)", .city, city))
            }

            for (key, level, name) in keys {
                var draft = drafts[key] ?? Draft(level: level, name: name)
                draft.days.formUnion(days)
                draft.minLat = min(draft.minLat, coord.latitude)
                draft.maxLat = max(draft.maxLat, coord.latitude)
                draft.minLon = min(draft.minLon, coord.longitude)
                draft.maxLon = max(draft.maxLon, coord.longitude)
                drafts[key] = draft
            }
        }

        return drafts.map { key, draft in
            var visits: [DateInterval] = []
            for day in draft.days.sorted() {
                let end = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
                if let last = visits.last, last.end >= day {
                    visits[visits.count - 1] = DateInterval(start: last.start, end: end)
                } else {
                    visits.append(DateInterval(start: day, end: end))
                }
            }
            let pad = reach(draft.level)
            return RoutePlace(
                level: draft.level,
                id: key,
                name: draft.name,
                visits: visits,
                minLat: draft.minLat - pad,
                maxLat: draft.maxLat + pad,
                minLon: draft.minLon - pad,
                maxLon: draft.maxLon + pad
            )
        }
        .sorted { ($0.days, $1.name) > ($1.days, $0.name) }
    }
}

/// 走过的路：全屏深色轨迹总览地图（支持按国家/省份/城市与自选起止时间筛选，适配 iOS 16）
enum RoutesBaseMapStyle: String, CaseIterable, Identifiable {
    case night
    case standard
    case satellite
    var id: String { rawValue }
    var title: String {
        switch self {
        case .night: return "夜间地图"
        case .standard: return "标准地图"
        case .satellite: return "卫星地图"
        }
    }
    var symbol: String {
        switch self {
        case .night: return "moon.stars.fill"
        case .standard: return "map"
        case .satellite: return "globe.asia.australia.fill"
        }
    }
}

private final class RoutesMapCaptureProxy {
    weak var mapView: MKMapView?
}

struct AllRoutesMapScreen: View {
    var embeddedInUnifiedMap: Bool = false
    var sharedRegion: Binding<MKCoordinateRegion?> = .constant(nil)
    var sharedHost: UnifiedSharedMapHost? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @AppStorage("wt16.routesMap.style") private var mapStyleRaw: String = RoutesBaseMapStyle.night.rawValue
    @AppStorage(UnifiedSharedMapHost.styleStorageKey) private var unifiedStyleRaw: String = UnifiedBaseMapStyle.standard.rawValue

    enum RouteSpan: Hashable {
        case today, week, month, year, all
        case past(Int)
        case custom(DateInterval)

        static let quick: [RouteSpan] = [.today, .week, .month, .year, .all]

        var title: String {
            switch self {
            case .today: return "今天"
            case .week: return "本周"
            case .month: return "本月"
            case .year: return "今年"
            case .all: return "全部"
            case .past(let y): return "\(y)"
            case .custom: return "自选"
            }
        }

        func interval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval? {
            switch self {
            case .today: return calendar.dateInterval(of: .day, for: now)
            case .week: return calendar.dateInterval(of: .weekOfYear, for: now)
            case .month: return calendar.dateInterval(of: .month, for: now)
            case .year: return calendar.dateInterval(of: .year, for: now)
            case .all: return nil
            case .past(let y):
                return calendar.date(from: DateComponents(year: y)).flatMap { calendar.dateInterval(of: .year, for: $0) }
            case .custom(let interval):
                return interval
            }
        }

        var fitsWhole: Bool {
            switch self {
            case .today, .week, .month, .custom: return true
            case .year, .all, .past: return false
            }
        }
    }

    enum RouteKind: String, CaseIterable, Identifiable {
        case all, onFoot, cycling, driving, train, flying
        var id: String { rawValue }

        func includes(_ mode: MovementMode) -> Bool {
            switch self {
            case .all: return true
            case .onFoot: return mode == .walking || mode == .running
            case .cycling: return mode == .cycling
            case .driving: return mode == .automotive || mode == .subway
            case .train: return mode == .train
            case .flying: return mode == .flying
            }
        }

        var title: String {
            switch self {
            case .all: return "全部"
            case .onFoot: return "步行"
            case .cycling: return "骑行"
            case .driving: return "乘车"
            case .train: return "高铁/火车"
            case .flying: return "飞行"
            }
        }

        var symbol: String {
            switch self {
            case .all: return "sparkles"
            case .onFoot: return "figure.walk"
            case .cycling: return "bicycle"
            case .driving: return "car.fill"
            case .train: return "train.side.front.car"
            case .flying: return "airplane"
            }
        }

        var tint: Color {
            Color(lineColor(for: self == .flying ? .flying : (self == .train ? .train : .walking)))
        }

        func lineColor(for mode: MovementMode, isLightMap: Bool = false) -> UIColor {
            if isLightMap {
                switch self {
                case .all:
                    return mode == .flying
                        ? UIColor(red: 0.28, green: 0.42, blue: 0.90, alpha: 1.0)
                        : UIColor(red: 0.90, green: 0.44, blue: 0.04, alpha: 1.0)
                case .onFoot: return UIColor(red: 0.10, green: 0.64, blue: 0.28, alpha: 1.0)
                case .cycling: return UIColor(red: 0.00, green: 0.58, blue: 0.68, alpha: 1.0)
                case .driving: return UIColor(red: 0.14, green: 0.42, blue: 0.88, alpha: 1.0)
                case .train: return UIColor(red: 0.05, green: 0.52, blue: 0.82, alpha: 1.0)
                case .flying: return UIColor(red: 0.48, green: 0.28, blue: 0.86, alpha: 1.0)
                }
            }
            switch self {
            case .all:
                return mode == .flying
                    ? UIColor(red: 0.72, green: 0.78, blue: 1.0, alpha: 1.0)
                    : UIColor(red: 1.0, green: 0.80, blue: 0.42, alpha: 1.0)
            case .onFoot: return UIColor(red: 0.45, green: 0.95, blue: 0.55, alpha: 1.0)
            case .cycling: return UIColor(red: 0.35, green: 0.92, blue: 0.95, alpha: 1.0)
            case .driving: return UIColor(red: 0.45, green: 0.68, blue: 1.0, alpha: 1.0)
            case .train: return UIColor(red: 0.25, green: 0.84, blue: 0.98, alpha: 1.0)
            case .flying: return UIColor(red: 0.80, green: 0.62, blue: 1.0, alpha: 1.0)
            }
        }
    }

    struct AtlasLine: Identifiable {
        let id: String
        let start: Date
        let distance: Double
        let mode: MovementMode
        let minLat: Double
        let maxLat: Double
        let minLon: Double
        let maxLon: Double
        let countryCoords: [CLLocationCoordinate2D]
        let cityCoords: [CLLocationCoordinate2D]
        let streetCoords: [CLLocationCoordinate2D]

        func coordinates(for detail: Detail) -> [CLLocationCoordinate2D] {
            switch detail {
            case .country: return countryCoords
            case .city: return cityCoords
            case .street: return streetCoords
            }
        }

        enum Detail: String { case country, city, street }
    }

    @State private var span: RouteSpan = .all
    @State private var kind: RouteKind = .all
    @State private var portraitFiltersExpanded = false
    @State private var showInlineRangePicker = false
    @State private var customStartDate: Date = Calendar.current.startOfDay(for: Date().addingTimeInterval(-7 * 86_400))
    @State private var customEndDate: Date = Calendar.current.startOfDay(for: Date())
    private enum ActiveSheet: Identifiable {
        case placePicker
        case visitList(RoutePlace)
        case share(ShareImage)

        var id: String {
            switch self {
            case .placePicker: return "placePicker"
            case .visitList(let place): return "visitList-\(place.id)"
            case .share(let img): return "share-\(img.id)"
            }
        }
    }

    @State private var selectedPlace: RoutePlace?
    @State private var activeSheet: ActiveSheet?
    @State private var allLines: [AtlasLine] = RoutesAtlasCache.lines
    @State private var allPlaces: [RoutePlace] = RoutesAtlasCache.places
    @State private var isLoaded = !RoutesAtlasCache.lines.isEmpty
    @State private var cachedShown: [AtlasLine] = RoutesAtlasCache.lines
    @State private var cachedPastYears: [Int] = RoutesAtlasCache.pastYears
    @State private var cachedAvailableKinds: [RouteKind] = RoutesAtlasCache.availableKinds
    @State private var cachedDaysCount: Int = RoutesAtlasCache.daysCount
    @State private var cachedTotalDistanceText: String = RoutesAtlasCache.totalDistanceText
    @State private var landscapeControlsCollapsed = false
    @State private var recenterToken = 0
    /// 筛选条件变化后必须重新取景。
    /// ⚠️ 不能靠 coordinator 比较 `focus`/`kind` 判断：`shown` 是在 `.onChange` 里重算的，
    /// 而视图会先用「新筛选 + 旧数据」更新一次地图（按旧数据取景），随后才换成新数据，
    /// 第二次更新时 focus/kind 已经没变化，于是不再取景 —— 表现就是「重新选了时间或交通方式，地图不跟着缩放」。
    @State private var reframeToken = 0
    @State private var captureProxy = RoutesMapCaptureProxy()
    /// 轨迹缓存重建完成后递增，让地图即使轨迹条数与首尾 ID 都没变也强制换用新坐标。
    @State private var atlasDataToken = 0
    /// 街道基准容差的待构建值。只有重建成功后才写入调参存储，保证坐标与绘制容差同时切换。
    @State private var requestedStreetToleranceM = AtlasParams.current.streetToleranceM
    @State private var isAtlasRebuilding = false
    #if DEBUG
    @State private var tuningToken: String = AtlasTuningStore.renderSignature
    #else
    private let tuningToken: String = ""
    #endif

    private var unifiedStyle: UnifiedBaseMapStyle {
        UnifiedBaseMapStyle(rawValue: unifiedStyleRaw) ?? .standard
    }

    private var mapStyle: RoutesBaseMapStyle {
        if sharedHost != nil {
            switch unifiedStyle {
            case .standard: return .standard
            case .satellite, .hybrid: return .satellite
            case .night, .midnightPurple: return .night
            }
        }
        return RoutesBaseMapStyle(rawValue: mapStyleRaw) ?? .night
    }

    private var isLandscape: Bool {
        verticalSizeClass == .compact
    }

    private var isDarkMap: Bool {
        if sharedHost != nil {
            return unifiedStyle.isDark || colorScheme == .dark
        }
        return mapStyle != .standard || colorScheme == .dark
    }

    private var isLightMap: Bool {
        !isDarkMap
    }

    private var ctrlPrimary: Color {
        isDarkMap ? .white : .primary
    }

    private var ctrlSecondary: Color {
        isDarkMap ? .white.opacity(0.68) : .secondary
    }

    private var ctrlStroke: Color {
        isDarkMap ? Color.white.opacity(0.16) : Color.primary.opacity(0.12)
    }

    private var ctrlPillBg: Color {
        isDarkMap ? Color.white.opacity(0.12) : Color.primary.opacity(0.08)
    }

    private var shown: [AtlasLine] { cachedShown }

    private var liveLine: AtlasLine? {
        let pts = engine.pendingPoints
        guard engine.isRecording, pts.count > 1 else { return nil }
        let coords = pts.map { $0.coordinate.onMap }
        let lats = coords.map(\.latitude), lons = coords.map(\.longitude)
        return AtlasLine(
            id: "live",
            start: pts.first?.timestamp ?? Date(),
            distance: TrackPoint.distance(of: pts),
            mode: MotionClassifier.mode(forSpeeds: pts.map(\.speed)),
            minLat: lats.min() ?? 0,
            maxLat: lats.max() ?? 0,
            minLon: lons.min() ?? 0,
            maxLon: lons.max() ?? 0,
            countryCoords: coords,
            cityCoords: coords,
            streetCoords: coords
        )
    }

    private var everything: [AtlasLine] {
        allLines + (liveLine.map { [$0] } ?? [])
    }

    private var pastYears: [Int] { cachedPastYears }
    private var availableKinds: [RouteKind] { cachedAvailableKinds }
    private var daysCount: Int { cachedDaysCount }
    private var totalDistanceText: String { cachedTotalDistanceText }

    private static func formatDistance(_ meters: Double) -> String {
        let km = meters / 1000.0
        if km >= 100 {
            let formatted = NumberFormatter.localizedString(from: NSNumber(value: SafeNumber.int(km, rounding: .toNearestOrAwayFromZero)), number: .decimal)
            return "\(formatted) 公里"
        } else if km >= 1 {
            return String(format: "%.1f 公里", km)
        }
        return "\(SafeNumber.int(meters, rounding: .toNearestOrAwayFromZero)) 米"
    }

    private func recomputeFilteredSummary() {
        #if DEBUG
        let recomputeStart = CFAbsoluteTimeGetCurrent()
        defer { AtlasTraceBox.shared.time("recomputeFilteredSummary", (CFAbsoluteTimeGetCurrent() - recomputeStart) * 1000) }
        #endif
        // ⚠️ 原来这里要跑 6 遍全量：`scopeLines` 过滤、`filtered` 过滤、`years` 的 map、
        // `kinds` 对 6 个枚举各做一次 `scopeLines.contains`（6×n）、`days` 的 map、再加一次 reduce。
        // 这个函数挂在 span / kind / selectedPlace / pendingPoints.count 四个 onChange 上，
        // 录制中每来一个新点就会整段重跑，是「打开地图后一直掉帧」的主要来源之一。
        // 现在压成**两遍**：一遍扫 pool 得出 scope/filtered/天数/里程/出现的交通方式，
        // 一遍扫 allLines 得年份；`kinds` 改为查已出现的 mode 集合，不再 6×n 线性扫。
        let pool = everything
        let interval = span.interval()
        let cal = Calendar.current

        var scopeLines: [AtlasLine] = []
        var filtered: [AtlasLine] = []
        var days = Set<Date>()
        var totalDistance = 0.0
        var modesInScope = Set<MovementMode>()

        for line in pool {
            if let interval, !(line.start >= interval.start && line.start < interval.end) { continue }
            if let place = selectedPlace, !place.contains(line) { continue }
            scopeLines.append(line)
            modesInScope.insert(line.mode)
            guard kind.includes(line.mode) else { continue }
            filtered.append(line)
            days.insert(cal.startOfDay(for: line.start))
            totalDistance += line.distance
        }

        let currentYear = cal.component(.year, from: Date())
        var yearSet = Set<Int>()
        for line in allLines {
            let y = cal.component(.year, from: line.start)
            if y != currentYear { yearSet.insert(y) }
        }

        cachedShown = filtered
        #if DEBUG
        AtlasTraceBox.shared.note("筛选：池 \(pool.count) 条 → 显示 \(filtered.count) 条")
        #endif
        cachedPastYears = yearSet.sorted(by: >)
        cachedAvailableKinds = RouteKind.allCases.filter { k in
            k == .all || modesInScope.contains { k.includes($0) }
        }
        cachedDaysCount = days.count
        cachedTotalDistanceText = Self.formatDistance(totalDistance)
    }

    private var rangeText: String? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        guard let interval = span.interval() else {
            if let place = selectedPlace, let first = place.visits.first, let last = place.visits.last {
                return place.visits.count == 1
                    ? Self.formatDateInterval(first)
                    : Self.formatDateInterval(DateInterval(start: first.start, end: last.end))
            }
            guard let first = allLines.map(\.start).min() else { return nil }
            f.dateFormat = "yyyy年M月"
            return "从 \(f.string(from: first)) 至今"
        }
        let end = max(interval.start, interval.end.addingTimeInterval(-1))
        switch span {
        case .today:
            f.dateFormat = "M月d日 EEEE"
            return f.string(from: interval.start)
        case .week:
            f.dateFormat = "M月d日"
            return "\(f.string(from: interval.start)) – \(f.string(from: end))"
        case .month:
            f.dateFormat = "yyyy年M月"
            return f.string(from: interval.start)
        case .year, .past:
            f.dateFormat = "yyyy年"
            return f.string(from: interval.start)
        case .custom:
            return Self.formatDateInterval(interval)
        case .all:
            return nil
        }
    }

    static func formatDateInterval(_ interval: DateInterval) -> String {
        let cal = Calendar.current
        let start = interval.start
        let end = max(start, interval.end.addingTimeInterval(-1))
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        if cal.isDate(start, inSameDayAs: end) {
            f.dateFormat = "yyyy年M月d日"
            return f.string(from: start)
        }
        f.dateFormat = "yyyy年M月d日"
        let s1 = f.string(from: start)
        f.dateFormat = cal.isDate(start, equalTo: end, toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return "\(s1) – \(f.string(from: end))"
    }

    var body: some View {
        let mapSafeEdges: Edge.Set = .all
        ZStack {
            if sharedHost == nil {
                (isDarkMap ? Color.black : Color(.systemBackground)).ignoresSafeArea(edges: mapSafeEdges)
            } else {
                // 撑满全屏且不拦截手势，避免 ZStack 仅含 0x0 驱动视图时塌缩到屏幕正中导致 .overlay 按钮错位。
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            // ⚠️ 地图**不能**被 isLoaded 挡住。原来的写法是 `if isLoaded { 地图 } else { 转圈 }`，
            // 冷启动时 RoutesAtlasCache 为空 → isLoaded=false → 地图压根没被创建，
            // 必须等 buildAtlasLines() 把全部轨迹简化完才出现。表现为「打开地图先是空白网格 +
            // 一直转圈」，瓦片下载也被整段推迟。
            // 现在地图无条件渲染（空数据也先出来，瓦片立刻开始加载），转圈降级为一个小浮层。
            if sharedHost != nil {
                AllRoutesMKMapView(
                    lines: shown,
                    kind: kind,
                    focus: "\(span)|\(selectedPlace?.id ?? "")",
                    fitsWhole: span.fitsWhole || selectedPlace != nil,
                    everywhere: allLines,
                    mapStyle: mapStyle,
                    unifiedStyle: unifiedStyle,
                    isLightMap: isLightMap,
                    initialRegion: sharedRegion.wrappedValue,
                    recenterToken: recenterToken,
                    frameToken: reframeToken,
                    dataToken: atlasDataToken,
                    tuningToken: tuningToken,
                    captureProxy: captureProxy,
                    sharedHost: sharedHost,
                        onRegionChanged: { reg in
                            sharedRegion.wrappedValue = reg
                        }
                    )
                    .frame(width: 0, height: 0)
            } else {
                AllRoutesMKMapView(
                    lines: shown,
                    kind: kind,
                    focus: "\(span)|\(selectedPlace?.id ?? "")",
                    fitsWhole: span.fitsWhole || selectedPlace != nil,
                    everywhere: allLines,
                    mapStyle: mapStyle,
                    unifiedStyle: unifiedStyle,
                    isLightMap: isLightMap,
                    initialRegion: sharedRegion.wrappedValue,
                    recenterToken: recenterToken,
                    frameToken: reframeToken,
                    dataToken: atlasDataToken,
                    tuningToken: tuningToken,
                    captureProxy: captureProxy,
                    sharedHost: nil,
                    onRegionChanged: { reg in
                        sharedRegion.wrappedValue = reg
                    }
                )
                .ignoresSafeArea(edges: mapSafeEdges)
            }

            // 空态只在**已加载完**且确实没有可画的东西时才显示；
            // 加载中不能显示空态（那会让人以为「没有轨迹」而不是「还在算」）。
            if isLoaded {
                if shown.isEmpty {
                    emptyOverlay
                }
            } else {
                VStack(spacing: 10) {
                    ProgressView().tint(ctrlPrimary)
                    Text("正在整理全部路线…")
                        .font(.footnote)
                        .foregroundColor(ctrlSecondary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .environment(\.colorScheme, isDarkMap ? .dark : .light)
        .overlay(alignment: .top) {
            topHeader
        }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if isLoaded {
                AtlasTuningPanel(token: $tuningToken, isRebuilding: isAtlasRebuilding) { tolerance in
                    guard !isAtlasRebuilding else { return }
                    guard abs(requestedStreetToleranceM - tolerance) > 0.001 else { return }
                    isAtlasRebuilding = true
                    requestedStreetToleranceM = tolerance
                }
                    .padding(.leading, 12)
                    .padding(.top, isLandscape ? (embeddedInUnifiedMap ? 46 : 54) : (embeddedInUnifiedMap ? 116 : 64))
            }
        }
        #endif
        .overlay(alignment: .bottom) {
            if isLoaded {
                VStack(spacing: 8) {
                    if showInlineRangePicker {
                        inlineRangePickerCard
                            .transition(.opacity)
                    }
                    if isLandscape {
                        landscapeBottomControls
                    } else {
                        bottomControls
                    }
                }
            }
        }
        .sheet(item: $activeSheet, onDismiss: { activeSheet = nil }) { sheet in
            switch sheet {
            case .placePicker:
                RoutePlacePickerSheet(places: allPlaces, chosen: selectedPlace) { picked in
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedPlace = picked
                        if picked != nil { span = .all }
                    }
                }
            case .visitList(let place):
                RouteVisitListSheet(
                    place: place,
                    lines: allLines.filter(place.contains),
                    currentSpan: span
                ) { picked in
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        span = picked
                    }
                }
            case .share(let shareImg):
                ShareCardsSheet(
                    cards: [shareImg],
                    title: "分享走过的路",
                    note: store.privacyZones.isEmpty ? nil : "隐私区域内的轨迹和地点已隐藏"
                )
            }
        }
        .task(id: atlasBuildIdentity) {
            await buildAtlasLines()
        }
        .onAppear {
            if isLoaded {
                recomputeFilteredSummary()
                reframeToken &+= 1
            }
        }
        .onChange(of: span) { _ in
            recomputeFilteredSummary()
            reframeToken &+= 1
        }
        .onChange(of: selectedPlace?.id) { _ in
            recomputeFilteredSummary()
            reframeToken &+= 1
        }
        .onChange(of: kind) { _ in
            recomputeFilteredSummary()
            reframeToken &+= 1
        }
        .onChange(of: engine.pendingPoints.count) { _ in
            if engine.isRecording { recomputeFilteredSummary() }
        }
        #if DEBUG
        .debugPerfTrackPage("走过的路")
        #endif
        .allowLandscapeOrientation()
    }

    @ViewBuilder
    private var topSummaryCard: some View {
        if isLoaded {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(totalDistanceText)
                        .font(.system(.title3, design: .rounded).weight(.bold))
                        .monospacedDigit()
                        .foregroundColor(ctrlPrimary)
                    Text("\(daysCount) 天")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundColor(ctrlSecondary)
                }
                .lineLimit(1)

                let subText = [selectedPlace?.name, rangeText ?? span.title]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                if !subText.isEmpty {
                    Text(subText)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(ctrlSecondary)
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
        }
    }

    private var topHeader: some View {
        Group {
            if isLandscape && embeddedInUnifiedMap {
                ZStack(alignment: .topLeading) {
                    topSummaryCard
                        .padding(.leading, 12)

                    GeometryReader { geo in
                        HStack(spacing: 6) {
                            routesActionButtons(size: 32)
                        }
                        .frame(height: 34)
                        .padding(.leading, max(0, geo.size.width / 2 + 98))
                    }
                    .frame(height: 34)
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    if !embeddedInUnifiedMap {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.white)
                                .frame(width: 38, height: 38)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                        }
                        .accessibilityLabel("关闭")
                    }

                    topSummaryCard

                    Spacer(minLength: 4)

                    if isLandscape {
                        HStack(spacing: 6) {
                            routesActionButtons(size: 32)
                        }
                        .frame(height: 34)
                    } else {
                        VStack(spacing: 8) {
                            routesActionButtons(size: 36)
                        }
                    }
                }
                .overlay(alignment: .top) {
                    if !embeddedInUnifiedMap {
                        Text("走过的路")
                            .font(.headline.weight(.bold))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.5), radius: 4)
                            .padding(.top, 8)
                    }
                }
            }
        }
        .padding(.horizontal, (isLandscape && embeddedInUnifiedMap) ? 0 : 12)
        .padding(.top, embeddedInUnifiedMap ? (isLandscape ? 6 : 56) : 8)
    }

    @ViewBuilder
    private func routesActionButtons(size: CGFloat) -> some View {
        Button {
            Haptics.selection()
            AppOrientationLock.toggleOrientation()
        } label: {
            Image(systemName: "rotate.right")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("切换横竖屏")

        Button {
            Haptics.selection()
            recenterToken &+= 1
        } label: {
            Image(systemName: "viewfinder")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("复位轨迹视野")

        if sharedHost != nil {
            Menu {
                ForEach(UnifiedBaseMapStyle.allCases) { style in
                    Button {
                        Haptics.selection()
                        unifiedStyleRaw = style.rawValue
                    } label: {
                        if unifiedStyle == style {
                            Label(style.title, systemImage: "checkmark")
                        } else {
                            Label(style.title, systemImage: style.symbol)
                        }
                    }
                }
            } label: {
                Image(systemName: "square.3.layers.3d")
                    .font(.footnote.weight(.bold))
                    .foregroundColor(.primary)
                    .frame(width: size, height: size)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("切换底图样式")
        } else {
            Menu {
                ForEach(RoutesBaseMapStyle.allCases) { style in
                    Button {
                        Haptics.selection()
                        mapStyleRaw = style.rawValue
                    } label: {
                        if mapStyle == style {
                            Label(style.title, systemImage: "checkmark")
                        } else {
                            Label(style.title, systemImage: style.symbol)
                        }
                    }
                }
            } label: {
                Image(systemName: "square.3.layers.3d")
                    .font(.footnote.weight(.bold))
                    .foregroundColor(.primary)
                    .frame(width: size, height: size)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("切换底图样式")
        }

        Button {
            Haptics.selection()
            captureAndShareRoutes()
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("分享轨迹图")
    }

    @MainActor
    private func captureAndShareRoutes() {
        guard let mapView = captureProxy.mapView, mapView.bounds.width > 10, mapView.bounds.height > 10 else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        let base = UIGraphicsImageRenderer(size: mapView.bounds.size, format: format).image { _ in
            mapView.drawHierarchy(in: mapView.bounds, afterScreenUpdates: false)
        }
        let size = base.size
        let composed = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            base.draw(at: .zero)
            let cg = ctx.cgContext
            let badgeH: CGFloat = 54
            let badgeW: CGFloat = min(size.width - 32, 300)
            let rect = CGRect(x: 16, y: size.height - badgeH - 18, width: badgeW, height: badgeH)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 18)
            cg.setFillColor(UIColor.black.withAlphaComponent(0.68).cgColor)
            path.fill()
            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.22).cgColor)
            path.lineWidth = 1
            path.stroke()

            let titleStr = "\(totalDistanceText) · \(daysCount) 天"
            let subStr = [selectedPlace?.name ?? "走过的路", rangeText ?? span.title].joined(separator: " · ")
            let tAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 16, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let sAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.75)
            ]
            (titleStr as NSString).draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + 9), withAttributes: tAttr)
            (subStr as NSString).draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + 31), withAttributes: sAttr)
        }
        activeSheet = .share(ShareImage(id: "routes-\(UUID().uuidString)", title: "走过的路", image: composed))
    }

    /// 横屏专属：单行极简胶囊栏（可一键收起），释放 85%+ 地图视野
    private var landscapeBottomControls: some View {
        let goldTint = RouteKind.all.tint
        return HStack(spacing: 8) {
            if landscapeControlsCollapsed {
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) { landscapeControlsCollapsed = false }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(totalDistanceText)
                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                        Text("\(daysCount) 天")
                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                            .foregroundColor(ctrlSecondary)
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(isDarkMap ? goldTint : .orange)
                    }
                    .foregroundColor(ctrlPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(ctrlStroke, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            } else {
                HStack(spacing: 6) {
                    if !allPlaces.isEmpty {
                        Button {
                            Haptics.selection()
                            activeSheet = .placePicker
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "mappin.and.ellipse")
                                Text(selectedPlace?.name ?? "全部地点")
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(selectedPlace == nil ? ctrlPrimary : .black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(selectedPlace == nil ? ctrlPillBg : goldTint, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Menu {
                        ForEach(RouteSpan.quick, id: \.self) { option in
                            Button {
                                Haptics.selection()
                                span = option
                            } label: {
                                if span == option { Label(option.title, systemImage: "checkmark") } else { Text(option.title) }
                            }
                        }
                        Divider()
                        Button {
                            openInlineRangePicker()
                        } label: {
                            Label("自选起止时间…", systemImage: "calendar.badge.clock")
                        }
                        if !pastYears.isEmpty {
                            Divider()
                            ForEach(pastYears, id: \.self) { y in
                                Button {
                                    Haptics.selection()
                                    span = .past(y)
                                } label: {
                                    if span == .past(y) { Label(String(y), systemImage: "checkmark") } else { Text(String(y)) }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                            Text(span.title)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(goldTint, in: Capsule())
                    }

                    if availableKinds.count > 2 {
                        Menu {
                            ForEach(availableKinds) { option in
                                Button {
                                    Haptics.selection()
                                    kind = option
                                } label: {
                                    if kind == option {
                                        Label(option.title, systemImage: "checkmark")
                                    } else {
                                        Label(option.title, systemImage: option.symbol)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: kind.symbol)
                                Text(kind.title)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(kind == .all ? ctrlPrimary : .black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(kind == .all ? ctrlPillBg : kind.tint, in: Capsule())
                        }
                    }

                    Divider().frame(height: 18).overlay(ctrlStroke)

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(totalDistanceText)
                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                            .foregroundColor(ctrlPrimary)
                            .lineLimit(1)
                        Text("\(daysCount) 天")
                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                            .foregroundColor(ctrlSecondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 4)

                    Button {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) { landscapeControlsCollapsed = true }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(ctrlPrimary)
                            .frame(width: 26, height: 26)
                            .background(ctrlPillBg, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起底部栏")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(ctrlStroke, lineWidth: 0.8))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private var placeFilterRow: some View {
        let goldTint = RouteKind.all.tint
        return HStack(spacing: 8) {
            Button {
                Haptics.selection()
                activeSheet = .placePicker
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mappin.and.ellipse")
                    if let place = selectedPlace {
                        Text(place.name).lineLimit(1)
                    } else {
                        Text("全部地点")
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.bold))
                        .opacity(0.75)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundColor(selectedPlace == nil ? ctrlPrimary : .black)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    selectedPlace == nil ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(goldTint),
                    in: Capsule()
                )
                .overlay(Capsule().stroke(selectedPlace == nil ? ctrlStroke : Color.clear, lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            if let place = selectedPlace {
                Button {
                    Haptics.selection()
                    activeSheet = .visitList(place)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                        Text("\(place.visits.count) 次到访")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .opacity(0.7)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(ctrlPrimary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(ctrlStroke, lineWidth: 0.8))
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedPlace = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundColor(ctrlPrimary)
                        .frame(width: 32, height: 32)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(ctrlStroke, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }

    private var hasActiveRouteFilter: Bool {
        selectedPlace != nil || span != .all || kind != .all
    }

    private var bottomControls: some View {
        let goldTint = RouteKind.all.tint
        let spanLabel: String = {
            switch span {
            case .all: return "全部时间"
            case .custom: return "自选时间"
            case .past(let y): return "\(y)年"
            default: return span.title
            }
        }()
        let kindLabel = (kind == .all) ? "全部方式" : kind.title

        return HStack(spacing: 8) {
            Menu {
                ForEach(RouteSpan.quick, id: \.self) { option in
                    Button {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) { span = option }
                    } label: {
                        if span == option {
                            Label(option == .all ? "全部时间" : option.title, systemImage: "checkmark")
                        } else {
                            Text(option == .all ? "全部时间" : option.title)
                        }
                    }
                }
                Divider()
                Button {
                    openInlineRangePicker()
                } label: {
                    Label("自选起止时间…", systemImage: "calendar.badge.clock")
                }
                if !pastYears.isEmpty {
                    Divider()
                    ForEach(pastYears, id: \.self) { y in
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) { span = .past(y) }
                        } label: {
                            if span == .past(y) {
                                Label("\(y)年", systemImage: "checkmark")
                            } else {
                                Text("\(y)年")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "calendar")
                        .font(.caption.weight(.semibold))
                    Text(spanLabel)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .opacity(0.75)
                }
                .font(.footnote.weight(.semibold))
                .foregroundColor(span == .all ? ctrlPrimary : .black)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(
                    span == .all ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(goldTint),
                    in: Capsule()
                )
                .overlay(Capsule().stroke(span == .all ? ctrlStroke : Color.clear, lineWidth: 0.8))
                .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
            }

            if availableKinds.count > 2 {
                Menu {
                    ForEach(availableKinds) { option in
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) { kind = option }
                        } label: {
                            if kind == option {
                                Label(option == .all ? "全部方式" : option.title, systemImage: "checkmark")
                            } else {
                                Label(option == .all ? "全部方式" : option.title, systemImage: option.symbol)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: kind.symbol)
                            .font(.caption.weight(.semibold))
                        Text(kindLabel)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .opacity(0.75)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(kind == .all ? ctrlPrimary : .black)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(
                        kind == .all ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(kind.tint),
                        in: Capsule()
                    )
                    .overlay(Capsule().stroke(kind == .all ? ctrlStroke : Color.clear, lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                }
            }

            if !allPlaces.isEmpty {
                if let place = selectedPlace {
                    Menu {
                        Button {
                            Haptics.selection()
                            activeSheet = .visitList(place)
                        } label: {
                            Label("查看 \(place.visits.count) 次到访", systemImage: "clock")
                        }
                        Button {
                            Haptics.selection()
                            activeSheet = .placePicker
                        } label: {
                            Label("更换地点…", systemImage: "mappin.and.ellipse")
                        }
                        Divider()
                        Button(role: .destructive) {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) { selectedPlace = nil }
                        } label: {
                            Label("清除地点筛选", systemImage: "xmark.circle")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.caption.weight(.semibold))
                            Text(place.name)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .opacity(0.75)
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(goldTint, in: Capsule())
                        .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                    }
                } else {
                    Button {
                        Haptics.selection()
                        activeSheet = .placePicker
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.caption.weight(.semibold))
                            Text("全部地点")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .opacity(0.75)
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(ctrlPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(ctrlStroke, lineWidth: 0.8))
                        .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var spanPicker: some View {
        let goldTint = RouteKind.all.tint
        let isCustomOrPast: Bool = {
            switch span {
            case .past, .custom: return true
            default: return false
            }
        }()
        let menuTitle: String? = {
            switch span {
            case .past(let y): return String(y)
            case .custom: return "自选"
            default: return nil
            }
        }()
        return HStack(spacing: 2) {
            ForEach(RouteSpan.quick, id: \.self) { option in
                let selected = (span == option)
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        span = option
                    }
                } label: {
                    Text(option.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(selected ? .black : ctrlPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background {
                            if selected { Capsule().fill(goldTint) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Menu {
                Button {
                    openInlineRangePicker()
                } label: {
                    Label("自选起止时间…", systemImage: "calendar.badge.clock")
                }
                if !pastYears.isEmpty {
                    Divider()
                    ForEach(pastYears, id: \.self) { y in
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                span = .past(y)
                            }
                        } label: {
                            if span == .past(y) {
                                Label(String(y), systemImage: "checkmark")
                            } else {
                                Text(String(y))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    if let menuTitle {
                        Text(menuTitle)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    Image(systemName: isCustomOrPast ? "chevron.up.chevron.down" : "calendar")
                        .font(isCustomOrPast ? .caption2.weight(.bold) : .footnote.weight(.semibold))
                }
                .font(.footnote.weight(.semibold))
                .foregroundColor(isCustomOrPast ? .black : ctrlPrimary)
                .lineLimit(1)
                .padding(.horizontal, isCustomOrPast ? 9 : 10)
                .padding(.vertical, 8)
                .background {
                    if isCustomOrPast { Capsule().fill(goldTint) }
                }
                .contentShape(Capsule())
            }
            .layoutPriority(1)
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .clipShape(Capsule())
        .overlay(Capsule().stroke(ctrlStroke, lineWidth: 0.8))
        .padding(.horizontal, 16)
    }

    private var emptyOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "point.topright.arrow.triangle.backward.to.point.bottomleft.scurvepath")
                .font(.largeTitle)
                .foregroundColor(ctrlSecondary)
            Text(span == .all && selectedPlace == nil ? "这里还没有路线" : "当前筛选条件下没有路线")
                .font(.headline)
                .foregroundColor(ctrlPrimary)
            Text("切换地点或时间范围试试。")
                .font(.subheadline)
                .foregroundColor(ctrlSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(28)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private var currentDataSignature: String {
        let cFirst = store.chunks.first?.id.uuidString ?? ""
        let cLast = store.chunks.last?.id.uuidString ?? ""
        let cMode = store.chunks.last?.modeRaw ?? ""
        let sFirst = store.stays.first?.id.uuidString ?? ""
        return "\(store.chunks.count)|\(cFirst)|\(cLast)|\(cMode)|\(store.stays.count)|\(sFirst)"
    }

    private var atlasBuildIdentity: String {
        "\(currentDataSignature)|\(requestedStreetToleranceM)"
    }

    private func buildAtlasLines() async {
        #if DEBUG
        let buildStart = CFAbsoluteTimeGetCurrent()
        defer { AtlasTraceBox.shared.time("buildAtlasLines.total", (CFAbsoluteTimeGetCurrent() - buildStart) * 1000) }
        #endif
        let sig = atlasBuildIdentity
        if RoutesAtlasCache.signature == sig, !RoutesAtlasCache.lines.isEmpty {
            allLines = RoutesAtlasCache.lines
            allPlaces = RoutesAtlasCache.places
            isLoaded = true
            recomputeFilteredSummary()
            isAtlasRebuilding = false
            return
        }
        isAtlasRebuilding = true
        let chunks = store.chunks
        let stays = store.stays
        // 必须用任务启动时捕获的同一个值完成构建；不能在构建期间从调参存储读取，
        // 否则地图会先用新容差重绘旧坐标，缓存完成后再重绘一次，污染 FPS 与内存测试。
        let streetTolerance = requestedStreetToleranceM
        let built = await Task.detached(priority: .userInitiated) { () -> ([AtlasLine], [RoutePlace]) in
            let lines = chunks.compactMap { chunk -> AtlasLine? in
                let pts = chunk.points
                guard pts.count >= 2 else { return nil }
                // ⚠️ 逐级简化：city / country 从**上一级已简化的结果**再简化，
                // 而不是各自对原始点独立跑一遍 Douglas-Peucker。
                // 原来每段要跑 3 次全量 DP；现在只有 street 那次碰原始点，
                // 后两级输入已经小了一到两个数量级。容差是逐级放大的，
                // 视觉结果与原来几乎一致，但耗时大幅下降。
                let streetPts = pts.simplified(tolerance: streetTolerance)
                guard streetPts.count >= 2 else { return nil }
                let cityPts = streetPts.simplified(tolerance: 60)
                let countryPts = cityPts.simplified(tolerance: 400)
                let street = streetPts.map { $0.coordinate.onMap }
                let city = cityPts.map { $0.coordinate.onMap }
                let country = countryPts.map { $0.coordinate.onMap }
                return AtlasLine(
                    id: chunk.id.uuidString,
                    start: chunk.startDate,
                    distance: chunk.distance,
                    mode: chunk.mode,
                    // chunk 自带包围盒，直接用，不必再对坐标做 4 次 map + min/max。
                    minLat: chunk.minLatitude,
                    maxLat: chunk.maxLatitude,
                    minLon: chunk.minLongitude,
                    maxLon: chunk.maxLongitude,
                    countryCoords: country.count >= 2 ? country : street,
                    cityCoords: city.count >= 2 ? city : street,
                    streetCoords: street
                )
            }
            .sorted { $0.start < $1.start }
            let places = RoutePlace.all(from: stays)
            return (lines, places)
        }.value
        // ⚠️ detached 任务不可取消：`.task(id: currentDataSignature)` 在签名变化时会取消本 task 并起新任务，
        // 旧任务晚完成若仍写 @State 与全局缓存，界面会回退到过期数据、缓存也会被盖上过期签名。
        guard !Task.isCancelled else { return }
        #if DEBUG
        if abs(AtlasTuningStore.load().streetToleranceM - streetTolerance) > 0.001 {
            AtlasTuningStore.set("streetToleranceM", streetTolerance)
        }
        #endif
        allLines = built.0
        allPlaces = built.1
        isLoaded = true
        #if DEBUG
        AtlasTraceBox.shared.note("数据规模：轨迹段 \(built.0.count) 条")
        #endif
        recomputeFilteredSummary()
        atlasDataToken &+= 1
        isAtlasRebuilding = false
        RoutesAtlasCache.signature = sig
        RoutesAtlasCache.lines = built.0
        RoutesAtlasCache.places = built.1
        RoutesAtlasCache.pastYears = cachedPastYears
        RoutesAtlasCache.availableKinds = cachedAvailableKinds
        RoutesAtlasCache.daysCount = cachedDaysCount
        RoutesAtlasCache.totalDistanceText = cachedTotalDistanceText
        RoutesAtlasCache.countryOverlayCache.removeAll()
    }

    private func openInlineRangePicker() {
        let cal = Calendar.current
        let base = span.interval() ?? DateInterval(start: Date().addingTimeInterval(-7 * 86_400), end: Date())
        let earliestDay = allLines.first.map { cal.startOfDay(for: $0.start) } ?? .distantPast
        let s = max(earliestDay, cal.startOfDay(for: base.start))
        let adjustedEnd = max(s, base.end.addingTimeInterval(-1))
        let e = min(cal.startOfDay(for: Date()), cal.startOfDay(for: adjustedEnd))
        customStartDate = s
        customEndDate = max(s, e)
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.18)) {
            showInlineRangePicker = true
        }
    }

    private func applyCustomDateRange(start: Date, end: Date) {
        let cal = Calendar.current
        let s = cal.startOfDay(for: start)
        let eDay = cal.startOfDay(for: max(s, end))
        let e = cal.date(byAdding: .day, value: 1, to: eDay) ?? eDay.addingTimeInterval(86_400)
        span = .custom(DateInterval(start: s, end: e))
    }

    private var inlineRangePickerCard: some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let earliestDay = allLines.first.map { cal.startOfDay(for: $0.start) } ?? .distantPast
        let startBinding = Binding<Date>(
            get: { customStartDate },
            set: { newStart in
                let clamped = min(today, max(earliestDay, cal.startOfDay(for: newStart)))
                customStartDate = clamped
                if customEndDate < clamped { customEndDate = clamped }
                applyCustomDateRange(start: customStartDate, end: customEndDate)
            }
        )
        let endBinding = Binding<Date>(
            get: { customEndDate },
            set: { newEnd in
                let clamped = min(today, max(customStartDate, cal.startOfDay(for: newEnd)))
                customEndDate = clamped
                applyCustomDateRange(start: customStartDate, end: customEndDate)
            }
        )

        return VStack(spacing: 8) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("开始")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(ctrlSecondary)
                    DatePicker("开始", selection: startBinding, in: earliestDay...today, displayedComponents: .date)
                        .labelsHidden()
                        .datePickerStyle(.compact)
                }
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showInlineRangePicker = false
                    }
                } label: {
                    Text("完成")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RouteKind.all.tint, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Divider().overlay(ctrlStroke)
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("结束")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(ctrlSecondary)
                    DatePicker("结束", selection: endBinding, in: customStartDate...today, displayedComponents: .date)
                        .labelsHidden()
                        .datePickerStyle(.compact)
                }
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        span = .all
                        showInlineRangePicker = false
                    }
                } label: {
                    Text("全部")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(ctrlPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ctrlPillBg, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 310)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(ctrlStroke, lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .padding(.horizontal, 16)
    }
}

// MARK: - Place Picker, Visit List & Custom Date Range Sheets

private struct RoutePlacePickerSheet: View {
    let places: [RoutePlace]
    let chosen: RoutePlace?
    let onPick: (RoutePlace?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [RoutePlace] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return places }
        return places.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Button {
                            onPick(nil)
                            dismiss()
                        } label: {
                            HStack {
                                Label("全部地点", systemImage: "globe.asia.australia.fill")
                                    .foregroundColor(.primary)
                                Spacer()
                                if chosen == nil {
                                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }

                ForEach(RoutePlace.Level.allCases, id: \.self) { level in
                    let items = filtered.filter { $0.level == level }
                    if !items.isEmpty {
                        Section(level.title) {
                            ForEach(items) { item in
                                Button {
                                    onPick(item)
                                    dismiss()
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name)
                                                .foregroundColor(.primary)
                                            Text("\(item.days) 天 · \(item.visits.count) 次到访")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                        if chosen?.id == item.id {
                                            Image(systemName: "checkmark").foregroundColor(.accentColor)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索国家、省份或城市")
            .navigationTitle("按地点筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct RouteVisitListSheet: View {
    let place: RoutePlace
    let lines: [AllRoutesMapScreen.AtlasLine]
    let currentSpan: AllRoutesMapScreen.RouteSpan
    let onPick: (AllRoutesMapScreen.RouteSpan) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        onPick(.all)
                        dismiss()
                    } label: {
                        HStack {
                            Text("全部 \(place.visits.count) 次到访")
                                .foregroundColor(.primary)
                            Spacer()
                            if currentSpan == .all {
                                Image(systemName: "checkmark").foregroundColor(.accentColor)
                            }
                        }
                    }
                }

                Section("按到访时段查看") {
                    ForEach(place.visits.reversed(), id: \.self) { visit in
                        let dist = lines.filter { $0.start >= visit.start && $0.start < visit.end }.reduce(0.0) { $0 + $1.distance }
                        let days = max(1, Int((visit.duration / 86_400).rounded()))
                        Button {
                            onPick(.custom(visit))
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(AllRoutesMapScreen.formatDateInterval(visit))
                                        .foregroundColor(.primary)
                                    Text("\(days) 天 · \(Formatters.distance(dist))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if case .custom(let cur) = currentSpan, cur == visit {
                                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(place.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

@MainActor
private enum RoutesAtlasCache {
    static var signature: String = ""
    static var lines: [AllRoutesMapScreen.AtlasLine] = []
    static var places: [RoutePlace] = []
    static var pastYears: [Int] = []
    static var availableKinds: [AllRoutesMapScreen.RouteKind] = AllRoutesMapScreen.RouteKind.allCases
    static var daysCount: Int = 0
    static var totalDistanceText: String = "0 米"
    static var countryOverlayCache: [String: [MKOverlay]] = [:]
}

// MARK: - Multi-Layer Glowing MKMapView

private struct AllRoutesMKMapView: UIViewRepresentable {
    let lines: [AllRoutesMapScreen.AtlasLine]
    let kind: AllRoutesMapScreen.RouteKind
    let focus: String
    let fitsWhole: Bool
    let everywhere: [AllRoutesMapScreen.AtlasLine]
    let mapStyle: RoutesBaseMapStyle
    var unifiedStyle: UnifiedBaseMapStyle = .night
    let isLightMap: Bool
    let initialRegion: MKCoordinateRegion?
    let recenterToken: Int
    /// 筛选条件变化时递增，coordinator 据此用**最新数据**重新取景
    var frameToken: Int = 0
    /// 轨迹缓存重建完成后递增，coordinator 据此丢弃按旧坐标建立的 overlay。
    var dataToken: Int = 0
    var tuningToken: String = ""
    let captureProxy: RoutesMapCaptureProxy
    var sharedHost: UnifiedSharedMapHost? = nil
    var onRegionChanged: ((MKCoordinateRegion) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        if let host = sharedHost {
            let map = host.mapView
            context.coordinator.attachedMap = map
            map.delegate = context.coordinator
            map.isScrollEnabled = true
            map.isZoomEnabled = true
            map.showsUserLocation = false
            UnifiedSharedMapHost.applyStyle(unifiedStyle, to: map, excludingPOIs: false)
            captureProxy.mapView = map
            if host.hasFramedInitial {
                context.coordinator.markExternallyFramed()
            } else if let initialRegion {
                map.setRegion(initialRegion, animated: false)
                context.coordinator.markExternallyFramed()
                host.hasFramedInitial = true
            }
            let driver = UIView(frame: .zero)
            driver.isHidden = true
            driver.isUserInteractionEnabled = false
            return driver
        }

        let map = MKMapView()
        map.delegate = context.coordinator
        applyMapStyle(mapStyle, to: map)
        map.showsUserLocation = false
        map.isPitchEnabled = false
        map.showsCompass = false
        map.showsScale = false
        map.layoutMargins = .zero
        captureProxy.mapView = map
        if let initialRegion {
            map.setRegion(initialRegion, animated: false)
            context.coordinator.markExternallyFramed()
        }
        return map
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let map = sharedHost?.mapView ?? (uiView as? MKMapView) else { return }
        if map.delegate !== context.coordinator {
            map.delegate = context.coordinator
        }
        captureProxy.mapView = map
        if sharedHost != nil {
            UnifiedSharedMapHost.applyStyle(unifiedStyle, to: map, excludingPOIs: false)
        } else {
            applyMapStyle(mapStyle, to: map)
        }
        context.coordinator.onRegionChanged = onRegionChanged
        context.coordinator.update(map, lines: lines, kind: kind, isLightMap: isLightMap, focus: focus, fitsWhole: fitsWhole, everywhere: everywhere, recenterToken: recenterToken, frameToken: frameToken, dataToken: dataToken, tuningToken: tuningToken)
        if sharedHost != nil && (!lines.isEmpty || !everywhere.isEmpty) {
            sharedHost?.hasFramedInitial = true
        }
    }

    private func applyMapStyle(_ style: RoutesBaseMapStyle, to map: MKMapView) {
        switch style {
        case .night:
            if map.overrideUserInterfaceStyle != .dark { map.overrideUserInterfaceStyle = .dark }
            if !(map.preferredConfiguration is MKStandardMapConfiguration) {
                let cfg = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
                cfg.pointOfInterestFilter = .excludingAll
                cfg.showsTraffic = false
                map.preferredConfiguration = cfg
            }
        case .standard:
            if map.overrideUserInterfaceStyle != .unspecified { map.overrideUserInterfaceStyle = .unspecified }
            if !(map.preferredConfiguration is MKStandardMapConfiguration) {
                let cfg = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
                cfg.pointOfInterestFilter = .excludingAll
                cfg.showsTraffic = false
                map.preferredConfiguration = cfg
            }
        case .satellite:
            if map.overrideUserInterfaceStyle != .dark { map.overrideUserInterfaceStyle = .dark }
            if !(map.preferredConfiguration is MKHybridMapConfiguration) {
                let cfg = MKHybridMapConfiguration(elevationStyle: .flat)
                cfg.pointOfInterestFilter = .excludingAll
                map.preferredConfiguration = cfg
            }
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        coordinator.onRegionChanged = nil
        if let map = coordinator.attachedMap ?? (uiView as? MKMapView) {
            // 只移除本 coordinator 加过的覆盖层。三模式共享同一个 MKMapView，
            // 无条件 map.removeOverlays(map.overlays) 会把别的模式刚画好的图层一起删掉，
            // 表现为「轨迹 → 地点 → 轨迹」后轨迹消失。
            if !coordinator.appliedOverlays.isEmpty {
                map.removeOverlays(coordinator.appliedOverlays)
            }
            if map.delegate === coordinator {
                map.delegate = nil
            }
        }
        coordinator.cleanup()
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var attachedMap: MKMapView?
        private var lines: [AllRoutesMapScreen.AtlasLine] = []
        private var kind: AllRoutesMapScreen.RouteKind = .all
        private var isLightMap = false
        private var focus = ""
        private var framed = false
        private var atHome = false
        private var lastRecenterToken = 0
        private var lastFrameToken = 0
        private var lastDataToken = 0
        private var lastTuningToken = ""
        private var drawnDetail: AllRoutesMapScreen.AtlasLine.Detail?
        private var drawnIsLightMap: Bool?
        private var drawnKind: AllRoutesMapScreen.RouteKind?
        private var drawnBox: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double)?
        private var drawnTolerance: Double = 0
        private var rendererCache: [ObjectIdentifier: MKOverlayRenderer] = [:]
        private var redrawGeneration: Int = 0
        private var countryCache: [String: [MKOverlay]] = [:]
        /// 后台正在重建 overlay。重建期间不再并发再起一次（连续拖动/缩放时每次区域变化都会触发重建，
        /// 几份重建同时跑会让内存和 CPU 成倍叠加），改为记下来，等这次重建落地后再补一次重绘。
        private var isBuilding = false
        private var needsRedrawAfterBuild = false
        var appliedOverlays: [MKOverlay] = []
        private var memoryWarningObserver: NSObjectProtocol?
        var onRegionChanged: ((MKCoordinateRegion) -> Void)?
        var isDismantled = false

        override init() {
            super.init()
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.countryCache.removeAll()
                Task { @MainActor in RoutesAtlasCache.countryOverlayCache.removeAll() }
            }
        }

        deinit {
            if let memoryWarningObserver {
                NotificationCenter.default.removeObserver(memoryWarningObserver)
            }
        }

        func markExternallyFramed() {
            framed = true
        }

        func cleanup() {
            redrawGeneration += 1
            lines = []
            countryCache = [:]
            appliedOverlays = []
            rendererCache = [:]
            drawnDetail = nil
            drawnIsLightMap = nil
            drawnKind = nil
            drawnBox = nil
            drawnTolerance = 0
            if let memoryWarningObserver {
                NotificationCenter.default.removeObserver(memoryWarningObserver)
                self.memoryWarningObserver = nil
            }
        }

        func update(_ map: MKMapView, lines: [AllRoutesMapScreen.AtlasLine], kind: AllRoutesMapScreen.RouteKind,
                    isLightMap: Bool, focus: String, fitsWhole: Bool, everywhere: [AllRoutesMapScreen.AtlasLine], recenterToken: Int, frameToken: Int = 0, dataToken: Int = 0, tuningToken: String = "") {
            #if DEBUG
            AtlasTraceBox.shared.time("updateUIView.call", 0)
            let updateStart = CFAbsoluteTimeGetCurrent()
            defer { AtlasTraceBox.shared.time("updateUIView.total", (CFAbsoluteTimeGetCurrent() - updateStart) * 1000) }
            #endif
            let changed = lines.count != self.lines.count
                || lines.first?.id != self.lines.first?.id
                || lines.last?.id != self.lines.last?.id
                || kind != self.kind
                || isLightMap != self.isLightMap
                || lines.last?.distance != self.lines.last?.distance

            let forceRecenter = recenterToken != lastRecenterToken
            lastRecenterToken = recenterToken
            let reframeRequested = frameToken != lastFrameToken
            lastFrameToken = frameToken
            let dataChanged = dataToken != lastDataToken
            lastDataToken = dataToken
            if tuningToken != lastTuningToken {
                lastTuningToken = tuningToken
                redrawGeneration += 1
                countryCache = [:]
                RoutesAtlasCache.countryOverlayCache.removeAll()
                drawnDetail = nil
                drawnIsLightMap = nil
                drawnKind = nil
                drawnBox = nil
                drawnTolerance = 0
            }
            if dataChanged {
                redrawGeneration += 1
                countryCache = [:]
                RoutesAtlasCache.countryOverlayCache.removeAll()
                drawnDetail = nil
                drawnIsLightMap = nil
                drawnKind = nil
                drawnBox = nil
                drawnTolerance = 0
            }
            // 只认「筛选变了」的显式信号：此时传进来的 lines 已经是按新筛选重算过的数据。
            // （旧的 focus/kind 比对会先用旧数据取景一次，之后换了数据却不再取景。）
            let refilter = ((reframeRequested || forceRecenter) && !lines.isEmpty)
            self.lines = lines
            self.kind = kind
            self.isLightMap = isLightMap
            self.focus = focus
            if changed {
                redrawGeneration += 1
                countryCache = [:]
                drawnDetail = nil
                drawnIsLightMap = nil
                drawnKind = nil
                drawnBox = nil
                drawnTolerance = 0
            }

            let padding = UIEdgeInsets(top: 56, left: 24, bottom: 68, right: 24)
            if !framed, !lines.isEmpty {
                framed = true
                map.setVisibleMapRect(fitsWhole ? Self.whole(lines) : Self.framing(lines), edgePadding: padding, animated: atHome)
            } else if !framed, !atHome, !everywhere.isEmpty {
                atHome = true
                map.setVisibleMapRect(Self.framing(everywhere), edgePadding: padding, animated: false)
            } else if refilter {
                let rect = fitsWhole
                    ? Self.whole(lines)
                    : (kind == .onFoot || kind == .cycling ? Self.busiestPlace(lines) : Self.framing(lines))
                map.setVisibleMapRect(rect, edgePadding: padding, animated: true)
            }
            redraw(map)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            redraw(mapView)
            if !isDismantled, mapView.bounds.width > 10 && mapView.bounds.height > 10 {
                let region = mapView.region
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isDismantled else { return }
                    self.onRegionChanged?(region)
                }
            }
        }

        private func detail(for map: MKMapView) -> AllRoutesMapScreen.AtlasLine.Detail {
            let span = map.region.span.latitudeDelta
            return span > 5 ? .country : (span > 0.3 ? .city : .street)
        }

        private func redraw(_ map: MKMapView) {
            #if DEBUG
            AtlasTraceBox.shared.time("redraw.call", 0)
            let redrawStart = CFAbsoluteTimeGetCurrent()
            defer { AtlasTraceBox.shared.time("redraw.total", (CFAbsoluteTimeGetCurrent() - redrawStart) * 1000) }
            #endif
            let det = detail(for: map)
            let currentKind = kind
            let currentIsLight = isLightMap
            let mpp = Self.metersPerPoint(for: map)
            let params = AtlasParams.current

            if det == .country {
                // ⚠️ 1.9.48 曾在这里按可见范围裁剪 + 把包围盒写进缓存键，实测是负收益：
                // country 级每 pt 约 1.8km、纬度跨度 >5°，缓冲 1.4 倍后裁剪框约等于整个数据范围，
                // 2155 条只筛到 1964 条（-9%），缓存键却多了一维、更容易失效。已回退。
                if drawnDetail == .country, drawnIsLightMap == currentIsLight, drawnKind == currentKind {
                    return
                }
                // 重建期间不再并发再起一次，等这次落地后补一次重绘
                guard !isBuilding else { needsRedrawAfterBuild = true; return }
                drawnDetail = .country
                drawnIsLightMap = currentIsLight
                drawnKind = currentKind
                drawnBox = nil
                drawnTolerance = Self.tolerance(for: .country, metersPerPoint: mpp, params: params)
                let tolBucket = SafeNumber.int((drawnTolerance / 200.0).rounded()) * 200

                let cacheKey = "country|\(lines.count)|\(lines.first?.id ?? "")|\(lines.last?.id ?? "")|\(currentIsLight)|\(currentKind.rawValue)|\(tolBucket)"
                if let cached = countryCache[cacheKey] ?? RoutesAtlasCache.countryOverlayCache[cacheKey] {
                    countryCache[cacheKey] = cached
                    applyOverlays(cached, to: map)
                    return
                }
                let snapshotLines = lines
                if snapshotLines.count > 200 {
                    redrawGeneration += 1
                    let gen = redrawGeneration
                    isBuilding = true
                    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak map] in
                        let overlays = atlasMeasure("build.async") {
                            Self.buildOverlays(snapshotLines, detail: .country, kind: currentKind, isLightMap: currentIsLight, metersPerPoint: mpp, clipBox: nil)
                        }
                        DispatchQueue.main.async {
                            guard let self, let map, !self.isDismantled else { return }
                            self.isBuilding = false
                            guard self.redrawGeneration == gen else { self.redrawIfNeeded(map); return }
                            self.countryCache[cacheKey] = overlays
                            if RoutesAtlasCache.countryOverlayCache.count >= 4 {
                                RoutesAtlasCache.countryOverlayCache.removeAll()
                            }
                            RoutesAtlasCache.countryOverlayCache[cacheKey] = overlays
                            self.applyOverlays(overlays, to: map)
                            self.redrawIfNeeded(map)
                        }
                    }
                } else {
                    let overlays = atlasMeasure("build.sync") {
                        Self.buildOverlays(snapshotLines, detail: .country, kind: currentKind, isLightMap: currentIsLight, metersPerPoint: mpp, clipBox: nil)
                    }
                    countryCache[cacheKey] = overlays
                    if RoutesAtlasCache.countryOverlayCache.count >= 4 {
                        RoutesAtlasCache.countryOverlayCache.removeAll()
                    }
                    RoutesAtlasCache.countryOverlayCache[cacheKey] = overlays
                    applyOverlays(overlays, to: map)
                }
                return
            }

            let region = map.region
            let halfLat = max(0.002, region.span.latitudeDelta * 0.55)
            let halfLon = max(0.002, region.span.longitudeDelta * 0.55)
            let visMinLat = region.center.latitude - halfLat
            let visMaxLat = region.center.latitude + halfLat
            let visMinLon = region.center.longitude - halfLon
            let visMaxLon = region.center.longitude + halfLon
            let tol = Self.tolerance(for: det, metersPerPoint: mpp, params: params)

            let ratio = drawnTolerance > 0 ? tol / drawnTolerance : 0
            let toleranceStable = ratio > 0.5 && ratio < 2.0
            if drawnDetail == det,
               drawnIsLightMap == currentIsLight,
               drawnKind == currentKind,
               toleranceStable,
               let box = drawnBox,
               visMinLat >= box.minLat, visMaxLat <= box.maxLat,
               visMinLon >= box.minLon, visMaxLon <= box.maxLon {
                #if DEBUG
                AtlasTraceBox.shared.time("redraw.earlyReturn", 0)
                #endif
                return
            }
            // 重建期间不再并发再起一次，等这次落地后补一次重绘
            guard !isBuilding else { needsRedrawAfterBuild = true; return }

            let bufLat = max(0.01, region.span.latitudeDelta * params.bufferScale)
            let bufLon = max(0.01, region.span.longitudeDelta * params.bufferScale)
            let box = (
                minLat: region.center.latitude - bufLat,
                maxLat: region.center.latitude + bufLat,
                minLon: region.center.longitude - bufLon,
                maxLon: region.center.longitude + bufLon
            )
            // 折线按这个框裁剪：每条折线的包围盒都被限制在「可见范围 + 缓冲」里，
            // MapKit 就不会因为一条跨省的长线去分配巨大的渲染画布（足迹页内存暴涨的主因）。
            let clipBox = AtlasClipBox(minLat: box.minLat, maxLat: box.maxLat, minLon: box.minLon, maxLon: box.maxLon)
            drawnDetail = det
            drawnIsLightMap = currentIsLight
            drawnKind = currentKind
            drawnBox = box
            drawnTolerance = tol

            let visible = atlasMeasure("redraw.filter") {
                lines.filter {
                    $0.maxLat >= box.minLat && $0.minLat <= box.maxLat &&
                    $0.maxLon >= box.minLon && $0.minLon <= box.maxLon
                }
            }
            let clustered = atlasMeasure("redraw.cluster") { Self.cluster(visible, metersPerPoint: mpp, params: params) }
            var drawn = clustered.lines
            let weights = clustered.weights
            // 预算截断前的条数。降级判定与密度容差必须按它算：
            // 旧实现用截断后的 `drawn.count`（≤ maxVisibleLines = 300）去比 3000 / 300 / 800，
            // 三个阈值永假 —— 街道级降级简化与密度放大全部失效，密集区域反而更吃内存。
            let preBudgetCount = drawn.count
            if drawn.count > params.maxVisibleLines {
                let sorted: [AllRoutesMapScreen.AtlasLine]
                switch params.budgetStrategy {
                case 1: // 冷门优先：经过次数少优先（同次数按里程长优先）
                    sorted = drawn.sorted {
                        let w0 = weights[$0.id] ?? 1
                        let w1 = weights[$1.id] ?? 1
                        return w0 != w1 ? w0 < w1 : $0.distance > $1.distance
                    }
                case 2: // 长途优先
                    sorted = drawn.sorted { $0.distance > $1.distance }
                default: // 0: 常走优先
                    sorted = drawn.sorted { (weights[$0.id] ?? 1) > (weights[$1.id] ?? 1) }
                }
                drawn = Array(sorted.prefix(params.maxVisibleLines))
            }
            #if DEBUG
            let merged = visible.count - clustered.lines.count
            AtlasTraceBox.shared.note("聚类 \(visible.count)→\(clustered.lines.count)条(合并\(merged)) 预算后=\(drawn.count)")
            #endif
            let level: AllRoutesMapScreen.AtlasLine.Detail = (det == .street && preBudgetCount > 3_000) ? .city : det
            if drawn.count > 200 {
                redrawGeneration += 1
                let gen = redrawGeneration
                isBuilding = true
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak map] in
                    let overlays = atlasMeasure("build.async") {
                        Self.buildOverlays(drawn, detail: level, kind: currentKind, isLightMap: currentIsLight, metersPerPoint: mpp, densityCount: preBudgetCount, clipBox: clipBox)
                    }
                    DispatchQueue.main.async {
                        guard let self, let map, !self.isDismantled else { return }
                        self.isBuilding = false
                        guard self.redrawGeneration == gen else { self.redrawIfNeeded(map); return }
                        self.applyOverlays(overlays, to: map)
                        self.redrawIfNeeded(map)
                    }
                }
            } else {
                let overlays = atlasMeasure("build.sync") {
                    Self.buildOverlays(drawn, detail: level, kind: currentKind, isLightMap: currentIsLight, metersPerPoint: mpp, densityCount: preBudgetCount, clipBox: clipBox)
                }
                applyOverlays(overlays, to: map)
            }
        }

        /// 重建期间被跳过的重绘：等这次重建落地后补一次。
        private func redrawIfNeeded(_ map: MKMapView) {
            guard needsRedrawAfterBuild else { return }
            needsRedrawAfterBuild = false
            redraw(map)
        }

        private func applyOverlays(_ overlays: [MKOverlay], to map: MKMapView) {
            if !appliedOverlays.isEmpty {
                for old in appliedOverlays {
                    rendererCache.removeValue(forKey: ObjectIdentifier(old))
                }
                atlasMeasure("apply.remove") { map.removeOverlays(appliedOverlays) }
            }
            appliedOverlays = overlays
            if !overlays.isEmpty {
                atlasMeasure("apply.add") { map.addOverlays(overlays, level: .aboveRoads) }
            }
        }

        private static func metersPerPoint(for map: MKMapView) -> Double {
            let height = map.bounds.height > 10 ? Double(map.bounds.height) : 800.0
            return map.region.span.latitudeDelta * 111_320.0 / height
        }

        private static func tolerance(for detail: AllRoutesMapScreen.AtlasLine.Detail,
                                      metersPerPoint: Double,
                                      params: AtlasParams) -> Double {
            let baseline: Double = (detail == .street) ? params.streetToleranceM : ((detail == .city) ? 60 : 400)
            return Swift.max(baseline, metersPerPoint * params.tolerancePt)
        }

        static func cluster(_ lines: [AllRoutesMapScreen.AtlasLine],
                            metersPerPoint: Double,
                            params: AtlasParams) -> (lines: [AllRoutesMapScreen.AtlasLine], weights: [String: Int]) {
            guard lines.count > 1 else { return (lines, [:]) }
            let cellDeg = Swift.max(metersPerPoint * params.clusterCellPt / 111_320.0, 0.0002)
            var best: [String: AllRoutesMapScreen.AtlasLine] = [:]
            var counts: [String: Int] = [:]
            for line in lines {
                let midLat = (line.minLat + line.maxLat) / 2
                let midLon = (line.minLon + line.maxLon) / 2
                // 包围盒来自库里的轨迹点，可能是 NaN；Int(Double) 遇 NaN 会直接崩溃，统一走 SafeNumber
                let key = "\(SafeNumber.int(midLat / cellDeg, rounding: .down))|\(SafeNumber.int(midLon / cellDeg, rounding: .down))"
                counts[key, default: 0] += 1
                if let existing = best[key] {
                    if line.distance > existing.distance { best[key] = line }
                } else {
                    best[key] = line
                }
            }
            var weights: [String: Int] = [:]
            var result: [AllRoutesMapScreen.AtlasLine] = []
            result.reserveCapacity(best.count)
            for (key, line) in best {
                weights[line.id] = counts[key] ?? 1
                result.append(line)
            }
            return (result, weights)
        }

        private static func buildOverlays(_ lines: [AllRoutesMapScreen.AtlasLine],
                                          detail: AllRoutesMapScreen.AtlasLine.Detail,
                                          kind: AllRoutesMapScreen.RouteKind,
                                          isLightMap: Bool,
                                          metersPerPoint: Double,
                                          densityCount: Int? = nil,
                                          clipBox: AtlasClipBox?) -> [MKOverlay] {
            guard !lines.isEmpty else { return [] }
            let params = AtlasParams.current
            // 密度判定必须用**预算截断前**的条数：lines 可能已被 maxVisibleLines（默认 300）截断，
            // 用它去比 densityMidCount(300) / densityHighCount(800) 会让两个阈值永假。
            let densityCount = densityCount ?? lines.count
            let densityBoost: Double = {
                guard detail != .country else { return 1.0 }
                if densityCount > params.densityHighCount { return params.densityHighBoost }
                if densityCount > params.densityMidCount { return params.densityMidBoost }
                return 1.0
            }()
            let tol = tolerance(for: detail, metersPerPoint: metersPerPoint, params: params) * densityBoost
            var minLat = Double.greatestFiniteMagnitude, maxLat = -Double.greatestFiniteMagnitude
            var minLon = Double.greatestFiniteMagnitude, maxLon = -Double.greatestFiniteMagnitude
            for l in lines {
                if l.minLat < minLat { minLat = l.minLat }
                if l.maxLat > maxLat { maxLat = l.maxLat }
                if l.minLon < minLon { minLon = l.minLon }
                if l.maxLon > maxLon { maxLon = l.maxLon }
            }
            let cell = Swift.max(Swift.max(maxLat - minLat, maxLon - minLon), 0.0001) / Swift.max(params.gridDivisions, 1)
            var groups: [String: (color: UIColor, flying: Bool, lines: [MKPolyline])] = [:]
            var totalCoords = 0
            var geodesicCount = 0
            for line in lines {
                let raw = line.coordinates(for: detail)
                // 先按可见范围裁剪成若干段，再逐段简化：裁剪后每条折线的包围盒都被限制在可见范围 + 缓冲里，
                // MapKit 不会因为一条跨省的长线去分配巨大的渲染画布（足迹页内存暴涨的主因）。
                let pieces = clipBox.map { AtlasClipBox.segments(of: raw, in: $0) } ?? [raw]
                let c = kind.lineColor(for: line.mode, isLightMap: isLightMap)
                let cLat = SafeNumber.int(((line.minLat + line.maxLat) * 0.5 - minLat) / cell, rounding: .towardZero)
                let cLon = SafeNumber.int(((line.minLon + line.maxLon) * 0.5 - minLon) / cell, rounding: .towardZero)
                let key = "\(line.mode == .flying)|\(cLat)|\(cLon)|\(c.description)"
                for piece in pieces {
                    let coords = piece.simplifiedCoords(tolerance: tol)
                    guard coords.count > 1 else { continue }
                    totalCoords += coords.count
                    var mutable = coords
                    let polyline: MKPolyline
                    // geodesicOff=1 时飞行线降级成普通折线：MKGeodesicPolyline 要做大圆插值，
                    // 渲染时还会再细分，跨省长线尤其贵。
                    if line.mode == .flying && params.geodesicOff < 0.5 {
                        geodesicCount += 1
                        polyline = MKGeodesicPolyline(coordinates: &mutable, count: mutable.count)
                    } else {
                        polyline = MKPolyline(coordinates: &mutable, count: mutable.count)
                    }
                    if var g = groups[key] {
                        g.lines.append(polyline)
                        groups[key] = g
                    } else {
                        groups[key] = (c, line.mode == .flying, [polyline])
                    }
                }
            }
            if groups.count > params.maxGroups {
                var merged: [String: (color: UIColor, flying: Bool, lines: [MKPolyline])] = [:]
                for g in groups.values {
                    let k = "\(g.flying)|\(g.color.description)"
                    if var m = merged[k] {
                        m.lines.append(contentsOf: g.lines)
                        merged[k] = m
                    } else {
                        merged[k] = g
                    }
                }
                groups = merged
            }
            // 不再画 halo 描边层：它和本体各占一套渲染器与路径缓存，几十万点时内存直接翻倍。
            var cores: [MKOverlay] = []
            for group in groups.values {
                cores.append(AtlasRouteOverlay(group.lines, color: group.color, flying: group.flying, detail: detail))
            }
            #if DEBUG
            AtlasTraceBox.shared.record(
                level: detail.rawValue,
                stats: "可见折线=\(lines.count) overlay=\(cores.count) 分组=\(groups.count) "
                    + "总坐标点=\(totalCoords) 测地线=\(geodesicCount) 容差=\(Int(tol))m "
                    + "每pt=\(String(format: "%.1f", metersPerPoint))m 内存=\(Int(DebugPerfMonitor.readPhysFootprintMB()))MB"
            )
            #endif
            return cores
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let overlay = overlay as? AtlasRouteOverlay else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let key = ObjectIdentifier(overlay)
            if let cached = rendererCache[key] {
                #if DEBUG
                AtlasTraceBox.shared.time("rendererFor.hit", 0)
                #endif
                return cached
            }
            #if DEBUG
            AtlasTraceBox.shared.time("rendererFor.miss", 0)
            #endif
            let r = atlasMeasure("rendererFor.new") { MKMultiPolylineRenderer(multiPolyline: overlay) }
            let params = AtlasParams.current
            let fine = overlay.detail == .street
            // 调到 1.0 时全部不透明（含飞行线）；否则飞行线沿用原来的 0.55。
            let alpha = params.strokeAlpha >= 1.0 ? 1.0 : (overlay.flying ? 0.55 : params.strokeAlpha)
            r.strokeColor = overlay.color.withAlphaComponent(CGFloat(alpha))
            let baseWidth: CGFloat = overlay.flying ? 1.2 : (fine ? 2.2 : 1.6)
            r.lineWidth = baseWidth
            let useRound = fine && params.roundCaps >= 0.5
            r.lineCap = useRound ? .round : .butt
            r.lineJoin = useRound ? .round : .miter
            if overlay.flying {
                r.lineDashPattern = [3, 6]
            }
            rendererCache[key] = r
            return r
        }

        private static func whole(_ lines: [AllRoutesMapScreen.AtlasLine]) -> MKMapRect {
            return framing(lines)
        }

        private static func busiestPlace(_ lines: [AllRoutesMapScreen.AtlasLine]) -> MKMapRect {
            let cells = Dictionary(grouping: lines) { line in
                [SafeNumber.int(((line.minLat + line.maxLat) / 2).rounded()), SafeNumber.int(((line.minLon + line.maxLon) / 2).rounded())]
            }
            var rect = MKMapRect.null
            for line in cells.values.max(by: { $0.count < $1.count }) ?? [] {
                for c in [
                    CLLocationCoordinate2D(latitude: line.minLat, longitude: line.minLon),
                    CLLocationCoordinate2D(latitude: line.maxLat, longitude: line.maxLon)
                ] {
                    rect = rect.union(MKMapRect(origin: MKMapPoint(c), size: MKMapSize(width: 0, height: 0)))
                }
            }
            let minimum = 2_000 * MKMapPointsPerMeterAtLatitude(rect.origin.coordinate.latitude)
            guard rect.width < minimum, rect.height < minimum else { return rect }
            return MKMapRect(x: rect.midX - minimum / 2, y: rect.midY - minimum / 2, width: minimum, height: minimum)
        }

        private static func framing(_ lines: [AllRoutesMapScreen.AtlasLine]) -> MKMapRect {
            let ground = lines.filter { $0.mode != .flying }
            let rawPool = ground.isEmpty ? lines : ground
            let pool = rawPool.filter {
                abs($0.minLat) <= 85 && abs($0.maxLat) <= 85
                    && abs($0.minLon) <= 180 && abs($0.maxLon) <= 180
                    && !(abs($0.minLat) < 0.5 && abs($0.minLon) < 0.5 && abs($0.maxLat) < 0.5 && abs($0.maxLon) < 0.5)
            }
            guard !pool.isEmpty else { return MKMapRect.world }

            let allMinLat = pool.map(\.minLat).min() ?? 0
            let allMaxLat = pool.map(\.maxLat).max() ?? 0
            let allMinLon = pool.map(\.minLon).min() ?? 0
            let allMaxLon = pool.map(\.maxLon).max() ?? 0

            let target: [AllRoutesMapScreen.AtlasLine]
            let medLat: Double
            if (allMaxLon - allMinLon) <= 50 && (allMaxLat - allMinLat) <= 32 {
                target = pool
                medLat = (allMinLat + allMaxLat) / 2
            } else {
                let lats = pool.map { ($0.minLat + $0.maxLat) / 2 }.sorted()
                let lons = pool.map { ($0.minLon + $0.maxLon) / 2 }.sorted()
                medLat = lats[lats.count / 2]
                let medLon = lons[lons.count / 2]
                let main = pool.filter {
                    abs(($0.minLat + $0.maxLat) / 2 - medLat) <= 22 && abs(($0.minLon + $0.maxLon) / 2 - medLon) <= 32
                }
                target = main.isEmpty ? pool : main
            }
            var rect = MKMapRect.null
            for line in target {
                for c in [
                    CLLocationCoordinate2D(latitude: line.minLat, longitude: line.minLon),
                    CLLocationCoordinate2D(latitude: line.maxLat, longitude: line.maxLon)
                ] {
                    rect = rect.union(MKMapRect(origin: MKMapPoint(c), size: MKMapSize(width: 0, height: 0)))
                }
            }
            let minimum = 4_000 * MKMapPointsPerMeterAtLatitude(medLat)
            if rect.width < minimum || rect.height < minimum {
                let side = max(rect.width, rect.height, minimum)
                rect = MKMapRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            }
            return rect
        }
    }
}

private final class AtlasDuskOverlay: MKPolygon {
    static func world() -> AtlasDuskOverlay {
        let w = MKMapRect.world
        var corners = [
            MKMapPoint(x: w.minX, y: w.minY),
            MKMapPoint(x: w.maxX, y: w.minY),
            MKMapPoint(x: w.maxX, y: w.maxY),
            MKMapPoint(x: w.minX, y: w.maxY)
        ]
        return AtlasDuskOverlay(points: &corners, count: corners.count)
    }
}

/// 轨迹页渲染参数。正式版走默认值（零开销）；DEBUG 下可由调试面板实时改写。
struct AtlasParams {
    /// overlay 空间拆分格数（每边）。每个 overlay 都要 MapKit 单独分配一套渲染瓦片，别调太大。
    var gridDivisions: Double = 2.0
    /// overlay 分组硬上限，超出就合并。
    var maxGroups: Int = 4
    /// 折线条数预算，聚类后仍超出才截断。
    ///
    /// ⚠️ 真正决定「画多少条」的是**聚类**（`clusterCellPt`），不是这个预算：
    /// 流程是先聚类再按预算截断。实测日志 `聚类 1260→341条 预算后=300` —— 预算从 300 调到 1500
    /// 实际只从 300 条变成 341 条（341 < 1500 根本不截断），所以两者帧数完全一样。
    /// 要显示更多线必须调小 `clusterCellPt`；这里调高只是解除上限。
    var maxVisibleLines: Int = 3000
    /// 聚类格子边长（屏幕 pt）。越小合并越少、线条越多；越大合并越多、可能把并排的两条路并成一条。
    /// 4pt 是 1.9.52 真机验证后的默认值：最密区域拖动仍能保持约 45 FPS。
    var clusterCellPt: Double = 4.0
    /// 简化容差 = 每 pt 米数 × 这个系数（再与各级别固定基线取大）。
    var tolerancePt: Double = 0.5
    /// 街道级固定简化下限（米）。它同时决定缓存里的街道坐标和绘制时的最小容差。
    var streetToleranceM: Double = 6.0
    /// 可见折线超过该条数时，容差额外放大（城市/街道级用）。
    ///
    /// ⚠️ **阈值和放大的方向相反**：放大（Boost）调高 = 容差更大 = 点更少 = 更快；
    /// 阈值（Count）调高 = 更难触发简化 = 点更多 = **更慢**。别把阈值也往高调。
    var densityMidCount: Int = 1000
    var densityMidBoost: Double = 6.0
    var densityHighCount: Int = 3000
    var densityHighBoost: Double = 12.0
    /// 预算截断策略：0=常走优先，1=冷门优先，2=长途优先。
    var budgetStrategy: Int = 0
    /// 缓冲包围盒半宽倍数（相对屏幕跨度，默认 1.4 = 总范围 2.8×2.8 屏）。
    var bufferScale: Double = 1.4
    /// 描边不透明度。半透明强制每帧与底图混合，走不了不透明快速路径；
    /// 拖动时 MapKit 每帧都要把 overlay 重新光栅化到新位置，这一项在密集网格下代价很高。
    ///
    /// ⚠️ 默认必须是 1.0（不透明）。半透明描边会明显拉低密集区域的拖动帧率。
    var strokeAlpha: Double = 1.0
    /// 街道级是否用圆角 + 圆头（1=round，0=butt/miter）。
    /// 1.9.52 真机实测：开启只有 30 多 FPS，关闭约 45 FPS，因此正式默认关闭。
    var roundCaps: Double = 0.0
    /// 飞行线是否降级成普通 MKPolyline（1=降级）。MKGeodesicPolyline 要做大圆插值，渲染时还会再细分。
    var geodesicOff: Double = 0.0

    static var current: AtlasParams {
        #if DEBUG
        return AtlasTuningStore.load()
        #else
        return AtlasParams()
        #endif
    }
}

#if DEBUG
/// DEBUG 调试面板的取值存储（UserDefaults）。没有存过就用默认值。
enum AtlasTuningStore {
    static let prefix = "wt.atlas.tuning."

    static func load() -> AtlasParams {
        var p = AtlasParams()
        let d = UserDefaults.standard
        func f(_ k: String, _ def: Double) -> Double {
            d.object(forKey: prefix + k) == nil ? def : d.double(forKey: prefix + k)
        }
        p.gridDivisions = f("gridDivisions", p.gridDivisions)
        p.maxGroups = Int(f("maxGroups", Double(p.maxGroups)))
        p.maxVisibleLines = Int(f("maxVisibleLines", Double(p.maxVisibleLines)))
        p.clusterCellPt = f("clusterCellPt", p.clusterCellPt)
        p.tolerancePt = f("tolerancePt", p.tolerancePt)
        p.streetToleranceM = f("streetToleranceM", p.streetToleranceM)
        p.densityMidCount = Int(f("densityMidCount", Double(p.densityMidCount)))
        p.densityMidBoost = f("densityMidBoost", p.densityMidBoost)
        p.densityHighCount = Int(f("densityHighCount", Double(p.densityHighCount)))
        p.densityHighBoost = f("densityHighBoost", p.densityHighBoost)
        p.budgetStrategy = Int(f("budgetStrategy", Double(p.budgetStrategy)))
        p.bufferScale = f("bufferScale", p.bufferScale)
        p.strokeAlpha = f("strokeAlpha", p.strokeAlpha)
        p.roundCaps = f("roundCaps", p.roundCaps)
        p.geodesicOff = f("geodesicOff", p.geodesicOff)
        return p
    }

    static func set(_ key: String, _ value: Double) {
        UserDefaults.standard.set(value, forKey: prefix + key)
    }

    static func reset(preservingStreetTolerance: Bool = false) {
        let d = UserDefaults.standard
        for k in ["gridDivisions", "maxGroups", "maxVisibleLines", "clusterCellPt",
                  "tolerancePt", "streetToleranceM", "densityMidCount", "densityMidBoost", "densityHighCount",
                  "densityHighBoost", "budgetStrategy", "bufferScale",
                  "strokeAlpha", "roundCaps", "geodesicOff"] {
            if preservingStreetTolerance, k == "streetToleranceM" { continue }
            d.removeObject(forKey: prefix + k)
        }
    }

    /// 只包含实时重绘参数。街道基准容差会改变缓存坐标，因此不参与此签名。
    static var renderSignature: String {
        let p = load()
        return "\(p.gridDivisions)|\(p.maxGroups)|\(p.maxVisibleLines)|"
            + "\(p.clusterCellPt)|\(p.tolerancePt)|\(p.densityMidCount)|\(p.densityMidBoost)|"
            + "\(p.densityHighCount)|\(p.densityHighBoost)|\(p.budgetStrategy)|\(p.bufferScale)|"
            + "\(p.strokeAlpha)|\(p.roundCaps)|\(p.geodesicOff)"
    }

}
#endif

#if DEBUG
/// 轨迹页参数调试面板：拖滑块实时改渲染参数，地图立即按新参数重建。
/// 仅 DEBUG 编译；正式版零开销。
struct AtlasTuningPanel: View {
    @Binding var token: String
    let isRebuilding: Bool
    let onStreetToleranceCommit: (Double) -> Void
    @State private var expanded = false
    @State private var p = AtlasParams()
    @State private var pendingStreetToleranceM = AtlasTuningStore.load().streetToleranceM

    private func bind(_ key: String, _ get: @escaping (AtlasParams) -> Double,
                      _ set: @escaping (inout AtlasParams, Double) -> Void) -> Binding<Double> {
        Binding(
            get: { get(p) },
            set: { newValue in
                var copy = p
                set(&copy, newValue)
                p = copy
                AtlasTuningStore.set(key, newValue)
                token = AtlasTuningStore.renderSignature
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
                    if expanded {
                        p = AtlasTuningStore.load()
                        pendingStreetToleranceM = p.streetToleranceM
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "slider.horizontal.3")
                        Text(expanded ? "轨迹参数" : "调参")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(.primary)
                }
                .buttonStyle(.plain)

                if expanded {
                    Spacer()
                    Button("重置") {
                        let defaultStreetTolerance = AtlasParams().streetToleranceM
                        // 街道容差先保留旧值，等新坐标重建成功后再由主视图统一写入，
                        // 避免地图先用 12m 容差重绘旧的 6m 坐标。
                        AtlasTuningStore.reset(preservingStreetTolerance: true)
                        p = AtlasTuningStore.load()
                        pendingStreetToleranceM = defaultStreetTolerance
                        token = AtlasTuningStore.renderSignature
                        onStreetToleranceCommit(defaultStreetTolerance)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.orange)
                    .buttonStyle(.plain)
                    .disabled(isRebuilding)
                }
            }

            if expanded {
                Picker("", selection: Binding(
                    get: { p.budgetStrategy },
                    set: { val in
                        p.budgetStrategy = val
                        AtlasTuningStore.set("budgetStrategy", Double(val))
                        token = AtlasTuningStore.renderSignature
                    }
                )) {
                    Text("常走").tag(0)
                    Text("冷门").tag(1)
                    Text("长途").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 4) {
                        // —— 拖动卡顿专项：逐项关掉看哪一项是主因 ——
                        slider("描边不透明度", "strokeAlpha", 0.2, 1.0, 0.04,
                               { $0.strokeAlpha }, { $0.strokeAlpha = $1 })
                        slider("圆角圆头(1开/0关)", "roundCaps", 0, 1, 1,
                               { $0.roundCaps }, { $0.roundCaps = $1 })
                        slider("测地线降级(1开/0关)", "geodesicOff", 0, 1, 1,
                               { $0.geodesicOff }, { $0.geodesicOff = $1 })
                        Divider().overlay(Color.primary.opacity(0.15))
                        slider("缓冲盒倍数", "bufferScale", 0.6, 2.0, 0.1,
                               { $0.bufferScale }, { $0.bufferScale = $1 })
                        slider("聚类格子(pt)", "clusterCellPt", 4, 40, 1,
                               { $0.clusterCellPt }, { $0.clusterCellPt = $1 })
                        slider("条数预算", "maxVisibleLines", 50, 3000, 50,
                               { Double($0.maxVisibleLines) }, { $0.maxVisibleLines = Int($1) })
                        slider("容差系数(pt)", "tolerancePt", 0.5, 6.0, 0.1,
                               { $0.tolerancePt }, { $0.tolerancePt = $1 })
                        VStack(alignment: .leading, spacing: 1) {
                            HStack {
                                Text("街道基准容差(m)").font(.caption2).foregroundColor(.primary.opacity(0.85))
                                Spacer()
                                Text(isRebuilding ? "重建中…" : String(format: "%.0f", pendingStreetToleranceM))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundColor(.orange)
                            }
                            Slider(
                                value: $pendingStreetToleranceM,
                                in: 1...12,
                                step: 1,
                                onEditingChanged: { editing in
                                    guard !editing else { return }
                                    onStreetToleranceCommit(pendingStreetToleranceM)
                                }
                            )
                            .tint(.orange)
                            .disabled(isRebuilding)
                        }
                        slider("网格拆分格数", "gridDivisions", 1, 8, 1,
                               { $0.gridDivisions }, { $0.gridDivisions = $1 })
                        slider("分组上限", "maxGroups", 1, 12, 1,
                               { Double($0.maxGroups) }, { $0.maxGroups = Int($1) })
                        slider("密集阈值·中", "densityMidCount", 50, 1000, 50,
                               { Double($0.densityMidCount) }, { $0.densityMidCount = Int($1) })
                        slider("密集放大·中", "densityMidBoost", 1, 16, 0.5,
                               { $0.densityMidBoost }, { $0.densityMidBoost = $1 })
                        slider("密集阈值·高", "densityHighCount", 100, 3000, 50,
                               { Double($0.densityHighCount) }, { $0.densityHighCount = Int($1) })
                        slider("密集放大·高", "densityHighBoost", 1, 32, 0.5,
                               { $0.densityHighBoost }, { $0.densityHighBoost = $1 })
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(width: expanded ? 232 : nil)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
        .onAppear {
            p = AtlasTuningStore.load()
            pendingStreetToleranceM = p.streetToleranceM
        }
        .onChange(of: isRebuilding) { rebuilding in
            guard !rebuilding else { return }
            p = AtlasTuningStore.load()
            pendingStreetToleranceM = p.streetToleranceM
        }
    }

    private func slider(_ title: String, _ key: String, _ lo: Double, _ hi: Double, _ step: Double,
                        _ get: @escaping (AtlasParams) -> Double,
                        _ set: @escaping (inout AtlasParams, Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title).font(.caption2).foregroundColor(.primary.opacity(0.85))
                Spacer()
                Text(String(format: step >= 1 ? "%.0f" : "%.1f", get(p)))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundColor(.orange)
            }
            Slider(value: bind(key, get, set), in: lo...hi, step: step)
                .tint(.orange)
        }
    }
}
#endif

#if DEBUG
/// 轨迹页渲染探针：按 LOD 级别分别记录「最近一次构建规模 + 累计重建次数」，
/// 并对主线程关键路径做耗时累计（调用次数 / 总耗时 / 单次最大）。
/// 目的：区分「我们的代码慢」和「MapKit 内部慢」——如果所有自有路径都只有几毫秒
/// 而主线程仍被阻塞 200ms+，那就是 MapKit 在 addOverlays / rendererFor 内部同步干活。
final class AtlasTraceBox {
    static let shared = AtlasTraceBox()
    private let lock = NSLock()
    private var byLevel: [String: String] = [:]
    private var rebuilds: [String: Int] = [:]
    private var timings: [String: (count: Int, total: Double, max: Double)] = [:]
    private var lastPublish: CFAbsoluteTime = 0
    private var notes: [String] = []

    /// 记录一次性事件说明（如预算裁剪丢弃了多少条）。
    func note(_ text: String) {
        lock.lock()
        if notes.last != text {
            notes.append(text)
            if notes.count > 6 { notes.removeFirst() }
        }
        lock.unlock()
        publish()
    }

    func record(level: String, stats: String) {
        lock.lock()
        byLevel[level] = stats
        rebuilds[level, default: 0] += 1
        lock.unlock()
        publish()
    }

    /// 累计某个自有路径的耗时（毫秒）。
    func time(_ label: String, _ ms: Double) {
        lock.lock()
        var entry = timings[label] ?? (0, 0, 0)
        entry.count += 1
        entry.total += ms
        entry.max = Swift.max(entry.max, ms)
        timings[label] = entry
        let now = CFAbsoluteTimeGetCurrent()
        let shouldPublish = now - lastPublish > 0.5
        if shouldPublish { lastPublish = now }
        lock.unlock()
        if shouldPublish { publish() }
        // 单次明显偏慢时实时推一条（限流），直接定位是哪个路径拖慢了地图
        if ms >= 150 {
            wtPerfTiming("地图渲染慢", ms, label, thresholdMs: 150, minInterval: 3)
        }
    }

    func publish() {
        lock.lock()
        let levels = ["street", "city", "country"].compactMap { lvl -> String? in
            guard let s = byLevel[lvl] else { return nil }
            return "\(lvl)[重建\(rebuilds[lvl] ?? 0)次] \(s)"
        }
        let sorted = timings.keys.sorted()
        let timingText = sorted.map { key -> String in
            let t = timings[key]!
            return "\(key)=\(t.count)次/\(Int(t.total))ms/最大\(Int(t.max))ms"
        }
        let noteText = notes
        lock.unlock()
        var parts: [String] = []
        if !levels.isEmpty { parts.append(levels.joined(separator: " ‖ ")) }
        if !noteText.isEmpty { parts.append("✂ " + noteText.joined(separator: " · ")) }
        if !timingText.isEmpty { parts.append("⏱ " + timingText.joined(separator: " · ")) }
        let text = parts.isEmpty ? "(轨迹页尚未重绘)" : parts.joined(separator: "\n  ")
        DispatchQueue.main.async { DebugPerfMonitor.shared.setTraceProbe(text) }
    }
}
#endif

/// DEBUG 计时包装：测完把耗时记进探针。非 DEBUG 下退化为直接调用，零开销。
/// 注意本函数不能被 `#if DEBUG` 包住——调用点是无条件的，正式版也必须能编译。
@inline(__always)
func atlasMeasure<T>(_ label: String, _ body: () -> T) -> T {
    #if DEBUG
    let t0 = CFAbsoluteTimeGetCurrent()
    let result = body()
    AtlasTraceBox.shared.time(label, (CFAbsoluteTimeGetCurrent() - t0) * 1000)
    return result
    #else
    return body()
    #endif
}

private extension Array where Element == CLLocationCoordinate2D {
    /// Douglas–Peucker 简化（与 `TrackPoint.simplified` 同一算法）。
    /// 用于在已预计算的 street/city/country 坐标之上，按当前屏幕像素密度再做一次二次精简。
    func simplifiedCoords(tolerance meters: Double) -> [CLLocationCoordinate2D] {
        guard count > 2, meters > 0 else { return self }
        var keep = [Bool](repeating: false, count: count)
        keep[0] = true
        keep[count - 1] = true
        var stack: [(Int, Int)] = [(0, count - 1)]
        let origin = self[0]
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = 111_320.0 * cos(origin.latitude * .pi / 180)
        func xy(_ c: CLLocationCoordinate2D) -> (Double, Double) {
            ((c.longitude - origin.longitude) * metersPerDegLon, (c.latitude - origin.latitude) * metersPerDegLat)
        }
        while let (start, end) = stack.popLast() {
            guard end > start + 1 else { continue }
            let (x1, y1) = xy(self[start]), (x2, y2) = xy(self[end])
            let dx = x2 - x1, dy = y2 - y1
            let length = Swift.max((dx * dx + dy * dy).squareRoot(), 0.0001)
            var maxDistance = 0.0
            var index = start
            for i in (start + 1)..<end {
                let (x0, y0) = xy(self[i])
                let d = abs(dy * x0 - dx * y0 + x2 * y1 - y2 * x1) / length
                if d > maxDistance { maxDistance = d; index = i }
            }
            if maxDistance > meters {
                keep[index] = true
                stack.append((start, index))
                stack.append((index, end))
            }
        }
        return enumerated().compactMap { keep[$0.offset] ? $0.element : nil }
    }
}

private final class AtlasRouteOverlay: MKMultiPolyline {
    let color: UIColor
    let flying: Bool
    let detail: AllRoutesMapScreen.AtlasLine.Detail

    init(_ lines: [MKPolyline], color: UIColor, flying: Bool,
         detail: AllRoutesMapScreen.AtlasLine.Detail) {
        self.color = color
        self.flying = flying
        self.detail = detail
        super.init(lines)
    }
}

/// 折线裁剪框（经纬度）。城市 / 街道级重绘时把每条线裁到「可见范围 + 缓冲」里，
/// 这样每条折线的包围盒都不会超出屏幕太多，MapKit 给 overlay 分配渲染瓦片时不会因为一条跨省的长线去分配巨大的画布。
private struct AtlasClipBox {
    let minLat: Double
    let maxLat: Double
    let minLon: Double
    let maxLon: Double

    private func contains(_ coord: CLLocationCoordinate2D) -> Bool {
        coord.latitude >= minLat && coord.latitude <= maxLat
            && coord.longitude >= minLon && coord.longitude <= maxLon
    }

    /// 一条线段与框的交段（Liang–Barsky）。完全在框外返回 nil。
    /// 补线 / 飞行这类点很稀的线必须按线段裁：只看「有没有点落在框内」会把穿过可见区域的长线整条丢掉。
    private func clipped(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> (entry: CLLocationCoordinate2D, exit: CLLocationCoordinate2D)? {
        let dx = b.longitude - a.longitude
        let dy = b.latitude - a.latitude
        let p = [-dx, dx, -dy, dy]
        let q = [a.longitude - minLon, maxLon - a.longitude, a.latitude - minLat, maxLat - a.latitude]
        var t0 = 0.0
        var t1 = 1.0
        for i in 0..<4 {
            if p[i] == 0 {
                if q[i] < 0 { return nil }
            } else {
                let r = q[i] / p[i]
                if p[i] < 0 {
                    if r > t1 { return nil }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return nil }
                    if r < t1 { t1 = r }
                }
            }
        }
        guard t0 <= t1 else { return nil }
        return (
            CLLocationCoordinate2D(latitude: a.latitude + t0 * dy, longitude: a.longitude + t0 * dx),
            CLLocationCoordinate2D(latitude: a.latitude + t1 * dy, longitude: a.longitude + t1 * dx)
        )
    }

    /// 把一条线按框裁成若干段，每段的点都在框内（含框边上的交点）。相邻两段不共用同一个点。
    static func segments(of coords: [CLLocationCoordinate2D], in box: AtlasClipBox) -> [[CLLocationCoordinate2D]] {
        guard coords.count >= 2 else { return [] }
        var segments: [[CLLocationCoordinate2D]] = []
        var current: [CLLocationCoordinate2D] = []
        for index in 0..<(coords.count - 1) {
            let a = coords[index]
            let b = coords[index + 1]
            guard let (entry, exit) = box.clipped(a, b) else {
                if current.count >= 2 { segments.append(current) }
                current = []
                continue
            }
            if current.isEmpty {
                current.append(entry)
            } else if !box.contains(a) {
                if current.count >= 2 { segments.append(current) }
                current = [entry]
            }
            if box.contains(b) {
                if current.last.map({ !Self.same($0, b) }) ?? true { current.append(b) }
            } else {
                if current.last.map({ !Self.same($0, exit) }) ?? true { current.append(exit) }
                if current.count >= 2 { segments.append(current) }
                current = []
            }
        }
        if current.count >= 2 { segments.append(current) }
        return segments
    }

    private static func same(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool {
        a.latitude == b.latitude && a.longitude == b.longitude
    }
}
