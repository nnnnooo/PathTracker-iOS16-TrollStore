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
    @State private var allLines: [AtlasLine] = []
    @State private var allPlaces: [RoutePlace] = []
    @State private var isLoaded = false
    @State private var landscapeControlsCollapsed = false
    @State private var recenterToken = 0
    @State private var captureProxy = RoutesMapCaptureProxy()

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

    private var inScope: [AtlasLine] {
        let interval = span.interval()
        return everything.filter { line in
            (interval.map { line.start >= $0.start && line.start < $0.end } ?? true)
                && (selectedPlace?.contains(line) ?? true)
        }
    }

    private var shown: [AtlasLine] {
        inScope.filter { kind.includes($0.mode) }
    }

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

    private var pastYears: [Int] {
        let cal = Calendar.current
        let current = cal.component(.year, from: Date())
        return Set(allLines.map { cal.component(.year, from: $0.start) })
            .filter { $0 != current }
            .sorted(by: >)
    }

    private var availableKinds: [RouteKind] {
        let pool = inScope
        return RouteKind.allCases.filter { k in
            k == .all || pool.contains { k.includes($0.mode) }
        }
    }

    private var daysCount: Int {
        let cal = Calendar.current
        return Set(shown.map { cal.startOfDay(for: $0.start) }).count
    }

    private var totalDistanceText: String {
        let meters = shown.reduce(0.0) { $0 + $1.distance }
        let km = meters / 1000.0
        if km >= 100 {
            let formatted = NumberFormatter.localizedString(from: NSNumber(value: Int(km.rounded())), number: .decimal)
            return "\(formatted) 公里"
        } else if km >= 1 {
            return String(format: "%.1f 公里", km)
        }
        return "\(Int(meters.rounded())) 米"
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
            }

            if isLoaded {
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
                        captureProxy: captureProxy,
                        sharedHost: nil,
                        onRegionChanged: { reg in
                            sharedRegion.wrappedValue = reg
                        }
                    )
                    .ignoresSafeArea(edges: mapSafeEdges)
                }

                if shown.isEmpty {
                    emptyOverlay
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView().tint(ctrlPrimary)
                    Text("正在整理全部路线…")
                        .font(.footnote)
                        .foregroundColor(ctrlSecondary)
                }
            }
        }
        .environment(\.colorScheme, isDarkMap ? .dark : .light)
        .overlay(alignment: .top) {
            topHeader
        }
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
        .task(id: "\(store.chunks.count)|\(store.stays.count)") {
            await buildAtlasLines()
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

    private func buildAtlasLines() async {
        let chunks = store.chunks
        let stays = store.stays
        let built = await Task.detached(priority: .userInitiated) { () -> ([AtlasLine], [RoutePlace]) in
            let lines = chunks.compactMap { chunk -> AtlasLine? in
                let pts = chunk.points
                guard pts.count >= 2 else { return nil }
                let street = pts.simplified(tolerance: 12).map { $0.coordinate.onMap }
                let city = pts.simplified(tolerance: 60).map { $0.coordinate.onMap }
                let country = pts.simplified(tolerance: 400).map { $0.coordinate.onMap }
                guard street.count >= 2 else { return nil }
                let lats = street.map(\.latitude)
                let lons = street.map(\.longitude)
                return AtlasLine(
                    id: chunk.id.uuidString,
                    start: chunk.startDate,
                    distance: chunk.distance,
                    mode: chunk.mode,
                    minLat: lats.min() ?? 0,
                    maxLat: lats.max() ?? 0,
                    minLon: lons.min() ?? 0,
                    maxLon: lons.max() ?? 0,
                    countryCoords: country.count >= 2 ? country : street,
                    cityCoords: city.count >= 2 ? city : street,
                    streetCoords: street
                )
            }
            .sorted { $0.start < $1.start }
            let places = RoutePlace.all(from: stays)
            return (lines, places)
        }.value
        allLines = built.0
        allPlaces = built.1
        isLoaded = true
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
        context.coordinator.update(map, lines: lines, kind: kind, isLightMap: isLightMap, focus: focus, fitsWhole: fitsWhole, everywhere: everywhere, recenterToken: recenterToken)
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
            map.removeOverlays(map.overlays)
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
        private var drawnDetail: AllRoutesMapScreen.AtlasLine.Detail?
        private var drawnIsLightMap: Bool?
        private var drawnKind: AllRoutesMapScreen.RouteKind?
        private var drawnBox: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double)?
        private var redrawGeneration: Int = 0
        private var countryCache: [String: [MKOverlay]] = [:]
        private var memoryWarningObserver: NSObjectProtocol?
        var onRegionChanged: ((MKCoordinateRegion) -> Void)?
        var isDismantled = false
        // 单层 halo + core（共 2 层叠加，相比原先 4x2+1=9 层全球瓦片缓存内存直降 ~80%）
        private static let layers = 1

        override init() {
            super.init()
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.countryCache.removeAll()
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
            drawnDetail = nil
            drawnIsLightMap = nil
            drawnKind = nil
            drawnBox = nil
            if let memoryWarningObserver {
                NotificationCenter.default.removeObserver(memoryWarningObserver)
                self.memoryWarningObserver = nil
            }
        }

        func update(_ map: MKMapView, lines: [AllRoutesMapScreen.AtlasLine], kind: AllRoutesMapScreen.RouteKind,
                    isLightMap: Bool, focus: String, fitsWhole: Bool, everywhere: [AllRoutesMapScreen.AtlasLine], recenterToken: Int) {
            let changed = lines.count != self.lines.count
                || lines.first?.id != self.lines.first?.id
                || lines.last?.id != self.lines.last?.id
                || kind != self.kind
                || isLightMap != self.isLightMap
                || lines.last?.distance != self.lines.last?.distance

            let forceRecenter = recenterToken != lastRecenterToken
            lastRecenterToken = recenterToken
            let refilter = (framed && (kind != self.kind || focus != self.focus) && !lines.isEmpty) || (forceRecenter && !lines.isEmpty)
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
            let det = detail(for: map)
            let currentKind = kind
            let currentIsLight = isLightMap

            if det == .country {
                if drawnDetail == .country, drawnIsLightMap == currentIsLight, drawnKind == currentKind {
                    return
                }
                drawnDetail = .country
                drawnIsLightMap = currentIsLight
                drawnKind = currentKind
                drawnBox = nil

                let cacheKey = "country|\(currentIsLight)|\(currentKind.rawValue)"
                if let cached = countryCache[cacheKey] {
                    applyOverlays(cached, to: map)
                    return
                }
                let snapshot = lines
                if snapshot.count > 200 {
                    redrawGeneration += 1
                    let gen = redrawGeneration
                    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak map] in
                        let overlays = Self.buildOverlays(snapshot, detail: .country, kind: currentKind, isLightMap: currentIsLight)
                        DispatchQueue.main.async {
                            guard let self, let map, !self.isDismantled, self.redrawGeneration == gen else { return }
                            self.countryCache[cacheKey] = overlays
                            self.applyOverlays(overlays, to: map)
                        }
                    }
                } else {
                    let overlays = Self.buildOverlays(snapshot, detail: .country, kind: currentKind, isLightMap: currentIsLight)
                    countryCache[cacheKey] = overlays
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

            if drawnDetail == det,
               drawnIsLightMap == currentIsLight,
               drawnKind == currentKind,
               let box = drawnBox,
               visMinLat >= box.minLat, visMaxLat <= box.maxLat,
               visMinLon >= box.minLon, visMaxLon <= box.maxLon {
                return
            }

            // 以 2.8 倍视口作为缓冲包围盒，常规平移和小幅缩放不再重建覆盖层，避免频繁丢弃 MapKit 瓦片缓存
            let bufLat = max(0.01, region.span.latitudeDelta * 1.4)
            let bufLon = max(0.01, region.span.longitudeDelta * 1.4)
            let box = (
                minLat: region.center.latitude - bufLat,
                maxLat: region.center.latitude + bufLat,
                minLon: region.center.longitude - bufLon,
                maxLon: region.center.longitude + bufLon
            )
            drawnDetail = det
            drawnIsLightMap = currentIsLight
            drawnKind = currentKind
            drawnBox = box

            let visible = lines.filter {
                $0.maxLat >= box.minLat && $0.minLat <= box.maxLat &&
                $0.maxLon >= box.minLon && $0.minLon <= box.maxLon
            }
            let level: AllRoutesMapScreen.AtlasLine.Detail = (det == .street && visible.count > 3_000) ? .city : det
            if visible.count > 200 {
                redrawGeneration += 1
                let gen = redrawGeneration
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak map] in
                    let overlays = Self.buildOverlays(visible, detail: level, kind: currentKind, isLightMap: currentIsLight)
                    DispatchQueue.main.async {
                        guard let self, let map, !self.isDismantled, self.redrawGeneration == gen else { return }
                        self.applyOverlays(overlays, to: map)
                    }
                }
            } else {
                let overlays = Self.buildOverlays(visible, detail: level, kind: currentKind, isLightMap: currentIsLight)
                applyOverlays(overlays, to: map)
            }
        }

        private func applyOverlays(_ overlays: [MKOverlay], to map: MKMapView) {
            // 先移除旧覆盖层再添加新覆盖层，避免缩放/平移时新旧两套瓦片缓存同时驻留导致内存翻倍
            let old = map.overlays
            if !old.isEmpty {
                map.removeOverlays(old)
            }
            if !overlays.isEmpty {
                map.addOverlays(overlays, level: .aboveRoads)
            }
        }

        private static func buildOverlays(_ lines: [AllRoutesMapScreen.AtlasLine],
                                          detail: AllRoutesMapScreen.AtlasLine.Detail,
                                          kind: AllRoutesMapScreen.RouteKind,
                                          isLightMap: Bool) -> [MKOverlay] {
            var groups: [String: (color: UIColor, flying: Bool, lines: [MKPolyline])] = [:]
            for (index, line) in lines.enumerated() {
                var coords = line.coordinates(for: detail)
                guard coords.count > 1 else { continue }
                let flying = (line.mode == .flying)
                let poly = flying
                    ? MKGeodesicPolyline(coordinates: &coords, count: coords.count)
                    : MKPolyline(coordinates: &coords, count: coords.count)
                let color = kind.lineColor(for: line.mode, isLightMap: isLightMap)
                let key = "\(flying)|\(index % layers)"
                groups[key, default: (color, flying, [])].lines.append(poly)
            }
            return groups.values.flatMap { group -> [MKOverlay] in
                [
                    AtlasRouteOverlay(group.lines, color: group.color, halo: true, flying: group.flying, detail: detail),
                    AtlasRouteOverlay(group.lines, color: group.color, halo: false, flying: group.flying, detail: detail)
                ]
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let overlay = overlay as? AtlasRouteOverlay else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let r = MKMultiPolylineRenderer(multiPolyline: overlay)
            let fine = overlay.detail == .street
            r.strokeColor = overlay.color.withAlphaComponent(overlay.halo ? 0.24 : (overlay.flying ? 0.55 : 0.72))
            r.lineWidth = overlay.halo ? (fine ? 7.0 : 5.0) : (overlay.flying ? 1.2 : (fine ? 2.2 : 1.6))
            r.lineCap = .round
            r.lineJoin = .round
            if overlay.flying, !overlay.halo {
                r.lineDashPattern = [3, 6]
            }
            return r
        }

        private static func whole(_ lines: [AllRoutesMapScreen.AtlasLine]) -> MKMapRect {
            return framing(lines)
        }

        private static func busiestPlace(_ lines: [AllRoutesMapScreen.AtlasLine]) -> MKMapRect {
            let cells = Dictionary(grouping: lines) { line in
                [Int(((line.minLat + line.maxLat) / 2).rounded()), Int(((line.minLon + line.maxLon) / 2).rounded())]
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

private final class AtlasRouteOverlay: MKMultiPolyline {
    let color: UIColor
    let halo: Bool
    let flying: Bool
    let detail: AllRoutesMapScreen.AtlasLine.Detail

    init(_ lines: [MKPolyline], color: UIColor, halo: Bool, flying: Bool, detail: AllRoutesMapScreen.AtlasLine.Detail) {
        self.color = color
        self.halo = halo
        self.flying = flying
        self.detail = detail
        super.init(lines)
    }
}
