import SwiftUI
import MapKit
import CoreImage

// MARK: - 省市县地图默认尺寸与样式配置

enum ChinaMapLayoutConfig {
    /// 自动聚焦全部点亮区域时的外扩留白比例（1.28 表示四周留约 14% 边距）
    static let fitPaddingMultiplier: Double = 1.28
    /// 无任何点亮区域时的兜底中心点与跨度
    static let fallbackCenter = CLLocationCoordinate2D(latitude: 35.0, longitude: 104.5)
    static let fallbackLatDelta: CLLocationDegrees = 34.0
    static let fallbackLonDelta: CLLocationDegrees = 48.0
    /// 屏幕空间 Retina 矢量描边线宽（pt，全国全景与放大视图均保持锋利）
    static let litBorderScreenPoints: CGFloat = 1.05
    static let districtBorderScreenPoints: CGFloat = 0.80
    static let highlightBorderScreenPoints: CGFloat = 2.2
}

enum ChinaMapLayerStyle: String, CaseIterable, Identifiable {
    case standard
    case night
    case midnightPurple
    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准地图"
        case .night: return "夜间地图"
        case .midnightPurple: return "暗紫纯色"
        }
    }

    var symbol: String {
        switch self {
        case .standard: return "map"
        case .night: return "moon.stars.fill"
        case .midnightPurple: return "sparkles"
        }
    }
}

private struct WorldBorderRing: Sendable {
    let mapRect: MKMapRect
    let points: [MKMapPoint]
}

private final class ChinaMapCaptureProxy {
    weak var mapView: SafeChinaMapView?
}

private struct ChinaShareImageItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

// MARK: - Selected Region Visit Info

private struct SelectedChinaRegionInfo: Equatable {
    let feature: ChinaGeoFeature
    let isLit: Bool
    let firstVisit: Date?
    let lastVisit: Date?
    let visitDays: Int

    static func == (lhs: SelectedChinaRegionInfo, rhs: SelectedChinaRegionInfo) -> Bool {
        lhs.feature.id == rhs.feature.id && lhs.isLit == rhs.isLit && lhs.visitDays == rhs.visitDays
    }
}

// MARK: - Dedicated Bottom Tab for 省市县

struct ChinaLightUpTabView: View {
    @Binding var showingSettings: Bool
    @State private var isFullScreen = false
    @State private var hideChrome = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !isFullScreen {
                    AppStoreHeaderBar(title: "省市县") {
                        ProfileToolbarButton(showingSettings: $showingSettings, avatarSize: 34)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                    .transition(.opacity)
                }
                ChinaLightUpSection(
                    isFullScreen: $isFullScreen,
                    hideChrome: $hideChrome
                )
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(hideChrome ? .hidden : .automatic, for: .tabBar)
        }
    }
}

// MARK: - China Administrative Region Light-Up Map Section

struct ChinaLightUpSection: View {
    @Binding var isFullScreen: Bool
    @Binding var hideChrome: Bool
    var embeddedInUnifiedMap: Bool = false
    var sharedRegion: Binding<MKCoordinateRegion?> = .constant(nil)
    var sharedHost: UnifiedSharedMapHost? = nil
    /// 模式切换计数：变化时把视野重新缩放到当前层级的全景
    var activationToken: Int = 0

    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var chinaStore: ChinaRegionsStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @AppStorage("wt16.chinaMap.style") private var mapStyleRaw: String = ChinaMapLayerStyle.standard.rawValue
    @AppStorage(UnifiedSharedMapHost.styleStorageKey) private var unifiedStyleRaw: String = UnifiedBaseMapStyle.standard.rawValue
    private enum ActiveSheet: Identifiable {
        case sync
        case share(ChinaShareImageItem)

        var id: String {
            switch self {
            case .sync: return "sync"
            case .share(let item): return "share-\(item.id.uuidString)"
            }
        }
    }

    @State private var level: ChinaRegionLevel = .city
    @State private var isEditing = false
    @State private var activeSheet: ActiveSheet?
    @State private var features: [ChinaGeoFeature] = []
    @State private var provinceBaseFeatures: [ChinaGeoFeature] = []
    @State private var worldBorderRings: [WorldBorderRing] = []
    @State private var fitRegion: MKCoordinateRegion?
    @State private var renderRevision: Int = 0
    @State private var isLoadingLevel = false
    @State private var toastText: String?
    @State private var selectedInfo: SelectedChinaRegionInfo?
    @State private var captureProxy = ChinaMapCaptureProxy()

    private var unifiedStyle: UnifiedBaseMapStyle {
        UnifiedBaseMapStyle(rawValue: unifiedStyleRaw) ?? .standard
    }

    private var mapStyle: ChinaMapLayerStyle {
        if sharedHost != nil {
            switch unifiedStyle {
            case .standard: return .standard
            case .midnightPurple: return .midnightPurple
            case .night, .satellite, .hybrid: return .night
            }
        }
        return ChinaMapLayerStyle(rawValue: mapStyleRaw) ?? .standard
    }

    init(
        isFullScreen: Binding<Bool> = .constant(false),
        hideChrome: Binding<Bool> = .constant(false),
        embeddedInUnifiedMap: Bool = false,
        sharedRegion: Binding<MKCoordinateRegion?> = .constant(nil),
        sharedHost: UnifiedSharedMapHost? = nil,
        activationToken: Int = 0
    ) {
        _isFullScreen = isFullScreen
        _hideChrome = hideChrome
        self.embeddedInUnifiedMap = embeddedInUnifiedMap
        self.sharedRegion = sharedRegion
        self.sharedHost = sharedHost
        self.activationToken = activationToken
    }

    private var litCountForCurrentLevel: Int {
        switch level {
        case .province: return chinaStore.litProvinceCount
        case .city: return chinaStore.litCityCount
        case .district: return chinaStore.litDistrictCount
        }
    }

    private var totalCountForCurrentLevel: Int {
        switch level {
        case .province: return 34
        case .city: return 337
        case .district: return 2847
        }
    }

    private var currentLitSet: Set<String> {
        switch level {
        case .district: return chinaStore.visitedDistricts
        case .city: return chinaStore.visitedCities.union(chinaStore.visitedMunicipalities)
        case .province: return chinaStore.visitedProvinces.union(chinaStore.visitedMunicipalities)
        }
    }

    private func toggleFullScreen() {
        Haptics.selection()
        if !isFullScreen {
            // 进入全屏：先隐藏导航栏与底栏，再平滑展开地图
            hideChrome = true
            withAnimation(.easeInOut(duration: 0.25)) {
                isFullScreen = true
            }
        } else {
            // 退出全屏：先恢复底栏与导航栏占位（不带动画，避免地图穿到底部导航栏后面卡顿），再平滑收回卡片
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                hideChrome = false
            }
            withAnimation(.easeInOut(duration: 0.24)) {
                isFullScreen = false
            }
        }
    }

    var body: some View {
        let effectiveFullScreen = embeddedInUnifiedMap || isFullScreen
        VStack(alignment: .leading, spacing: effectiveFullScreen ? 0 : 12) {
            if !effectiveFullScreen {
                // Summary Header
                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(litCountForCurrentLevel)")
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .foregroundColor(mapStyle == .midnightPurple ? Color(red: 0.62, green: 0.46, blue: 0.96) : .blue)
                        Text("/ \(totalCountForCurrentLevel)")
                            .font(.title3)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("已点亮\(level.fullTitle)")
                            .font(.subheadline.weight(.semibold))
                        Text("\(chinaStore.litProvinceCount) 省 · \(chinaStore.litCityCount) 市 · \(chinaStore.litDistrictCount) 区县")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .transition(.opacity)
            }

            // Single persistent MKMapView instance
            Group {
                if effectiveFullScreen {
                    mapContainer(interactive: true, fullScreen: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    mapContainer(interactive: true, fullScreen: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowLandscapeOrientation(isFullScreen)
        .task(id: level) {
            await loadFeatures(for: level)
        }
        .onChange(of: currentLitSet) { _ in
            renderRevision &+= 1
        }
        .onChange(of: isEditing) { _ in
            renderRevision &+= 1
        }
        .onChange(of: colorScheme) { _ in
            renderRevision &+= 1
        }
        .onChange(of: mapStyleRaw) { _ in
            handleMapStyleChanged()
        }
        .onChange(of: unifiedStyleRaw) { _ in
            handleMapStyleChanged()
        }
        .sheet(item: $activeSheet, onDismiss: { activeSheet = nil }) { sheet in
            switch sheet {
            case .sync:
                ChinaGitHubSyncSheet(initialLevel: level)
            case .share(let item):
                ShareCardsSheet(
                    cards: [ShareImage(id: "china-map", title: "省市县足迹", image: item.image)],
                    title: "分享省市县足迹"
                )
            }
        }
    }

    private func handleMapStyleChanged() {
        if mapStyle == .midnightPurple {
            if worldBorderRings.isEmpty {
                Task { await loadWorldBordersIfNeeded() }
            }
            if provinceBaseFeatures.isEmpty {
                Task {
                    let base = await Task.detached(priority: .userInitiated) {
                        ChinaGeoLoader.loadProvinces()
                    }.value
                    if !Task.isCancelled {
                        provinceBaseFeatures = base
                        renderRevision &+= 1
                    }
                }
            }
        } else if !worldBorderRings.isEmpty {
            worldBorderRings = []
        }
        renderRevision &+= 1
    }

    @ViewBuilder
    private func mapContainer(interactive: Bool, fullScreen: Bool) -> some View {
        let isPurePurple = (mapStyle == .midnightPurple)
        let isForcedDark = (mapStyle == .midnightPurple || mapStyle == .night || (sharedHost != nil && unifiedStyle.isDark))
        let effectiveIsDark = isForcedDark || colorScheme == .dark
        let hudAccent: Color = isPurePurple ? Color(red: 0.62, green: 0.46, blue: 0.96) : .blue
        let isLandscapeFullScreen = fullScreen && verticalSizeClass == .compact
        ZStack {
            if sharedHost != nil {
                ChinaRegionsMKMapView(
                    features: features,
                    provinceBaseFeatures: provinceBaseFeatures,
                    worldBorderRings: worldBorderRings,
                    litKeys: currentLitSet,
                    highlightedFeatureID: selectedInfo?.feature.id,
                    fitRegion: sharedRegion.wrappedValue ?? fitRegion,
                    level: level,
                    mapStyle: mapStyle,
                    unifiedStyle: unifiedStyle,
                    isEditing: isEditing,
                    isDark: effectiveIsDark,
                    renderRevision: renderRevision,
                    interactive: interactive,
                    captureProxy: captureProxy,
                    sharedHost: sharedHost,
                    activationToken: activationToken,
                    refitRegion: fitRegion,
                    onRegionChanged: { reg in
                        sharedRegion.wrappedValue = reg
                    }
                ) { tapped in
                    handleRegionTap(tapped)
                }
                .frame(width: 0, height: 0)
            } else {
                ChinaRegionsMKMapView(
                    features: features,
                    provinceBaseFeatures: provinceBaseFeatures,
                    worldBorderRings: worldBorderRings,
                    litKeys: currentLitSet,
                    highlightedFeatureID: selectedInfo?.feature.id,
                    fitRegion: sharedRegion.wrappedValue ?? fitRegion,
                    level: level,
                    mapStyle: mapStyle,
                    unifiedStyle: unifiedStyle,
                    isEditing: isEditing,
                    isDark: effectiveIsDark,
                    renderRevision: renderRevision,
                    interactive: interactive,
                    captureProxy: captureProxy,
                    sharedHost: nil,
                    onRegionChanged: { reg in
                        sharedRegion.wrappedValue = reg
                    }
                ) { tapped in
                    handleRegionTap(tapped)
                }
                .ignoresSafeArea(edges: (hideChrome || isLandscapeFullScreen || embeddedInUnifiedMap) ? .all : [])
            }

            if isLoadingLevel {
                ProgressView("加载\(level.fullTitle)…")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
            }

            VStack(spacing: 8) {
                // Top Control Area: Left Stats/Status + Right Action Buttons (Horizontal in Landscape Fullscreen)
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 8) {
                        if fullScreen {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline, spacing: 3) {
                                    Text("\(litCountForCurrentLevel)")
                                        .font(.system(.title3, design: .rounded).weight(.bold))
                                        .foregroundColor(hudAccent)
                                    Text("/ \(totalCountForCurrentLevel) \(level.fullTitle)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundColor(.secondary)
                                }
                                .lineLimit(1)
                                Text("\(chinaStore.litProvinceCount) 省 · \(chinaStore.litCityCount) 市 · \(chinaStore.litDistrictCount) 区县")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                        }
                        if isEditing {
                            Label("点击区域点亮/取消", systemImage: "hand.tap.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(hudAccent.opacity(0.92), in: Capsule())
                        }
                    }
                    .padding(.leading, 12)

                    if isLandscapeFullScreen {
                        if embeddedInUnifiedMap {
                            GeometryReader { geo in
                                HStack(spacing: 6) {
                                    mapActionButtons(fullScreen: fullScreen, hudAccent: hudAccent, buttonSize: 32, closeLast: true)
                                }
                                .frame(height: 34)
                                .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                                .padding(.leading, max(0, geo.size.width / 2 + 98))
                            }
                            .frame(height: 34)
                        } else {
                            HStack {
                                Spacer(minLength: 4)
                                HStack(spacing: 6) {
                                    mapActionButtons(fullScreen: fullScreen, hudAccent: hudAccent, buttonSize: 32, closeLast: true)
                                }
                                .frame(height: 34)
                                .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                                .padding(.trailing, 12)
                            }
                        }
                    } else {
                        HStack {
                            Spacer(minLength: 4)
                            VStack(spacing: 8) {
                                mapActionButtons(fullScreen: fullScreen, hudAccent: hudAccent, buttonSize: 36, closeLast: false)
                            }
                            .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                            .padding(.trailing, 12)
                        }
                    }
                }
                .padding(.top, embeddedInUnifiedMap ? (isLandscapeFullScreen ? 6 : 56) : (isLandscapeFullScreen ? 8 : 12))

                if let toastText {
                    Text(toastText)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.76), in: Capsule())
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                Spacer()

                if let info = selectedInfo {
                    selectedRegionCard(info)
                        .padding(.horizontal, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Bottom Bar: 县 / 市 / 省 Switcher
                HStack(alignment: .bottom, spacing: 10) {
                    HStack(spacing: 8) {
                        ForEach(ChinaRegionLevel.allCases) { item in
                            Button {
                                guard level != item else { return }
                                Haptics.selection()
                                selectedInfo = nil
                                level = item
                            } label: {
                                Text(item.shortTitle)
                                    .font(.subheadline.weight(level == item ? .bold : .semibold))
                                    .foregroundColor(level == item ? .white : .primary)
                                    .frame(width: 48, height: 38)
                                    .background(
                                        level == item ? hudAccent : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(5)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)

                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .environment(\.colorScheme, isForcedDark ? .dark : colorScheme)
        }
    }

    @ViewBuilder
    private func mapActionButtons(fullScreen: Bool, hudAccent: Color, buttonSize: CGFloat, closeLast: Bool) -> some View {
        if !closeLast && !embeddedInUnifiedMap {
            closeOrExpandButton(fullScreen: fullScreen, buttonSize: buttonSize)
        }

        if fullScreen {
            Button {
                Haptics.selection()
                AppOrientationLock.toggleOrientation()
            } label: {
                Image(systemName: "rotate.right")
                    .font(.footnote.weight(.bold))
                    .foregroundColor(.primary)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("切换横竖屏")
        }

        Button {
            Haptics.selection()
            recenterChinaOverview()
        } label: {
            Image(systemName: "viewfinder")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: buttonSize, height: buttonSize)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("全国全景视图")

        if sharedHost != nil {
            Menu {
                ForEach(UnifiedBaseMapStyle.allCases) { style in
                    Button {
                        Haptics.selection()
                        unifiedStyleRaw = style.rawValue
                        showToast("已切换：\(style.title)")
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
                    .foregroundColor(unifiedStyle != .standard ? .white : .primary)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(
                        unifiedStyle != .standard ? AnyShapeStyle(hudAccent) : AnyShapeStyle(.ultraThinMaterial),
                        in: Circle()
                    )
            }
            .accessibilityLabel("切换地图图层")
        } else {
            Menu {
                ForEach(ChinaMapLayerStyle.allCases) { style in
                    Button {
                        Haptics.selection()
                        mapStyleRaw = style.rawValue
                        showToast("已切换：\(style.title)")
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
                    .foregroundColor(mapStyle != .standard ? .white : .primary)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(
                        mapStyle != .standard ? AnyShapeStyle(hudAccent) : AnyShapeStyle(.ultraThinMaterial),
                        in: Circle()
                    )
            }
            .accessibilityLabel("切换地图图层")
        }

        Button {
            Haptics.selection()
            isEditing.toggle()
        } label: {
            Image(systemName: isEditing ? "checkmark" : "pencil")
                .font(.footnote.weight(.bold))
                .foregroundColor(isEditing ? .white : .primary)
                .frame(width: buttonSize, height: buttonSize)
                .background(
                    isEditing ? AnyShapeStyle(hudAccent) : AnyShapeStyle(.ultraThinMaterial),
                    in: Circle()
                )
        }
        .accessibilityLabel(isEditing ? "完成编辑" : "编辑点亮区域")

        Button {
            Haptics.selection()
            activeSheet = .sync
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.footnote.weight(.bold))
                    .foregroundColor(.primary)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(.ultraThinMaterial, in: Circle())
                if chinaStore.hasUnsyncedChanges {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 9, height: 9)
                        .offset(x: -1, y: 1)
                }
            }
        }
        .accessibilityLabel("地区管理与同步")

        Button {
            Haptics.selection()
            shareCurrentMap()
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: buttonSize, height: buttonSize)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("分享省市县足迹图")

        if closeLast && !embeddedInUnifiedMap {
            closeOrExpandButton(fullScreen: fullScreen, buttonSize: buttonSize)
        }
    }

    private func closeOrExpandButton(fullScreen: Bool, buttonSize: CGFloat) -> some View {
        Button {
            toggleFullScreen()
        } label: {
            Image(systemName: fullScreen ? "xmark" : "arrow.up.left.and.arrow.down.right")
                .font(.footnote.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: buttonSize, height: buttonSize)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel(fullScreen ? "退出全屏" : "全屏查看地图")
    }

    private func recenterChinaOverview() {
        guard let mapView = captureProxy.mapView else { return }
        let size = (mapView.bounds.width > 10 && mapView.bounds.height > 10)
            ? mapView.bounds.size
            : UIScreen.main.bounds.size
        let rect = Self.chinaFittedMapRect(for: size)
        mapView.setVisibleMapRect(rect, animated: true)
    }

    /// 计算完整中国区域（含海南、台湾及全部省市）的最大居中外接 MKMapRect
    private static func chinaFittedMapRect(for size: CGSize) -> MKMapRect {
        let topLeft = MKMapPoint(CLLocationCoordinate2D(latitude: 53.7, longitude: 73.3))
        let bottomRight = MKMapPoint(CLLocationCoordinate2D(latitude: 17.8, longitude: 135.2))
        let rawW = max(1, bottomRight.x - topLeft.x)
        let rawH = max(1, bottomRight.y - topLeft.y)
        let padLeft = rawW * 0.04
        let padRight = rawW * 0.04
        let padTop = rawH * 0.05
        let padBottom = rawH * 0.14
        var rect = MKMapRect(
            x: topLeft.x - padLeft,
            y: topLeft.y - padTop,
            width: rawW + padLeft + padRight,
            height: rawH + padTop + padBottom
        )
        let targetAspect = max(0.3, Double(size.width / max(size.height, 1)))
        let rectAspect = rect.width / max(rect.height, 1)
        if rectAspect > targetAspect {
            let newH = rect.width / targetAspect
            let dy = (newH - rect.height) * 0.5
            rect = MKMapRect(x: rect.minX, y: rect.minY - dy, width: rect.width, height: newH)
        } else {
            let newW = rect.height * targetAspect
            let dx = (newW - rect.width) * 0.5
            rect = MKMapRect(x: rect.minX - dx, y: rect.minY, width: newW, height: rect.height)
        }
        return rect
    }

    private func shareCurrentMap() {
        // 固定使用适配中国东西/南北跨度的 4:3 高清画布（1200×900 pt @3x = 3600×2700 像素），
        // 避免横屏手机超宽比例把底图拉到土耳其，同时导出分辨率比直接截屏高数倍
        let exportSize = CGSize(width: 1200, height: 900)
        let exportScale: CGFloat = 3.0
        let fittedRect = Self.chinaFittedMapRect(for: exportSize)
        let isPurple = (mapStyle == .midnightPurple)
        let liveIsDark = captureProxy.mapView?.traitCollection.userInterfaceStyle == .dark
        let isDarkCard = (mapStyle == .midnightPurple || mapStyle == .night || colorScheme == .dark || (mapStyle == .standard && liveIsDark))
        let litSnapshot = currentLitSet
        let featSnapshot = features
        let baseProvSnapshot = provinceBaseFeatures.isEmpty
            ? (level == .province ? features : ChinaGeoLoader.loadProvinces())
            : provinceBaseFeatures
        let worldSnapshot = worldBorderRings
        let currentLevel = level
        let countStr = "\(litCountForCurrentLevel)"
        let totalStr = " / \(totalCountForCurrentLevel) \(level.fullTitle)"
        let detailStr = "\(chinaStore.litProvinceCount) 省 · \(chinaStore.litCityCount) 市 · \(chinaStore.litDistrictCount) 区县"

        /// 在已绘制好的高清底图上叠加左下角真实高斯模糊毛玻璃信息卡片（不含右下角品牌水印）
        @Sendable func composeFrostedInfoCard(onto baseImage: UIImage, size: CGSize) -> UIImage {
            let k = size.width / 640.0 // 相对 640pt 基准等比放大卡片字号与圆角
            let accentUI = isPurple ? UIColor(red: 0.62, green: 0.46, blue: 0.96, alpha: 1) : UIColor.systemBlue
            let secondaryText = isDarkCard ? UIColor(white: 0.86, alpha: 1.0) : UIColor(white: 0.26, alpha: 1.0)

            let numAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28 * k, weight: .bold),
                .foregroundColor: accentUI
            ]
            let totAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 15 * k, weight: .medium),
                .foregroundColor: secondaryText
            ]
            let detAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 13.5 * k, weight: .medium),
                .foregroundColor: secondaryText
            ]
            let numSize = (countStr as NSString).size(withAttributes: numAttr)
            let totSize = (totalStr as NSString).size(withAttributes: totAttr)
            let detSize = (detailStr as NSString).size(withAttributes: detAttr)
            let padX = 18 * k
            let padY = 12 * k
            let boxW = max(numSize.width + totSize.width, detSize.width) + padX * 2
            let boxH = numSize.height + detSize.height + padY * 2 + 4 * k
            let margin = 24 * k
            let boxRect = CGRect(x: margin, y: size.height - boxH - margin, width: boxW, height: boxH)
            let boxPath = UIBezierPath(roundedRect: boxRect, cornerRadius: 18 * k)

            var blurredCardCG: CGImage?
            if let baseCG = baseImage.cgImage {
                let imgScale = baseImage.scale
                let pixelH = CGFloat(baseCG.height)
                let exactPixelRect = CGRect(
                    x: boxRect.minX * imgScale,
                    y: pixelH - boxRect.maxY * imgScale,
                    width: boxRect.width * imgScale,
                    height: boxRect.height * imgScale
                ).integral
                let ciInput = CIImage(cgImage: baseCG)
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 20.0 * k * imgScale])
                    .cropped(to: exactPixelRect)
                let ciContext = CIContext(options: [.useSoftwareRenderer: false])
                blurredCardCG = ciContext.createCGImage(ciInput, from: exactPixelRect)
            }

            let format = UIGraphicsImageRendererFormat()
            format.scale = baseImage.scale
            format.opaque = true
            return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                let cg = ctx.cgContext
                baseImage.draw(at: .zero)

                cg.saveGState()
                cg.setShadow(
                    offset: CGSize(width: 0, height: 6 * k),
                    blur: 18 * k,
                    color: UIColor.black.withAlphaComponent(isDarkCard ? 0.36 : 0.16).cgColor
                )
                cg.setFillColor(UIColor.black.withAlphaComponent(0.01).cgColor)
                boxPath.fill()
                cg.restoreGState()

                cg.saveGState()
                boxPath.addClip()
                if let blurredCardCG {
                    UIImage(cgImage: blurredCardCG, scale: baseImage.scale, orientation: .up).draw(in: boxRect)
                }
                let materialTint = isDarkCard
                    ? UIColor(red: 0.13, green: 0.13, blue: 0.17, alpha: 0.56)
                    : UIColor(white: 1.0, alpha: 0.58)
                cg.setFillColor(materialTint.cgColor)
                cg.fill(boxRect)

                let sheenColors = [
                    UIColor.white.withAlphaComponent(isDarkCard ? 0.12 : 0.38).cgColor,
                    UIColor.white.withAlphaComponent(0.0).cgColor
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: sheenColors, locations: [0, 1]) {
                    cg.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: boxRect.midX, y: boxRect.minY),
                        end: CGPoint(x: boxRect.midX, y: boxRect.maxY),
                        options: []
                    )
                }
                cg.restoreGState()

                cg.setStrokeColor((isDarkCard ? UIColor.white.withAlphaComponent(0.24) : UIColor.white.withAlphaComponent(0.80)).cgColor)
                boxPath.lineWidth = 1.2 * k
                boxPath.stroke()

                (countStr as NSString).draw(at: CGPoint(x: boxRect.minX + padX, y: boxRect.minY + padY), withAttributes: numAttr)
                (totalStr as NSString).draw(at: CGPoint(x: boxRect.minX + padX + numSize.width, y: boxRect.minY + padY + numSize.height - totSize.height - 3 * k), withAttributes: totAttr)
                (detailStr as NSString).draw(at: CGPoint(x: boxRect.minX + padX, y: boxRect.minY + padY + numSize.height + 3 * k), withAttributes: detAttr)
            }
        }

        if isPurple {
            showToast("正在生成 4:3 超清分享图…")
            Task.detached(priority: .userInitiated) {
                let format = UIGraphicsImageRendererFormat()
                format.scale = exportScale
                format.opaque = true
                let baseRendered = UIGraphicsImageRenderer(size: exportSize, format: format).image { ctx in
                let cg = ctx.cgContext
                UIColor(red: 0.102, green: 0.100, blue: 0.148, alpha: 1.0).setFill()
                cg.fill(CGRect(origin: .zero, size: exportSize))

                let scaleX = Double(exportSize.width) / fittedRect.width
                let scaleY = Double(exportSize.height) / fittedRect.height
                func project(_ mp: MKMapPoint) -> CGPoint {
                    CGPoint(x: (mp.x - fittedRect.minX) * scaleX, y: (mp.y - fittedRect.minY) * scaleY)
                }

                let worldPath = CGMutablePath()
                let maxJump = Double(exportSize.width) * 0.85
                for ring in worldSnapshot where ring.mapRect.intersects(fittedRect) && ring.points.count >= 3 {
                    let first = project(ring.points[0])
                    var lastX = Double(first.x)
                    worldPath.move(to: first)
                    for i in 1..<ring.points.count {
                        let p = project(ring.points[i])
                        if abs(Double(p.x) - lastX) > maxJump {
                            worldPath.move(to: p)
                        } else {
                            worldPath.addLine(to: p)
                        }
                        lastX = Double(p.x)
                    }
                    worldPath.closeSubpath()
                }
                cg.addPath(worldPath)
                cg.setFillColor(UIColor(red: 0.136, green: 0.132, blue: 0.190, alpha: 1.0).cgColor)
                cg.setStrokeColor(UIColor(red: 0.45, green: 0.42, blue: 0.64, alpha: 0.34).cgColor)
                cg.setLineWidth(1.2)
                cg.drawPath(using: .fillStroke)

                let basePath = CGMutablePath()
                for feat in baseProvSnapshot {
                    for ring in feat.mapRings where ring.count >= 3 {
                        basePath.move(to: project(ring[0]))
                        for i in 1..<ring.count { basePath.addLine(to: project(ring[i])) }
                        basePath.closeSubpath()
                    }
                }
                cg.addPath(basePath)
                cg.setFillColor(UIColor(red: 0.160, green: 0.154, blue: 0.222, alpha: 1.0).cgColor)
                cg.setStrokeColor(UIColor(red: 0.58, green: 0.54, blue: 0.76, alpha: 0.40).cgColor)
                cg.setLineWidth(1.3)
                cg.drawPath(using: .fillStroke)

                let litPath = CGMutablePath()
                for feat in featSnapshot where litSnapshot.contains(feat.visitedKey) || litSnapshot.contains(feat.name) {
                    for ring in feat.mapRings where ring.count >= 3 {
                        litPath.move(to: project(ring[0]))
                        for i in 1..<ring.count { litPath.addLine(to: project(ring[i])) }
                        litPath.closeSubpath()
                    }
                }
                cg.addPath(litPath)
                cg.setFillColor(UIColor(red: 0.52, green: 0.37, blue: 0.86, alpha: 0.90).cgColor)
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(currentLevel == .district ? 1.5 : 2.1)
                cg.setLineJoin(.round)
                    cg.drawPath(using: .fillStroke)
                }
                let finalImage = composeFrostedInfoCard(onto: baseRendered, size: exportSize)
                await MainActor.run {
                    activeSheet = .share(ChinaShareImageItem(image: finalImage))
                }
            }
            return
        }

        showToast("正在生成 4:3 超清分享图…")
        let options = MKMapSnapshotter.Options()
        options.mapRect = fittedRect
        options.size = exportSize
        options.scale = exportScale
        if #available(iOS 17.0, *) {
            let config = MKStandardMapConfiguration(elevationStyle: .flat)
            config.pointOfInterestFilter = .excludingAll
            options.preferredConfiguration = config
        } else {
            options.mapType = .mutedStandard
            options.pointOfInterestFilter = .excludingAll
        }
        let baseTraits = captureProxy.mapView?.traitCollection ?? UITraitCollection.current
        options.traitCollection = UITraitCollection(traitsFrom: [
            baseTraits,
            UITraitCollection(userInterfaceStyle: isDarkCard ? .dark : .light)
        ])
        let snapshotter = MKMapSnapshotter(options: options)
        snapshotter.start(with: DispatchQueue.global(qos: .userInitiated)) { snapshot, _ in
            guard let snapshot else {
                DispatchQueue.main.async { showToast("生成分享图失败，请重试") }
                return
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = exportScale
            format.opaque = true
            let baseRendered = UIGraphicsImageRenderer(size: exportSize, format: format).image { ctx in
                snapshot.image.draw(at: .zero)
                let cg = ctx.cgContext

                let litPath = CGMutablePath()
                for feat in featSnapshot where litSnapshot.contains(feat.visitedKey) || litSnapshot.contains(feat.name) {
                    for ring in feat.mapRings where ring.count >= 3 {
                        litPath.move(to: snapshot.point(for: ring[0].coordinate))
                        for i in 1..<ring.count {
                            litPath.addLine(to: snapshot.point(for: ring[i].coordinate))
                        }
                        litPath.closeSubpath()
                    }
                }
                let fillColor = isDarkCard
                    ? UIColor(red: 0.32, green: 0.74, blue: 1.0, alpha: 0.38).cgColor
                    : UIColor(red: 0.22, green: 0.55, blue: 0.96, alpha: 0.30).cgColor
                let strokeColor = isDarkCard
                    ? UIColor(red: 0.72, green: 0.93, blue: 1.0, alpha: 0.96).cgColor
                    : UIColor(red: 0.08, green: 0.36, blue: 0.82, alpha: 0.94).cgColor
                cg.addPath(litPath)
                cg.setFillColor(fillColor)
                cg.setStrokeColor(strokeColor)
                cg.setLineWidth(currentLevel == .district ? 1.4 : 2.0)
                cg.setLineJoin(.round)
                cg.drawPath(using: .fillStroke)
            }
            let finalImage = composeFrostedInfoCard(onto: baseRendered, size: exportSize)
            DispatchQueue.main.async {
                activeSheet = .share(ChinaShareImageItem(image: finalImage))
            }
        }
    }

    private func selectedRegionCard(_ info: SelectedChinaRegionInfo) -> some View {
        let accentColor: Color = (mapStyle == .midnightPurple) ? Color(red: 0.62, green: 0.46, blue: 0.96) : .blue
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(info.feature.name)
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(info.isLit ? "已点亮" : "未点亮")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(info.isLit ? accentColor : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (info.isLit ? accentColor : Color.secondary).opacity(0.14),
                            in: Capsule()
                        )
                        .fixedSize()
                }

                if let first = info.firstVisit {
                    let dateDesc: String = {
                        if let last = info.lastVisit, !Calendar.current.isDate(first, inSameDayAs: last) {
                            return "去过 \(info.visitDays) 天 · \(Self.compactDateRange(first, last))"
                        }
                        return "到访于 \(Self.compactDate(first)) · \(info.visitDays) 天"
                    }()
                    Text(dateDesc)
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                } else {
                    Text(info.isLit ? "来自历史标记 / 手动点亮" : "还没有足迹记录")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button {
                let nowLit = chinaStore.toggle(info.feature)
                Haptics.medium()
                selectedInfo = SelectedChinaRegionInfo(
                    feature: info.feature,
                    isLit: nowLit,
                    firstVisit: info.firstVisit,
                    lastVisit: info.lastVisit,
                    visitDays: info.visitDays
                )
                renderRevision &+= 1
                showToast(nowLit ? "已点亮：\(info.feature.name)" : "已取消：\(info.feature.name)")
            } label: {
                Text(info.isLit ? "取消" : "点亮")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(info.isLit ? .primary : .white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        info.isLit ? Color(.tertiarySystemFill) : accentColor,
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .layoutPriority(2)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    selectedInfo = nil
                    renderRevision &+= 1
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color(.tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private func handleRegionTap(_ tapped: ChinaGeoFeature) {
        if isEditing {
            let nowLit = chinaStore.toggle(tapped)
            Haptics.medium()
            showToast(nowLit ? "已点亮：\(tapped.name)" : "已取消：\(tapped.name)")
            updateSelectedInfo(for: tapped, isLit: nowLit)
        } else if selectedInfo?.feature.id == tapped.id {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.2)) {
                selectedInfo = nil
                renderRevision &+= 1
            }
        } else {
            Haptics.selection()
            let lit = chinaStore.isLit(tapped)
            updateSelectedInfo(for: tapped, isLit: lit)
        }
    }

    private func updateSelectedInfo(for feature: ChinaGeoFeature, isLit: Bool) {
        let staysSnap = store.stays
        Task.detached(priority: .userInitiated) {
            let cal = Calendar.current
            let matched = staysSnap.filter { stay in
                feature.contains(gcj02: stay.coordinate.onMap)
            }
            let first = matched.map(\.arrival).min()
            let last = matched.map { $0.departure ?? $0.arrival }.max()
            let days = Set(matched.map { cal.startOfDay(for: $0.arrival) }).count
            let info = SelectedChinaRegionInfo(
                feature: feature,
                isLit: isLit,
                firstVisit: first,
                lastVisit: last,
                visitDays: days
            )
            await MainActor.run {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                    selectedInfo = info
                    renderRevision &+= 1
                }
            }
        }
    }

    private func loadWorldBordersIfNeeded() async {
        guard mapStyle == .midnightPurple, worldBorderRings.isEmpty else { return }
        let built = await Task.detached(priority: .userInitiated) { () -> [WorldBorderRing] in
            let raw = CountryBorders.allWorldRings(excluding: ["CN"])
            var out: [WorldBorderRing] = []
            out.reserveCapacity(raw.count)
            for ring in raw where ring.count >= 3 {
                var pts: [MKMapPoint] = []
                pts.reserveCapacity(ring.count)
                var minX = Double.greatestFiniteMagnitude
                var maxX = -Double.greatestFiniteMagnitude
                var minY = Double.greatestFiniteMagnitude
                var maxY = -Double.greatestFiniteMagnitude
                for coord in ring where CLLocationCoordinate2DIsValid(coord) {
                    let mp = MKMapPoint(coord)
                    if !mp.x.isFinite || !mp.y.isFinite { continue }
                    pts.append(mp)
                    if mp.x < minX { minX = mp.x }
                    if mp.x > maxX { maxX = mp.x }
                    if mp.y < minY { minY = mp.y }
                    if mp.y > maxY { maxY = mp.y }
                }
                if pts.count >= 3 {
                    let rect = MKMapRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
                    out.append(WorldBorderRing(mapRect: rect, points: pts))
                }
            }
            return out
        }.value
        guard !Task.isCancelled, mapStyle == .midnightPurple else { return }
        worldBorderRings = built
        renderRevision &+= 1
    }

    private func loadFeatures(for targetLevel: ChinaRegionLevel) async {
        isLoadingLevel = true
        let litSnapshot = currentLitSet
        let needProvinceBase = (mapStyle == .midnightPurple) && provinceBaseFeatures.isEmpty
        let needWorldBorders = (mapStyle == .midnightPurple) && worldBorderRings.isEmpty
        let result = await Task.detached(priority: .userInitiated) { () -> ([ChinaGeoFeature], [ChinaGeoFeature]?, [WorldBorderRing]?, MKCoordinateRegion) in
            let loaded = ChinaGeoLoader.load(level: targetLevel)
            let baseProvinces: [ChinaGeoFeature]? = needProvinceBase
                ? (targetLevel == .province ? loaded : ChinaGeoLoader.loadProvinces())
                : nil
            let worldRings: [WorldBorderRing]? = needWorldBorders ? { () -> [WorldBorderRing] in
                let raw = CountryBorders.allWorldRings(excluding: ["CN"])
                var built: [WorldBorderRing] = []
                built.reserveCapacity(raw.count)
                for ring in raw where ring.count >= 3 {
                    var pts: [MKMapPoint] = []
                    pts.reserveCapacity(ring.count)
                    var minX = Double.greatestFiniteMagnitude
                    var maxX = -Double.greatestFiniteMagnitude
                    var minY = Double.greatestFiniteMagnitude
                    var maxY = -Double.greatestFiniteMagnitude
                    for coord in ring where CLLocationCoordinate2DIsValid(coord) {
                        let mp = MKMapPoint(coord)
                        if !mp.x.isFinite || !mp.y.isFinite { continue }
                        pts.append(mp)
                        if mp.x < minX { minX = mp.x }
                        if mp.x > maxX { maxX = mp.x }
                        if mp.y < minY { minY = mp.y }
                        if mp.y > maxY { maxY = mp.y }
                    }
                    if pts.count >= 3 {
                        let rect = MKMapRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
                        built.append(WorldBorderRing(mapRect: rect, points: pts))
                    }
                }
                return built
            }() : nil
            var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0
            var hasLit = false
            for feat in loaded {
                if litSnapshot.contains(feat.visitedKey) || litSnapshot.contains(feat.name) {
                    hasLit = true
                    if feat.minLat < minLat { minLat = feat.minLat }
                    if feat.maxLat > maxLat { maxLat = feat.maxLat }
                    if feat.minLon < minLon { minLon = feat.minLon }
                    if feat.maxLon > maxLon { maxLon = feat.maxLon }
                }
            }
            let region: MKCoordinateRegion
            if hasLit {
                let pad = ChinaMapLayoutConfig.fitPaddingMultiplier
                region = MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2.0, longitude: (minLon + maxLon) / 2.0),
                    span: MKCoordinateSpan(
                        latitudeDelta: min(56.0, max(5.0, (maxLat - minLat) * pad)),
                        longitudeDelta: min(72.0, max(6.0, (maxLon - minLon) * pad))
                    )
                )
            } else {
                region = MKCoordinateRegion(
                    center: ChinaMapLayoutConfig.fallbackCenter,
                    span: MKCoordinateSpan(
                        latitudeDelta: ChinaMapLayoutConfig.fallbackLatDelta,
                        longitudeDelta: ChinaMapLayoutConfig.fallbackLonDelta
                    )
                )
            }
            return (loaded, baseProvinces, worldRings, region)
        }.value

        guard !Task.isCancelled else { return }
        features = result.0
        if let base = result.1 {
            provinceBaseFeatures = base
        }
        if let world = result.2 {
            worldBorderRings = world
        }
        if fitRegion == nil {
            fitRegion = result.3
        }
        renderRevision &+= 1
        isLoadingLevel = false
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastText = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run {
                if toastText == text {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        toastText = nil
                    }
                }
            }
        }
    }

    private static func compactDate(_ date: Date) -> String {
        Formatters.string(date, format: "yyyy.M.d")
    }

    private static func compactDateRange(_ first: Date, _ last: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(first, equalTo: last, toGranularity: .year) {
            return "\(compactDate(first))–\(Formatters.string(last, format: "M.d"))"
        }
        return "\(compactDate(first))–\(compactDate(last))"
    }
}

// MARK: - Screen-Space Retina Vector Overlay (Leaflet + Progressive 3-Tier LOD, 60/120fps)

private struct ChinaRenderSnapshot {
    let features: [ChinaGeoFeature]
    let provinceBaseFeatures: [ChinaGeoFeature]
    let worldBorderRings: [WorldBorderRing]
    let litKeys: Set<String>
    let highlightedID: String?
    let level: ChinaRegionLevel
    let mapStyle: ChinaMapLayerStyle
    let isEditing: Bool
    let isDark: Bool
}

/// 屏幕空间 Retina 矢量叠加层（仿 Leaflet SVG/Canvas + 华住会多级 LOD）：
/// 直接以原生 3x CAShapeLayer 绘制在 MKMapView 之上，彻底绕过 MKOverlayRenderer 低分辨率位图瓦片模糊问题。
private final class ChinaVectorOverlayView: UIView {
    private let worldLandLayer = CAShapeLayer()
    private let baseLandLayer = CAShapeLayer()
    private let unlitLayer = CAShapeLayer()
    private let litLayer = CAShapeLayer()
    private let highlightLayer = CAShapeLayer()

    private let lightLitFill = UIColor(red: 0.22, green: 0.55, blue: 0.96, alpha: 0.30).cgColor
    private let lightLitStroke = UIColor(red: 0.08, green: 0.36, blue: 0.82, alpha: 0.94).cgColor
    private let lightUnlitStroke = UIColor(red: 0.30, green: 0.36, blue: 0.45, alpha: 0.44).cgColor
    private let lightHlStroke = UIColor(red: 0.04, green: 0.24, blue: 0.72, alpha: 1.0).cgColor

    private let darkLitFill = UIColor(red: 0.32, green: 0.74, blue: 1.0, alpha: 0.38).cgColor
    private let darkLitStroke = UIColor(red: 0.72, green: 0.93, blue: 1.0, alpha: 0.96).cgColor
    private let darkUnlitStroke = UIColor(white: 0.86, alpha: 0.38).cgColor
    private let darkHlStroke = UIColor.white.cgColor

    // 暗紫纯色图层配色：暗夜海洋底色 + 周边国家暗靛陆地与边界 + 中国暗靛蓝省界 + 紫色点亮填充 + 纯白点亮轮廓 + 暖金选中纯轮廓
    private let pureBgColor = UIColor(red: 0.102, green: 0.100, blue: 0.148, alpha: 1.0)
    private let pureWorldFill = UIColor(red: 0.136, green: 0.132, blue: 0.190, alpha: 1.0).cgColor
    private let pureWorldStroke = UIColor(red: 0.45, green: 0.42, blue: 0.64, alpha: 0.34).cgColor
    private let pureLandFill = UIColor(red: 0.160, green: 0.154, blue: 0.222, alpha: 1.0).cgColor
    private let pureLandStroke = UIColor(red: 0.58, green: 0.54, blue: 0.76, alpha: 0.38).cgColor
    private let pureLitFill = UIColor(red: 0.52, green: 0.37, blue: 0.86, alpha: 0.90).cgColor
    private let pureLitStroke = UIColor.white.cgColor
    private let pureUnlitStroke = UIColor(red: 0.78, green: 0.75, blue: 0.92, alpha: 0.32).cgColor
    private let pureHlStroke = UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1.0).cgColor

    // 两点精确仿射校准锚点（位于中国境内，避免跨日界线跳变）
    private static let anchorC1 = CLLocationCoordinate2D(latitude: 50.0, longitude: 75.0)
    private static let anchorC2 = CLLocationCoordinate2D(latitude: 18.0, longitude: 135.0)
    private static let anchorMP1 = MKMapPoint(anchorC1)
    private static let anchorMP2 = MKMapPoint(anchorC2)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = true

        let scale = UIScreen.main.scale
        for l in [worldLandLayer, baseLandLayer, unlitLayer, litLayer, highlightLayer] {
            l.contentsScale = scale
            l.lineJoin = .round
            l.lineCap = .round
            l.miterLimit = 2.0
            layer.addSublayer(l)
        }
        unlitLayer.fillColor = nil
        highlightLayer.fillColor = nil
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        worldLandLayer.frame = bounds
        baseLandLayer.frame = bounds
        unlitLayer.frame = bounds
        litLayer.frame = bounds
        highlightLayer.frame = bounds
        CATransaction.commit()
    }

    func redraw(for map: MKMapView, snapshot snap: ChinaRenderSnapshot) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let isPurePurple = (snap.mapStyle == .midnightPurple)
        backgroundColor = isPurePurple ? pureBgColor : .clear
        guard !snap.features.isEmpty else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            worldLandLayer.path = nil
            baseLandLayer.path = nil
            unlitLayer.path = nil
            litLayer.path = nil
            highlightLayer.path = nil
            CATransaction.commit()
            return
        }

        // 1. 两点线性校准：获取当前帧 MKMapPoint -> 屏幕 CGPoint 的亚像素精确仿射参数
        let p1 = map.convert(Self.anchorC1, toPointTo: self)
        let p2 = map.convert(Self.anchorC2, toPointTo: self)
        let dmpX = Self.anchorMP2.x - Self.anchorMP1.x
        let dmpY = Self.anchorMP2.y - Self.anchorMP1.y
        guard abs(dmpX) > 1, abs(dmpY) > 1 else { return }

        let scaleX = Double(p2.x - p1.x) / dmpX
        let scaleY = Double(p2.y - p1.y) / dmpY
        guard scaleX > 1e-10, scaleY > 1e-10 else { return }

        let offsetX = Double(p1.x) - Self.anchorMP1.x * scaleX
        let offsetY = Double(p1.y) - Self.anchorMP1.y * scaleY

        // 2. 反算当前屏幕可见 MKMapRect（外扩 24pt 防边缘裁切）
        let padPts = 24.0
        let visMinX = (-padPts - offsetX) / scaleX
        let visMaxX = (Double(bounds.width) + padPts - offsetX) / scaleX
        let visMinY = (-padPts - offsetY) / scaleY
        let visMaxY = (Double(bounds.height) + padPts - offsetY) / scaleY
        let visibleRect = MKMapRect(
            x: min(visMinX, visMaxX),
            y: min(visMinY, visMaxY),
            width: abs(visMaxX - visMinX),
            height: abs(visMaxY - visMinY)
        )

        // 3. 三档渐进 LOD（模仿华住会：全国全景粗略极速 -> 省市中等 -> 放大高精度轮廓）
        let visibleMapWidth = Double(bounds.width) / scaleX
        let lodTier: Int
        if visibleMapWidth > 18_000_000 {
            lodTier = 0 // 全国全景
        } else if visibleMapWidth > 3_500_000 {
            lodTier = 1 // 省/区域
        } else {
            lodTier = 2 // 城市/区县放大
        }

        // 像素级抽稀阈值（Leaflet smoothFactor 原理）：过滤 <0.75pt 的冗余子像素点，兼顾锋利与高帧率
        let minPixelStep: Double = (lodTier == 2) ? 0.55 : 0.75

        @inline(__always)
        func ringsFor(_ feat: ChinaGeoFeature) -> [[MKMapPoint]] {
            switch lodTier {
            case 0: return feat.coarseMapRings
            case 1: return feat.mediumMapRings
            default: return feat.mapRings
            }
        }

        @inline(__always)
        func appendRings(_ rings: [[MKMapPoint]], to path: CGMutablePath) {
            for ring in rings where ring.count >= 3 {
                let first = ring[0]
                var lastX = offsetX + first.x * scaleX
                var lastY = offsetY + first.y * scaleY
                path.move(to: CGPoint(x: lastX, y: lastY))
                let count = ring.count
                for i in 1..<count {
                    let mp = ring[i]
                    let x = offsetX + mp.x * scaleX
                    let y = offsetY + mp.y * scaleY
                    if i == count - 1 || abs(x - lastX) + abs(y - lastY) >= minPixelStep {
                        path.addLine(to: CGPoint(x: x, y: y))
                        lastX = x
                        lastY = y
                    }
                }
                path.closeSubpath()
            }
        }

        let worldLandPath = CGMutablePath()
        let baseLandPath = CGMutablePath()
        if isPurePurple {
            let maxWorldJump = Double(bounds.width) * 0.85
            let worldStep: Double = (lodTier == 0) ? 1.2 : 0.85
            for ring in snap.worldBorderRings where ring.mapRect.intersects(visibleRect) {
                let pts = ring.points
                guard pts.count >= 3 else { continue }
                let first = pts[0]
                var lastX = offsetX + first.x * scaleX
                var lastY = offsetY + first.y * scaleY
                worldLandPath.move(to: CGPoint(x: lastX, y: lastY))
                let count = pts.count
                for i in 1..<count {
                    let mp = pts[i]
                    let x = offsetX + mp.x * scaleX
                    let y = offsetY + mp.y * scaleY
                    if abs(x - lastX) > maxWorldJump {
                        worldLandPath.move(to: CGPoint(x: x, y: y))
                        lastX = x
                        lastY = y
                    } else if i == count - 1 || abs(x - lastX) + abs(y - lastY) >= worldStep {
                        worldLandPath.addLine(to: CGPoint(x: x, y: y))
                        lastX = x
                        lastY = y
                    }
                }
                worldLandPath.closeSubpath()
            }

            let baseSource = snap.provinceBaseFeatures.isEmpty ? (snap.level == .province ? snap.features : []) : snap.provinceBaseFeatures
            for feat in baseSource where feat.mapRect.intersects(visibleRect) {
                appendRings(ringsFor(feat), to: baseLandPath)
            }
        }

        let unlitPath = CGMutablePath()
        let litPath = CGMutablePath()
        let hlPath = CGMutablePath()
        let drawUnlit = snap.isEditing && (snap.level != .district || visibleMapWidth < 12_000_000)
        var hasHighlight = false

        for feat in snap.features where feat.mapRect.intersects(visibleRect) {
            let isLit = snap.litKeys.contains(feat.visitedKey) || snap.litKeys.contains(feat.name)
            if feat.id == snap.highlightedID {
                hasHighlight = true
                appendRings(ringsFor(feat), to: hlPath)
            }
            if isLit {
                appendRings(ringsFor(feat), to: litPath)
            } else if drawUnlit && feat.id != snap.highlightedID {
                appendRings(ringsFor(feat), to: unlitPath)
            }
        }

        // 4. 根据缩放与层级微调屏幕线宽（始终保持 1px+ Retina 锐利轮廓）
        let baseLit = snap.level == .district ? ChinaMapLayoutConfig.districtBorderScreenPoints : ChinaMapLayoutConfig.litBorderScreenPoints
        let litLineWidth: CGFloat = lodTier == 2 ? (baseLit + 0.25) : (lodTier == 1 ? (baseLit + 0.10) : baseLit)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if isPurePurple {
            worldLandLayer.fillColor = pureWorldFill
            worldLandLayer.strokeColor = pureWorldStroke
            worldLandLayer.lineWidth = lodTier == 2 ? 0.85 : 0.65
            worldLandLayer.path = worldLandPath

            baseLandLayer.fillColor = pureLandFill
            baseLandLayer.strokeColor = pureLandStroke
            baseLandLayer.lineWidth = lodTier == 2 ? 0.85 : 0.65
            baseLandLayer.path = baseLandPath
        } else {
            worldLandLayer.path = nil
            baseLandLayer.path = nil
        }

        unlitLayer.strokeColor = isPurePurple ? pureUnlitStroke : (snap.isDark ? darkUnlitStroke : lightUnlitStroke)
        unlitLayer.lineWidth = lodTier == 2 ? 0.75 : 0.55
        unlitLayer.path = drawUnlit ? unlitPath : nil

        litLayer.fillColor = isPurePurple ? pureLitFill : (snap.isDark ? darkLitFill : lightLitFill)
        litLayer.strokeColor = isPurePurple ? pureLitStroke : (snap.isDark ? darkLitStroke : lightLitStroke)
        litLayer.lineWidth = isPurePurple ? (litLineWidth + 0.2) : litLineWidth
        litLayer.path = litPath

        // 当前选中区域仅绘制轮廓、不填充底色，便于与已点亮标记区域直观区分
        highlightLayer.fillColor = nil
        if hasHighlight {
            highlightLayer.strokeColor = isPurePurple ? pureHlStroke : (snap.isDark ? darkHlStroke : lightHlStroke)
            highlightLayer.lineWidth = ChinaMapLayoutConfig.highlightBorderScreenPoints
            highlightLayer.path = hlPath
        } else {
            highlightLayer.path = nil
        }

        CATransaction.commit()
    }
}

// MARK: - Layout-Aware MKMapView (Prevents Cold-Start Bottom Blank Strip)

final class SafeChinaMapView: MKMapView {
    var pendingInitialRegion: MKCoordinateRegion?
    var onLayout: (() -> Void)?
    private var didApplyInitialLayoutRegion = false

    override func layoutSubviews() {
        super.layoutSubviews()
        if !didApplyInitialLayoutRegion, bounds.width > 10, bounds.height > 10, let reg = pendingInitialRegion {
            didApplyInitialLayoutRegion = true
            pendingInitialRegion = nil
            setRegion(reg, animated: false)
        }
        onLayout?()
    }
}

// MARK: - MapView Wrapper

private struct ChinaRegionsMKMapView: UIViewRepresentable {
    let features: [ChinaGeoFeature]
    let provinceBaseFeatures: [ChinaGeoFeature]
    let worldBorderRings: [WorldBorderRing]
    let litKeys: Set<String>
    let highlightedFeatureID: String?
    let fitRegion: MKCoordinateRegion?
    let level: ChinaRegionLevel
    let mapStyle: ChinaMapLayerStyle
    var unifiedStyle: UnifiedBaseMapStyle = .standard
    let isEditing: Bool
    let isDark: Bool
    let renderRevision: Int
    let interactive: Bool
    let captureProxy: ChinaMapCaptureProxy
    var sharedHost: UnifiedSharedMapHost? = nil
    /// 模式切换计数：变化时把视野重新缩放到当前层级全景
    var activationToken: Int = 0
    /// 切换过来时要缩放到的全景区域。不能用 `fitRegion`—— 共享地图下它是别的模式留下的当前区域。
    var refitRegion: MKCoordinateRegion? = nil
    var onRegionChanged: ((MKCoordinateRegion) -> Void)? = nil
    let onTapFeature: (ChinaGeoFeature) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let map: SafeChinaMapView
        if let host = sharedHost {
            map = host.mapView
            context.coordinator.attachedMap = map
            UnifiedSharedMapHost.applyStyle(unifiedStyle, to: map, excludingPOIs: true)
            // 省市县模式不显示当前定位蓝点（共享地图会被上一个模式打开）
            map.showsUserLocation = false
        } else {
            map = SafeChinaMapView()
            let config = MKStandardMapConfiguration(elevationStyle: .flat)
            config.pointOfInterestFilter = .excludingAll
            map.preferredConfiguration = config
            map.overrideUserInterfaceStyle = (mapStyle == .standard) ? .unspecified : .dark
            map.showsCompass = false
            map.showsScale = false
            map.isRotateEnabled = false
            map.isPitchEnabled = false
        }
        map.isScrollEnabled = interactive
        map.isZoomEnabled = interactive
        map.delegate = context.coordinator
        captureProxy.mapView = map

        let overlay = context.coordinator.vectorOverlay
        overlay.frame = map.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        map.addSubview(overlay)

        let coordinator = context.coordinator
        map.onLayout = { [weak map, weak coordinator] in
            guard let map, let coordinator else { return }
            coordinator.vectorOverlay.frame = map.bounds
            coordinator.redrawVectorOverlay(on: map)
        }

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        context.coordinator.tapGesture = tap
        map.addGestureRecognizer(tap)

        if let host = sharedHost, host.hasFramedInitial {
            context.coordinator.hasFramedInitialRegion = true
            if map.bounds.width > 10 && map.bounds.height > 10 {
                context.coordinator.redrawVectorOverlay(on: map)
            }
        } else if let initial = fitRegion {
            if sharedHost != nil, map.bounds.width > 10 && map.bounds.height > 10 {
                map.setRegion(initial, animated: false)
            } else {
                map.pendingInitialRegion = initial
            }
            context.coordinator.hasFramedInitialRegion = true
            sharedHost?.hasFramedInitial = true
        } else {
            let fallback = MKCoordinateRegion(
                center: ChinaMapLayoutConfig.fallbackCenter,
                span: MKCoordinateSpan(
                    latitudeDelta: ChinaMapLayoutConfig.fallbackLatDelta,
                    longitudeDelta: ChinaMapLayoutConfig.fallbackLonDelta
                )
            )
            if sharedHost != nil, map.bounds.width > 10 && map.bounds.height > 10 {
                map.setRegion(fallback, animated: false)
            } else {
                map.pendingInitialRegion = fallback
            }
        }

        if sharedHost != nil {
            let driver = UIView(frame: .zero)
            driver.isHidden = true
            driver.isUserInteractionEnabled = false
            return driver
        }
        return map
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let map = sharedHost?.mapView ?? (uiView as? SafeChinaMapView) else { return }
        context.coordinator.parent = self
        if map.delegate !== context.coordinator {
            map.delegate = context.coordinator
        }
        captureProxy.mapView = map
        if sharedHost != nil {
            UnifiedSharedMapHost.applyStyle(unifiedStyle, to: map, excludingPOIs: true)
            map.showsUserLocation = false
            // 模式切换过来时重新缩放到当前层级全景（原来切过来地图不动）。
            // ⚠️ 不能只在 token 变化的那一轮直接 setRegion：全景区域 `refitRegion` 来自
            // ChinaLightUpSection 的 `.task` 异步加载，刚切过来的第一轮 updateUIView 里它还是 nil。
            // 旧实现记下 token 后就再也不重试 —— 地点↔省市县 切换因此完全不缩放；
            // 而「省市县→地点→省市县 快速连点」时上一轮加载刚好已完成，区域已就绪，所以看起来正常。
            // 改成「记标记 + 区域到位就消费」，fitRegion 算出来后的下一轮 updateUIView 就会执行。
            if context.coordinator.lastActivationToken != activationToken {
                context.coordinator.lastActivationToken = activationToken
                context.coordinator.pendingRefit = true
            }
            if context.coordinator.pendingRefit,
               let target = refitRegion,
               map.bounds.width > 10, map.bounds.height > 10 {
                context.coordinator.pendingRefit = false
                // 已经基本在这个视野上就不必再动一次，避免无意义的抖动
                let cur = map.region
                let centerClose = abs(cur.center.latitude - target.center.latitude) < target.span.latitudeDelta * 0.02
                    && abs(cur.center.longitude - target.center.longitude) < target.span.longitudeDelta * 0.02
                let spanClose = abs(cur.span.latitudeDelta - target.span.latitudeDelta) < target.span.latitudeDelta * 0.02
                    && abs(cur.span.longitudeDelta - target.span.longitudeDelta) < target.span.longitudeDelta * 0.02
                if !(centerClose && spanClose) {
                    map.setRegion(target, animated: true)
                }
            } else if context.coordinator.pendingRefit {
                // 地图还没布局好（或全景区域还没算出来）：下一轮 updateUIView 再试
                DispatchQueue.main.async { [weak map] in
                    guard let map, !context.coordinator.isDismantled else { return }
                    if context.coordinator.pendingRefit,
                       let t = context.coordinator.parent.refitRegion,
                       map.bounds.width > 10, map.bounds.height > 10 {
                        context.coordinator.pendingRefit = false
                        map.setRegion(t, animated: true)
                    }
                }
            }
        } else {
            let desiredUIStyle: UIUserInterfaceStyle = (mapStyle == .standard) ? .unspecified : .dark
            if map.overrideUserInterfaceStyle != desiredUIStyle {
                map.overrideUserInterfaceStyle = desiredUIStyle
            }
        }

        if !context.coordinator.hasFramedInitialRegion, !(sharedHost?.hasFramedInitial ?? false), let target = fitRegion {
            context.coordinator.hasFramedInitialRegion = true
            sharedHost?.hasFramedInitial = true
            if map.bounds.width > 10 && map.bounds.height > 10 {
                map.setRegion(target, animated: false)
            } else {
                map.pendingInitialRegion = target
            }
        } else if sharedHost?.hasFramedInitial == true {
            context.coordinator.hasFramedInitialRegion = true
        }

        let snap = ChinaRenderSnapshot(
            features: features,
            provinceBaseFeatures: provinceBaseFeatures,
            worldBorderRings: worldBorderRings,
            litKeys: litKeys,
            highlightedID: highlightedFeatureID,
            level: level,
            mapStyle: mapStyle,
            isEditing: isEditing,
            isDark: isDark
        )
        context.coordinator.latestSnapshot = snap
        if context.coordinator.lastRevision != renderRevision || context.coordinator.lastIsDark != isDark || context.coordinator.lastMapStyle != mapStyle || context.coordinator.lastUnifiedStyle != unifiedStyle {
            context.coordinator.lastRevision = renderRevision
            context.coordinator.lastIsDark = isDark
            context.coordinator.lastMapStyle = mapStyle
            context.coordinator.lastUnifiedStyle = unifiedStyle
            context.coordinator.redrawVectorOverlay(on: map)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        if let map = coordinator.attachedMap ?? (uiView as? SafeChinaMapView) {
            // 共享地图上只有仍持有 delegate 时才允许拆自己的钩子，
            // 否则会把别的模式刚装上的 onLayout / 点击手势一并拆掉。
            if map.delegate === coordinator {
                map.onLayout = nil
                if let tap = coordinator.tapGesture {
                    map.removeGestureRecognizer(tap)
                }
                map.delegate = nil
            }
        }
        coordinator.tapGesture = nil
        coordinator.latestSnapshot = ChinaRenderSnapshot(features: [], provinceBaseFeatures: [], worldBorderRings: [], litKeys: [], highlightedID: nil, level: .city, mapStyle: .standard, isEditing: false, isDark: false)
        coordinator.vectorOverlay.removeFromSuperview()
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var attachedMap: SafeChinaMapView?
        weak var tapGesture: UITapGestureRecognizer?
        var parent: ChinaRegionsMKMapView
        var isDismantled = false
        let vectorOverlay = ChinaVectorOverlayView()
        var latestSnapshot = ChinaRenderSnapshot(features: [], provinceBaseFeatures: [], worldBorderRings: [], litKeys: [], highlightedID: nil, level: .city, mapStyle: .standard, isEditing: false, isDark: false)
        var lastRevision = -1
        var lastIsDark = false
        var lastMapStyle: ChinaMapLayerStyle = .standard
        var lastUnifiedStyle: UnifiedBaseMapStyle = .standard
        var hasFramedInitialRegion = false
        /// 模式切换计数；-1 保证第一次进入也会自动缩放到全景
        var lastActivationToken = -1
        /// 待执行的「缩放到当前层级全景」。
        /// 全景区域是 `.task` 异步算出来的，刚切过来的第一轮 updateUIView 里它还是 nil，
        /// 所以必须留标记等它到位，不能只在 token 变化的那一轮尝试一次。
        var pendingRefit = false

        init(_ parent: ChinaRegionsMKMapView) {
            self.parent = parent
        }

        func redrawVectorOverlay(on map: MKMapView) {
            vectorOverlay.redraw(for: map, snapshot: latestSnapshot)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            redrawVectorOverlay(on: mapView)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            redrawVectorOverlay(on: mapView)
            if !isDismantled, mapView.bounds.width > 10 && mapView.bounds.height > 10 {
                let region = mapView.region
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isDismantled else { return }
                    self.parent.onRegionChanged?(region)
                }
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let map = gesture.view as? MKMapView else { return }
            let pt = gesture.location(in: map)
            let coord = map.convert(pt, toCoordinateFrom: map)
            if let hit = parent.features.first(where: { $0.contains(gcj02: coord) }) {
                parent.onTapFeature(hit)
            }
        }
    }
}

// MARK: - 地区管理与可折叠 GitHub 同步面板（复刻原版四标签管理界面）

struct ChinaGitHubSyncSheet: View {
    @EnvironmentObject private var chinaStore: ChinaRegionsStore
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: ChinaRegionsStore.ManageTab
    @State private var searchText = ""
    @State private var newItemText = ""
    @State private var showSyncConfig = false
    @State private var candidatePool: [ChinaGeoFeature] = []

    init(initialLevel: ChinaRegionLevel = .city) {
        switch initialLevel {
        case .district: _selectedTab = State(initialValue: .district)
        case .city: _selectedTab = State(initialValue: .city)
        case .province: _selectedTab = State(initialValue: .province)
        }
    }

    private var allItemsInTab: [String] {
        chinaStore.items(for: selectedTab)
    }

    private var filteredItems: [String] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return allItemsInTab }
        return allItemsInTab.filter { displayName(for: $0).localizedCaseInsensitiveContains(q) || $0.localizedCaseInsensitiveContains(q) }
    }

    private var addSuggestions: [ChinaGeoFeature] {
        let q = newItemText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return Array(candidatePool.filter { feat in
            let matchesName = feat.name.localizedCaseInsensitiveContains(q)
            if !matchesName { return false }
            if selectedTab == .municipality {
                return ChinaRegionsStore.municipalityNames.contains(feat.name)
            } else if selectedTab == .province || selectedTab == .city {
                return !ChinaRegionsStore.municipalityNames.contains(feat.name)
            }
            return true
        }.prefix(8))
    }

    private func displayName(for rawKey: String) -> String {
        if let bar = rawKey.firstIndex(of: "|") {
            return String(rawKey[..<bar])
        }
        return rawKey
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 1. 可折叠的 GitHub 同步与足迹匹配配置（默认收起，避免误触拉取和推送）
                if showSyncConfig {
                    collapsibleSyncPanel
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // 1.5 内联搜索栏（替代 iOS 16 .searchable，彻底避免展开同步面板时与 UISearchController 重叠及列表高度塌陷）
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    TextField("搜索\(selectedTab.title)…", text: $searchText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, showSyncConfig ? 0 : 8)
                .padding(.bottom, 4)

                // 2. 四大下划线标签栏：区县 / 城市 / 省份 / 直辖市（当前标签附带计数角标）
                HStack(spacing: 0) {
                    ForEach(ChinaRegionsStore.ManageTab.allCases) { tab in
                        let active = selectedTab == tab
                        Button {
                            guard selectedTab != tab else { return }
                            Haptics.selection()
                            selectedTab = tab
                            searchText = ""
                            newItemText = ""
                        } label: {
                            VStack(spacing: 8) {
                                HStack(spacing: 4) {
                                    Text(tab.title)
                                        .font(.subheadline.weight(active ? .semibold : .regular))
                                        .foregroundColor(active ? .primary : .secondary)
                                    if active {
                                        Text("\(filteredItems.count)")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundColor(.blue)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Color.blue.opacity(0.12), in: Capsule())
                                    }
                                }
                                Rectangle()
                                    .fill(active ? Color.blue : Color.clear)
                                    .frame(height: 2.5)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 6)
                .overlay(alignment: .bottom) {
                    Divider()
                }

            // 5. 已点亮地区卡片列表（右侧红色 × 快速删除）
            ScrollView {
                LazyVStack(spacing: 8) {
                    if filteredItems.isEmpty {
                        Text(searchText.isEmpty ? "暂无已点亮的\(selectedTab.title)" : "没有找到匹配的\(selectedTab.title)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else {
                        ForEach(filteredItems, id: \.self) { rawKey in
                            HStack(spacing: 12) {
                                Text(displayName(for: rawKey))
                                    .font(.body)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    Haptics.light()
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        chinaStore.removeItem(rawKey, from: selectedTab)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(.red)
                                        .frame(width: 34, height: 30)
                                        .background(Color.red.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.leading, 16)
                            .padding(.trailing, 10)
                            .padding(.vertical, 10)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }
            .frame(maxHeight: .infinity)

            // 6. 底部添加栏（支持候选补全 + 手动添加）与同步状态条
            VStack(spacing: 10) {
                if !addSuggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(addSuggestions) { feat in
                                Button {
                                    addFeature(feat)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus")
                                            .font(.caption2.weight(.bold))
                                        Text(feat.name)
                                            .font(.caption.weight(.medium))
                                    }
                                    .foregroundColor(.blue)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.blue.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                HStack(spacing: 10) {
                    TextField(selectedTab.placeholder, text: $newItemText)
                        .font(.subheadline)
                        .submitLabel(.done)
                        .onSubmit { addManualInput() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
                        )

                    Button {
                        addManualInput()
                    } label: {
                        Image(systemName: "plus")
                            .font(.title3.weight(.semibold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 42)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(newItemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(newItemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
                }
                .padding(.horizontal, 16)

                // 底部状态按钮：只展开配置，防止误触直接推送
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        showSyncConfig = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: chinaStore.hasUnsyncedChanges ? "arrow.triangle.2.circlepath" : "checkmark")
                            .font(.subheadline.weight(.semibold))
                        Text(chinaStore.hasUnsyncedChanges ? "有本地改动 · 点此展开 GitHub 同步" : "已是最新")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundColor(chinaStore.hasUnsyncedChanges ? .white : .white.opacity(0.95))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(
                        chinaStore.hasUnsyncedChanges ? Color.blue : Color(.systemGray3),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .padding(.top, 8)
            .background(Color(.systemGroupedBackground))
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("地区管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        showSyncConfig.toggle()
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: showSyncConfig ? "gearshape.fill" : "gearshape")
                            .foregroundColor(showSyncConfig ? .blue : .primary)
                        if chinaStore.hasUnsyncedChanges && !showSyncConfig {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 7, height: 7)
                                .offset(x: 2, y: -2)
                        }
                    }
                }
                .accessibilityLabel("GitHub 同步与足迹匹配设置")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    Haptics.selection()
                    dismiss()
                }
                .fontWeight(.semibold)
            }
        }
        .task(id: selectedTab) {
            let tab = selectedTab
            let loaded = await Task.detached(priority: .utility) { () -> [ChinaGeoFeature] in
                switch tab {
                case .district: return ChinaGeoLoader.loadDistricts()
                case .city: return ChinaGeoLoader.loadCities()
                case .province, .municipality: return ChinaGeoLoader.loadProvinces()
                }
            }.value
            // ⚠️ detached 任务不响应取消：快速切换页签时旧任务可能晚于新任务完成并覆盖，
            // 导致显示的是上一个页签的地理数据。必须查取消并核对页签未变。
            guard !Task.isCancelled, tab == selectedTab else { return }
            candidatePool = loaded
        }
        }
    }

    private var collapsibleSyncPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("GitHub 同步与足迹匹配", systemImage: "icloud.and.arrow.up")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("收起") {
                    withAnimation(.easeInOut(duration: 0.2)) { showSyncConfig = false }
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.blue)
            }

            Button {
                Task {
                    let added = await chinaStore.autoMatch(stays: store.stays, includeDistricts: true)
                    chinaStore.syncMessage = "从足迹新增：\(added.provinces) 省 · \(added.cities) 市 · \(added.districts) 区县"
                }
            } label: {
                HStack {
                    Label("从漫迹足迹自动匹配点亮", systemImage: "sparkles")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if chinaStore.isAutoMatching { ProgressView().scaleEffect(0.85) }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(chinaStore.isAutoMatching)

            VStack(spacing: 8) {
                TextField("仓库（用户名/仓库名）", text: $chinaStore.ghRepo)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                TextField("分支（默认 main）", text: $chinaStore.ghBranch)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                SecureField("GitHub Personal Access Token", text: $chinaStore.ghToken)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack(spacing: 10) {
                Button {
                    Task { await chinaStore.pullFromGitHub() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("从 GitHub 拉取")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.blue)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(chinaStore.isSyncing || !chinaStore.isGitHubConfigured)
                .opacity((chinaStore.isSyncing || !chinaStore.isGitHubConfigured) ? 0.45 : 1)

                Button {
                    Task { await chinaStore.pushToGitHub() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.circle.fill")
                        Text("推送到 GitHub")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(chinaStore.isSyncing || !chinaStore.isGitHubConfigured)
                .opacity((chinaStore.isSyncing || !chinaStore.isGitHubConfigured) ? 0.45 : 1)
            }

            if chinaStore.isSyncing {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.8)
                    Text("正在与 GitHub 通信…").font(.caption).foregroundColor(.secondary)
                }
            }
            if let msg = chinaStore.syncMessage {
                Text(msg).font(.caption).foregroundColor(.green)
            }
            if let err = chinaStore.syncError {
                Text(err).font(.caption).foregroundColor(.red)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func addFeature(_ feat: ChinaGeoFeature) {
        Haptics.light()
        let key = selectedTab == .district ? feat.visitedKey : feat.name
        chinaStore.addItem(key, to: selectedTab)
        newItemText = ""
    }

    private func addManualInput() {
        let trimmed = newItemText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Haptics.light()
        if selectedTab == .district,
           let matched = candidatePool.first(where: { $0.name == trimmed }) {
            chinaStore.addItem(matched.visitedKey, to: .district)
        } else {
            chinaStore.addItem(trimmed, to: selectedTab)
        }
        newItemText = ""
    }
}
