import SwiftUI
import MapKit
import CoreLocation
import UIKit

// MARK: - Unified Full-Screen Map Tab (省市县 / 地点 / 轨迹)

enum UnifiedMapMode: String, CaseIterable, Identifiable {
    case regions
    case places
    case routes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .regions: return "省市县"
        case .places: return "地点"
        case .routes: return "轨迹"
        }
    }
}

enum UnifiedBaseMapStyle: String, CaseIterable, Identifiable {
    case standard
    case night
    case midnightPurple
    case satellite
    case hybrid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准地图"
        case .night: return "夜间地图"
        case .midnightPurple: return "暗紫纯色"
        case .satellite: return "卫星地图"
        case .hybrid: return "混合地图"
        }
    }

    var symbol: String {
        switch self {
        case .standard: return "map"
        case .night: return "moon.stars.fill"
        case .midnightPurple: return "sparkles"
        case .satellite: return "globe.asia.australia.fill"
        case .hybrid: return "square.2.layers.3d.top.filled"
        }
    }

    var isDark: Bool {
        self != .standard
    }
}

@MainActor
final class UnifiedSharedMapHost {
    static let styleStorageKey = "wt16.unifiedMap.style"
    let mapView = SafeChinaMapView()
    var hasFramedInitial = false

    init() {
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.isPitchEnabled = false
        mapView.isRotateEnabled = false
        mapView.layoutMargins = .zero
    }

    static func applyStyle(_ style: UnifiedBaseMapStyle, to map: MKMapView, excludingPOIs: Bool) {
        let desiredUI: UIUserInterfaceStyle = style.isDark ? .dark : .unspecified
        if map.overrideUserInterfaceStyle != desiredUI {
            map.overrideUserInterfaceStyle = desiredUI
        }
        switch style {
        case .standard:
            let desiredFilter: MKPointOfInterestFilter = excludingPOIs ? .excludingAll : .includingAll
            let needsConfig: Bool
            if let cur = map.preferredConfiguration as? MKStandardMapConfiguration {
                needsConfig = cur.emphasisStyle != .default || cur.pointOfInterestFilter != desiredFilter
            } else {
                needsConfig = true
            }
            if needsConfig {
                let cfg = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
                cfg.pointOfInterestFilter = desiredFilter
                cfg.showsTraffic = false
                map.preferredConfiguration = cfg
            }
        case .night, .midnightPurple:
            let desiredFilter: MKPointOfInterestFilter = excludingPOIs ? .excludingAll : .includingAll
            let needsConfig: Bool
            if let cur = map.preferredConfiguration as? MKStandardMapConfiguration {
                needsConfig = cur.emphasisStyle != .muted || cur.pointOfInterestFilter != desiredFilter
            } else {
                needsConfig = true
            }
            if needsConfig {
                let cfg = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
                cfg.pointOfInterestFilter = desiredFilter
                cfg.showsTraffic = false
                map.preferredConfiguration = cfg
            }
        case .satellite:
            if !(map.preferredConfiguration is MKImageryMapConfiguration) {
                map.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .flat)
            }
        case .hybrid:
            let desiredFilter: MKPointOfInterestFilter = excludingPOIs ? .excludingAll : .includingAll
            let needsConfig: Bool
            if let cur = map.preferredConfiguration as? MKHybridMapConfiguration {
                needsConfig = cur.pointOfInterestFilter != desiredFilter
            } else {
                needsConfig = true
            }
            if needsConfig {
                let cfg = MKHybridMapConfiguration(elevationStyle: .flat)
                cfg.pointOfInterestFilter = desiredFilter
                map.preferredConfiguration = cfg
            }
        }
    }
}

private struct UnifiedSharedMapCanvas: UIViewRepresentable {
    let host: UnifiedSharedMapHost
    func makeUIView(context: Context) -> SafeChinaMapView { host.mapView }
    func updateUIView(_ uiView: SafeChinaMapView, context: Context) {}
}

private final class SharedMapRegionBox {
    var region: MKCoordinateRegion?
}

struct UnifiedMapTabView: View {
    @Binding var showingSettings: Bool
    @AppStorage("wt16.map.lastMode") private var modeRaw: String = UnifiedMapMode.regions.rawValue
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var sharedRegionBox = SharedMapRegionBox()
    @State private var sharedMapHost = UnifiedSharedMapHost()

    private var sharedRegionBinding: Binding<MKCoordinateRegion?> {
        Binding(
            get: { sharedRegionBox.region },
            set: { sharedRegionBox.region = $0 }
        )
    }

    private var mode: UnifiedMapMode {
        UnifiedMapMode(rawValue: modeRaw) ?? .regions
    }

    private var isLandscape: Bool {
        verticalSizeClass == .compact
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                UnifiedSharedMapCanvas(host: sharedMapHost)
                    .ignoresSafeArea(edges: .all)

                Group {
                    switch mode {
                    case .regions:
                        ChinaLightUpSection(
                            isFullScreen: .constant(true),
                            hideChrome: .constant(isLandscape),
                            embeddedInUnifiedMap: true,
                            sharedRegion: sharedRegionBinding,
                            sharedHost: sharedMapHost
                        )
                    case .places:
                        RondPlacesMapContent(
                            sharedRegion: sharedRegionBinding,
                            sharedHost: sharedMapHost
                        )
                    case .routes:
                        AllRoutesMapScreen(
                            embeddedInUnifiedMap: true,
                            sharedRegion: sharedRegionBinding,
                            sharedHost: sharedMapHost
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Top Floating 3-Mode Switcher + Profile Button (Zero Title Bar, Full-Screen Map)
                topFloatingSwitcher
            }
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(isLandscape ? .hidden : .visible, for: .tabBar)
            .toolbarBackground(isLandscape ? .hidden : .visible, for: .tabBar)
            .toolbarBackground(.ultraThinMaterial, for: .tabBar)
            .allowLandscapeOrientation(true)
        }
    }

    private var topFloatingSwitcher: some View {
        ZStack {
            HStack(spacing: 2) {
                ForEach(UnifiedMapMode.allCases) { item in
                    let active = (mode == item)
                    Button {
                        guard mode != item else { return }
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            modeRaw = item.rawValue
                        }
                    } label: {
                        Text(item.title)
                            .font(isLandscape ? .footnote.weight(active ? .bold : .semibold) : .subheadline.weight(active ? .bold : .semibold))
                            .foregroundColor(active ? .white : .primary)
                            .padding(.horizontal, isLandscape ? 11 : 14)
                            .padding(.vertical, isLandscape ? 6 : 7)
                            .background {
                                if active {
                                    Capsule().fill(Color.accentColor)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.7))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            .frame(maxWidth: .infinity, alignment: .center)

            if !isLandscape {
                HStack {
                    Spacer()
                    ProfileToolbarButton(showingSettings: $showingSettings, avatarSize: 32)
                        .padding(2)
                        .background(.ultraThinMaterial, in: Circle())
                        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, isLandscape ? 6 : 8)
    }
}

// MARK: - Rond-Style Clustered Places Map Mode

private struct MapPlaceEntity: Identifiable {
    let id: String
    let name: String
    let coordinate: CLLocationCoordinate2D
    let categoryRaw: String?
    let isLandmark: Bool
    let visitCount: Int
    let totalDuration: TimeInterval
    let latestStay: Stay
    let stayIDs: Set<UUID>
    let searchKeywords: String
    let noteKeywords: String
    let rule: PlaceRule?

    var isMarked: Bool {
        categoryRaw != nil || isLandmark
    }

    var displayTint: UIColor {
        if !isMarked { return UIColor.systemGray }
        return UIColor(PlaceCategory.displayTint(forRawValue: isLandmark ? "sight" : categoryRaw))
    }

    var displaySymbol: String {
        if isLandmark { return "star.fill" }
        if let raw = categoryRaw, !raw.isEmpty {
            return PlaceCategory.displaySymbol(forRawValue: raw)
        }
        return "mappin"
    }

    var displayCategoryTitle: String {
        if isLandmark { return "景点" }
        if let raw = categoryRaw, !raw.isEmpty {
            return PlaceCategory.displayTitle(forRawValue: raw)
        }
        return "未标记"
    }
}

private enum PlacesFilter: String, CaseIterable, Identifiable {
    case all
    case unmarked
    case frequent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .unmarked: return "未标记"
        case .frequent: return "常去"
        }
    }
}

private final class PlacesMapCaptureProxy {
    weak var mapView: MKMapView?
}

private struct PlacesTrackLine: Sendable {
    let minX: Double
    let maxX: Double
    let minY: Double
    let maxY: Double
    let coarseCoords: [CLLocationCoordinate2D]
    let mediumCoords: [CLLocationCoordinate2D]
}

@MainActor
private enum PlacesEntityCache {
    static var signature: String = ""
    static var entities: [MapPlaceEntity] = []
    static var trackSignature: String = ""
    static var trackLines: [PlacesTrackLine] = []
}

private struct RondPlacesMapContent: View {
    @Binding var sharedRegion: MKCoordinateRegion?
    let sharedHost: UnifiedSharedMapHost

    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage(UnifiedSharedMapHost.styleStorageKey) private var mapStyleRaw: String = UnifiedBaseMapStyle.standard.rawValue

    @State private var entities: [MapPlaceEntity] = PlacesEntityCache.entities
    @State private var cachedTrackLines: [PlacesTrackLine] = PlacesEntityCache.trackLines
    @State private var filter: PlacesFilter = .all
    @State private var showTracksOverlay = false
    @State private var recenterToken = 0
    @State private var locateUserToken = 0
    @State private var isLoading = PlacesEntityCache.entities.isEmpty
    @State private var captureProxy = PlacesMapCaptureProxy()

    private enum ActiveSheet: Identifiable {
        case placeRule(MapPlaceEntity)
        case placeList
        case share(ShareImage)

        var id: String {
            switch self {
            case .placeRule(let e): return "rule-\(e.id)"
            case .placeList: return "placeList"
            case .share(let img): return "share-\(img.id)"
            }
        }
    }
    @State private var activeSheet: ActiveSheet?
    @State private var focusCoordinate: CLLocationCoordinate2D?
    @State private var focusToken = 0

    private var mapStyle: UnifiedBaseMapStyle {
        UnifiedBaseMapStyle(rawValue: mapStyleRaw) ?? .standard
    }

    private var isLandscape: Bool {
        verticalSizeClass == .compact
    }

    private var filteredEntities: [MapPlaceEntity] {
        switch filter {
        case .all: return entities
        case .unmarked: return entities.filter { !$0.isMarked }
        case .frequent: return entities.filter { $0.visitCount >= 3 }
        }
    }

    private var unmarkedCount: Int {
        entities.reduce(0) { $0 + ($1.isMarked ? 0 : 1) }
    }

    private var frequentCount: Int {
        entities.reduce(0) { $0 + ($1.visitCount >= 3 ? 1 : 0) }
    }

    var body: some View {
        ZStack {
            RondPlacesClusterMKMapView(
                sharedHost: sharedHost,
                entities: filteredEntities,
                trackLines: showTracksOverlay ? cachedTrackLines : [],
                mapStyle: mapStyle,
                isLandscape: isLandscape,
                initialRegion: sharedRegion,
                recenterToken: recenterToken,
                locateUserToken: locateUserToken,
                userLocation: engine.currentLocation?.coordinate,
                focusCoordinate: focusCoordinate,
                focusToken: focusToken,
                captureProxy: captureProxy,
                onRegionChanged: { reg in
                    sharedRegion = reg
                },
                onSelectEntity: { entity in
                    Haptics.selection()
                    activeSheet = .placeRule(entity)
                }
            )
            .frame(width: 0, height: 0)

            if isLoading && entities.isEmpty {
                ProgressView("整理地点中…")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
            }

            VStack(spacing: 8) {
                if isLandscape {
                    ZStack(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            filterChip(.all, count: entities.count)
                            filterChip(.unmarked, count: unmarkedCount)
                            filterChip(.frequent, count: frequentCount)
                        }
                        .frame(height: 34)
                        .padding(.leading, 12)

                        GeometryReader { geo in
                            HStack(spacing: 5) {
                                placesActionButtons(size: 30)
                            }
                            .frame(height: 34)
                            .padding(.leading, max(0, geo.size.width / 2 + 98))
                        }
                        .frame(height: 34)
                    }
                    .padding(.top, 6)
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        HStack(spacing: 4) {
                            filterChip(.all, count: entities.count)
                            filterChip(.unmarked, count: unmarkedCount)
                            filterChip(.frequent, count: frequentCount)
                        }
                        .padding(.leading, 12)

                        Spacer(minLength: 4)

                        VStack(spacing: 8) {
                            placesActionButtons(size: 36)
                        }
                        .padding(.trailing, 12)
                    }
                    .padding(.top, 56)
                }

                Spacer()
            }
            .environment(\.colorScheme, mapStyle.isDark ? .dark : .light)
        }
        .task(id: store.placesRevision) {
            await rebuildEntities()
        }
        .task(id: "\(showTracksOverlay)|\(store.chunks.count)") {
            guard showTracksOverlay else { return }
            await rebuildTrackLinesIfNeeded()
        }
        .sheet(item: $activeSheet, onDismiss: { activeSheet = nil }) { sheet in
            switch sheet {
            case .placeRule(let entity):
                PlaceRuleEditorSheet(
                    stay: entity.latestStay,
                    preMatchedStayIDs: entity.stayIDs
                )
            case .placeList:
                MapPlacesSearchSheet(
                    entities: entities,
                    initialFilter: filter,
                    onLocate: { entity in
                        PresentationScheduler.whenReady {
                            focusCoordinate = entity.coordinate.onMap
                            focusToken &+= 1
                        }
                    },
                    onOpenDetail: { entity in
                        PresentationScheduler.whenReady {
                            activeSheet = .placeRule(entity)
                        }
                    }
                )
            case .share(let img):
                ShareCardsSheet(
                    cards: [img],
                    title: "分享足迹地点图",
                    note: store.privacyZones.isEmpty ? nil : "隐私区域内的轨迹和地点已隐藏"
                )
            }
        }
    }

    private func filterChip(_ item: PlacesFilter, count: Int) -> some View {
        let selected = (filter == item)
        return Button {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.18)) {
                filter = item
            }
        } label: {
            Text("\(item.title) \(count)")
                .font(.caption2.weight(selected ? .bold : .semibold).monospacedDigit())
                .foregroundColor(selected ? .white : .primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    selected ? AnyShapeStyle(item == .unmarked ? Color.orange : Color.accentColor) : AnyShapeStyle(.ultraThinMaterial),
                    in: Capsule()
                )
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func placesActionButtons(size: CGFloat) -> some View {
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
            locateUserToken &+= 1
        } label: {
            Image(systemName: "location")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("定位到当前位置")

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
        .accessibilityLabel("查看全部地点")

        Menu {
            ForEach(UnifiedBaseMapStyle.allCases) { style in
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

        Button {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.2)) {
                showTracksOverlay.toggle()
            }
        } label: {
            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                .font(.footnote.weight(.bold))
                .foregroundColor(showTracksOverlay ? .white : .primary)
                .frame(width: size, height: size)
                .background(
                    showTracksOverlay ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.ultraThinMaterial),
                    in: Circle()
                )
        }
        .accessibilityLabel(showTracksOverlay ? "隐藏叠加轨迹" : "叠加轨迹底线")

        Button {
            Haptics.selection()
            activeSheet = .placeList
        } label: {
            Image(systemName: "list.bullet")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("搜索地点列表")

        Button {
            Haptics.selection()
            captureAndSharePlaces()
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("分享地点地图")
    }

    @MainActor
    private func captureAndSharePlaces() {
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
            let rect = CGRect(x: 16, y: size.height - 68, width: min(size.width - 32, 230), height: 50)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 16)
            cg.setFillColor(UIColor.black.withAlphaComponent(0.68).cgColor)
            path.fill()
            let tAttr: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 16, weight: .bold), .foregroundColor: UIColor.white]
            let sAttr: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: UIColor.white.withAlphaComponent(0.75)]
            ("\(filteredEntities.count) 个地点" as NSString).draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + 8), withAttributes: tAttr)
            ("漫迹足迹地点" as NSString).draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + 29), withAttributes: sAttr)
        }
        activeSheet = .share(ShareImage(id: "places-\(UUID().uuidString)", title: "足迹地点", image: composed))
    }

    private func rebuildEntities() async {
        let sig = "\(store.placesRevision)|\(store.stays.count)|\(store.placeRules.count)"
        if PlacesEntityCache.signature == sig && !PlacesEntityCache.entities.isEmpty {
            entities = PlacesEntityCache.entities
            isLoading = false
            return
        }
        let staysSnap = store.stays
        let rulesSnap = store.placeRules
        let built = await Task.detached(priority: .userInitiated) { () -> [MapPlaceEntity] in
            Self.clusterStays(stays: staysSnap, rules: rulesSnap)
        }.value
        guard !Task.isCancelled else { return }
        PlacesEntityCache.signature = sig
        PlacesEntityCache.entities = built
        entities = built
        isLoading = false
    }

    private func rebuildTrackLinesIfNeeded() async {
        let sig = "\(store.chunks.count)|\(store.chunks.last?.id.uuidString ?? "")"
        if PlacesEntityCache.trackSignature == sig && !PlacesEntityCache.trackLines.isEmpty {
            cachedTrackLines = PlacesEntityCache.trackLines
            return
        }
        let chunksSnap = store.chunks
        let built = await Task.detached(priority: .userInitiated) { () -> [PlacesTrackLine] in
            var result: [PlacesTrackLine] = []
            result.reserveCapacity(chunksSnap.count)
            for chunk in chunksSnap {
                guard chunk.hasTrack, chunk.mode != .flying, chunk.points.count >= 2 else { continue }
                let medium = chunk.points.simplified(tolerance: 80).map { $0.coordinate.onMap }
                guard medium.count >= 2 else { continue }
                let coarseRaw = chunk.points.simplified(tolerance: 450).map { $0.coordinate.onMap }
                let coarse = coarseRaw.count >= 2 ? coarseRaw : medium
                var minX = Double.greatestFiniteMagnitude
                var maxX = -Double.greatestFiniteMagnitude
                var minY = Double.greatestFiniteMagnitude
                var maxY = -Double.greatestFiniteMagnitude
                for c in medium {
                    let mp = MKMapPoint(c)
                    if mp.x < minX { minX = mp.x }
                    if mp.x > maxX { maxX = mp.x }
                    if mp.y < minY { minY = mp.y }
                    if mp.y > maxY { maxY = mp.y }
                }
                result.append(PlacesTrackLine(minX: minX, maxX: maxX, minY: minY, maxY: maxY, coarseCoords: coarse, mediumCoords: medium))
            }
            return result
        }.value
        guard !Task.isCancelled else { return }
        PlacesEntityCache.trackSignature = sig
        PlacesEntityCache.trackLines = built
        cachedTrackLines = built
    }

    private nonisolated static func fastMeters(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let rad = Double.pi / 180.0
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat * 0.5)
        let b = sin(dLon * 0.5)
        let h = a * a + cos(lat1 * rad) * cos(lat2 * rad) * b * b
        return 12_742_000.0 * asin(min(1.0, sqrt(h)))
    }

    private nonisolated static func clusterStays(stays: [Stay], rules: [PlaceRule]) -> [MapPlaceEntity] {
        struct Bucket {
            var id: String
            var name: String
            var latSum: Double
            var lonSum: Double
            var count: Int
            var totalDuration: TimeInterval
            var categoryRaw: String?
            var isLandmark: Bool
            var latestStay: Stay
            var stayIDs: Set<UUID>
            var keywords: Set<String>
            var noteKeywords: Set<String>
            var rule: PlaceRule?
            var centerLat: Double
            var centerLon: Double
        }

        let sorted = stays.sorted { $0.arrival > $1.arrival }
        var buckets: [Bucket] = []
        // 空间网格索引加速 10,000+ 条停留记录聚合（~200m 格网）
        var grid: [Int64: [Int]] = [:]

        func cellKey(_ lat: Double, _ lon: Double) -> Int64 {
            let gx = Int64((lat / 0.002).rounded(.down))
            let gy = Int64((lon / 0.002).rounded(.down))
            return gx &* 1_000_003 &+ gy
        }

        for stay in sorted {
            let name = stay.displayName
            let matchedRule = rules.first { rule in
                guard abs(rule.latitude - stay.latitude) < 0.006, abs(rule.longitude - stay.longitude) < 0.006 else {
                    return false
                }
                let d = fastMeters(rule.latitude, rule.longitude, stay.latitude, stay.longitude)
                return d <= rule.radius || (stay.customName == rule.name && d <= max(rule.radius, 140))
            }

            let gx = Int64((stay.latitude / 0.002).rounded(.down))
            let gy = Int64((stay.longitude / 0.002).rounded(.down))
            var foundIdx: Int?

            for dx in -1...1 {
                for dy in -1...1 {
                    let key = (gx + Int64(dx)) &* 1_000_003 &+ (gy + Int64(dy))
                    guard let candidates = grid[key] else { continue }
                    for idx in candidates {
                        let b = buckets[idx]
                        if let mr = matchedRule, let br = b.rule, mr.id == br.id {
                            foundIdx = idx
                            break
                        }
                        if b.name == name {
                            let d = fastMeters(b.centerLat, b.centerLon, stay.latitude, stay.longitude)
                            if d <= max(b.rule?.radius ?? 140, 140) {
                                foundIdx = idx
                                break
                            }
                        }
                    }
                    if foundIdx != nil { break }
                }
                if foundIdx != nil { break }
            }

            if let idx = foundIdx {
                buckets[idx].count += 1
                buckets[idx].latSum += stay.latitude
                buckets[idx].lonSum += stay.longitude
                buckets[idx].totalDuration += stay.duration
                buckets[idx].stayIDs.insert(stay.id)
                for kw in [stay.displayName, stay.placeName, stay.customName, stay.street, stay.district, stay.city] {
                    if let kw, !kw.isEmpty { buckets[idx].keywords.insert(kw) }
                }
                if let note = stay.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    buckets[idx].noteKeywords.insert(note)
                }
                if buckets[idx].categoryRaw == nil, let cat = stay.categoryRaw {
                    buckets[idx].categoryRaw = cat
                }
                if stay.isLandmark { buckets[idx].isLandmark = true }
            } else {
                let lat = matchedRule?.latitude ?? stay.latitude
                let lon = matchedRule?.longitude ?? stay.longitude
                var kwSet: Set<String> = []
                for kw in [matchedRule?.name, name, stay.placeName, stay.customName, stay.street, stay.district, stay.city] {
                    if let kw, !kw.isEmpty { kwSet.insert(kw) }
                }
                var noteSet: Set<String> = []
                if let note = stay.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    noteSet.insert(note)
                }
                let b = Bucket(
                    id: matchedRule?.id.uuidString ?? "p-\(stay.id.uuidString)",
                    name: matchedRule?.name ?? name,
                    latSum: stay.latitude,
                    lonSum: stay.longitude,
                    count: 1,
                    totalDuration: stay.duration,
                    categoryRaw: matchedRule?.categoryRaw ?? stay.categoryRaw,
                    isLandmark: stay.isLandmark,
                    latestStay: stay,
                    stayIDs: [stay.id],
                    keywords: kwSet,
                    noteKeywords: noteSet,
                    rule: matchedRule,
                    centerLat: lat,
                    centerLon: lon
                )
                let newIndex = buckets.count
                buckets.append(b)
                grid[cellKey(lat, lon), default: []].append(newIndex)
            }
        }

        return buckets.map { b in
            let coord = b.rule?.coordinate ?? CLLocationCoordinate2D(
                latitude: b.latSum / Double(max(1, b.count)),
                longitude: b.lonSum / Double(max(1, b.count))
            )
            return MapPlaceEntity(
                id: b.id,
                name: b.name,
                coordinate: coord,
                categoryRaw: b.categoryRaw,
                isLandmark: b.isLandmark,
                visitCount: b.count,
                totalDuration: b.totalDuration,
                latestStay: b.latestStay,
                stayIDs: b.stayIDs,
                searchKeywords: b.keywords.joined(separator: "\n"),
                noteKeywords: b.noteKeywords.joined(separator: "\n"),
                rule: b.rule
            )
        }
        .sorted { $0.visitCount > $1.visitCount }
    }
}

// MARK: - Native MKMapView with 60fps Viewport-Culled Grid Clustering (Rond-Style)

private struct ProjectedEntity {
    let entity: MapPlaceEntity
    let coordinate: CLLocationCoordinate2D
    let mapPoint: MKMapPoint
}

private protocol DiffablePlaceAnnotation: MKAnnotation {
    var diffKey: String { get }
    var showLabel: Bool { get set }
    var priorityScore: Int { get }
}

private final class PlaceEntityAnnotation: NSObject, DiffablePlaceAnnotation {
    let diffKey: String
    let entity: MapPlaceEntity
    let coordinate: CLLocationCoordinate2D
    var showLabel: Bool = true
    var priorityScore: Int { (entity.isMarked ? 10_000 : 0) + entity.visitCount }
    var title: String? { entity.name }
    var subtitle: String? { entity.displayCategoryTitle }

    init(entity: MapPlaceEntity, coordinate: CLLocationCoordinate2D) {
        self.diffKey = "p|\(entity.id)"
        self.entity = entity
        self.coordinate = coordinate
    }
}

private final class GridClusterAnnotation: NSObject, DiffablePlaceAnnotation {
    let diffKey: String
    let coordinate: CLLocationCoordinate2D
    let count: Int
    let topEntity: MapPlaceEntity
    let dominantTint: UIColor
    let boundingRect: MKMapRect
    var showLabel: Bool = true
    var priorityScore: Int { 20_000 + count * 10 + (topEntity.isMarked ? 5 : 0) }
    var title: String? { topEntity.name }
    var subtitle: String? { "+还有\(max(1, count - 1))条" }

    init(
        cellKey: Int64,
        coordinate: CLLocationCoordinate2D,
        count: Int,
        topEntity: MapPlaceEntity,
        dominantTint: UIColor,
        boundingRect: MKMapRect
    ) {
        self.diffKey = "c|\(cellKey)|\(count)|\(topEntity.id)"
        self.coordinate = coordinate
        self.count = count
        self.topEntity = topEntity
        self.dominantTint = dominantTint
        self.boundingRect = boundingRect
    }
}

private struct RondPlacesClusterMKMapView: UIViewRepresentable {
    let sharedHost: UnifiedSharedMapHost
    let entities: [MapPlaceEntity]
    let trackLines: [PlacesTrackLine]
    let mapStyle: UnifiedBaseMapStyle
    let isLandscape: Bool
    let initialRegion: MKCoordinateRegion?
    let recenterToken: Int
    let locateUserToken: Int
    let userLocation: CLLocationCoordinate2D?
    let focusCoordinate: CLLocationCoordinate2D?
    let focusToken: Int
    let captureProxy: PlacesMapCaptureProxy
    var onRegionChanged: ((MKCoordinateRegion) -> Void)?
    let onSelectEntity: (MapPlaceEntity) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelectEntity: onSelectEntity) }

    func makeUIView(context: Context) -> UIView {
        let map = sharedHost.mapView
        context.coordinator.attachedMap = map
        map.delegate = context.coordinator
        map.isScrollEnabled = true
        map.isZoomEnabled = true
        map.showsUserLocation = true
        UnifiedSharedMapHost.applyStyle(mapStyle, to: map, excludingPOIs: false)
        captureProxy.mapView = map

        if sharedHost.hasFramedInitial {
            context.coordinator.didFrameInitial = true
        } else if let reg = initialRegion,
                  CLLocationCoordinate2DIsValid(reg.center),
                  !(abs(reg.center.latitude) < 1.0 && abs(reg.center.longitude) < 1.0),
                  reg.span.longitudeDelta < 95.0 {
            map.setRegion(reg, animated: false)
            context.coordinator.didFrameInitial = true
            sharedHost.hasFramedInitial = true
        }

        let driver = UIView(frame: .zero)
        driver.isHidden = true
        driver.isUserInteractionEnabled = false
        return driver
    }

    func updateUIView(_ driver: UIView, context: Context) {
        let map = sharedHost.mapView
        if map.delegate !== context.coordinator {
            map.delegate = context.coordinator
        }
        if !map.showsUserLocation {
            map.showsUserLocation = true
        }
        captureProxy.mapView = map
        UnifiedSharedMapHost.applyStyle(mapStyle, to: map, excludingPOIs: false)
        context.coordinator.onRegionChanged = onRegionChanged
        context.coordinator.onSelectEntity = onSelectEntity

        let overviewPadding = isLandscape
            ? UIEdgeInsets(top: 76, left: 60, bottom: 24, right: 60)
            : UIEdgeInsets(top: 156, left: 28, bottom: 28, right: 64)

        // 1. Pre-project entities once per data signature and cluster only visible viewport (O(N), zero flicker diff)
        let coordAndMetaHash = entities.reduce(0) { acc, e in
            let latKey = Int((e.coordinate.latitude * 100_000).rounded())
            let lonKey = Int((e.coordinate.longitude * 100_000).rounded())
            return acc &+ latKey &* 31 &+ lonKey &+ e.visitCount &+ (e.isMarked ? 7 : 0)
        }
        let sig = "\(entities.count)|\(entities.first?.id ?? "")|\(entities.last?.id ?? "")|\(coordAndMetaHash)"
        if context.coordinator.lastEntitySig != sig {
            context.coordinator.lastEntitySig = sig
            context.coordinator.setEntities(entities)

            if !sharedHost.hasFramedInitial && !context.coordinator.didFrameInitial, !context.coordinator.allBoundingRect.isNull {
                context.coordinator.didFrameInitial = true
                sharedHost.hasFramedInitial = true
                map.setVisibleMapRect(
                    context.coordinator.allBoundingRect,
                    edgePadding: overviewPadding,
                    animated: false
                )
            } else {
                context.coordinator.didFrameInitial = true
            }
            context.coordinator.reclusterVisible(on: map, force: true)
        }

        // 2. Update optional viewport-culled background tracks overlay
        let trackSig = "\(trackLines.count)"
        if context.coordinator.lastTrackSig != trackSig {
            context.coordinator.lastTrackSig = trackSig
            context.coordinator.setTrackLines(trackLines)
            context.coordinator.updateVisibleTracks(on: map, force: true)
        }

        // 3. Recenter all places (uses primary-cluster bounding rect, immune to (0,0) / overseas outliers)
        if context.coordinator.lastRecenterToken != recenterToken {
            context.coordinator.lastRecenterToken = recenterToken
            if !context.coordinator.allBoundingRect.isNull {
                map.setVisibleMapRect(
                    context.coordinator.allBoundingRect,
                    edgePadding: overviewPadding,
                    animated: true
                )
            }
        }

        // 4. Center on user location
        if context.coordinator.lastLocateToken != locateUserToken {
            context.coordinator.lastLocateToken = locateUserToken
            if let coord = userLocation?.onMap ?? map.userLocation.location?.coordinate,
               CLLocationCoordinate2DIsValid(coord), coord.latitude.isFinite, coord.longitude.isFinite {
                let reg = MKCoordinateRegion(center: coord, latitudinalMeters: 2_500, longitudinalMeters: 2_500)
                map.setRegion(reg, animated: true)
            }
        }

        // 5. Focus on specific searched place
        if context.coordinator.lastFocusToken != focusToken, let coord = focusCoordinate {
            context.coordinator.lastFocusToken = focusToken
            if CLLocationCoordinate2DIsValid(coord), coord.latitude.isFinite, coord.longitude.isFinite {
                let reg = MKCoordinateRegion(center: coord, latitudinalMeters: 800, longitudinalMeters: 800)
                map.setRegion(reg, animated: true)
            }
        }
    }

    static func dismantleUIView(_ driver: UIView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        coordinator.onRegionChanged = nil
        if let map = coordinator.attachedMap {
            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations)
            map.showsUserLocation = false
            if map.delegate === coordinator {
                map.delegate = nil
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var attachedMap: MKMapView?
        var onSelectEntity: (MapPlaceEntity) -> Void
        var onRegionChanged: ((MKCoordinateRegion) -> Void)?
        var isDismantled = false
        var lastEntitySig = ""
        var lastTrackSig = ""
        var lastRecenterToken = 0
        var lastLocateToken = 0
        var lastFocusToken = 0
        var didFrameInitial = false

        private(set) var projectedEntities: [ProjectedEntity] = []
        private(set) var allBoundingRect: MKMapRect = .null
        private var trackLines: [PlacesTrackLine] = []
        private var lastClusterKey = ""
        private var lastTrackViewKey = ""
        private var wasStreetFanOut = false
        private var singlePinCache: [String: UIImage] = [:]
        private var clusterCache: [String: UIImage] = [:]

        init(onSelectEntity: @escaping (MapPlaceEntity) -> Void) {
            self.onSelectEntity = onSelectEntity
        }

        func setTrackLines(_ lines: [PlacesTrackLine]) {
            trackLines = lines
            lastTrackViewKey = ""
        }

        func setEntities(_ entities: [MapPlaceEntity]) {
            var projected: [ProjectedEntity] = []
            projected.reserveCapacity(entities.count)
            var validForFraming: [ProjectedEntity] = []
            validForFraming.reserveCapacity(entities.count)

            for entity in entities {
                let coord = entity.coordinate.onMap
                guard CLLocationCoordinate2DIsValid(coord) else { continue }
                // 过滤 (0,0) 几内亚湾零点脏数据，避免全景视图和首次加载落到非洲
                let isZeroIsland = abs(coord.latitude) < 0.05 && abs(coord.longitude) < 0.05
                let mp = MKMapPoint(coord)
                if !mp.x.isFinite || !mp.y.isFinite { continue }
                let item = ProjectedEntity(entity: entity, coordinate: coord, mapPoint: mp)
                projected.append(item)
                if !isZeroIsland {
                    validForFraming.append(item)
                }
            }
            projectedEntities = projected

            guard !validForFraming.isEmpty else {
                allBoundingRect = .null
                return
            }

            // 计算有效点包围盒；仅剔除跨洲极端单点漂移，保留国内东西部（如新疆喀什与东南沿海）及周边区域
            let lats = validForFraming.map { $0.coordinate.latitude }.sorted()
            let lons = validForFraming.map { $0.coordinate.longitude }.sorted()
            let latSpan = (lats.last ?? 0) - (lats.first ?? 0)
            let lonSpan = (lons.last ?? 0) - (lons.first ?? 0)

            let framingPool: [ProjectedEntity]
            if latSpan <= 45.0 && lonSpan <= 62.0 {
                framingPool = validForFraming
            } else {
                let medLat = lats[lats.count / 2]
                let medLon = lons[lons.count / 2]
                let mainCluster = validForFraming.filter {
                    abs($0.coordinate.latitude - medLat) <= 35.0 && abs($0.coordinate.longitude - medLon) <= 52.0
                }
                framingPool = mainCluster.isEmpty ? validForFraming : mainCluster
            }

            var minX = Double.greatestFiniteMagnitude
            var maxX = -Double.greatestFiniteMagnitude
            var minY = Double.greatestFiniteMagnitude
            var maxY = -Double.greatestFiniteMagnitude
            for item in framingPool {
                let mp = item.mapPoint
                if mp.x < minX { minX = mp.x }
                if mp.x > maxX { maxX = mp.x }
                if mp.y < minY { minY = mp.y }
                if mp.y > maxY { maxY = mp.y }
            }
            allBoundingRect = MKMapRect(
                x: minX,
                y: minY,
                width: max(2_000, maxX - minX),
                height: max(2_000, maxY - minY)
            )
        }

        /// 视口裁剪 + 两档 LOD 叠加轨迹（仅绘制当前视野内轨迹，彻底消除叠加轨迹卡顿）
        func updateVisibleTracks(on mapView: MKMapView, force: Bool = false) {
            if trackLines.isEmpty {
                if !mapView.overlays.isEmpty {
                    mapView.removeOverlays(mapView.overlays)
                }
                lastTrackViewKey = ""
                return
            }
            guard mapView.bounds.width > 10, mapView.bounds.height > 10 else { return }
            let vis = mapView.visibleMapRect
            guard vis.width > 0, vis.height > 0 else { return }

            let useCoarse = vis.width > 1_200_000
            let step = max(vis.width * 0.5, 5_000)
            let key = "\(useCoarse)|\(Int64(vis.minX / step))|\(Int64(vis.minY / step))|\(Int64(log2(max(1.0, vis.width)) * 2.0))"
            if !force && key == lastTrackViewKey { return }
            lastTrackViewKey = key

            let padX = vis.width * 0.35
            let padY = vis.height * 0.35
            let minX = vis.minX - padX
            let maxX = vis.maxX + padX
            let minY = vis.minY - padY
            let maxY = vis.maxY + padY

            var polys: [MKPolyline] = []
            polys.reserveCapacity(128)
            for line in trackLines {
                if line.maxX >= minX && line.minX <= maxX && line.maxY >= minY && line.minY <= maxY {
                    var coords = useCoarse ? line.coarseCoords : line.mediumCoords
                    if coords.count >= 2 {
                        polys.append(MKPolyline(coordinates: &coords, count: coords.count))
                    }
                }
            }

            let old = mapView.overlays
            if !old.isEmpty {
                mapView.removeOverlays(old)
            }
            if !polys.isEmpty {
                mapView.addOverlay(MKMultiPolyline(polys), level: .aboveRoads)
            }
        }

        /// O(N) 视口裁剪 + 屏幕空间 68pt 网格聚合 + 严格增量 Diff（保留视野内未变标注，彻底消除平移闪烁与图标串位）
        func reclusterVisible(on mapView: MKMapView, force: Bool = false) {
            guard mapView.bounds.width > 10, mapView.bounds.height > 10 else { return }

            let vis = mapView.visibleMapRect
            guard vis.width > 0, vis.height > 0 else { return }

            let cellPt: Double = 68.0
            let cellMapSize = max(120.0, (vis.width / Double(mapView.bounds.width)) * cellPt)
            let key = "\(Int64(vis.minX / (cellMapSize * 0.5)))|\(Int64(vis.minY / (cellMapSize * 0.5)))|\(Int64(log2(max(1.0, vis.width)) * 4.0))"
            if !force && key == lastClusterKey { return }
            lastClusterKey = key

            let padX = vis.width * 0.22
            let padY = vis.height * 0.22
            let minX = vis.minX - padX
            let maxX = vis.maxX + padX
            let minY = vis.minY - padY
            let maxY = vis.maxY + padY

            var visible: [ProjectedEntity] = []
            visible.reserveCapacity(128)
            for item in projectedEntities {
                let p = item.mapPoint
                if p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY {
                    visible.append(item)
                }
            }

            // 街道级直出带迟滞区间，避免边界缩放时反复在聚合/散开之间闪烁
            let shouldFanOut: Bool
            if wasStreetFanOut {
                shouldFanOut = vis.width < 19_000 && visible.count <= 160
            } else {
                shouldFanOut = vis.width < 15_000 && visible.count <= 130
            }
            wasStreetFanOut = shouldFanOut

            var desiredByKey: [String: DiffablePlaceAnnotation] = [:]
            if shouldFanOut {
                desiredByKey.reserveCapacity(visible.count)
                for item in visible {
                    let ann = PlaceEntityAnnotation(entity: item.entity, coordinate: item.coordinate)
                    desiredByKey[ann.diffKey] = ann
                }
            } else {
                struct CellBucket {
                    var cellKey: Int64
                    var count = 0
                    var sumX = 0.0
                    var sumY = 0.0
                    var minX = Double.greatestFiniteMagnitude
                    var maxX = -Double.greatestFiniteMagnitude
                    var minY = Double.greatestFiniteMagnitude
                    var maxY = -Double.greatestFiniteMagnitude
                    var firstItem: ProjectedEntity
                    var topEntity: MapPlaceEntity
                    var bestMarkedEntity: MapPlaceEntity?
                }

                var buckets: [Int64: CellBucket] = [:]
                buckets.reserveCapacity(64)

                for item in visible {
                    let gx = Int64(floor(item.mapPoint.x / cellMapSize))
                    let gy = Int64(floor(item.mapPoint.y / cellMapSize))
                    let cellKey = (gx &* 73856093) ^ (gy &* 19349663)
                    if var b = buckets[cellKey] {
                        b.count += 1
                        b.sumX += item.mapPoint.x
                        b.sumY += item.mapPoint.y
                        if item.mapPoint.x < b.minX { b.minX = item.mapPoint.x }
                        if item.mapPoint.x > b.maxX { b.maxX = item.mapPoint.x }
                        if item.mapPoint.y < b.minY { b.minY = item.mapPoint.y }
                        if item.mapPoint.y > b.maxY { b.maxY = item.mapPoint.y }
                        if item.entity.visitCount > b.topEntity.visitCount {
                            b.topEntity = item.entity
                        }
                        if item.entity.isMarked {
                            if let cur = b.bestMarkedEntity {
                                if item.entity.visitCount > cur.visitCount {
                                    b.bestMarkedEntity = item.entity
                                }
                            } else {
                                b.bestMarkedEntity = item.entity
                            }
                        }
                        buckets[cellKey] = b
                    } else {
                        buckets[cellKey] = CellBucket(
                            cellKey: cellKey,
                            count: 1,
                            sumX: item.mapPoint.x,
                            sumY: item.mapPoint.y,
                            minX: item.mapPoint.x,
                            maxX: item.mapPoint.x,
                            minY: item.mapPoint.y,
                            maxY: item.mapPoint.y,
                            firstItem: item,
                            topEntity: item.entity,
                            bestMarkedEntity: item.entity.isMarked ? item.entity : nil
                        )
                    }
                }

                desiredByKey.reserveCapacity(buckets.count)
                for b in buckets.values {
                    if b.count == 1 {
                        let ann = PlaceEntityAnnotation(entity: b.firstItem.entity, coordinate: b.firstItem.coordinate)
                        desiredByKey[ann.diffKey] = ann
                    } else {
                        let centerMP = MKMapPoint(x: b.sumX / Double(b.count), y: b.sumY / Double(b.count))
                        let tint = b.bestMarkedEntity?.displayTint ?? UIColor.systemGray
                        let rect = MKMapRect(
                            x: b.minX,
                            y: b.minY,
                            width: max(500, b.maxX - b.minX),
                            height: max(500, b.maxY - b.minY)
                        )
                        let cluster = GridClusterAnnotation(
                            cellKey: b.cellKey,
                            coordinate: centerMP.coordinate,
                            count: b.count,
                            topEntity: b.topEntity,
                            dominantTint: tint,
                            boundingRect: rect
                        )
                        desiredByKey[cluster.diffKey] = cluster
                    }
                }
            }

            // 屏幕空间标签碰撞剔除：高优先级（常去/已标记/聚合）优先保留文字，碰撞的重叠标注仅保留图标
            let prioritized = desiredByKey.values.sorted { $0.priorityScore > $1.priorityScore }
            var occupiedLabelRects: [CGRect] = []
            occupiedLabelRects.reserveCapacity(prioritized.count)
            for ann in prioritized {
                let pt = mapView.convert(ann.coordinate, toPointTo: mapView)
                let labelRect = CGRect(x: pt.x - 46, y: pt.y + 2, width: 92, height: 28)
                let pinRect = CGRect(x: pt.x - 16, y: pt.y - 34, width: 32, height: 34)
                let collides = occupiedLabelRects.contains { $0.intersects(labelRect) || $0.intersects(pinRect) }
                ann.showLabel = !collides
                occupiedLabelRects.append(pinRect)
                if ann.showLabel {
                    occupiedLabelRects.append(labelRect)
                }
            }

            // 增量 Diff：已存在的同 diffKey 标注原地更新，仅移除离开视野的、添加新进入视野的
            var existingKeys = Set<String>()
            var toRemove: [MKAnnotation] = []
            for ann in mapView.annotations {
                if ann is MKUserLocation { continue }
                if var diffable = ann as? DiffablePlaceAnnotation {
                    if let desired = desiredByKey[diffable.diffKey] {
                        existingKeys.insert(diffable.diffKey)
                        if diffable.showLabel != desired.showLabel {
                            diffable.showLabel = desired.showLabel
                            if let rondView = mapView.view(for: diffable) as? RondPlaceAnnotationView {
                                rondView.setLabelVisible(desired.showLabel)
                            }
                        }
                    } else {
                        toRemove.append(ann)
                    }
                } else {
                    toRemove.append(ann)
                }
            }

            var toAdd: [MKAnnotation] = []
            for (k, ann) in desiredByKey where !existingKeys.contains(k) {
                toAdd.append(ann)
            }

            if !toRemove.isEmpty {
                mapView.removeAnnotations(toRemove)
            }
            if !toAdd.isEmpty {
                mapView.addAnnotations(toAdd)
            }
        }

        private func configureAnnotationView(_ view: RondPlaceAnnotationView, for annotation: DiffablePlaceAnnotation) {
            if let cluster = annotation as? GridClusterAnnotation {
                let subtitle = "\(cluster.topEntity.name)\n+还有\(max(1, cluster.count - 1))条"
                let diameter: CGFloat = cluster.count >= 100 ? 38 : (cluster.count >= 10 ? 34 : 30)
                let pointerH: CGFloat = 5
                let topY: CGFloat = 2
                let tipY = topY + diameter + pointerH
                let pinImg = clusterBubbleImage(count: cluster.count, tint: cluster.dominantTint)
                let lblImg = clusterLabelImage(label: subtitle)
                view.configure(pinImage: pinImg, labelImage: lblImg, showLabel: cluster.showLabel, tipY: tipY)
            } else if let ann = annotation as? PlaceEntityAnnotation {
                let diameter: CGFloat = 30
                let pointerH: CGFloat = 5
                let topY: CGFloat = 2
                let tipY = topY + diameter + pointerH
                let pinImg = singlePinBubbleImage(for: ann.entity)
                let lblImg = singlePinLabelImage(for: ann.entity)
                view.configure(pinImage: pinImg, labelImage: lblImg, showLabel: ann.showLabel, tipY: tipY)
            }
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if !isDismantled, mapView.bounds.width > 10 && mapView.bounds.height > 10 {
                reclusterVisible(on: mapView)
                updateVisibleTracks(on: mapView)
                let region = mapView.region
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isDismantled else { return }
                    self.onRegionChanged?(region)
                }
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let multi = overlay as? MKMultiPolyline {
                let r = MKMultiPolylineRenderer(multiPolyline: multi)
                r.strokeColor = UIColor.systemOrange.withAlphaComponent(0.55)
                r.lineWidth = 2.2
                r.lineCap = .round
                r.lineJoin = .round
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }

            if let cluster = annotation as? GridClusterAnnotation {
                let id = "rondGridCluster"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? RondPlaceAnnotationView)
                    ?? RondPlaceAnnotationView(annotation: cluster, reuseIdentifier: id)
                view.annotation = cluster
                view.canShowCallout = false
                view.displayPriority = .required
                configureAnnotationView(view, for: cluster)
                return view
            }

            if let ann = annotation as? PlaceEntityAnnotation {
                let id = "rondSinglePlace"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? RondPlaceAnnotationView)
                    ?? RondPlaceAnnotationView(annotation: ann, reuseIdentifier: id)
                view.annotation = ann
                view.canShowCallout = false
                view.displayPriority = .required
                configureAnnotationView(view, for: ann)
                return view
            }

            return nil
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let cluster = view.annotation as? GridClusterAnnotation {
                mapView.deselectAnnotation(cluster, animated: false)
                Haptics.selection()
                let curVis = mapView.visibleMapRect
                // 如果聚合包络盒过小，直接按当前视野缩放到 28% 以便快速散开
                if cluster.boundingRect.width < curVis.width * 0.08 && cluster.boundingRect.height < curVis.height * 0.08 {
                    let targetW = max(3_500, curVis.width * 0.28)
                    let targetH = max(3_500, curVis.height * 0.28)
                    let centerMP = MKMapPoint(cluster.coordinate)
                    let rect = MKMapRect(x: centerMP.x - targetW / 2, y: centerMP.y - targetH / 2, width: targetW, height: targetH)
                    mapView.setVisibleMapRect(rect, animated: true)
                } else {
                    mapView.setVisibleMapRect(
                        cluster.boundingRect,
                        edgePadding: UIEdgeInsets(top: 120, left: 56, bottom: 90, right: 64),
                        animated: true
                    )
                }
                return
            }
            if let ann = view.annotation as? PlaceEntityAnnotation {
                mapView.deselectAnnotation(ann, animated: false)
                onSelectEntity(ann.entity)
            }
        }

        private func drawRondBubblePin(
            in cg: CGContext,
            circleRect: CGRect,
            pointerHeight: CGFloat,
            tint: UIColor
        ) {
            let radius = circleRect.width / 2
            let center = CGPoint(x: circleRect.midX, y: circleRect.midY)
            let delta = asin(min(0.65, 5.2 / max(1, radius)))
            let startAngle = CGFloat.pi / 2 + delta
            let endAngle = CGFloat.pi / 2 - delta
            let tipPoint = CGPoint(x: circleRect.midX, y: circleRect.maxY + pointerHeight)

            // 单一连续闭合矢量路径（圆弧 + 底部指针），无重叠加减环绕穿帮
            let outerPath = UIBezierPath(
                arcCenter: center,
                radius: radius,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: true
            )
            outerPath.addLine(to: tipPoint)
            outerPath.close()

            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 4.5, color: UIColor.black.withAlphaComponent(0.28).cgColor)
            UIColor.white.setFill()
            outerPath.fill()
            cg.restoreGState()

            // 内部渐变色圆面
            let innerRect = circleRect.insetBy(dx: 2.2, dy: 2.2)
            let innerPath = UIBezierPath(ovalIn: innerRect)
            cg.saveGState()
            innerPath.addClip()

            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            let topColor: UIColor
            let bottomColor: UIColor
            if tint.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
                topColor = UIColor(hue: h, saturation: max(0, s * 0.82), brightness: min(1.0, b * 1.18), alpha: a)
                bottomColor = UIColor(hue: h, saturation: min(1.0, s * 1.08), brightness: max(0.18, b * 0.78), alpha: a)
            } else {
                topColor = tint
                bottomColor = tint.withAlphaComponent(0.85)
            }

            let colors = [topColor.cgColor, tint.cgColor, bottomColor.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.52, 1.0]) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: innerRect.minX, y: innerRect.minY),
                    end: CGPoint(x: innerRect.maxX, y: innerRect.maxY),
                    options: []
                )
            } else {
                tint.setFill()
                innerPath.fill()
            }
            cg.restoreGState()
        }

        private func singlePinBubbleImage(for entity: MapPlaceEntity) -> UIImage {
            let key = "pin|\(entity.displaySymbol)|\(entity.isMarked)|\(entity.displayTint.description)"
            if let cached = singlePinCache[key] { return cached }

            let circleSize: CGFloat = 30
            let pointerH: CGFloat = 5
            let topY: CGFloat = 2
            let w: CGFloat = circleSize + 10
            let h: CGFloat = topY + circleSize + pointerH + 4
            let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { ctx in
                let cg = ctx.cgContext
                let circleRect = CGRect(x: (w - circleSize) / 2, y: topY, width: circleSize, height: circleSize)
                drawRondBubblePin(in: cg, circleRect: circleRect, pointerHeight: pointerH, tint: entity.displayTint)
                if let sym = UIImage(
                    systemName: entity.displaySymbol,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
                )?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                    let s = sym.size
                    sym.draw(in: CGRect(
                        x: circleRect.midX - s.width / 2,
                        y: circleRect.midY - s.height / 2,
                        width: s.width,
                        height: s.height
                    ))
                }
            }
            if singlePinCache.count > 500 { singlePinCache.removeAll(keepingCapacity: true) }
            singlePinCache[key] = img
            return img
        }

        private func singlePinLabelImage(for entity: MapPlaceEntity) -> UIImage {
            let shortName = String(entity.name.prefix(10))
            let sub = entity.displayCategoryTitle
            let key = "lbl|\(shortName)|\(sub)"
            if let cached = singlePinCache[key] { return cached }

            let maxLabelW: CGFloat = 104
            let img = UIGraphicsImageRenderer(size: CGSize(width: maxLabelW, height: 26)).image { _ in
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                para.lineBreakMode = .byTruncatingTail
                let titleAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: UIColor.label,
                    .strokeColor: UIColor.systemBackground.withAlphaComponent(0.92),
                    .strokeWidth: -3.5,
                    .paragraphStyle: para
                ]
                let subAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 9.5, weight: .medium),
                    .foregroundColor: UIColor.secondaryLabel,
                    .strokeColor: UIColor.systemBackground.withAlphaComponent(0.92),
                    .strokeWidth: -3.0,
                    .paragraphStyle: para
                ]
                (shortName as NSString).draw(in: CGRect(x: 2, y: 0, width: maxLabelW - 4, height: 13), withAttributes: titleAttr)
                (sub as NSString).draw(in: CGRect(x: 2, y: 12, width: maxLabelW - 4, height: 12), withAttributes: subAttr)
            }
            if singlePinCache.count > 500 { singlePinCache.removeAll(keepingCapacity: true) }
            singlePinCache[key] = img
            return img
        }

        private func clusterBubbleImage(count: Int, tint: UIColor) -> UIImage {
            let key = "cpin|\(count)|\(tint.description)"
            if let cached = clusterCache[key] { return cached }

            let diameter: CGFloat = count >= 100 ? 38 : (count >= 10 ? 34 : 30)
            let pointerH: CGFloat = 5
            let topY: CGFloat = 2
            let w: CGFloat = diameter + 10
            let h: CGFloat = topY + diameter + pointerH + 4
            let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { ctx in
                let cg = ctx.cgContext
                let circleRect = CGRect(x: (w - diameter) / 2, y: topY, width: diameter, height: diameter)
                drawRondBubblePin(in: cg, circleRect: circleRect, pointerHeight: pointerH, tint: tint)
                let numStr = "\(count)" as NSString
                let numAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: count >= 1000 ? 10.5 : (count >= 100 ? 11.5 : 13), weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let ns = numStr.size(withAttributes: numAttr)
                numStr.draw(at: CGPoint(x: circleRect.midX - ns.width / 2, y: circleRect.midY - ns.height / 2), withAttributes: numAttr)
            }
            if clusterCache.count > 250 { clusterCache.removeAll(keepingCapacity: true) }
            clusterCache[key] = img
            return img
        }

        private func clusterLabelImage(label: String) -> UIImage {
            let key = "clbl|\(label)"
            if let cached = clusterCache[key] { return cached }

            let maxW: CGFloat = 114
            let img = UIGraphicsImageRenderer(size: CGSize(width: maxW, height: 26)).image { _ in
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                para.lineBreakMode = .byTruncatingTail
                let labelAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 10, weight: .semibold),
                    .foregroundColor: UIColor.label,
                    .strokeColor: UIColor.systemBackground.withAlphaComponent(0.92),
                    .strokeWidth: -3.2,
                    .paragraphStyle: para
                ]
                (label as NSString).draw(in: CGRect(x: 2, y: 0, width: maxW - 4, height: 26), withAttributes: labelAttr)
            }
            if clusterCache.count > 250 { clusterCache.removeAll(keepingCapacity: true) }
            clusterCache[key] = img
            return img
        }
    }
}

/// 独立气泡与文字双图层标注视图：文字显隐仅切换 labelImageView.isHidden，bounds 与 centerOffset 恒定不变，彻底杜绝平移地图时圆泡拉伸变形或位置跳动。
private final class RondPlaceAnnotationView: MKAnnotationView {
    private let pinImageView = UIImageView()
    private let labelImageView = UIImageView()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        clipsToBounds = false
        backgroundColor = .clear
        addSubview(pinImageView)
        addSubview(labelImageView)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(pinImage: UIImage, labelImage: UIImage, showLabel: Bool, tipY: CGFloat) {
        let pinSize = pinImage.size
        let lblSize = labelImage.size
        image = nil
        bounds = CGRect(origin: .zero, size: pinSize)
        centerOffset = CGPoint(x: 0, y: pinSize.height / 2 - tipY)
        pinImageView.image = pinImage
        pinImageView.frame = CGRect(origin: .zero, size: pinSize)
        labelImageView.image = labelImage
        labelImageView.frame = CGRect(x: (pinSize.width - lblSize.width) / 2, y: tipY + 1, width: lblSize.width, height: lblSize.height)
        labelImageView.isHidden = !showLabel
    }

    func setLabelVisible(_ visible: Bool) {
        labelImageView.isHidden = !visible
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.contains(point)
    }
}

// MARK: - Places Search & Filter Sheet (Quickly Find Unmarked Drift Spots)

private struct MapPlacesSearchSheet: View {
    let entities: [MapPlaceEntity]
    let initialFilter: PlacesFilter
    let onLocate: (MapPlaceEntity) -> Void
    let onOpenDetail: (MapPlaceEntity) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var filter: PlacesFilter
    @State private var query = ""
    @State private var isClosing = false

    init(
        entities: [MapPlaceEntity],
        initialFilter: PlacesFilter,
        onLocate: @escaping (MapPlaceEntity) -> Void,
        onOpenDetail: @escaping (MapPlaceEntity) -> Void
    ) {
        self.entities = entities
        self.initialFilter = initialFilter
        self.onLocate = onLocate
        self.onOpenDetail = onOpenDetail
        _filter = State(initialValue: initialFilter)
    }

    private var filtered: [MapPlaceEntity] {
        let base: [MapPlaceEntity]
        switch filter {
        case .all: base = entities
        case .unmarked: base = entities.filter { !$0.isMarked }
        case .frequent: base = entities.filter { $0.visitCount >= 3 }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.searchKeywords.localizedCaseInsensitiveContains(q)
                || $0.noteKeywords.localizedCaseInsensitiveContains(q)
                || ($0.latestStay.city?.localizedCaseInsensitiveContains(q) ?? false)
                || ($0.latestStay.street?.localizedCaseInsensitiveContains(q) ?? false)
                || ($0.latestStay.district?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("筛选", selection: $filter) {
                    ForEach(PlacesFilter.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                List {
                    if filtered.isEmpty {
                        VStack(spacing: 10) {
                            Text("没有符合条件的地点")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !q.isEmpty && filter != .all {
                                Button("切换到「全部」") {
                                    Haptics.selection()
                                    filter = .all
                                }
                                .font(.subheadline.weight(.medium))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    } else {
                        ForEach(filtered.prefix(300)) { entity in
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(Color(entity.displayTint).opacity(0.16))
                                        .frame(width: 36, height: 36)
                                    Image(systemName: entity.displaySymbol)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(Color(entity.displayTint))
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entity.name)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    if let hint = matchedSearchHint(for: entity, query: query) {
                                        Text("\(hint.label)：\(hint.value)")
                                            .font(.caption)
                                            .foregroundColor(hint.isNote ? .orange : .accentColor)
                                            .lineLimit(1)
                                    }
                                    Text("\(entity.displayCategoryTitle) · \(entity.visitCount) 次 · 累计 \(Formatters.duration(entity.totalDuration))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    guard !isClosing else { return }
                                    isClosing = true
                                    Haptics.selection()
                                    dismiss()
                                    PresentationScheduler.afterDismiss {
                                        onLocate(entity)
                                    }
                                } label: {
                                    Image(systemName: "scope")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                        .frame(width: 32, height: 32)
                                        .background(Color.accentColor.opacity(0.12), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !isClosing else { return }
                                isClosing = true
                                Haptics.selection()
                                dismiss()
                                PresentationScheduler.afterDismiss {
                                    onOpenDetail(entity)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点名或城市")
            .navigationTitle("所有地点（\(filtered.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        guard !isClosing else { return }
                        isClosing = true
                        dismiss()
                    }
                }
            }
        }
    }

    private func matchedSearchHint(for entity: MapPlaceEntity, query: String) -> (label: String, value: String, isNote: Bool)? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !entity.name.localizedCaseInsensitiveContains(q) else { return nil }
        for line in entity.searchKeywords.split(separator: "\n") {
            let s = String(line)
            if s != entity.name && s.localizedCaseInsensitiveContains(q) {
                return ("原名/关联", s, false)
            }
        }
        for extra in [entity.latestStay.city, entity.latestStay.district, entity.latestStay.street] {
            if let extra, !extra.isEmpty, extra != entity.name, extra.localizedCaseInsensitiveContains(q) {
                return ("原名/关联", extra, false)
            }
        }
        for line in entity.noteKeywords.split(separator: "\n") {
            let s = String(line)
            if s.localizedCaseInsensitiveContains(q) {
                return ("备注", s, true)
            }
        }
        return nil
    }
}

// MARK: - Rond-Style Place Visits List View (Grouped by Year-Month -> StayDetailSheet)

struct PlaceVisitsListView: View {
    @EnvironmentObject private var store: DataStore

    let placeTitle: String
    let centerCoordinate: CLLocationCoordinate2D
    let radius: Double
    let seedStayIDs: Set<UUID>

    @State private var selectedStay: Stay?

    private var liveVisits: [Stay] {
        let centerLoc = CLLocation(latitude: centerCoordinate.latitude, longitude: centerCoordinate.longitude)
        let activeRule = store.placeRules.first {
            $0.isActive && $0.name == placeTitle &&
            CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: centerLoc) <= max($0.radius, 50)
        }
        return store.stays.filter { item in
            let d = item.location.distance(from: centerLoc)
            if let activeRule {
                return item.location.distance(from: activeRule.location) <= activeRule.radius
            }
            if seedStayIDs.contains(item.id) && d <= max(radius, 140) { return true }
            return item.displayName == placeTitle && d <= max(radius, 140)
        }
        .sorted { $0.arrival > $1.arrival }
    }

    private struct MonthGroup: Identifiable {
        let id: String
        let title: String
        let stays: [Stay]
    }

    private var groupedByMonth: [MonthGroup] {
        let cal = Calendar.current
        var order: [String] = []
        var map: [String: (title: String, stays: [Stay])] = [:]
        for stay in liveVisits {
            let comps = cal.dateComponents([.year, .month], from: stay.arrival)
            let y = comps.year ?? 0
            let m = comps.month ?? 0
            let key = String(format: "%04d-%02d", y, m)
            if map[key] == nil {
                order.append(key)
                map[key] = ("\(y)年\(m)月", [stay])
            } else {
                map[key]?.stays.append(stay)
            }
        }
        return order.compactMap { key in
            guard let entry = map[key] else { return nil }
            return MonthGroup(id: key, title: entry.title, stays: entry.stays)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if groupedByMonth.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "mappin.slash")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text("暂无到访记录")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                } else {
                    ForEach(groupedByMonth) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.title)
                                .font(.headline.bold())
                                .foregroundColor(.primary)
                                .padding(.leading, 4)

                            VStack(spacing: 0) {
                                ForEach(Array(group.stays.enumerated()), id: \.element.id) { idx, visit in
                                    Button {
                                        Haptics.selection()
                                        selectedStay = visit
                                    } label: {
                                        HStack(spacing: 12) {
                                            let hasCat = visit.categoryRaw != nil || visit.isLandmark
                                            ZStack {
                                                Circle()
                                                    .fill(hasCat ? visit.categoryDisplayTint.opacity(0.16) : Color(.tertiarySystemFill))
                                                    .frame(width: 36, height: 36)
                                                Image(systemName: hasCat ? visit.categoryDisplaySymbol : "questionmark")
                                                    .font(.system(size: 15, weight: .semibold))
                                                    .foregroundColor(hasCat ? visit.categoryDisplayTint : .secondary)
                                            }

                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(visit.displayName)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundColor(.primary)
                                                    .lineLimit(1)
                                                Text(visitRangeText(visit))
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundColor(.secondary)
                                            }

                                            Spacer(minLength: 8)

                                            Text(Formatters.duration(visit.duration))
                                                .font(.caption.weight(.medium).monospacedDigit())
                                                .foregroundColor(.secondary)
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 4)
                                                .background(Color(.tertiarySystemFill), in: Capsule())
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if idx < group.stays.count - 1 {
                                        Divider().padding(.leading, 62)
                                    }
                                }
                            }
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(placeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedStay) { stay in
            StayDetailSheet(stay: stay, showsDayLink: true, allowsPlaceRuleEdit: false)
        }
    }

    private func visitRangeText(_ stay: Stay) -> String {
        let start = Formatters.string(stay.arrival, format: "M月d日 HH:mm")
        guard let dep = stay.departure else { return "\(start)–现在" }
        if Calendar.current.isDate(stay.arrival, inSameDayAs: dep) {
            return "\(start)–\(Formatters.timeHM(dep))"
        }
        return "\(start)–\(Formatters.string(dep, format: "M月d日 HH:mm"))"
    }
}
