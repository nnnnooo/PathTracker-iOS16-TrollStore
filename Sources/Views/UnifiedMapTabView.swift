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
    /// 每次切换模式 +1，交给各模式自己决定「切过来时缩放到哪」。
    /// 只有轨迹模式原来会自动缩放，地点 / 省市县切过去时地图不动。
    @State private var modeSwitchToken = 0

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
                            sharedHost: sharedMapHost,
                            activationToken: modeSwitchToken
                        )
                    case .places:
                        RondPlacesMapContent(
                            sharedRegion: sharedRegionBinding,
                            sharedHost: sharedMapHost,
                            activationToken: modeSwitchToken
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
            .onChange(of: mode) { newMode in
                // 只有「地点」模式要显示当前定位蓝点；省市县 / 轨迹都不显示。
                // 三个模式共享同一个 MKMapView，谁后跑 updateUIView 谁说了算，
                // 所以这里在模式切换完成后统一再压一次，避免被上一个模式的设置盖掉。
                sharedMapHost.mapView.showsUserLocation = (newMode == .places)
            }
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
                        modeSwitchToken &+= 1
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

    /// 视觉签名：分类 raw + 图标 + 解析后的图钉颜色。
    /// 增量 diff 只按 key 判断「标注有没有变」，签名不含颜色时，改分类（两个类型共用同一图标）
    /// 或改了某类型的颜色覆盖之后 key 不变 → 图钉永久停在旧颜色，标注里持有的 entity 快照也是旧的。
    var styleSignature: String {
        "\(categoryRaw ?? "")|\(isLandmark ? 1 : 0)|\(displaySymbol)|\(colorSignature(displayTint))"
    }
}

/// UIColor → 稳定字符串签名（供 diffKey / 实体签名使用）。
/// `getRed` 对非 RGB 色彩空间会返回 false，此时退化成常量，该颜色变化将不再触发重建。
private func colorSignature(_ color: UIColor) -> String {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "?" }
    return "\(SafeNumber.int(Double(r) * 255))|\(SafeNumber.int(Double(g) * 255))|\(SafeNumber.int(Double(b) * 255))|\(SafeNumber.int(Double(a) * 255))"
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

/// 横屏工具栏的按钮尺寸与间距（7 个按钮 → 占位宽 240pt）。
/// 改按钮数量或尺寸时必须同步 `placesToolbarButtonCount`，否则右侧出屏夹取会失准。
private let placesToolbarButtonSize: CGFloat = 30
private let placesToolbarSpacing: CGFloat = 5
private let placesToolbarButtonCount = 7
/// 竖屏右侧浮动按钮列的避让宽度（按钮 36pt + 右边距 12pt + 余量）。
/// 取景时右侧边距至少留这么多，否则最右边的图钉会被按钮列压住。
private let placesToolbarRightClearance: CGFloat = 64

private struct RondPlacesMapContent: View {
    @Binding var sharedRegion: MKCoordinateRegion?
    let sharedHost: UnifiedSharedMapHost
    /// 模式切换计数：变化时把视野重新缩放到全部地点
    var activationToken: Int = 0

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
                activationToken: activationToken,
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

            // ⚠️ 这里曾经有一个 `ProgressView("整理地点中…")` 胶囊。
            // 地点聚类通常几十毫秒就结束，胶囊只会「闪一下」然后消失，比没有更难受。
            // 结果直接来自 PlacesEntityCache（跨页面常驻），地图本身已经渲染，不缺这个提示。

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
                            let toolbarWidth = CGFloat(placesToolbarButtonCount) * placesToolbarButtonSize
                                + CGFloat(placesToolbarButtonCount - 1) * placesToolbarSpacing
                            HStack(spacing: placesToolbarSpacing) {
                                placesActionButtons(size: placesToolbarButtonSize)
                            }
                            .frame(height: 34)
                            // 起点与另两页对齐（屏中 + 98）；但窄屏必须夹到右侧不出屏：
                            // iPhone 8 / SE 横屏只有 667pt，按钮组占 240pt，
                            // 纯用「屏中 + 98」会让最后一个按钮出屏约 4.5pt。
                            .padding(.leading, max(0, min(geo.size.width / 2 + 98, geo.size.width - toolbarWidth - 12)))
                        }
                        .frame(height: 34)
                    }
                    .padding(.top, 6)
                } else {
                    // 筛选条原先是 `.padding(.leading, 12)` 左对齐，右侧到按钮列之间空出一大片，
                    // 与正上方居中的分段控件不对齐，视觉上就是「左边贴边、右边空」。
                    // 改为整行居中；右侧按钮列仍贴右，用 ZStack 分层，两者互不挤压。
                    ZStack(alignment: .topTrailing) {
                        HStack(spacing: 4) {
                            filterChip(.all, count: entities.count)
                            filterChip(.unmarked, count: unmarkedCount)
                            filterChip(.frequent, count: frequentCount)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)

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
                    preMatchedStayIDs: entity.stayIDs,
                    // 同 PlacesManagementView：必须传这一行自己的 rule，
                    // 否则编辑器会用 stay 坐标反查，半径重叠时打开的是另一条规则。
                    explicitRuleID: entity.rule?.id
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
        #if DEBUG
        let tCluster = CFAbsoluteTimeGetCurrent()
        #endif
        let built = await Task.detached(priority: .userInitiated) { () -> [MapPlaceEntity] in
            Self.clusterStays(stays: staysSnap, rules: rulesSnap)
        }.value
        #if DEBUG
        wtPerfTiming("停留点聚合", (CFAbsoluteTimeGetCurrent() - tCluster) * 1000.0, "停留 \(staysSnap.count) 个 · 聚合后 \(built.count) 个", thresholdMs: 200)
        #endif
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
        #if DEBUG
        let tLines = CFAbsoluteTimeGetCurrent()
        #endif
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
        #if DEBUG
        wtPerfTiming("地图轨迹构建", (CFAbsoluteTimeGetCurrent() - tLines) * 1000.0, "轨迹段 \(chunksSnap.count) · 生成 \(built.count) 条", thresholdMs: 200)
        #endif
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
        // 规则 ID → 桶下标。规则半径最大 500m（约 2~3 格），只靠 3×3 邻域会漏掉同一规则的远处停留，
        // 从而新建一个 id 相同的桶，导致 ForEach 出现重复 ID。
        var ruleIndex: [UUID: Int] = [:]

        func cellKey(_ lat: Double, _ lon: Double) -> Int64 {
            let gx = Int64((lat / 0.002).rounded(.down))
            let gy = Int64((lon / 0.002).rounded(.down))
            return gx &* 1_000_003 &+ gy
        }

        for stay in sorted {
            let name = stay.displayName
            // ⚠️ 同 PlacesManagementView：必须同名优先。
            // 原实现只看 `d <= rule.radius`，落进半径的异名停留会被认到这条规则上，
            // 于是地图上这个地点的标记显示在别人家的位置上。
            // 同名候选放宽到 `displaySameNameRadius`（园区大 / GPS 漂移），异名候选仍严格限制在半径内。
            func distance(to rule: PlaceRule) -> Double? {
                guard abs(rule.latitude - stay.latitude) < 0.006, abs(rule.longitude - stay.longitude) < 0.006 else {
                    return nil
                }
                return fastMeters(rule.latitude, rule.longitude, stay.latitude, stay.longitude)
            }
            let sameNameRules = rules.filter { rule in
                guard let d = distance(to: rule) else { return false }
                return d <= max(rule.radius, PlaceMatch.displaySameNameRadius) && PlaceMatch.sameName(stay: stay, ruleName: rule.name)
            }
            // 没有同名规则时，**只有这条停留还没有地点身份**才按纯距离认领。
            //
            // ⚠️ 原实现这一支不校验名称：已命名的「青田会展中心」离 150m 的「金色时代国际商务汇」
            // 只有 80m，于是被它认领，地图上这个地点的标记显示在别人家的位置上。
            // 半径重叠是常态 —— 一个大圈本来就会盖住旁边一整片别的地点。
            // 已经**有名字**的停留认不到同名规则 = 它不属于任何已有规则，自己成一条。
            let unnamed = PlaceMatch.displayName(of: stay) == nil
            let fallbackRules = sameNameRules.isEmpty
                ? rules.filter { rule in
                    guard let d = distance(to: rule) else { return false }
                    return d <= rule.radius && unnamed
                }
                : []
            let matchedRule = (sameNameRules.isEmpty ? fallbackRules : sameNameRules)
                .min(by: { (distance(to: $0) ?? .greatestFiniteMagnitude) < (distance(to: $1) ?? .greatestFiniteMagnitude) })

            let gx = Int64((stay.latitude / 0.002).rounded(.down))
            let gy = Int64((stay.longitude / 0.002).rounded(.down))
            var foundIdx: Int? = matchedRule.flatMap { ruleIndex[$0.id] }

            if foundIdx == nil {
                for dx in -1...1 {
                    for dy in -1...1 {
                        let key = (gx + Int64(dx)) &* 1_000_003 &+ (gy + Int64(dy))
                        guard let candidates = grid[key] else { continue }
                        for idx in candidates {
                            let b = buckets[idx]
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
                if let matchedRule { ruleIndex[matchedRule.id] = newIndex }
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
                noteKeywords: b.noteKeywords.joined(separator: "\u{2028}"),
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
}

/// 散开档标题碰撞布局的几何常量（pt）。
/// ⚠️ 全部是**模拟器实测值**，不是估算：`MKMarkerAnnotationView` 的标题由 MapKit 自己绘制、
/// 不在视图层级里（`view.subviews` 只有气球与 glyph），拿不到 label frame，只能实测。
/// 实测方法：DEBUG 下打印 `view.frame` / `centerOffset` / 子视图 frame，再对截图量标题墨迹。
/// 改 iOS 版本或换 Marker 样式后必须重新实测 —— 用估算值会让碰撞检测整体错位 20pt+，
/// 表现为「标题被旁边图钉压住半个字却没被隐藏」。
private enum PlaceTitleLayout {
    /// 图钉气球的真实尺寸。实测：视图 bounds 28×28、`centerOffset=(0,-14)`，
    /// 气球图片子视图 frame=(0,-5,28,33) → **尖端正好落在锚点上，主体在锚点上方 33pt**。
    static let pinSize = CGSize(width: 28, height: 33)
    /// 标题字号。实测 7 个汉字墨迹宽 67.7pt（居中于锚点）→ 约 10pt，不是 12pt。
    static let titleFont = UIFont.systemFont(ofSize: 10)
    /// 标题墨迹顶端到锚点的距离。实测 +1.8~+2.1pt（多个不同宽度的标题）。
    static let titleTopOffset: CGFloat = 1.5
    /// 标题行高。实测墨迹高 8~8.3pt，加描边留白取 11pt。
    static let titleHeight: CGFloat = 11
    /// 标题左右额外留白（MapKit 给标题画了白色描边），避免相邻标题贴边
    static let titleHorizontalPadding: CGFloat = 4
    /// 标题与屏幕边缘的最小留白（pt）。标题放不下这条边就整条隐藏，绝不半个字出屏。
    static let titleEdgeMargin: CGFloat = 6
    /// 取景时按标题半宽预留的边距上限。超长地名（半宽超过这个值）不靠压缩地图来迁就，
    /// 交给 `resolveVisibleTitles` 的出屏保护隐藏标题（图钉仍保留可点）。
    static let framingHalfTitleCap: CGFloat = 56
    /// 取景边距的下限（pt），地名都很短时也不比原来的 28pt 更紧。
    static let framingMinSideInset: CGFloat = 28

    /// 标题占位总宽（文本宽 + 左右留白）
    static func titleWidth(for name: String) -> CGFloat {
        (name as NSString).size(withAttributes: [.font: titleFont]).width + titleHorizontalPadding * 2
    }
}

private final class PlaceEntityAnnotation: NSObject, DiffablePlaceAnnotation {
    let diffKey: String
    let entity: MapPlaceEntity
    let coordinate: CLLocationCoordinate2D
    /// 本轮布局判定该标题是否放得下（放不下只隐藏标题，图钉仍然保留且可点）。
    /// ⚠️ 刻意**不进 diffKey**：标题显隐随缩放/平移频繁变化，并进 key 会让标注反复
    /// remove/add、播放飞入飞出动画而闪烁。改为在增量 diff 里对已存在的标注原地同步。
    var showsTitle: Bool = true
    var title: String? { entity.name }
    var subtitle: String? { entity.displayCategoryTitle }

    init(entity: MapPlaceEntity, coordinate: CLLocationCoordinate2D) {
        // ⚠️ diffKey 必须带坐标与内容签名：既有标注命中同 key 时不会更新 `coordinate`，
        // 也不会替换 `entity` 快照。规则圆心被挪动、或地点被改名/改分类后，
        // 只带 id 的 key 会让图钉永久停在旧位置、图标与颜色也保持旧值，直到它离开视野重建。
        // 颜色来自 `categoryRaw` 而不是 `displaySymbol`（两个类型可共用同一图标），
        // 所以必须带 `styleSignature`，否则改分类后颜色不刷新。
        self.diffKey = "p|\(entity.id)|\(SafeNumber.int(coordinate.latitude * 1e5))|\(SafeNumber.int(coordinate.longitude * 1e5))|\(entity.name)|\(entity.styleSignature)"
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
        // ⚠️ diffKey 必须带质心坐标：既有标注命中同 key 时不更新 `coordinate`，
        // 平移时若格子成员构成变化（一个离开、一个进入）而 count/topEntity 不变，
        // 质心已经移动但 key 不变 → 聚合标记永久停在旧位置。
        // 另需带 `dominantTint` 与包围盒签名：成员分类变了但 count/topEntity.id/质心都没变时，
        // key 不变会让聚合标记保持旧颜色，点击时也会按旧包围盒缩放。
        self.diffKey = "c|\(cellKey)|\(count)|\(topEntity.id)|\(SafeNumber.int(coordinate.latitude * 1e5))|\(SafeNumber.int(coordinate.longitude * 1e5))|\(colorSignature(dominantTint))|\(SafeNumber.int(boundingRect.width))|\(SafeNumber.int(boundingRect.height))"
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
    let activationToken: Int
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

        // ⚠️ 取景边距必须按「标题半宽」预留，不是按图钉半径；而且要用闭包延迟到 setEntities 之后再取
        // （最宽地名在 setEntities 里才知道）。
        // 原先竖屏是 left 28 / right 64：左侧图钉中心离边只有 28pt，而 MapKit 的标题以图钉为中心
        // 绘制、**不做贴边夹紧** —— 稍长一点的地名（半宽 40pt+）直接被屏幕裁掉半个字，
        // 这就是「左边标题超出屏幕」；右侧那 64pt 则是给浮动按钮列留的，不是算错。
        // 现在左侧按包围盒内最宽地名的半宽（封顶 56pt）预留，右侧在标题之外再让开按钮列；
        // 仍然放不下的超长名字由 `resolveVisibleTitles` 的出屏保护整条隐藏，绝不半个字出屏。
        let overviewPadding: () -> UIEdgeInsets = {
            let leftInset = max(
                PlaceTitleLayout.framingMinSideInset,
                context.coordinator.framingLeftHalfTitle + PlaceTitleLayout.titleEdgeMargin
            )
            let rightInset = max(
                PlaceTitleLayout.framingMinSideInset,
                context.coordinator.framingRightHalfTitle + PlaceTitleLayout.titleEdgeMargin
            )
            return isLandscape
                ? UIEdgeInsets(
                    top: 76,
                    left: max(60, leftInset),
                    bottom: 24,
                    right: max(60, rightInset)
                )
                : UIEdgeInsets(
                    top: 156,
                    left: leftInset,
                    bottom: 28,
                    right: max(placesToolbarRightClearance, rightInset)
                )
        }

        // 1. Pre-project entities once per data signature and cluster only visible viewport (O(N), zero flicker diff)
        // ⚠️ 签名必须覆盖「名称 / 分类」：只带坐标与 isMarked 时，把地点从一个已标记类型改成另一个
        // 已标记类型（count / 首尾 id / 坐标 / isMarked 全都不变）会让签名不变，
        // setEntities 与 reclusterVisible 都不会被调用 → 图钉颜色与标注里的 entity 快照永久停在旧值。
        // 这里只哈希 categoryRaw / name，不解析颜色：颜色解析要加锁查类型偏好表，
        // 上万个实体在主线程逐个解析会拖慢每次 updateUIView。颜色本身由标注的 diffKey
        // （`styleSignature`）负责，但那只在签名变化、走到重算时才会生效——
        // 单独改「某类型的颜色覆盖」不会改动停留/规则，`placesRevision` 不变，这里也不会重算。
        let coordAndMetaHash = entities.reduce(0) { acc, e in
            let latKey = SafeNumber.int(e.coordinate.latitude * 100_000, rounding: .toNearestOrAwayFromZero)
            let lonKey = SafeNumber.int(e.coordinate.longitude * 100_000, rounding: .toNearestOrAwayFromZero)
            return acc &+ latKey &* 31 &+ lonKey &+ e.visitCount &+ (e.isMarked ? 7 : 0)
                &+ (e.categoryRaw?.hashValue ?? 0) &+ e.name.hashValue &+ (e.isLandmark ? 3 : 0)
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
                    edgePadding: overviewPadding(),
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
        if context.coordinator.lastActivationToken != activationToken {
            context.coordinator.lastActivationToken = activationToken
            context.coordinator.pendingAutoFrame = true
        }
        if context.coordinator.lastRecenterToken != recenterToken {
            context.coordinator.lastRecenterToken = recenterToken
            context.coordinator.pendingAutoFrame = true
        }

        // 4. Center on user location
        if context.coordinator.lastLocateToken != locateUserToken {
            context.coordinator.lastLocateToken = locateUserToken
            if let coord = userLocation?.onMap ?? map.userLocation.location?.coordinate,
               CLLocationCoordinate2DIsValid(coord), coord.latitude.isFinite, coord.longitude.isFinite {
                // 定位范围与全屏每日地图（1000m）保持一致；原 2500m 视野过大，看不清当前所在位置。
                let reg = MKCoordinateRegion(center: coord, latitudinalMeters: 1_000, longitudinalMeters: 1_000)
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

        // 6. 模式切换 / 点「回到全部地点」时缩放到全部地点。
        // 放在最后：包围盒要等本轮投影算完才有值，而且要盖过上面的定位/搜索聚焦。
        if context.coordinator.pendingAutoFrame, !context.coordinator.allBoundingRect.isNull {
            context.coordinator.pendingAutoFrame = false
            map.setVisibleMapRect(
                context.coordinator.allBoundingRect,
                edgePadding: overviewPadding(),
                animated: true
            )
        }
    }

    static func dismantleUIView(_ driver: UIView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        coordinator.onRegionChanged = nil
        if let map = coordinator.attachedMap {
            // 只清自己加过的东西：省市县 / 地点 / 轨迹三模式共享同一个 MKMapView。
            // 无条件 map.removeOverlays(map.overlays) / removeAnnotations(map.annotations)
            // 会把别的模式刚画好的图层一起删掉——这正是「轨迹 → 地点 → 轨迹」后轨迹消失的原因：
            // SwiftUI 同一事务里先建好新的轨迹视图并加回折线，随后才回收旧分支触发这里。
            map.removeOverlays(coordinator.appliedOverlays)
            coordinator.appliedOverlays = []
            let ownAnnotations = map.annotations.filter { $0 is DiffablePlaceAnnotation }
            if !ownAnnotations.isEmpty {
                map.removeAnnotations(ownAnnotations)
            }
            if map.delegate === coordinator {
                map.showsUserLocation = false
                map.delegate = nil
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        /// 聚合/散开动画的「一次最多变动多少个标注」阈值，可在设置 → 调试里实时调。
        static let clusterAnimThresholdKey = "wt16.debug.clusterAnimThreshold"
        static func clusterAnimThreshold() -> Int {
            let stored = UserDefaults.standard.object(forKey: clusterAnimThresholdKey) as? Int
            return max(0, stored ?? 200)
        }

        weak var attachedMap: MKMapView?
        /// 本 coordinator 当前加到（共享）地图上的轨迹覆盖层，销毁时只移除这一批。
        var appliedOverlays: [MKOverlay] = []
        var onSelectEntity: (MapPlaceEntity) -> Void
        var onRegionChanged: ((MKCoordinateRegion) -> Void)?
        var isDismantled = false
        var lastEntitySig = ""
        var lastTrackSig = ""
        var lastRecenterToken = 0
        /// 模式切换计数；-1 保证第一次进入也会自动缩放到全部地点
        var lastActivationToken = -1
        /// 待执行的「缩放到全部地点」。包围盒要等本轮投影算完才有值，
        /// 所以标记留到 updateUIView 末尾再消费。
        var pendingAutoFrame = false
        var lastLocateToken = 0
        var lastFocusToken = 0
        var didFrameInitial = false

        private(set) var projectedEntities: [ProjectedEntity] = []
        private(set) var allBoundingRect: MKMapRect = .null
        /// 取景后落在最左 / 最右边缘的那两个地点，其标题半宽（封顶 `PlaceTitleLayout.framingHalfTitleCap`）。
        /// 取景边距按它预留：标题以图钉为中心绘制、不做贴边夹紧，边距不够就会被屏幕裁掉半个字。
        /// 只取边缘那两个点的宽度（而不是全局最宽），避免一个不在边缘的长地名白白把地图缩小。
        private(set) var framingLeftHalfTitle: CGFloat = 0
        private(set) var framingRightHalfTitle: CGFloat = 0
        private var trackLines: [PlacesTrackLine] = []
        private var lastClusterKey = ""
        private var lastTrackViewKey = ""
        private var wasStreetFanOut = false
        /// 上一次重算时的缩放档位。只有缩放档位或聚合/散开档位变了，才播聚合/分散的过渡动画；
        /// 纯平移时进出视野的标注都在屏幕外的缓冲带里，直接增删即可，播动画反而会让它们横穿屏幕。
        private var lastZoomBucket = Int64.min
        /// 正在播放退场动画、尚未真正从地图移除的标注。下一次重算聚合前必须先清掉，
        /// 否则它们会被当成「已存在」而让同 diffKey 的新标注不再补建，屏幕上就留下一个隐形标记。
        private var dyingAnnotations: [MKAnnotation] = []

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
                framingLeftHalfTitle = 0
                framingRightHalfTitle = 0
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

            // 标题以图钉为中心绘制，取景必须按边缘那两个点的标题半宽留边，
            // 否则贴边的地名会被屏幕裁掉半个字。左右各自取自己的边缘点，不混用。
            let leftMost = framingPool.min { $0.mapPoint.x < $1.mapPoint.x }
            let rightMost = framingPool.max { $0.mapPoint.x < $1.mapPoint.x }
            framingLeftHalfTitle = min(
                (leftMost.map { PlaceTitleLayout.titleWidth(for: $0.entity.name) / 2 }) ?? 0,
                PlaceTitleLayout.framingHalfTitleCap
            )
            framingRightHalfTitle = min(
                (rightMost.map { PlaceTitleLayout.titleWidth(for: $0.entity.name) / 2 }) ?? 0,
                PlaceTitleLayout.framingHalfTitleCap
            )
        }

        /// 视口裁剪 + 两档 LOD 叠加轨迹（仅绘制当前视野内轨迹，彻底消除叠加轨迹卡顿）
        func updateVisibleTracks(on mapView: MKMapView, force: Bool = false) {
            if trackLines.isEmpty {
                if !appliedOverlays.isEmpty {
                    mapView.removeOverlays(appliedOverlays)
                    appliedOverlays = []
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

            // 只移除本 coordinator 自己加过的覆盖层，绝不能清空 mapView.overlays（共享地图）。
            if !appliedOverlays.isEmpty {
                mapView.removeOverlays(appliedOverlays)
                appliedOverlays = []
            }
            if !polys.isEmpty {
                let overlay = MKMultiPolyline(polys)
                mapView.addOverlay(overlay, level: .aboveRoads)
                appliedOverlays = [overlay]
            }
        }

        /// 散开档的局部聚合：把屏幕内「图钉矩形会相交」的点并成一组，返回若干组。
        ///
        /// 按 `visitCount` 降序逐个处理：图钉矩形不压到任何已有组 → 自己成一组（单独出图钉）；
        /// 压到了 → 并入它碰到的第一组，该组的碰撞矩形随之扩成成员矩形的并集（所以相邻的点会连锁合并）。
        /// 一组的并集矩形超过 `maxSpan` 就不再吸收新成员，避免沿一条街把整片都并成一个大气泡。
        /// 屏幕外的点（视口外 22% 缓冲带）各自单独成组，既不出气泡也不挡别人。
        struct FanOutGroup {
            var key: Int64
            var members: [ProjectedEntity]
        }

        static func resolveFanOutGroups(on mapView: MKMapView, items: [ProjectedEntity]) -> [FanOutGroup] {
            struct Placed {
                var rect: CGRect
                var index: Int
            }

            let bounds = mapView.bounds
            let pinW = PlaceTitleLayout.pinSize.width
            let pinH = PlaceTitleLayout.pinSize.height
            let margin: CGFloat = 2
            let maxSpan = CGSize(width: pinW * 5, height: pinH * 5)

            let ordered = items.sorted { $0.entity.visitCount > $1.entity.visitCount }
            var groups: [FanOutGroup] = []
            var placed: [Placed] = []
            groups.reserveCapacity(ordered.count)
            placed.reserveCapacity(ordered.count)

            for item in ordered {
                let p = mapView.convert(item.coordinate, toPointTo: mapView)
                let rect = CGRect(
                    x: p.x - pinW / 2 - margin,
                    // 图钉尖端在锚点上、主体在锚点上方（实测），不是以锚点为中心
                    y: p.y - pinH - margin,
                    width: pinW + margin * 2,
                    height: pinH + margin * 2
                )
                guard p.x.isFinite, p.y.isFinite, rect.intersects(bounds) else {
                    groups.append(FanOutGroup(key: Self.fanOutKey([item.entity.id]), members: [item]))
                    continue
                }

                var target: Int?
                for entry in placed where entry.rect.intersects(rect) {
                    let union = entry.rect.union(rect)
                    if union.width <= maxSpan.width, union.height <= maxSpan.height {
                        target = entry.index
                        break
                    }
                }

                if let idx = target {
                    groups[idx].members.append(item)
                    groups[idx].key = Self.fanOutKey(groups[idx].members.map { $0.entity.id })
                    if let slot = placed.firstIndex(where: { $0.index == idx }) {
                        placed[slot].rect = placed[slot].rect.union(rect)
                    }
                } else {
                    groups.append(FanOutGroup(key: Self.fanOutKey([item.entity.id]), members: [item]))
                    placed.append(Placed(rect: rect, index: groups.count - 1))
                }
            }
            return groups
        }

        /// 一组成员的稳定 key：按 id 排序后折叠，成员不变则 key 不变（供聚合标注的 diffKey 使用）。
        private static func fanOutKey(_ ids: [String]) -> Int64 {
            var acc: Int64 = 17
            for id in ids.sorted() {
                acc = (acc &* 1_000_003) &+ Int64(truncatingIfNeeded: id.hashValue)
            }
            return acc | 1
        }

        /// 散开档标题贪心布局：返回「标题放得下」的 entity id 集合。
        ///
        /// 图钉永远保留、永远可点，只对标题做碰撞剔除。抢位顺序按 `visitCount` 降序
        /// （常去的地方优先，不区分是否已标记）。障碍物 = 已放置的标题矩形 + 所有图钉矩形
        /// —— 标题不能压在下方图钉上，这是密集区糊成一片的主因之一。
        /// 屏幕外的图钉不参与（标题也在屏幕外，既不显示也不当障碍物）。
        /// 复杂度 O(N²)，散开档上限 130/160 个点，开销可忽略。
        static func resolveVisibleTitles(on mapView: MKMapView, items: [ProjectedEntity]) -> Set<String> {
            guard !items.isEmpty else { return [] }
            let bounds = mapView.bounds

            struct Candidate {
                let id: String
                let visitCount: Int
                let titleRect: CGRect
            }

            var pinRects: [CGRect] = []
            var candidates: [Candidate] = []
            pinRects.reserveCapacity(items.count)
            candidates.reserveCapacity(items.count)

            for item in items {
                let p = mapView.convert(item.coordinate, toPointTo: mapView)
                guard p.x.isFinite, p.y.isFinite else { continue }
                // ⚠️ 图钉的**尖端落在锚点上**，主体在锚点上方 —— 不是以锚点为中心。
                // 实测 centerOffset=(0,-14)、气球 frame=(0,-5,28,33)：
                // 按「以锚点为中心」算会让矩形整体下移半个图钉高度，碰撞检测全部错位。
                let pinRect = CGRect(
                    x: p.x - PlaceTitleLayout.pinSize.width / 2,
                    y: p.y - PlaceTitleLayout.pinSize.height,
                    width: PlaceTitleLayout.pinSize.width,
                    height: PlaceTitleLayout.pinSize.height
                )
                guard pinRect.intersects(bounds) else { continue }
                pinRects.append(pinRect)

                let titleWidth = PlaceTitleLayout.titleWidth(for: item.entity.name)
                let titleRect = CGRect(
                    x: p.x - titleWidth / 2,
                    // 标题紧贴锚点（尖端）下方，实测 +1.5~2.1pt
                    y: p.y + PlaceTitleLayout.titleTopOffset,
                    width: titleWidth,
                    height: PlaceTitleLayout.titleHeight
                )
                // ⚠️ 出屏保护：标题以图钉为中心绘制，MapKit 不会把它夹回屏幕内，
                // 贴边的标题只会被裁掉半个字（这正是「左边标题超出屏幕」的现象）。
                // 放不下就整条隐藏，图钉仍然保留且可点。
                guard titleRect.minX >= bounds.minX + PlaceTitleLayout.titleEdgeMargin,
                      titleRect.maxX <= bounds.maxX - PlaceTitleLayout.titleEdgeMargin,
                      titleRect.maxY <= bounds.maxY - PlaceTitleLayout.titleEdgeMargin else { continue }
                candidates.append(
                    Candidate(id: item.entity.id, visitCount: item.entity.visitCount, titleRect: titleRect)
                )
            }

            var placed: [CGRect] = []
            var result = Set<String>()
            placed.reserveCapacity(candidates.count)
            for c in candidates.sorted(by: { $0.visitCount > $1.visitCount }) {
                var blocked = false
                for r in placed where r.intersects(c.titleRect) { blocked = true; break }
                if !blocked {
                    for r in pinRects where r.intersects(c.titleRect) { blocked = true; break }
                }
                if blocked { continue }
                placed.append(c.titleRect)
                result.insert(c.id)
            }
            return result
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
            let prevFanOut = wasStreetFanOut
            wasStreetFanOut = shouldFanOut

            let zoomBucket = Int64(log2(max(1.0, vis.width)) * 8.0)
            let isZoomDriven = zoomBucket != lastZoomBucket || shouldFanOut != prevFanOut
            lastZoomBucket = zoomBucket

            var desiredByKey: [String: DiffablePlaceAnnotation] = [:]
            if shouldFanOut {
                // 散开档不再「全部散开」：屏幕内图钉会互相压到的点就地合并成一个数量气泡，
                // 其余的点仍单独出图钉。点数量气泡会放大视野，放大后它们自然散开成单个图钉。
                // 屏幕外缓冲带里的点不参与合并，避免把屏幕边缘的点也卷进去。
                let groups = Self.resolveFanOutGroups(on: mapView, items: visible)
                var singles: [ProjectedEntity] = []
                singles.reserveCapacity(groups.count)
                for group in groups where group.members.count > 1 {
                    let members = group.members
                    var minX = Double.greatestFiniteMagnitude, maxX = -Double.greatestFiniteMagnitude
                    var minY = Double.greatestFiniteMagnitude, maxY = -Double.greatestFiniteMagnitude
                    var sumX = 0.0, sumY = 0.0
                    for m in members {
                        let p = m.mapPoint
                        sumX += p.x; sumY += p.y
                        minX = min(minX, p.x); maxX = max(maxX, p.x)
                        minY = min(minY, p.y); maxY = max(maxY, p.y)
                    }
                    let center = MKMapPoint(x: sumX / Double(members.count), y: sumY / Double(members.count))
                    let cluster = GridClusterAnnotation(
                        cellKey: group.key,
                        coordinate: center.coordinate,
                        count: members.count,
                        topEntity: members[0].entity,
                        dominantTint: (members.first { $0.entity.isMarked }?.entity ?? members[0].entity).displayTint,
                        boundingRect: MKMapRect(x: minX, y: minY, width: max(500, maxX - minX), height: max(500, maxY - minY))
                    )
                    desiredByKey[cluster.diffKey] = cluster
                }
                singles = groups.filter { $0.members.count == 1 }.map { $0.members[0] }
                desiredByKey.reserveCapacity(singles.count)

                // 单个图钉的标题由 MapKit 直接画在图钉下方，对同优先级标题的避让不可靠 →
                // 密集区标题互相压盖、读不出完整名字。这里先在屏幕空间做一次贪心布局：
                // 放得下的显示标题，放不下的只隐藏标题（图钉仍然保留且可点），优先级按 visitCount 降序。
                let titleIDs = Self.resolveVisibleTitles(on: mapView, items: singles)
                for item in singles {
                    let ann = PlaceEntityAnnotation(entity: item.entity, coordinate: item.coordinate)
                    ann.showsTitle = titleIDs.contains(item.entity.id)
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

            // 增量 Diff：已存在的同 diffKey 标注原地保留，仅移除离开视野的、添加新进入视野的
            // 上一次退场动画还没播完的标注先清掉，避免被误判为「已存在」而漏建同 diffKey 的新标注
            if !dyingAnnotations.isEmpty {
                mapView.removeAnnotations(dyingAnnotations)
                dyingAnnotations.removeAll()
            }

            var existingKeys = Set<String>()
            var toRemove: [MKAnnotation] = []
            for ann in mapView.annotations {
                if ann is MKUserLocation { continue }
                if let diffable = ann as? DiffablePlaceAnnotation {
                    if let desired = desiredByKey[diffable.diffKey] {
                        existingKeys.insert(diffable.diffKey)
                        // 标题显隐刻意不进 diffKey（否则缩放时标注反复 remove/add 播动画而闪烁），
                        // 所以同 key 命中时必须在这里原地同步一次。必须放在下面
                        // `guard !toRemove.isEmpty || !toAdd.isEmpty` 之前：
                        // 标注集合没变、只有标题该显隐时，那个 guard 会直接 return。
                        if let existing = diffable as? PlaceEntityAnnotation,
                           let want = desired as? PlaceEntityAnnotation,
                           existing.showsTitle != want.showsTitle {
                            existing.showsTitle = want.showsTitle
                            (mapView.view(for: existing) as? MKMarkerAnnotationView)?.titleVisibility =
                                want.showsTitle ? .visible : .hidden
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

            guard !toRemove.isEmpty || !toAdd.isEmpty else { return }

            // 聚合/散开过渡动画：新增标注从最近的旧标注位置弹入，移除标注飞向最近的新标注并淡出。
            // 只在缩放（缩放档位或聚合/散开档位变化）时播放。纯平移时进出视野的标注都在屏幕外的
            // 缓冲带里，直接增删即可——给它们播「飞行」只会让旧标注从屏幕外横穿进来。
            // 一次性变动过多（首次加载/大范围跳变）时不做动画，避免几百个视图同时跑动画拖垮帧率。
            // 阈值可在「设置 → 调试」里实时调（wt16.debug.clusterAnimThreshold），默认 200。
            let animBudget = Self.clusterAnimThreshold()
            let shouldAnimate = isZoomDriven && (toRemove.count + toAdd.count) <= animBudget
            guard shouldAnimate else {
                if !toRemove.isEmpty { mapView.removeAnnotations(toRemove) }
                if !toAdd.isEmpty { mapView.addAnnotations(toAdd) }
                return
            }

            // ⚠️ 起点与终点必须在同一时刻、用同一份屏幕点算出来。旧实现把入场终点放到异步块里
            // 重新换算，而起点用的是这一轮算好的旧点；地图一移动两者就相差一整段平移量，
            // 算出来的位移随之失真 → 气泡从屏幕外飞进来。
            let addPoints = toAdd.map { mapView.convert($0.coordinate, toPointTo: mapView) }
            let removePoints = toRemove.map { mapView.convert($0.coordinate, toPointTo: mapView) }
            var entryDeltas: [ObjectIdentifier: CGPoint] = [:]
            entryDeltas.reserveCapacity(toAdd.count)
            for (idx, ann) in toAdd.enumerated() {
                let to = addPoints[idx]
                let from = removePoints.min(by: {
                    hypot($0.x - to.x, $0.y - to.y) < hypot($1.x - to.x, $1.y - to.y)
                }) ?? to
                entryDeltas[ObjectIdentifier(ann)] = CGPoint(x: from.x - to.x, y: from.y - to.y)
            }

            // 退场：飞向最近的新标注并缩小淡出
            for (idx, ann) in toRemove.enumerated() {
                guard let v = mapView.view(for: ann) else { continue }
                let from = removePoints[idx]
                let to = addPoints.min(by: {
                    hypot($0.x - from.x, $0.y - from.y) < hypot($1.x - from.x, $1.y - from.y)
                }) ?? from
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                    v.transform = CGAffineTransform(translationX: to.x - from.x, y: to.y - from.y).scaledBy(x: 0.35, y: 0.35)
                    v.alpha = 0
                }
            }
            dyingAnnotations = toRemove
            mapView.addAnnotations(toAdd)

            // 入场：从最近的旧标注位置弹到位（等 MapKit 完成本轮布局后再取视图）。
            // 位移用上面同一时刻算好的 `entryDeltas`，这里不再重新换算坐标。
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView, !self.isDismantled else { return }
                for ann in toAdd {
                    // 已经被后续某一轮判定退场的标注不再入场，否则会被重新淡入、类型也对不上
                    guard !self.dyingAnnotations.contains(where: { $0 === ann }) else { continue }
                    guard let v = mapView.view(for: ann), let delta = entryDeltas[ObjectIdentifier(ann)] else { continue }
                    v.transform = CGAffineTransform(translationX: delta.x, y: delta.y).scaledBy(x: 0.35, y: 0.35)
                    v.alpha = 0
                    UIView.animate(
                        withDuration: 0.46,
                        delay: 0.06,
                        usingSpringWithDamping: 0.74,
                        initialSpringVelocity: 0.5,
                        options: [.allowUserInteraction, .beginFromCurrentState]
                    ) {
                        v.transform = .identity
                        v.alpha = 1
                    }
                }
            }

            // 退场动画播完再真正移除，MapKit 才会把视图回收进复用队列
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self, weak mapView] in
                // ⚠️ 必须查 isDismantled：切换模式时本 coordinator 可能已被拆除，
                // 而 `toRemove` 会收集所有非 DiffablePlaceAnnotation 的注解（共享地图上含别的模式的），
                // 继续执行会把新模式刚加上的注解删掉。
                guard let self, let mapView, !self.isDismantled else { return }
                mapView.removeAnnotations(toRemove)
                let ids = Set(toRemove.map { ObjectIdentifier($0) })
                self.dyingAnnotations.removeAll { ids.contains(ObjectIdentifier($0)) }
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

            // 与「今天」页统一：全部使用原生 MKMarkerAnnotationView，
            // 不再使用自绘 RondPlaceAnnotationView。
            if let cluster = annotation as? GridClusterAnnotation {
                let id = "rondGridCluster"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: cluster, reuseIdentifier: id)
                // 复用视图可能刚播完聚合退场动画（缩小+透明），必须复位，否则新标注会隐形
                view.layer.removeAllAnimations()
                view.transform = .identity
                view.alpha = 1
                view.annotation = cluster
                // 聚合点点击即缩放散开，不需要气泡；数量已在 glyph 里，标题只会在密集时互相打架
                view.canShowCallout = false
                view.titleVisibility = .hidden
                view.displayPriority = .required
                view.markerTintColor = cluster.dominantTint
                view.glyphText = cluster.count > 999 ? "999+" : "\(cluster.count)"
                return view
            }

            if let ann = annotation as? PlaceEntityAnnotation {
                let id = "rondSinglePlace"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: ann, reuseIdentifier: id)
                view.layer.removeAllAnimations()
                view.transform = .identity
                view.alpha = 1
                view.annotation = ann
                // 点击直接进详情，不需要系统气泡
                view.canShowCallout = false
                // 地点名显示在图钉下方。MapKit 对同优先级标题的避让不可靠，密集区会互相压盖，
                // 所以显隐由散开档的贪心布局（`resolveVisibleTitles`）决定：
                // 放不下时只隐藏标题，图钉仍然保留且可点。
                view.titleVisibility = ann.showsTitle ? .visible : .hidden
                // 保持 .required：降级会让 MapKit 在密集时连图钉一起隐藏，那比标题重叠更糟。
                view.displayPriority = .required
                view.markerTintColor = ann.entity.displayTint
                view.glyphImage = UIImage(systemName: ann.entity.displaySymbol)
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
            // 单个地点：点一下直接进详情（方便改名/改分类），不再先弹气泡
            if let ann = view.annotation as? PlaceEntityAnnotation {
                mapView.deselectAnnotation(ann, animated: false)
                Haptics.selection()
                onSelectEntity(ann.entity)
            }
        }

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
                || PlaceMatch.searchableText($0.searchKeywords).localizedCaseInsensitiveContains(q)
                || PlaceMatch.searchableText($0.noteKeywords).localizedCaseInsensitiveContains(q)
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
        for line in entity.noteKeywords.split(separator: "\u{2028}") {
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
