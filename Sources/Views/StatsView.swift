import SwiftUI
import Charts
import UIKit

/// 1:1 Original PathTracker (漫迹) Stats Page adapted for iOS 16.
struct StatsView: View {
    @Binding var showingSettings: Bool
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var modalRouter = RootModalRouter.shared

    enum Period: String, CaseIterable, Identifiable {
        case week = "周"
        case month = "月"
        case year = "年"
        var id: String { rawValue }
    }

    @State private var period: Period = .week
    @State private var selectedMode: MovementMode?
    private enum ActiveFullScreen: String, Identifiable {
        case allRoutesMap, yearReport
        var id: String { rawValue }
    }
    @State private var activeFullScreen: ActiveFullScreen?
    @State private var cachedGroundMeters: Double = 0
    @State private var cachedPortrait: WayTravellerPortrait?
    @State private var cachedFirsts: (firsts: [WayLifeFirst], extremes: WayLifeExtremes)?
    @State private var cachedMilestoneProgress: WayMilestoneProgress?
    @State private var cachedPeriodFlightKm: Double = 0
    @State private var cachedPeriodModeStats: [(mode: MovementMode, km: Double, ratio: Double)] = []
    @State private var cachedPeriodTotalKm: Double = 0
    @State private var cachedStackedChartItems: [StackedBarItem] = []

    private struct StackedBarItem: Identifiable {
        let id: String
        let label: String
        let mode: MovementMode
        let km: Double
    }

    private var statsSignature: String {
        "\(store.stays.count)-\(store.chunks.count)-\(store.privacyZones.count)-\(store.stays.first?.id.uuidString ?? "")"
    }

    private var currentYear: Int {
        Calendar.current.component(.year, from: Date())
    }

    private var periodWindow: (start: Date, end: Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let end = cal.date(byAdding: .day, value: 1, to: today) ?? Date()
        switch period {
        case .week:
            let start = cal.date(byAdding: .day, value: -6, to: today) ?? today
            return (start, end)
        case .month:
            let start = cal.date(byAdding: .day, value: -29, to: today) ?? today
            return (start, end)
        case .year:
            let startOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
            let start = cal.date(byAdding: .month, value: -11, to: startOfMonth) ?? today
            return (start, end)
        }
    }

    private var periodFlightKm: Double { cachedPeriodFlightKm }
    private var periodModeStats: [(mode: MovementMode, km: Double, ratio: Double)] { cachedPeriodModeStats }
    private var periodTotalKm: Double { cachedPeriodTotalKm }
    private var stackedChartItems: [StackedBarItem] { cachedStackedChartItems }

    private nonisolated static func computePeriodMetrics(chunks: [TrackChunk], period: Period) -> (flightKm: Double, totalKm: Double, modeStats: [(mode: MovementMode, km: Double, ratio: Double)], chartItems: [StackedBarItem]) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let end = cal.date(byAdding: .day, value: 1, to: today) ?? Date()
        let start: Date
        switch period {
        case .week:
            start = cal.date(byAdding: .day, value: -6, to: today) ?? today
        case .month:
            start = cal.date(byAdding: .day, value: -29, to: today) ?? today
        case .year:
            let startOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
            start = cal.date(byAdding: .month, value: -11, to: startOfMonth) ?? today
        }
        let all = chunks.filter { $0.startDate >= start && $0.startDate < end }
        let ground = all.filter { $0.mode != .flying }
        let flightKm = all.filter { $0.mode == .flying }.reduce(0.0) { $0 + $1.distance } / 1000.0
        let totalKm = ground.reduce(0.0) { $0 + $1.distance } / 1000.0
        let grouped = Dictionary(grouping: ground) { $0.mode }
        let totals = grouped.map { ($0.key, $0.value.reduce(0.0) { $0 + $1.distance } / 1000.0) }
            .filter { $0.1 > 0.05 }
            .sorted { $0.1 > $1.1 }
        let sum = max(0.01, totals.reduce(0.0) { $0 + $1.1 })
        let modeStats = totals.map { ($0.0, $0.1, $0.1 / sum) }

        let weekdayNames = ["", "日", "一", "二", "三", "四", "五", "六"]
        var items: [StackedBarItem] = []
        switch period {
        case .week:
            for offset in (0..<7).reversed() {
                guard let day = cal.date(byAdding: .day, value: -offset, to: today),
                      let next = cal.date(byAdding: .day, value: 1, to: day) else { continue }
                let wd = cal.component(.weekday, from: day)
                let label = (wd >= 1 && wd <= 7) ? weekdayNames[wd] : "\(wd)"
                let dayChunks = ground.filter { $0.startDate >= day && $0.startDate < next }
                let byMode = Dictionary(grouping: dayChunks) { $0.mode }
                if byMode.isEmpty {
                    items.append(StackedBarItem(id: "w-\(offset)-empty", label: label, mode: .walking, km: 0))
                } else {
                    for (mode, list) in byMode.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                        let km = list.reduce(0.0) { $0 + $1.distance } / 1000.0
                        items.append(StackedBarItem(id: "w-\(offset)-\(mode.rawValue)", label: label, mode: mode, km: km))
                    }
                }
            }
        case .month:
            for offset in (0..<30).reversed() {
                guard let day = cal.date(byAdding: .day, value: -offset, to: today),
                      let next = cal.date(byAdding: .day, value: 1, to: day) else { continue }
                let label = "\(cal.component(.day, from: day))"
                let dayChunks = ground.filter { $0.startDate >= day && $0.startDate < next }
                let byMode = Dictionary(grouping: dayChunks) { $0.mode }
                if byMode.isEmpty {
                    items.append(StackedBarItem(id: "m-\(offset)-empty", label: label, mode: .walking, km: 0))
                } else {
                    for (mode, list) in byMode.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                        let km = list.reduce(0.0) { $0 + $1.distance } / 1000.0
                        items.append(StackedBarItem(id: "m-\(offset)-\(mode.rawValue)", label: label, mode: mode, km: km))
                    }
                }
            }
        case .year:
            let startOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
            for offset in (0..<12).reversed() {
                guard let m = cal.date(byAdding: .month, value: -offset, to: startOfMonth),
                      let next = cal.date(byAdding: .month, value: 1, to: m) else { continue }
                let label = "\(cal.component(.month, from: m))月"
                let mChunks = ground.filter { $0.startDate >= m && $0.startDate < next }
                let byMode = Dictionary(grouping: mChunks) { $0.mode }
                if byMode.isEmpty {
                    items.append(StackedBarItem(id: "y-\(offset)-empty", label: label, mode: .walking, km: 0))
                } else {
                    for (mode, list) in byMode.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                        let km = list.reduce(0.0) { $0 + $1.distance } / 1000.0
                        items.append(StackedBarItem(id: "y-\(offset)-\(mode.rawValue)", label: label, mode: mode, km: km))
                    }
                }
            }
        }
        return (flightKm, totalKm, modeStats, items)
    }

    private var groundLifetimeMeters: Double {
        cachedGroundMeters
    }

    /// 以下三项全部只在后台算好后才可读。缓存未就绪时返回 nil，
    /// 绝不能在 body 求值时同步兜底计算 —— 那会把三次全量遍历压在首帧主线程上（实测阻塞 250ms）。
    private var portrait: WayTravellerPortrait? { cachedPortrait }

    private var firstsData: (firsts: [WayLifeFirst], extremes: WayLifeExtremes)? { cachedFirsts }

    private var milestoneProgress: WayMilestoneProgress? { cachedMilestoneProgress }

    var body: some View {
        NavigationStack {
            ScrollView {
                // LazyVStack：首屏只构建可见卡片，折叠以下的图表/故事卡等滚动到附近再建，避免一次性把整页压在首帧
                LazyVStack(alignment: .leading, spacing: 16) {
                    AppStoreHeaderBar(title: "统计") {
                        ProfileToolbarButton(showingSettings: $showingSettings, avatarSize: 34)
                    }

                    Picker("周期", selection: $period) {
                        ForEach(Period.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)

                    milestonesSummaryCard
                    yearBannerCard
                    distanceChartCard
                    if !periodModeStats.isEmpty {
                        modeDonutCard
                    }
                    storiesSection
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .onChange(of: period) { _ in selectedMode = nil }
            .task(id: "\(statsSignature)|\(period.rawValue)") {
                let chunksSnap = store.chunks
                let selectedPeriod = period
                let metrics = await Task.detached(priority: .userInitiated) {
                    Self.computePeriodMetrics(chunks: chunksSnap, period: selectedPeriod)
                }.value
                // ⚠️ detached 任务不可取消：切换周期 / 数据变化会重启本 task，但不会中止在飞的后台计算，
                // 旧一轮慢计算晚落地会把过期数据盖到统计页上（下面那个 task 已经有同样的闸门）。
                guard !Task.isCancelled else { return }
                cachedPeriodFlightKm = metrics.flightKm
                cachedPeriodTotalKm = metrics.totalKm
                cachedPeriodModeStats = metrics.modeStats
                cachedStackedChartItems = metrics.chartItems
            }
            .task(id: statsSignature) {
                let staysSnap = store.stays
                let chunksSnap = store.chunks
                let zonesSnap = store.privacyZones
                // 这两个值必须在主线程取好再带进后台任务
                let screenScale = UIScreen.main.scale
                let contentWidth = Self.summaryCardContentWidth
                let computed = await Task.detached(priority: .userInitiated) { () -> (Double, WayTravellerPortrait, (firsts: [WayLifeFirst], extremes: WayLifeExtremes), WayMilestoneProgress) in
                    let meters = chunksSnap.filter { $0.mode != .flying }.reduce(0.0) { $0 + $1.distance }
                    let p = WayTravellerPortrait.build(stays: staysSnap, chunks: chunksSnap, privacyZones: zonesSnap)
                    let f = WayLifeFirstsEngine.build(stays: staysSnap)
                    let m = WayMilestoneProgress.build(stays: staysSnap, chunks: chunksSnap)

                    // ⚠️ 徽章位图必须在这里（数据落地**之前**）就烘好。
                    // 旧实现是先赋值 cachedMilestoneProgress、再异步 prewarm，
                    // 于是卡片先带着空徽章出现，图随后一张张补上 —— 就是「奖牌等一下才出现」。
                    // 现在同步烘完再返回，卡片首帧直接命中缓存。
                    let reached = Array(m.reached.prefix(4))
                    let next = m.next.first
                    let count = reached.count + (next == nil ? 0 : 1)
                    guard count > 0 else { return (meters, p, f, m) }
                    let leadPadding: CGFloat = reached.isEmpty ? 0 : 8
                    let size = Self.resolvedBadgeSize(count: count, leadPadding: leadPadding, contentWidth: contentWidth)
                    var requests: [(milestone: WayMilestone, isReached: Bool, progress: Double)] =
                        reached.map { ($0.milestone, true, 0) }
                    if let next {
                        requests.append((next.milestone, false, next.fraction))
                    }
                    WayMilestoneBadgeImageCache.shared.prewarmNow(requests: requests, size: size, scale: screenScale)
                    return (meters, p, f, m)
                }.value
                // ⚠️ detached 任务不可取消：`statsSignature` 变化会重启本 task，但不会中止在飞的后台计算。
                // 旧一轮慢计算晚落地会把过期数据盖到统计页上，且徽章已按旧数据烘过。
                guard !Task.isCancelled else { return }
                cachedGroundMeters = computed.0
                cachedPortrait = computed.1
                cachedFirsts = computed.2
                cachedMilestoneProgress = computed.3
                if let mp = cachedMilestoneProgress {
                    // 里程碑 3D 管线提前预热：等统计页首帧稳定（2s 后）再做，避免跟首屏渲染抢主线程。
                    // 用真实奖牌场景强制离屏渲染一帧，把着色器编译/纹理上传吃掉，之后第一次开奖杯不再卡。
                    let leadStatus = mp.reached.first.flatMap { r in mp.all.first { $0.id == r.id } }
                        ?? mp.all.filter(\.isNext).max { $0.fraction < $1.fraction }
                    // ⚠️ 旧的 `Task { @MainActor in … }` 是非结构化任务，视图消失/任务取消后仍会执行，
                    // 而 `warmUp` 内含主线程同步 `view.snapshot()`，会在用户滑到别的页面时卡一下。
                    // 改成在本 task 内直接 await：随 `.task(id:)` 一起取消。
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    await Medal3DViewPool.shared.warmUp(with: leadStatus)
                }
            }
            .fullScreenCover(item: $activeFullScreen, onDismiss: { activeFullScreen = nil }) { cover in
                switch cover {
                case .allRoutesMap:
                    AllRoutesMapScreen()
                case .yearReport:
                    YearReportView()
                }
            }
            .onAppear {
                consumeYearReportDeepLinkIfNeeded()
            }
            .onChange(of: modalRouter.wantsYearReport) { wants in
                if wants { consumeYearReportDeepLinkIfNeeded() }
            }
        }
    }

    private func consumeYearReportDeepLinkIfNeeded() {
        guard modalRouter.wantsYearReport else { return }
        modalRouter.wantsYearReport = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            activeFullScreen = .yearReport
        }
    }

    // MARK: - 1. 走过的路 Dark Gold-Trails Card

    private var allRoutesBannerCard: some View {
        Button {
            activeFullScreen = .allRoutesMap
        } label: {
            ZStack(alignment: .trailing) {
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.07, blue: 0.15), Color(red: 0.09, green: 0.11, blue: 0.22)],
                    startPoint: .leading,
                    endPoint: .trailing
                )

                AllRoutesGoldArtwork()
                    .frame(width: 170, height: 104)

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("走过的路")
                            .font(.system(.title3, design: .serif).weight(.bold))
                            .foregroundColor(.white)
                        Text("今天、本周、本月、今年，\n所有轨迹叠在一张地图上")
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.72))
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.55))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 18)
            }
            .frame(minHeight: 96)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(PressableStyle())
    }

    // MARK: - 2. 年度足迹 Card

    private var yearBannerCard: some View {
        Button {
            activeFullScreen = .yearReport
        } label: {
            HStack(spacing: 14) {
                Text(String(currentYear))
                    .font(.system(size: 18, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
                    .frame(width: 68, height: 56)
                    .background(
                        LinearGradient(colors: [Color(red: 1.0, green: 0.65, blue: 0.22), Color.orange], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text("年度足迹")
                        .font(.headline)
                        .foregroundColor(.primary)
                    // 不写死换行：页宽收窄后硬编码 \n 会叠成三行，交给系统按可用宽度自然折行
                    Text("这一年走了多远、去了哪里，可以分享")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(PressableStyle())
    }


    // MARK: - 4. 移动距离 Stacked Bar Chart Card

    private var distanceChartCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Label("移动距离", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.blue)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.formatKm(periodTotalKm))
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                    Text("合计 · 不含飞行")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }

            if !periodModeStats.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(periodModeStats, id: \.mode) { item in
                            HStack(spacing: 5) {
                                Image(systemName: item.mode.symbol)
                                    .font(.caption.weight(.bold))
                                Text(Self.formatKm(item.km))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                            }
                            .foregroundColor(item.mode.color)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(item.mode.color.opacity(0.14), in: Capsule())
                        }
                    }
                }
            }

            Chart(stackedChartItems) { item in
                BarMark(
                    x: .value("时间", item.label),
                    y: .value("公里", item.km)
                )
                .foregroundStyle(item.mode.color)
                .cornerRadius(4)
            }
            .animation(.easeInOut(duration: 0.25), value: period)
            .frame(height: 195)
            .chartYAxis {
                AxisMarks(position: .trailing) { val in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = val.as(Double.self) {
                            Text("\(SafeNumber.int(v, rounding: .toNearestOrAwayFromZero)) 公里")
                                .font(.caption2)
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - 5. 出行方式 1:1 Original Segmented Sector Donut Ring (Screenshot 1)

    private var modeDonutCard: some View {
        let stats = periodModeStats
        let focus = selectedMode.flatMap { m in stats.first { $0.mode == m } }

        return VStack(alignment: .leading, spacing: 14) {
            Text("出行方式")
                .font(.headline)

            HStack(spacing: 20) {
                ZStack {
                    OriginalModeDonutView(
                        slices: stats.map { (mode: $0.mode, color: $0.mode.color, ratio: $0.ratio) },
                        selectedMode: selectedMode
                    )
                    .frame(width: 132, height: 132)

                    VStack(spacing: 1) {
                        if let focus {
                            Image(systemName: focus.mode.symbol)
                                .font(.caption.weight(.bold))
                                .foregroundColor(focus.mode.color)
                            Text("\(SafeNumber.int(focus.ratio * 100, rounding: .toNearestOrAwayFromZero))%")
                                .font(.system(.title3, design: .rounded).weight(.bold))
                                .monospacedDigit()
                        } else {
                            Text(Self.formatKm(periodTotalKm))
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                                .monospacedDigit()
                                .multilineTextAlignment(.center)
                                .minimumScaleFactor(0.65)
                            Text("地面合计")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(width: 72)
                }

                VStack(spacing: 6) {
                    ForEach(stats.prefix(5), id: \.mode) { item in
                        let isSelected = (selectedMode == item.mode)
                        Button {
                            Haptics.selection()
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                                selectedMode = isSelected ? nil : item.mode
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.mode.symbol)
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.white)
                                    .frame(width: 26, height: 26)
                                    .background(
                                        LinearGradient(colors: [item.mode.color.opacity(0.85), item.mode.color], startPoint: .top, endPoint: .bottom),
                                        in: Circle()
                                    )
                                Text(item.mode.title)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                Spacer(minLength: 4)
                                Text(Self.formatKm(item.km))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? item.mode.color.opacity(0.14) : Color.clear)
                            )
                            .opacity(selectedMode == nil || isSelected ? 1.0 : 0.45)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if periodFlightKm > 0.5 {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: MovementMode.flying.symbol)
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 26, height: 26)
                        .background(MovementMode.flying.color, in: Circle())
                    Text("另有飞行")
                        .font(.subheadline)
                    Spacer(minLength: 4)
                    Text(Self.formatKm(periodFlightKm))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 8)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }


    // MARK: - 7. 你的故事 Section (1:1 Original Portrait + Silk Road Journey + Firsts)

    private var storiesSection: some View {
        // 画像/首次/极值同样等后台算好，首帧不同步兜底
        guard let p = portrait else {
            return AnyView(
                VStack(alignment: .leading, spacing: 14) {
                    Text("你的故事")
                        .font(.title3.bold())
                        .padding(.horizontal, 4)
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                        .frame(height: 160)
                }
            )
        }
        let fd = firstsData
        return AnyView(
            VStack(alignment: .leading, spacing: 14) {
                Text("你的故事")
                    .font(.title3.bold())
                    .padding(.horizontal, 4)

                WayPortraitCardView(portrait: p)
                WayJourneyCardView(groundMeters: groundLifetimeMeters)
                if let fd, !fd.firsts.isEmpty {
                    WayFirstsCardView(firsts: fd.firsts, extremes: fd.extremes)
                }
            }
        )
    }

    // MARK: - 8. 里程碑 Summary Card (1:1 Original Illustrated Badges)

    /// 里程碑摘要卡。
    ///
    /// ⚠️ 旧实现在缓存未就绪时返回一张「标题 + 67pt 灰块」的占位卡，与真实卡结构不同：
    /// 真实卡多出「下一个」那一行、徽章行也更高，于是数据一到整页内容被往下顶一截。
    /// 现在占位与真实卡**共用同一个骨架**（同样的标题行 / 徽章行高度 / 下一行高度），
    /// 只是内容为空 —— 数据到达时卡片高度不变，页面不会跳动。
    @ViewBuilder
    private var milestonesSummaryCard: some View {
        let mp = milestoneProgress
        let reached = Array(mp?.reached.prefix(4) ?? [])
        let next = mp?.next.first
        let body = summaryCardBody(
            reached: reached,
            next: next,
            countText: mp.map { "\($0.reached.count) / \($0.all.count)" } ?? " "
        )
        // ⚠️ 这里原先是 `AnyView(Group { ... })`。AnyView 会**擦除类型身份**，
        // SwiftUI 无法 diff，只能把整棵子树拆掉重建 —— 里程碑页已经推入导航栈时，
        // 父视图每次因 store 变化重求值都会把那个正在被滑动的页面整个重建一遍。
        // 改用 @ViewBuilder 让 if/else 分支保留各自的具体类型，结构变化才能被正常 diff。
        if let mp {
            NavigationLink {
                WayMilestonesDetailView(progress: mp)
            } label: {
                body
            }
            .buttonStyle(PressableStyle())
        } else {
            body
        }
    }

    private func summaryCardBody(
        reached: [WayMilestoneProgress.Status],
        next: WayMilestoneProgress.Status?,
        countText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("里程碑")
                    .font(.title3.bold())
                    .foregroundColor(.primary)
                Spacer()
                Text(countText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }

            // 徽章行必须按可用宽度自适应：固定 58pt × 5 枚的最小宽度是 328pt，
            // 超过卡片内容区 311pt，会把整个 VStack 撑宽约 17pt，
            // 导致标题与头像比其它页左右各外扩 8pt（此前「统计」页标题错位的根因）。
            //
            // ⚠️ 尺寸公式必须与预热时用的完全一致 —— 缓存键里带 size，差 1pt 就是未命中，
            // 徽章又会退回「先出卡片、后补图」。所以这里不再用 GeometryReader（它的宽度
            // 在预热时拿不到），而是统一走 `resolvedBadgeSize(...)` 这一个入口。
            let badgeCount = reached.count + (next == nil ? 0 : 1)
            let leadPadding: CGFloat = reached.isEmpty ? 0 : 8
            let badgeSize = Self.resolvedBadgeSize(
                count: badgeCount,
                leadPadding: leadPadding,
                contentWidth: Self.summaryCardContentWidth
            )
            HStack(alignment: .top, spacing: Self.summaryBadgeSpacing) {
                ForEach(reached) { item in
                    WayMilestoneBadge(milestone: item.milestone, isReached: true, size: badgeSize)
                }
                if let next {
                    WayMilestoneBadge(milestone: next.milestone, isReached: false, progress: next.fraction, size: badgeSize)
                        .padding(.leading, leadPadding)
                }
                Spacer(minLength: 0)
            }
            .frame(height: Self.summaryBadgeSize * 1.16, alignment: .top)

            // 「下一个」行：没有下一枚时也要占住同样的高度，否则卡片高度会随数据变化。
            if let next {
                // ⚠️ 必须走 SafeNumber：`next.current` 来自 chunk.distance 累加，
                // 脏数据（NaN/Infinity）会让 Int(Double) 直接触发运行时陷阱（SIGTRAP）。
                let curVal = SafeNumber.int(next.current)
                HStack(spacing: 6) {
                    Text("下一个")
                        .foregroundColor(.secondary)
                    Text(next.milestone.title)
                        .fontWeight(.semibold)
                        .foregroundColor(.primary)
                    Spacer()
                    Text("\(Self.formattedInt(curVal)) / \(Self.formattedInt(next.milestone.threshold))")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                .font(.subheadline)
            } else {
                // `.hidden()` 保留布局占位但不可见，高度与真实行完全一致
                Text("下一个")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .hidden()
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    /// 里程碑摘要卡徽章的目标尺寸（上限）。5 枚徽章 + 间距 + 前导缩进在 375pt 宽下最多可用 279pt，
    /// 取 54pt 保证不撑宽父容器（更窄设备上会继续收缩）。
    nonisolated private static let summaryBadgeSize: CGFloat = 54
    nonisolated private static let summaryBadgeSpacing: CGFloat = 6
    /// 卡片内容区宽度：屏幕宽 - 列表左右各 16 - 卡片自身左右各 16。
    private static var summaryCardContentWidth: CGFloat {
        UIScreen.main.bounds.width - 64
    }

    /// 徽章实际尺寸。布局与预热**共用这一个函数** —— 缓存键里带 size，
    /// 两边算出来差 1pt 就是未命中，徽章会退回「先出卡片、后补图」。
    ///
    /// `contentWidth` 必须显式传入：默认值里要读 `UIScreen`（主线程隔离），
    /// 放在默认参数里会让后台调用点被推断成 async。
    /// `nonisolated`：StatsView 整体是 MainActor 隔离的，后台任务里调用必须显式放开。
    nonisolated private static func resolvedBadgeSize(count: Int, leadPadding: CGFloat, contentWidth: CGFloat) -> CGFloat {
        let n = CGFloat(max(1, count))
        let avail = contentWidth - summaryBadgeSpacing * max(0, n - 1) - leadPadding
        return max(34, min(summaryBadgeSize, floor(avail / n)))
    }

    private static func formattedInt(_ n: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }

    private static func formatKm(_ km: Double) -> String {
        if km >= 10 {
            return "\(formattedInt(SafeNumber.int(km, rounding: .toNearestOrAwayFromZero))) 公里"
        }
        return String(format: "%.1f 公里", km)
    }

}

// MARK: - 1:1 Original Thick Rounded Sector Donut (Replicating iOS 17 SectorMark on iOS 16)

private struct OriginalModeDonutView: View {
    let slices: [(mode: MovementMode, color: Color, ratio: Double)]
    let selectedMode: MovementMode?

    var body: some View {
        Canvas { context, size in
            drawSectors(in: context, size: size)
        }
    }

    private func drawSectors(in context: GraphicsContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
        let maxR = min(size.width, size.height) / 2.0
        let gapRad: Double = slices.count > 1 ? 0.065 : 0.0
        let cornerR: CGFloat = 5.0
        var startAngle = -Double.pi / 2.0

        for slice in slices {
            let sweep = slice.ratio * 2.0 * Double.pi
            let endAngle = startAngle + sweep
            let isSelected = (selectedMode == slice.mode)
            let isDimmed = (selectedMode != nil && !isSelected)
            let outerR = maxR * (isSelected ? 0.98 : 0.90)
            let innerR = maxR * 0.58

            let a0 = startAngle + gapRad / 2.0
            let a1 = max(a0 + 0.03, endAngle - gapRad / 2.0)
            let sectorPath = roundedSectorPath(
                center: center,
                innerRadius: innerR,
                outerRadius: outerR,
                startAngle: a0,
                endAngle: a1,
                cornerRadius: cornerR
            )

            let topColor = slice.color.opacity(isDimmed ? 0.28 : 0.88)
            let bottomColor = slice.color.opacity(isDimmed ? 0.28 : 1.0)
            context.fill(
                sectorPath,
                with: .linearGradient(
                    Gradient(colors: [topColor, bottomColor]),
                    startPoint: CGPoint(x: center.x, y: center.y - outerR),
                    endPoint: CGPoint(x: center.x, y: center.y + outerR)
                )
            )
            startAngle = endAngle
        }
    }

    private func roundedSectorPath(
        center: CGPoint,
        innerRadius: CGFloat,
        outerRadius: CGFloat,
        startAngle: Double,
        endAngle: Double,
        cornerRadius: CGFloat
    ) -> Path {
        let span = endAngle - startAngle
        let cr = min(cornerRadius, (outerRadius - innerRadius) * 0.42, CGFloat(span) * innerRadius * 0.35)
        let outerInset = Double(cr / max(outerRadius, 1))
        let innerInset = Double(cr / max(innerRadius, 1))

        func pt(_ r: CGFloat, _ a: Double) -> CGPoint {
            CGPoint(x: center.x + r * CGFloat(cos(a)), y: center.y + r * CGFloat(sin(a)))
        }

        var path = Path()
        if span >= 2.0 * Double.pi - 0.02 {
            path.addArc(center: center, radius: outerRadius, startAngle: .radians(0), endAngle: .radians(2 * .pi), clockwise: false)
            path.addArc(center: center, radius: innerRadius, startAngle: .radians(2 * .pi), endAngle: .radians(0), clockwise: true)
            path.closeSubpath()
            return path
        }

        path.move(to: pt(outerRadius - cr, startAngle))
        path.addQuadCurve(to: pt(outerRadius, startAngle + outerInset), control: pt(outerRadius, startAngle))
        path.addArc(
            center: center,
            radius: outerRadius,
            startAngle: .radians(startAngle + outerInset),
            endAngle: .radians(endAngle - outerInset),
            clockwise: false
        )
        path.addQuadCurve(to: pt(outerRadius - cr, endAngle), control: pt(outerRadius, endAngle))
        path.addLine(to: pt(innerRadius + cr, endAngle))
        path.addQuadCurve(to: pt(innerRadius, endAngle - innerInset), control: pt(innerRadius, endAngle))
        path.addArc(
            center: center,
            radius: innerRadius,
            startAngle: .radians(endAngle - innerInset),
            endAngle: .radians(startAngle + innerInset),
            clockwise: true
        )
        path.addQuadCurve(to: pt(innerRadius + cr, startAngle), control: pt(innerRadius, startAngle))
        path.closeSubpath()
        return path
    }
}

private struct AllRoutesGoldArtwork: View {
    var body: some View {
        Canvas { context, size in
            drawGoldRoutes(in: context, size: size)
        }
    }

    private func drawGoldRoutes(in context: GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let hub = CGPoint(x: w * 0.56, y: h * 0.50)
        let gold = Color(red: 1.0, green: 0.78, blue: 0.36)

        let curves: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: 0, y: h * 0.12), CGPoint(x: w * 0.30, y: h * 0.42), hub),
            (CGPoint(x: 0, y: h * 0.86), CGPoint(x: w * 0.34, y: h * 0.62), hub),
            (hub, CGPoint(x: w * 0.78, y: h * 0.20), CGPoint(x: w, y: h * 0.08)),
            (hub, CGPoint(x: w * 0.76, y: h * 0.74), CGPoint(x: w, y: h * 0.94)),
            (CGPoint(x: w * 0.22, y: 0), CGPoint(x: w * 0.48, y: h * 0.25), hub),
            (hub, CGPoint(x: w * 0.66, y: h * 0.80), CGPoint(x: w * 0.74, y: h))
        ]
        for (start, ctrl, end) in curves {
            var p = Path()
            p.move(to: start)
            p.addQuadCurve(to: end, control: ctrl)
            context.stroke(p, with: .color(gold.opacity(0.35)), lineWidth: 1.4)
        }

        let glowRect = CGRect(x: hub.x - 24, y: hub.y - 24, width: 48, height: 48)
        context.fill(Path(ellipseIn: glowRect), with: .color(gold.opacity(0.18)))
        let dotRect = CGRect(x: hub.x - 4, y: hub.y - 4, width: 8, height: 8)
        context.fill(Path(ellipseIn: dotRect), with: .color(gold))
    }
}
