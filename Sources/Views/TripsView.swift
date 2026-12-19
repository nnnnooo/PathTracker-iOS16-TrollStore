import SwiftUI
import MapKit
import Photos
import PhotosUI
import CoreText
import UserNotifications
import UIKit

@MainActor
private final class TripsComputedCache {
    static let shared = TripsComputedCache()
    var signature: String = ""
    var discovered: [TripsView.DiscoveredCardData] = []
    var yearGroups: [TripsView.YearGroupModel] = []
    var recordingCards: [TripsView.TripCardModel] = []
}

struct TripsView: View {
    @Binding var showingSettings: Bool
    var replayToken: Int = 0
    @EnvironmentObject private var store: DataStore
    @Environment(\.colorScheme) private var colorScheme

    fileprivate struct DiscoveredCardData: Identifiable, Sendable {
        let item: TripFinder.DiscoveredTrip
        let coordinates: [CLLocationCoordinate2D]
        var id: String { item.id }
    }

    fileprivate struct TripCityPin: Identifiable, Sendable {
        let id: String
        let name: String
        let center: CLLocationCoordinate2D
        let days: Int
        let firstArrival: Date
    }

    fileprivate struct TripCardModel: Identifiable, Sendable {
        let trip: Trip
        let distance: Double
        let stayCount: Int
        let cities: [TripCityPin]
        let coordinates: [CLLocationCoordinate2D]
        let routePoints: [CLLocationCoordinate2D]
        let days: Int
        var id: UUID { trip.id }
    }

    fileprivate struct YearGroupModel: Identifiable, Sendable {
        let year: Int
        let totalDays: Int
        let cards: [TripCardModel]
        var id: Int { year }
    }

    private enum ActiveSheet: Identifiable {
        case newRecording
        case newTrip
        case tripsCalendar
        case allDiscovered
        case mergeTrips

        var id: Int {
            switch self {
            case .newRecording: return 0
            case .newTrip: return 1
            case .tripsCalendar: return 2
            case .allDiscovered: return 3
            case .mergeTrips: return 4
            }
        }
    }

    @State private var tab = 0 // 0 = 旅程, 1 = 记录
    @State private var selectedYear: Int = 0 // 0 = 全部
    @State private var activeSheet: ActiveSheet?
    /// 等待呈现栈空闲后再弹窗的挂起任务。必须持有并在不需要时取消：
    /// 否则连点日历后立刻关掉弹窗，尚未到期的回调会把 `activeSheet` 从 nil 重新设回去，
    /// 弹窗在用户关闭后自动重现；切走 tab 后回调还会把弹窗弹在别的页面上。
    @State private var pendingSheetTask: Task<Void, Never>?
    /// 加号下拉菜单是否展开。必须走全局 router：菜单展开时要吞掉下层一切手势
    /// （旅程卡片 / 滚动 / 底部标签栏），否则点旅程卡片会「既关菜单又进详情页」。
    /// 标签栏那一层的遮罩挂在 RootTabView，见 `TripsPlusMenuRouter`。
    @ObservedObject private var plusMenu = TripsPlusMenuRouter.shared
    private enum CalendarNavTarget: Hashable {
        case trip(Trip)
        case day(Date)
    }

    @State private var navPath = NavigationPath()
    @State private var pendingCalendarNavTarget: CalendarNavTarget?
    @State private var dismissedDiscoveredIDs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "wt16.trips.dismissedDiscovered") ?? [])
    @State private var discovered: [DiscoveredCardData] = TripsComputedCache.shared.discovered
    @State private var yearGroups: [YearGroupModel] = TripsComputedCache.shared.yearGroups
    @State private var recordingCards: [TripCardModel] = TripsComputedCache.shared.recordingCards
    @State private var hasLoadedOnce: Bool = !TripsComputedCache.shared.signature.isEmpty

    private var visibleDiscovered: [DiscoveredCardData] {
        discovered.filter { !dismissedDiscoveredIDs.contains($0.id) }
    }

    private var savedTripsCount: Int {
        store.trips.filter { !$0.isRecording }.count
    }
    private var savedRecordingsCount: Int {
        store.trips.filter { $0.isRecording }.count
    }

    private var filteredYearGroups: [YearGroupModel] {
        if selectedYear == 0 { return yearGroups }
        let matched = yearGroups.filter { $0.year == selectedYear }
        return matched.isEmpty ? yearGroups : matched
    }

    /// `.task(id:)` 的签名。必须是 O(1)：它在每次 body 求值时都会被重算，
    /// 而 body 会随 store 的任意 @Published 变化重算（包括本 tab 不可见时）。
    /// 原实现遍历全部 trips 做 6 次 hasher.combine，trips 多了就是持续的主线程开销。
    /// 改用 store.tripsRevision（任何 trips 变更都会 +1），语义不变但不再遍历。
    private var tripsContentSignature: String {
        "\(store.stays.count)|\(store.chunks.count)|\(store.tripsRevision)"
    }

    /// 菜单收起后等呈现栈空闲再弹窗。与日历按钮同一条路径：
    /// 面板淡出动画还没结束就 present 带 detent 的 sheet，detent 起始位置会算错而从上方掉落。
    private func presentSheetAfterMenu(_ sheet: ActiveSheet) {
        pendingSheetTask?.cancel()
        pendingSheetTask = PresentationScheduler.whenReady {
            activeSheet = sheet
        }
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    AppStoreHeaderBar(title: "旅程") {
                        TripsPlusMenuButton(
                            isMenuOpen: $plusMenu.isOpen,
                            discoveredCount: discovered.count,
                            canMergeTrips: savedTripsCount >= 2,
                            onNewTrip: { presentSheetAfterMenu(.newTrip) },
                            onOpenDiscovered: { presentSheetAfterMenu(.allDiscovered) },
                            onMergeTrips: { presentSheetAfterMenu(.mergeTrips) },
                            onNewRecording: { presentSheetAfterMenu(.newRecording) }
                        )

                        Button {
                            Haptics.selection()
                            // ⚠️ 必须等 UIKit 呈现栈空闲再弹：`.presentationDetents` 在 iOS 16 上
                            // 遇到上一个转场还没彻底结束时，detent 的起始位置会算错，
                            // 表现为日历弹窗「从上面往下掉」而不是从底部滑入。
                            // 快速连点、或刚关掉上一个 sheet 立刻再点时最容易命中。
                            // 连点时先取消上一个挂起任务，否则用户关掉弹窗后未到期的回调会把它重新弹出来。
                            pendingSheetTask?.cancel()
                            pendingSheetTask = PresentationScheduler.whenReady {
                                activeSheet = .tripsCalendar
                            }
                        } label: {
                            Image(systemName: "calendar")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.accentColor)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("旅程日历")

                        ProfileToolbarButton(showingSettings: $showingSettings, avatarSize: 34)
                    }

                    TripsActiveRecordingBanner()

                    Picker("类型", selection: $tab) {
                        Text("旅程 \(savedTripsCount)").tag(0)
                        Text("记录 \(savedRecordingsCount)").tag(1)
                    }
                    .pickerStyle(.segmented)

                    if tab == 0 {
                        if !visibleDiscovered.isEmpty {
                            discoveredSection
                        }
                        if savedTripsCount == 0 {
                            VStack(spacing: 12) {
                                Image(systemName: "suitcase")
                                    .font(.system(size: 40, weight: .light))
                                    .foregroundColor(.secondary.opacity(0.45))
                                Text("旅程把几天的轨迹、地点和照片收在一起。也可以为已经过去的日子补建旅程，轨迹会自动归入。")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 16)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 34)
                        } else {
                            // ⚠️ 这里曾经有一个 `ProgressView("正在整理旅程…")` 的加载态。
                            // 首次计算通常几十毫秒就结束，加载态只会「闪一下」然后被卡片顶掉，
                            // 观感比空白更难受。计算结果直接来自 TripsComputedCache（跨页面常驻），
                            // 所以这里直接渲染内容，算完自然出现即可。
                            // 原版年份筛选横向胶囊栏（全部 N | 2026 M | 2025 K ...）
                            if yearGroups.count > 1 {
                                yearFilterStrip
                            }

                            ForEach(filteredYearGroups) { group in
                                LazyVStack(alignment: .leading, spacing: 12) {
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(String(group.year))
                                            .font(.system(size: 28, weight: .heavy, design: .rounded))
                                        Text("\(group.cards.count) 段 · \(group.totalDays) 天")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(.secondary)
                                    }
                                    .padding(.horizontal, 4)
                                    .padding(.top, 2)

                                    ForEach(group.cards) { model in
                                        NavigationLink {
                                            TripDetailView(trip: model.trip)
                                        } label: {
                                            OriginalTripCardView(model: model, replayToken: replayToken)
                                        }
                                        .buttonStyle(PressableStyle())
                                    }
                                }
                            }
                        }
                    } else {
                        if savedRecordingsCount == 0 {
                            emptyCard(
                                icon: "figure.hiking",
                                title: "还没有运动记录",
                                subtitle: "徒步、跑步、骑行时可点右上角「开始高精度记录」，记录路线、配速与爬升。"
                            )
                        } else {
                            ForEach(recordingCards) { model in
                                NavigationLink {
                                    TripDetailView(trip: model.trip)
                                } label: {
                                    recordingCard(model)
                                }
                                .buttonStyle(PressableStyle())
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .scrollIndicators(.hidden)
            .toolbar(.hidden, for: .navigationBar)
            .onChange(of: tab) { _ in selectedYear = 0 }
            .sheet(item: $activeSheet, onDismiss: {
                activeSheet = nil
                // 弹窗已经关掉：此前挂起的「等空闲后弹窗」任务必须作废，
                // 否则它到期后会把 activeSheet 从 nil 重新设回去，弹窗自动重现。
                pendingSheetTask?.cancel()
                pendingSheetTask = nil
                if let target = pendingCalendarNavTarget {
                    pendingCalendarNavTarget = nil
                    PresentationScheduler.whenReady {
                        navPath.append(target)
                    }
                }
            }) { sheet in
                switch sheet {
                case .newRecording:
                    NewRecordingSheet()
                case .newTrip:
                    NewTripSheet()
                case .tripsCalendar:
                    TripsCalendarSheet(
                        onSelectTrip: { trip in
                            pendingCalendarNavTarget = .trip(trip)
                        },
                        onSelectDay: { day in
                            pendingCalendarNavTarget = .day(day)
                        }
                    )
                case .allDiscovered:
                    AllDiscoveredTripsSheet(
                        allItems: discovered.map(\.item),
                        dismissedIDs: dismissedDiscoveredIDs,
                        onSave: { saveDiscovered($0) },
                        onDismissItem: { dismissDiscovered($0.id) },
                        onRestoreItem: { restoreDiscovered($0.id) },
                        onRestoreAllDismissed: { restoreAllDismissedDiscovered() }
                    )
                case .mergeTrips:
                    MergeTripsSheet()
                }
            }
            // 使用值类型 NavigationPath + navigationDestination(for:)，避免 iOS 16 下 isPresented 计算绑定推入空白页
            .navigationDestination(for: CalendarNavTarget.self) { target in
                switch target {
                case .trip(let trip):
                    TripDetailView(trip: trip)
                case .day(let day):
                    DayDetailPage(date: day)
                }
            }
            .task(id: tripsContentSignature) {
                let sig = tripsContentSignature
                if TripsComputedCache.shared.signature == sig && hasLoadedOnce {
                    return
                }
                let staysSnapshot = store.stays
                let tripsSnapshot = store.trips
                let chunksSnapshot = store.chunks
                #if DEBUG
                let tCompute = CFAbsoluteTimeGetCurrent()
                #endif
                let computed = await Task.detached(priority: .userInitiated) { () -> ([DiscoveredCardData], [YearGroupModel], [TripCardModel]) in
                    let cal = Calendar.current

                    let found = TripFinder.discover(from: staysSnapshot, existingTrips: tripsSnapshot)
                    let discCards: [DiscoveredCardData] = found.map { item in
                        let coords = staysSnapshot
                            .filter { $0.arrival >= item.startDate && $0.arrival <= item.endDate }
                            .prefix(12)
                            .map { $0.coordinate.onMap }
                        return DiscoveredCardData(item: item, coordinates: Array(coords))
                    }

                    func makeCard(_ trip: Trip) -> TripCardModel {
                        let end = trip.endDate ?? Date()
                        let tripStays = staysSnapshot.filter { $0.arrival >= trip.startDate && $0.arrival <= end }
                        let tripChunks = chunksSnapshot.filter {
                            $0.tripID == trip.id || ($0.endDate >= trip.startDate && $0.startDate <= end)
                        }
                        let dist = tripChunks.reduce(0.0) { $0 + $1.distance }
                        let byCity = Dictionary(grouping: tripStays.filter { ($0.city?.isEmpty == false) }) { $0.city! }
                        let cityPins: [TripCityPin] = byCity.map { name, list in
                            let lat = list.map(\.latitude).reduce(0, +) / Double(list.count)
                            let lon = list.map(\.longitude).reduce(0, +) / Double(list.count)
                            let dCount = max(1, Set(list.map { cal.startOfDay(for: $0.arrival) }).count)
                            let firstArrival = list.map(\.arrival).min() ?? .distantFuture
                            return TripCityPin(
                                id: name,
                                name: name,
                                center: CLLocationCoordinate2D(latitude: lat, longitude: lon).onMap,
                                days: dCount,
                                firstArrival: firstArrival
                            )
                        }.sorted {
                            if $0.days != $1.days { return $0.days > $1.days }
                            if $0.firstArrival != $1.firstArrival { return $0.firstArrival < $1.firstArrival }
                            return $0.name < $1.name
                        }

                        let coords = Array(tripStays.prefix(20).map { $0.coordinate.onMap })
                        let routePts = tripChunks.prefix(6).flatMap { chunk -> [CLLocationCoordinate2D] in
                            let pts = chunk.points
                            let step = max(1, pts.count / 25)
                            return stride(from: 0, to: pts.count, by: step).map { pts[$0].coordinate.onMap }
                        }
                        let lastDay = max(trip.startDate, end.addingTimeInterval(-1))
                        let d = max(1, (cal.dateComponents([.day], from: cal.startOfDay(for: trip.startDate), to: cal.startOfDay(for: lastDay)).day ?? 0) + 1)
                        return TripCardModel(
                            trip: trip,
                            distance: dist,
                            stayCount: tripStays.count,
                            cities: cityPins,
                            coordinates: coords,
                            routePoints: routePts,
                            days: d
                        )
                    }

                    let saved = tripsSnapshot.filter { !$0.isRecording }.sorted { $0.startDate > $1.startDate }
                    let grouped = Dictionary(grouping: saved) { cal.component(.year, from: $0.startDate) }
                    let years: [YearGroupModel] = grouped.keys.sorted(by: >).map { yr in
                        let cards = (grouped[yr] ?? []).map(makeCard)
                        let totalDays = cards.reduce(0) { $0 + $1.days }
                        return YearGroupModel(year: yr, totalDays: totalDays, cards: cards)
                    }

                    let recs = tripsSnapshot.filter { $0.isRecording }.sorted { $0.startDate > $1.startDate }.map(makeCard)
                    return (discCards, years, recs)
                }.value
                #if DEBUG
                wtPerfTiming(
                    "旅程页计算",
                    (CFAbsoluteTimeGetCurrent() - tCompute) * 1000.0,
                    "停留 \(staysSnapshot.count) 个 · 旅程 \(tripsSnapshot.count) 段 · 发现 \(computed.0.count) 段",
                    thresholdMs: 300
                )
                #endif
                // ⚠️ detached 任务内部不响应取消（Task.isCancelled 在 detached 里恒为 false），
                // 签名变化会取消本 task 并起新任务；若旧任务晚完成并覆盖状态，用户看到的就是上一版数据。
                guard !Task.isCancelled else { return }

                TripsComputedCache.shared.signature = sig
                TripsComputedCache.shared.discovered = computed.0
                TripsComputedCache.shared.yearGroups = computed.1
                TripsComputedCache.shared.recordingCards = computed.2
                discovered = computed.0
                yearGroups = computed.1
                recordingCards = computed.2
                hasLoadedOnce = true
            }
            // 卡片地图快照预热：先只烘当前配色下的前几张。卡片 init 会直接读内存缓存，
            // 命中就是「一打开就已经有图」，不用等 MKMapSnapshotter 现拉瓦片。
            //
            // ⚠️ id 必须带上卡片数量：冷启动时计算任务正挂在 `await Task.detached` 上，
            // `recordingCards` / `yearGroups` 还是空的；若与计算任务共用 `tripsContentSignature`，
            // 预热任务第一条语句读到的 `all` 就是空数组，本次主打的「一打开就有图」在最常见场景完全无效。
            .task(id: "\(tripsContentSignature)-\(recordingCards.count)-\(yearGroups.count)") {
                let isDark = colorScheme == .dark
                let all = recordingCards + yearGroups.flatMap(\.cards)
                guard !all.isEmpty else { return }
                // 第一遍：把磁盘里已有的快照读回内存（纯文件读，很快）。
                // 内存缓存是 36 条 LRU，所以只预读最靠前的 24 张 —— 也就是用户马上会看到的那几屏。
                let keys = all.prefix(24).map { OriginalTripCardView.mapCacheKey(for: $0, isDark: isDark) }
                await Task.detached(priority: .utility) {
                    for key in keys {
                        if Task.isCancelled { return }
                        _ = TripCardMapCache.shared.loadFromDisk(key)
                    }
                }.value
                // 第二遍：只给最靠前的几张现渲染磁盘里没有的图。
                for card in all.prefix(6) {
                    if Task.isCancelled { return }
                    await OriginalTripCardView.prewarmMap(for: card, isDark: isDark)
                }
            }
            // 加号菜单展开时的全屏遮罩：吞掉下层一切手势（卡片 / 滚动 / 顶栏其它按钮），
            // 点击遮罩只关闭菜单。面板叠在遮罩之上，所以菜单本身仍可点。
            // ⚠️ 遮罩必须挂在 NavigationStack 内、ScrollView 外：挂在 ScrollView 内会跟着滚动，
            // 挂在 NavigationStack 外则盖不住 push 出来的详情页。
            .overlay {
                if plusMenu.isOpen {
                    ZStack(alignment: .topTrailing) {
                        Color.black.opacity(0.001)
                            .ignoresSafeArea()
                            .onTapGesture {
                                Haptics.selection()
                                plusMenu.close()
                            }
                        TripsPlusMenuPanel(
                            discoveredCount: discovered.count,
                            canMergeTrips: savedTripsCount >= 2,
                            // ⚠️ 菜单项同样必须等呈现栈空闲再弹：它们与日历走同一个 `activeSheet` 机制，
                            // 面板淡出动画与 sheet 上滑叠加时，detent 起始位置照样会算错而从上方掉落。
                            onNewTrip: { presentSheetAfterMenu(.newTrip) },
                            onOpenDiscovered: { presentSheetAfterMenu(.allDiscovered) },
                            onMergeTrips: { presentSheetAfterMenu(.mergeTrips) },
                            onNewRecording: { presentSheetAfterMenu(.newRecording) },
                            onClose: {
                                plusMenu.close()
                            }
                        )
                        .padding(.top, 58)
                        .padding(.trailing, 16)
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)))
                    }
                }
            }
            .onDisappear {
                // 离开页面时取消挂起的弹窗任务并收起菜单：否则回调会在用户已经离开后才执行，
                // 把弹窗弹在别的 tab 上；菜单遮罩也会残留在别的页面上导致那一页完全点不动。
                pendingSheetTask?.cancel()
                pendingSheetTask = nil
                plusMenu.close()
            }
        }
    }

    // MARK: - Year Filter Chips (Original 全部 113 | 2026 14 | 2025 23)

    private var yearFilterStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    yearChip(title: "全部", count: savedTripsCount, value: 0)
                        .id(0)
                    ForEach(yearGroups) { group in
                        yearChip(title: String(group.year), count: group.cards.count, value: group.year)
                            .id(group.year)
                    }
                }
                .padding(.vertical, 2)
            }
            .onAppear {
                if selectedYear != 0 {
                    proxy.scrollTo(selectedYear, anchor: .center)
                }
            }
            .onChange(of: selectedYear) { newYear in
                withAnimation(.easeInOut(duration: 0.22)) {
                    proxy.scrollTo(newYear, anchor: .center)
                }
            }
        }
    }

    private func yearChip(title: String, count: Int, value: Int) -> some View {
        let selected = selectedYear == value
        return Button {
            Haptics.selection()
            selectedYear = value
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text("\(count)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .opacity(0.75)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .foregroundColor(selected ? .white : .primary)
            .background(
                selected ? Color.blue : Color(.secondarySystemGroupedBackground),
                in: Capsule()
            )
            .animation(.easeInOut(duration: 0.16), value: selected)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Discovered Trips

    private var discoveredSection: some View {
        let list = visibleDiscovered
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("在足迹里找到 \(list.count) 段旅行")
                        .font(.title3.bold())
                    Text("根据你离开常住地的日子整理出来")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("查看全部") {
                    Haptics.selection()
                    activeSheet = .allDiscovered
                }
                .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(list.prefix(20)) { entry in
                        DiscoveredTripPhotoCard(
                            item: entry.item,
                            coordinates: entry.coordinates,
                            onSave: { saveDiscovered(entry.item) },
                            onDismiss: { dismissDiscovered(entry.id) }
                        )
                    }
                }
            }
        }
    }

    private func dismissDiscovered(_ id: String) {
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.22)) {
            _ = dismissedDiscoveredIDs.insert(id)
        }
        UserDefaults.standard.set(Array(dismissedDiscoveredIDs), forKey: "wt16.trips.dismissedDiscovered")
    }

    private func restoreDiscovered(_ id: String) {
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.22)) {
            dismissedDiscoveredIDs.remove(id)
        }
        UserDefaults.standard.set(Array(dismissedDiscoveredIDs), forKey: "wt16.trips.dismissedDiscovered")
    }

    private func restoreAllDismissedDiscovered() {
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.22)) {
            dismissedDiscoveredIDs.removeAll()
        }
        UserDefaults.standard.set(Array(dismissedDiscoveredIDs), forKey: "wt16.trips.dismissedDiscovered")
    }

    private func saveDiscovered(_ item: TripFinder.DiscoveredTrip) {
        let trip = Trip(
            title: item.title,
            startDate: item.startDate,
            endDate: item.endDate,
            notes: item.cities.joined(separator: " · "),
            coverEmoji: "🧳",
            activityRaw: nil
        )
        store.upsertTrip(trip)
    }

    private func recordingCard(_ model: TripCardModel) -> some View {
        let trip = model.trip
        return HStack(spacing: 14) {
            Text(trip.coverEmoji)
                .font(.title2)
                .frame(width: 48, height: 48)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(trip.title)
                    .font(.headline)
                    .foregroundColor(.primary)
                Text(trip.dateRangeText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("\(Formatters.distance(model.distance)) · \(Formatters.duration(trip.duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func emptyCard(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.largeTitle).foregroundColor(.secondary)
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

// MARK: - 1:1 Original TripCard (Map + City Tags + DateBadge + MiniPile + Fact Pills)

private struct TripCardMapResult {
    struct NamedPin {
        let name: String
        let point: CGPoint // normalized 0...1
    }
    let image: UIImage
    let pins: [NamedPin]
}

enum TripsMemoryCleaner {
    static func releaseMemoryCaches() {
        TripCardMapCache.shared.clearMemory()
        TripCardPhotoCache.shared.clearMemory()
        TripSnapshotCache.shared.clearMemory()
        TripAssetThumbnailCache.shared.clearMemory()
    }
}

private final class TripCardMapCache {
    static let shared = TripCardMapCache()
    private var cache: [String: TripCardMapResult] = [:]
    private var order: [String] = []
    private let lock = NSLock()
    private let diskDir: URL
    private let maxMemoryCount = 36

    private struct DiskPins: Codable {
        let names: [String]?
        let xs: [Double]
        let ys: [Double]
    }

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        diskDir = caches.appendingPathComponent("TripCardMaps", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    private func safeKey(_ key: String) -> String {
        key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    func clearMemory() {
        lock.lock()
        cache.removeAll()
        order.removeAll()
        lock.unlock()
    }

    private func insertMemoryLocked(_ value: TripCardMapResult, for key: String) {
        if cache[key] == nil {
            order.append(key)
        }
        cache[key] = value
        while order.count > maxMemoryCount {
            let oldest = order.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    func get(_ key: String) -> TripCardMapResult? {
        lock.lock(); defer { lock.unlock() }
        return cache[key]
    }

    func loadFromDisk(_ key: String) -> TripCardMapResult? {
        if let mem = get(key) { return mem }
        let safe = safeKey(key)
        let imgURL = diskDir.appendingPathComponent("\(safe).jpg")
        let pinURL = diskDir.appendingPathComponent("\(safe).json")
        guard let imgData = try? Data(contentsOf: imgURL), let img = UIImage(data: imgData) else { return nil }
        guard let pinData = try? Data(contentsOf: pinURL),
              let decoded = try? JSONDecoder().decode(DiskPins.self, from: pinData),
              let names = decoded.names,
              names.count == decoded.xs.count,
              decoded.xs.count == decoded.ys.count else {
            return nil
        }
        let pins = (0..<names.count).map { idx in
            TripCardMapResult.NamedPin(name: names[idx], point: CGPoint(x: decoded.xs[idx], y: decoded.ys[idx]))
        }
        let result = TripCardMapResult(image: img, pins: pins)
        lock.lock()
        insertMemoryLocked(result, for: key)
        lock.unlock()
        return result
    }

    func set(_ value: TripCardMapResult, for key: String) {
        lock.lock()
        insertMemoryLocked(value, for: key)
        lock.unlock()

        let safe = safeKey(key)
        let imgURL = diskDir.appendingPathComponent("\(safe).jpg")
        let pinURL = diskDir.appendingPathComponent("\(safe).json")
        let pins = DiskPins(
            names: value.pins.map(\.name),
            xs: value.pins.map { Double($0.point.x) },
            ys: value.pins.map { Double($0.point.y) }
        )
        DispatchQueue.global(qos: .utility).async {
            if let data = value.image.jpegData(compressionQuality: 0.84) {
                try? data.write(to: imgURL, options: .atomic)
            }
            if let pinData = try? JSONEncoder().encode(pins) {
                try? pinData.write(to: pinURL, options: .atomic)
            }
        }
    }
}

private final class TripCardPhotoCache {
    static let shared = TripCardPhotoCache()
    private var cache: [String: (count: Int, photos: [UIImage])] = [:]
    private let lock = NSLock()
    private let diskDir: URL

    private struct DiskMeta: Codable {
        let count: Int
        let imageCount: Int
    }

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        diskDir = caches.appendingPathComponent("TripCardPhotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    private func safeKey(_ key: String) -> String {
        key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    func clearMemory() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    func get(_ key: String) -> (count: Int, photos: [UIImage])? {
        lock.lock(); defer { lock.unlock() }
        return cache[key]
    }

    /// 从磁盘读回上次的「张数 + 三张缩略图」。
    /// 旅程卡片右下角那三张小照片原来是**纯内存缓存** —— 每次冷启动都要重新枚举整段行程的相册、
    /// 再逐张取缩略图，这正是「打开旅程页照片要等一会儿」的原因。落盘之后第二次打开直接秒出，
    /// 相册枚举退化成后台刷新（照片变了才会更新）。
    func loadFromDisk(_ key: String) -> (count: Int, photos: [UIImage])? {
        if let mem = get(key) { return mem }
        let safe = safeKey(key)
        let metaURL = diskDir.appendingPathComponent("\(safe).json")
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(DiskMeta.self, from: data) else { return nil }
        var images: [UIImage] = []
        for idx in 0..<meta.imageCount {
            let url = diskDir.appendingPathComponent("\(safe)-\(idx).jpg")
            guard let imgData = try? Data(contentsOf: url), let img = UIImage(data: imgData) else { continue }
            images.append(img)
        }
        guard images.count == meta.imageCount else { return nil }
        let value = (meta.count, images)
        lock.lock()
        // 与 `set` 保持同样的内存上限：旧实现直接写入，多张卡片从磁盘回填后内存缓存可无限增长。
        if cache.count > 48 { cache.removeAll() }
        cache[key] = value
        lock.unlock()
        return value
    }

    func set(_ value: (count: Int, photos: [UIImage]), for key: String) {
        lock.lock()
        if cache.count > 48 { cache.removeAll() }
        cache[key] = value
        lock.unlock()

        let safe = safeKey(key)
        let metaURL = diskDir.appendingPathComponent("\(safe).json")
        let meta = DiskMeta(count: value.count, imageCount: value.photos.count)
        let images = value.photos
        DispatchQueue.global(qos: .utility).async {
            for (idx, img) in images.enumerated() {
                let url = self.diskDir.appendingPathComponent("\(safe)-\(idx).jpg")
                if let data = img.jpegData(compressionQuality: 0.82) {
                    try? data.write(to: url, options: .atomic)
                }
            }
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: metaURL, options: .atomic)
            }
        }
    }

    func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        cache.removeValue(forKey: key)
    }
}

private final class TripDetailAssetsCache {
    static let shared = TripDetailAssetsCache()
    private var cache: [String: [PHAsset]] = [:]
    private let lock = NSLock()

    func get(_ key: String) -> [PHAsset]? {
        lock.lock(); defer { lock.unlock() }
        return cache[key]
    }

    func set(_ assets: [PHAsset], for key: String) {
        lock.lock(); defer { lock.unlock() }
        if cache.count > 80 { cache.removeAll() }
        cache[key] = assets
    }
}

/// 限制同时运行的 MKMapSnapshotter 数量。
/// 卡片一多（可见卡片 + 预热）会同时开十几个快照器，互相抢瓦片渲染资源，
/// 每一张都变慢；排队后总时长反而更短，可见卡片也能先出图。
private actor TripMapRenderGate {
    static let shared = TripMapRenderGate()
    private let limit = 3
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        // 有等待者就直接把名额让给它（running 不变），否则归还名额
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else if running > 0 {
            running -= 1
        }
    }
}

private struct OriginalTripCardView: View {
    let model: TripsView.TripCardModel
    let replayToken: Int
    @Environment(\.colorScheme) private var colorScheme

    @State private var mapResult: TripCardMapResult?
    @State private var pilePhotos: [UIImage]
    @State private var photoCount: Int

    private let mapHeight: CGFloat = 200

    private var trip: Trip { model.trip }

    fileprivate static func photoCacheKey(for trip: Trip) -> String {
        "\(trip.id.uuidString)-\(Int(trip.startDate.timeIntervalSince1970))-\(Int((trip.endDate ?? trip.startDate).timeIntervalSince1970))-\(StintPhotoFetcher.locatedOnly)"
    }

    fileprivate static func mapCacheKey(for model: TripsView.TripCardModel, isDark: Bool) -> String {
        // ⚠️ 这里原来用的是 `Hasher()`。Swift 的 Hasher **每个进程随机播种**，
        // 同一个输入在不同次启动里算出来的 finalize() 完全不一样 —— 结果就是磁盘缓存
        // 跨启动永远命中不了，每次打开旅程页所有卡片都要重新跑一遍 MKMapSnapshotter
        // （实测单张 300~500ms，还互相抢瓦片资源），表现就是「打开先是一片蓝，等一会儿才出图」。
        // 换成跨进程稳定的 FNV-1a，磁盘缓存才能真正复用。
        var parts: [String] = []
        let topCities = Array(model.cities.prefix(4))
        for city in topCities {
            parts.append("\(city.name)@\(Int((city.center.latitude * 1000).rounded()))_\(Int((city.center.longitude * 1000).rounded()))")
        }
        if topCities.isEmpty {
            parts.append("n\(model.coordinates.count)")
        }
        return "v3-\(model.trip.id.uuidString)-\(isDark ? "d" : "l")-\(stableHash(parts.joined(separator: "|")))"
    }

    /// FNV-1a 64 位：跨进程、跨版本稳定（Swift 的 Hasher 不是）。
    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    init(model: TripsView.TripCardModel, replayToken: Int = 0) {
        self.model = model
        self.replayToken = replayToken
        let pKey = Self.photoCacheKey(for: model.trip)
        if let cachedPhotos = TripCardPhotoCache.shared.get(pKey) {
            _photoCount = State(initialValue: cachedPhotos.count)
            _pilePhotos = State(initialValue: cachedPhotos.photos)
        } else {
            _photoCount = State(initialValue: 0)
            _pilePhotos = State(initialValue: [])
        }
        let lightKey = Self.mapCacheKey(for: model, isDark: false)
        let darkKey = Self.mapCacheKey(for: model, isDark: true)
        let preseeded = TripCardMapCache.shared.get(lightKey) ?? TripCardMapCache.shared.get(darkKey)
        _mapResult = State(initialValue: preseeded)
    }

    var body: some View {
        let currentKey = Self.mapCacheKey(for: model, isDark: colorScheme == .dark)
        let resolvedMap = TripCardMapCache.shared.get(currentKey) ?? mapResult

        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    if let resolvedMap {
                        Image(uiImage: resolvedMap.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                    } else {
                        LinearGradient(
                            colors: [Color.blue.opacity(0.10), Color.teal.opacity(0.16)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }

                    // 城市悬浮标签 + 橙/蓝圆点
                    if let resolvedMap {
                        ForEach(Array(placedTags(result: resolvedMap, size: geo.size).enumerated()), id: \.offset) { idx, item in
                            TripCityTagView(name: item.name, prominent: idx == 0)
                                .position(x: item.point.x, y: item.point.y - 14)
                        }
                    }

                    // 左上角日历徽章
                    TripCalendarBadge(start: trip.startDate, end: trip.endDate ?? trip.startDate)
                        .padding(12)

                    // 右下角 3 张扇形白边照片叠放
                    if !pilePhotos.isEmpty {
                        TripMiniPhotoPile(images: pilePhotos, replayToken: replayToken)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .padding(14)
                    }
                }
            }
            .frame(height: mapHeight)
            .clipped()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(trip.coverEmoji)
                        .font(.title3)
                    Text(trip.title)
                        .font(.title3.bold())
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    tripFactChip(symbol: "calendar", text: "\(model.days) 天")
                    if !model.cities.isEmpty {
                        tripFactChip(symbol: "building.2", text: "\(model.cities.count) 座城市")
                    }
                    if photoCount > 0 {
                        tripFactChip(symbol: "photo", text: "\(Self.formattedInt(photoCount)) 张照片")
                    }
                }

                if !model.cities.isEmpty {
                    Text(model.cities.prefix(5).map(\.name).joined(separator: " · "))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .task(id: "\(trip.id.uuidString)-\(trip.startDate.timeIntervalSince1970)-\(trip.endDate?.timeIntervalSince1970 ?? 0)-\(colorScheme == .dark)") {
            await loadMapAndPhotos()
        }
        // 这里原来还有一个 `.onAppear { refreshPhotosIfNeeded() }`，和 `.task` 里的 loadPhotos()
        // 是**同一次出现跑两遍完整相册枚举**。`.task` 在卡片消失时取消、重新出现时会重跑，
        // 已经完整覆盖 onAppear 的场景，留着只是白白把 PhotoKit 的工作量翻倍。
    }

    private func tripFactChip(symbol: String, text: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundColor(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(.tertiarySystemFill), in: Capsule())
    }

    private func placedTags(result: TripCardMapResult, size: CGSize) -> [(name: String, point: CGPoint)] {
        var placed: [(name: String, point: CGPoint)] = []
        for pinItem in result.pins {
            let pin = CGPoint(x: pinItem.point.x * size.width, y: pinItem.point.y * size.height)
            guard pin.x > 4, pin.x < size.width - 4, pin.y > 30, pin.y < size.height - 6 else { continue }
            let half = CGFloat(pinItem.name.count) * 7.5 + 14
            let point = CGPoint(x: min(max(pin.x, half + 6), size.width - half - 6), y: pin.y)
            let underBadge = point.x < 100 && point.y < 115
            let underPile = !pilePhotos.isEmpty && point.x > size.width - 135 && point.y > size.height - 105
            let crowded = placed.contains { abs($0.point.x - point.x) < 72 && abs($0.point.y - point.y) < 34 }
            if !underBadge && !underPile && !crowded {
                placed.append((pinItem.name, point))
            }
        }
        return placed
    }

    /// 页面出现时把卡片的地图快照提前烘好。卡片 `init` 会直接读内存缓存，
    /// 命中就是「一打开就已经有图」，不用等 MKMapSnapshotter 现拉瓦片。
    fileprivate static func prewarmMap(for model: TripsView.TripCardModel, isDark: Bool) async {
        let key = mapCacheKey(for: model, isDark: isDark)
        if TripCardMapCache.shared.get(key) != nil { return }
        if await Task.detached(priority: .utility, operation: { TripCardMapCache.shared.loadFromDisk(key) }).value != nil { return }
        let topCities = Array(model.cities.prefix(4))
        let fallbackCoords = topCities.isEmpty ? model.coordinates : topCities.map(\.center)
        guard let region = region(around: fallbackCoords) else { return }
        let size = CGSize(width: max(UIScreen.main.bounds.width - 32, 300), height: 200)
        let t0 = CFAbsoluteTimeGetCurrent()
        if let rendered = await renderMap(region: region, size: size, cities: topCities, dark: isDark) {
            TripCardMapCache.shared.set(rendered, for: key)
        }
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if ms > 500 {
            wtPerfLog("旅程地图慢", String(format: "预热%.0fms", ms))
        }
    }

    private func loadMapAndPhotos() async {
        // 地图快照（MKMapSnapshotter 要拉瓦片）和照片抓取互不依赖，旧实现是串行的，
        // 卡片要等地图出来才开始找照片。改成并发，两边同时跑。
        async let mapTask: Void = loadMap()
        async let photoTask: Void = loadPhotos()
        _ = await (mapTask, photoTask)
    }

    private func loadMap() async {
        let isDark = colorScheme == .dark
        let topCities = Array(model.cities.prefix(4))
        let fallbackCoords = topCities.isEmpty ? model.coordinates : topCities.map(\.center)
        let key = Self.mapCacheKey(for: model, isDark: isDark)
        let t0 = CFAbsoluteTimeGetCurrent()

        if let mem = TripCardMapCache.shared.get(key) {
            mapResult = mem
            return
        }
        if let disk = await Task.detached(priority: .userInitiated, operation: { TripCardMapCache.shared.loadFromDisk(key) }).value {
            mapResult = disk
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if ms > 300 {
                wtPerfLog("旅程地图慢", String(format: "磁盘读图%.0fms", ms))
            }
            return
        }
        guard let region = Self.region(around: fallbackCoords) else { return }
        let size = CGSize(width: max(UIScreen.main.bounds.width - 32, 300), height: mapHeight)
        if let rendered = await Self.renderMap(region: region, size: size, cities: topCities, dark: isDark) {
            TripCardMapCache.shared.set(rendered, for: key)
            mapResult = rendered
        }
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if ms > 500 {
            wtPerfLog("旅程地图慢", String(format: "卡片现渲染%.0fms（含磁盘读图）", ms))
        }
    }

    private func loadPhotos() async {
        let pKey = Self.photoCacheKey(for: trip)
        if let cachedPhotos = TripCardPhotoCache.shared.get(pKey) {
            photoCount = cachedPhotos.count
            pilePhotos = cachedPhotos.photos
        }
        await refreshPhotosIfNeeded()
    }

    private func refreshPhotosIfNeeded() async {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else { return }
        let pKey = Self.photoCacheKey(for: trip)
        // 先把上次落盘的三张缩略图顶上去，卡片立刻有照片；相册枚举退到后台做刷新。
        if TripCardPhotoCache.shared.get(pKey) == nil {
            if let disk = await Task.detached(priority: .userInitiated, operation: { TripCardPhotoCache.shared.loadFromDisk(pKey) }).value {
                photoCount = disk.count
                pilePhotos = disk.photos
            }
        }
        // 同一趟旅程的相册枚举整个 App 会话只做一次。
        // 旧实现每次卡片出现都把「整段行程日期范围」的照片全量枚举一遍（长旅程上千张，
        // 还要逐张算到锚点坐标的距离），卡片一多就是 N 遍全库扫描 —— 旅程页照片变慢的主因。
        // 详情页（loadTripPhotos）打开时仍会重新枚举并刷新这份缓存，新拍的照片不会漏。
        let found: [PHAsset]
        if let cachedAssets = TripDetailAssetsCache.shared.get(pKey) {
            found = cachedAssets
        } else {
            let t0 = CFAbsoluteTimeGetCurrent()
            let start = trip.startDate
            let end = trip.endDate ?? Date()
            let tripCoords = model.coordinates.isEmpty ? model.cities.map(\.center) : model.coordinates
            found = await TripPhotoFetcher.fetchAssets(from: start, to: end, nearCoordinates: tripCoords)
            // 取消时不能写缓存：`assets()` 被取消会返回截断/空结果，落进会话级缓存后
            // 该旅程本次会话永久只显示部分照片。
            if !Task.isCancelled { TripDetailAssetsCache.shared.set(found, for: pKey) }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if ms > 400 {
                wtPerfLog(
                    "旅程照片慢",
                    String(format: "相册枚举%.0fms · 命中%d张 · 跨度%.1f天 · 锚点%d个",
                           ms, found.count, end.timeIntervalSince(start) / 86_400, tripCoords.count)
                )
            }
        }
        let count = found.count
        if let cached = TripCardPhotoCache.shared.get(pKey), cached.count == count {
            if photoCount != count || pilePhotos.count != cached.photos.count {
                photoCount = cached.count
                pilePhotos = cached.photos
            }
            return
        }
        photoCount = count
        guard !found.isEmpty else {
            TripCardPhotoCache.shared.set((0, []), for: pKey)
            pilePhotos = []
            return
        }
        let favs = found.filter(\.isFavorite)
        let pool = favs.count >= 3 ? favs : found
        let step = max(1, pool.count / 3)
        let picked = stride(from: 0, to: pool.count, by: step).prefix(3).map { pool[$0] }
        // 三张缩略图并发取，不再一张一张串行等
        let thumbs = await withTaskGroup(of: (Int, UIImage?).self) { group -> [UIImage] in
            for (idx, asset) in picked.enumerated() {
                group.addTask { (idx, await TripPhotoFetcher.thumbnail(for: asset, side: 150)) }
            }
            var ordered = [UIImage?](repeating: nil, count: picked.count)
            for await (idx, img) in group { ordered[idx] = img }
            return ordered.compactMap { $0 }
        }
        TripCardPhotoCache.shared.set((count, thumbs), for: pKey)
        pilePhotos = thumbs
    }

    fileprivate static func region(around coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        let valid = coordinates.filter { CLLocationCoordinate2DIsValid($0) && $0.latitude.isFinite && $0.longitude.isFinite }
        guard !valid.isEmpty else { return nil }
        let lats = valid.map(\.latitude)
        guard let minLat = lats.min(), let maxLat = lats.max() else { return nil }
        let lons = valid.map(\.longitude).sorted()
        var widest = lons[0] + 360 - lons[lons.count - 1]
        var west = lons[0]
        for (a, b) in zip(lons, lons.dropFirst()) where b - a > widest {
            widest = b - a
            west = b
        }
        let covered = max(0, 360 - widest)
        let lonSpan = min(max(covered * (covered > 60 ? 1.6 : 2.0), 0.35), 300)
        let latSpan = min(max((maxLat - minLat) * 2.4, lonSpan * 0.45), 120)
        var centerLon = west + covered / 2 - lonSpan * 0.1
        while centerLon > 180 { centerLon -= 360 }
        while centerLon < -180 { centerLon += 360 }
        let centerLat = max(-85, min(85, (minLat + maxLat) / 2 + latSpan * 0.06))
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
            span: MKCoordinateSpan(latitudeDelta: latSpan, longitudeDelta: lonSpan)
        )
    }

    @MainActor
    fileprivate static func renderMap(region: MKCoordinateRegion, size: CGSize, cities: [TripsView.TripCityPin], dark: Bool) async -> TripCardMapResult? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite,
              CLLocationCoordinate2DIsValid(region.center),
              region.center.latitude.isFinite, region.center.longitude.isFinite,
              region.span.latitudeDelta.isFinite, region.span.longitudeDelta.isFinite,
              region.span.latitudeDelta > 0, region.span.longitudeDelta > 0 else { return nil }
        let t0 = CFAbsoluteTimeGetCurrent()
        // 限制同时进行的快照器数量：可见卡片 + 预热一起开十几个 MKMapSnapshotter 时，
        // 它们互相抢瓦片渲染资源，结果是每一张都变慢。排队总时长反而更短。
        await TripMapRenderGate.shared.acquire()
        let tGate = CFAbsoluteTimeGetCurrent()
        let options = MKMapSnapshotter.Options()
        options.region = region
        options.size = size
        // 卡片地图只有 200pt 高，2x 已经足够清晰；3x 要多渲染 2.25 倍像素，
        // 实测单张快照 508ms 里有相当大一部分就是这多出来的像素。降到 2x 后单张明显变快。
        // （地图缓存键不变，磁盘里已有的旧图继续命中，不会因为这次改动触发全量重渲染。）
        options.scale = 2
        options.mapType = .mutedStandard
        options.pointOfInterestFilter = .excludingAll
        options.traitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection.current,
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        ])
        let snapshotter = MKMapSnapshotter(options: options)
        let rendered: TripCardMapResult? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                snapshotter.start(with: DispatchQueue.global(qos: .userInitiated)) { snapshot, _ in
                    guard let snapshot else {
                        cont.resume(returning: nil)
                        return
                    }
                    let normPins = cities.map { city -> TripCardMapResult.NamedPin in
                        let pt = snapshot.point(for: city.center)
                        return TripCardMapResult.NamedPin(
                            name: city.name,
                            point: CGPoint(x: pt.x / size.width, y: pt.y / size.height)
                        )
                    }
                    cont.resume(returning: TripCardMapResult(image: snapshot.image, pins: normPins))
                }
            }
        } onCancel: {
            snapshotter.cancel()
        }
        await TripMapRenderGate.shared.release()
        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if totalMs > 300 {
            wtPerfLog(
                "旅程地图慢",
                String(format: "快照%.0fms · 排队%.0fms · %dx%d@%.0fx · %@",
                       totalMs, (tGate - t0) * 1000,
                       Int(size.width), Int(size.height), options.scale,
                       rendered == nil ? "失败" : "成功")
            )
        }
        return rendered
    }

    private static func formattedInt(_ n: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }
}

private struct TripCityTagView: View {
    let name: String
    let prominent: Bool

    var body: some View {
        VStack(spacing: 2) {
            Text(name)
                .font(prominent ? .footnote.weight(.bold) : .caption.weight(.semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
            Circle()
                .fill(prominent ? Color.orange : Color.blue)
                .frame(width: 9, height: 9)
                .overlay(Circle().stroke(Color.white, lineWidth: 1.8))
        }
        .fixedSize()
    }
}

private struct TripMiniPhotoPile: View {
    let images: [UIImage]
    let replayToken: Int
    @State private var appeared = false

    private static let angles: [Double] = [-8.0, 6.0, -2.0]

    var body: some View {
        ZStack {
            ForEach(Array(images.prefix(3).enumerated()).reversed(), id: \.offset) { index, img in
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 60, height: 74)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white, lineWidth: 2.2))
                    .shadow(color: .black.opacity(0.24), radius: 4, y: 2)
                    .rotationEffect(.degrees(appeared ? Self.angles[index] : 0))
                    .offset(
                        x: appeared ? CGFloat(index) * -22 : 0,
                        y: appeared ? CGFloat(index) * 2 : 14
                    )
                    .scaleEffect(appeared ? 1.0 : 0.78)
                    .opacity(appeared ? 1.0 : 0.0)
                    .animation(
                        .spring(response: 0.44, dampingFraction: 0.78)
                            .delay(Double(index) * 0.05),
                        value: appeared
                    )
            }
        }
        .padding(.leading, 44)
        .onAppear {
            appeared = true
        }
        .onChange(of: replayToken) { _ in
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { appeared = false }
            appeared = true
        }
        .onDisappear {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { appeared = false }
        }
    }
}

// MARK: - Trip Photo Fetcher Helper

private enum TripPhotoFetcher {
    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var reqID: PHImageRequestID = PHInvalidImageRequestID
        func setRequestID(_ id: PHImageRequestID) {
            lock.lock(); reqID = id; lock.unlock()
        }
        func cancelRequest() {
            lock.lock(); let id = reqID; lock.unlock()
            if id != PHInvalidImageRequestID { PHImageManager.default().cancelImageRequest(id) }
        }
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    static func fetchAssets(from start: Date, to end: Date, nearCoordinates: [CLLocationCoordinate2D] = [], maxDistanceMeters: CLLocationDistance = 120_000) async -> [PHAsset] {
        let requireLocation = StintPhotoFetcher.locatedOnly
        let anchors = nearCoordinates.filter { CLLocationCoordinate2DIsValid($0) && ($0.latitude != 0 || $0.longitude != 0) }
            .map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        // 走 `StintPhotoFetcher` 的按天索引：同一段日期范围无论被多少张卡片 / 详情页请求，
        // 相册只查一次，并且与时间线共用同一份缓存。
        // 旧实现在这里各发一次**无 fetchLimit** 的全量 `PHAsset.fetchAssets`，
        // 多张卡片同时出现就是 N 遍全库扫描（实测日志：单次 1~3.6 秒，命中 300~600 张）。
        #if DEBUG
        let tFetch = CFAbsoluteTimeGetCurrent()
        #endif
        let raw = await StintPhotoFetcher.shared.assets(from: start, to: end, limit: 3_000)
        let filtered = await Task.detached(priority: .utility) { () -> [PHAsset] in
            var arr: [PHAsset] = []
            arr.reserveCapacity(raw.count)
            for asset in raw {
                guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
                let hasLoc = StintPhotoFetcher.hasValidLocation(asset.location)
                if requireLocation && !hasLoc { continue }
                // 若照片带有有效 GPS 坐标且该旅程有地点坐标，则校验距离，防止把异地拍摄的照片误归入本旅程
                if hasLoc, let loc = asset.location, !anchors.isEmpty {
                    let nearTrip = anchors.contains { loc.distance(from: $0) <= maxDistanceMeters }
                    guard nearTrip else { continue }
                }
                arr.append(asset)
            }
            return arr
        }.value
        #if DEBUG
        wtPerfTiming(
            "旅程照片扫描",
            (CFAbsoluteTimeGetCurrent() - tFetch) * 1000.0,
            "原始 \(raw.count) 张 · 命中 \(filtered.count) 张",
            thresholdMs: 500
        )
        #endif
        return filtered
    }

    static func thumbnail(for asset: PHAsset, side: CGFloat) async -> UIImage? {
        let flag = OnceFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let req = PHImageRequestOptions()
                req.deliveryMode = .highQualityFormat
                req.resizeMode = .fast
                req.isNetworkAccessAllowed = true
                let id = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: side, height: side),
                    contentMode: .aspectFill,
                    options: req
                ) { img, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasErr = info?[PHImageErrorKey] != nil
                    if (!degraded || cancelled || hasErr), flag.claim() {
                        cont.resume(returning: img)
                    }
                }
                flag.setRequestID(id)
            }
        } onCancel: {
            flag.cancelRequest()
        }
    }
}

// MARK: - Original Photo-Cover Discovered Trip Card & Full List Sheet

private struct DiscoveredTripPhotoCard: View {
    let item: TripFinder.DiscoveredTrip
    let coordinates: [CLLocationCoordinate2D]
    let onSave: () -> Void
    let onDismiss: () -> Void

    @State private var coverPhoto: UIImage?

    private var dateRangeText: String {
        let cal = Calendar.current
        let end = max(item.startDate, item.endDate.addingTimeInterval(-1))
        let s = Formatters.string(item.startDate, format: "yyyy年M月d日")
        if cal.isDate(item.startDate, inSameDayAs: end) {
            return "\(s) · \(item.days) 天"
        } else if cal.isDate(item.startDate, equalTo: end, toGranularity: .month) {
            return "\(s)–\(cal.component(.day, from: end))日 · \(item.days) 天"
        } else if cal.isDate(item.startDate, equalTo: end, toGranularity: .year) {
            return "\(s)–\(Formatters.string(end, format: "M月d日")) · \(item.days) 天"
        } else {
            return "\(s)–\(Formatters.string(end, format: "yyyy年M月d日")) · \(item.days) 天"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let coverPhoto {
                        Image(uiImage: coverPhoto)
                            .resizable()
                            .scaledToFill()
                    } else {
                        TripSnapshotMapView(
                            cacheKey: "disc-\(item.id)",
                            coordinates: coordinates,
                            routePoints: [],
                            dark: true
                        )
                    }
                }
                .frame(width: 256, height: 158)
                .clipped()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.primary)
                        .frame(width: 28, height: 28)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .padding(10)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(item.title)
                    .font(.headline.bold())
                    .lineLimit(1)
                Text(dateRangeText)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !item.cities.isEmpty {
                    Text(item.cities.prefix(3).joined(separator: " · "))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Button {
                    Haptics.medium()
                    onSave()
                } label: {
                    Label("收进旅程", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.blue)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color(.systemBackground), in: Capsule())
                        .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
            .padding(14)
        }
        .frame(width: 256)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .task(id: item.id) {
            if coverPhoto != nil { return }
            if let anchor = coordinates.first {
                coverPhoto = await StintPhotoFetcher.shared.firstThumbnail(
                    around: item.startDate,
                    latitude: anchor.latitude,
                    longitude: anchor.longitude,
                    maxDistanceMeters: 80_000
                )
            } else {
                coverPhoto = await StintPhotoFetcher.shared.dayThumbnail(around: item.startDate)
            }
        }
    }
}

private struct AllDiscoveredTripsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let allItems: [TripFinder.DiscoveredTrip]
    let dismissedIDs: Set<String>
    let onSave: (TripFinder.DiscoveredTrip) -> Void
    let onDismissItem: (TripFinder.DiscoveredTrip) -> Void
    let onRestoreItem: (TripFinder.DiscoveredTrip) -> Void
    let onRestoreAllDismissed: () -> Void

    private var activeItems: [TripFinder.DiscoveredTrip] {
        allItems.filter { !dismissedIDs.contains($0.id) }
    }

    private var dismissedItems: [TripFinder.DiscoveredTrip] {
        allItems.filter { dismissedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if allItems.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary.opacity(0.55))
                        Text("暂未发现新的建议旅程")
                            .font(.headline)
                        Text("系统会根据你离开常住地的足迹自动整理建议旅程；已收入的旅程不会重复显示。")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                } else {
                    List {
                        if !activeItems.isEmpty {
                            Section("建议收进旅程（\(activeItems.count)）") {
                                ForEach(activeItems) { item in
                                    discoveredRow(item)
                                        .swipeActions(edge: .trailing) {
                                            Button(role: .destructive) {
                                                onDismissItem(item)
                                            } label: {
                                                Label("关闭", systemImage: "xmark")
                                            }
                                        }
                                }
                            }
                        }

                        if !dismissedItems.isEmpty {
                            Section {
                                ForEach(dismissedItems) { item in
                                    discoveredRow(item)
                                        .swipeActions(edge: .trailing) {
                                            Button {
                                                onRestoreItem(item)
                                            } label: {
                                                Label("恢复推荐", systemImage: "arrow.uturn.backward")
                                            }
                                            .tint(.blue)
                                        }
                                }
                            } header: {
                                HStack {
                                    Text("已关闭的建议（\(dismissedItems.count)）")
                                    Spacer()
                                    Button("全部恢复") {
                                        onRestoreAllDismissed()
                                    }
                                    .font(.caption.weight(.semibold))
                                }
                            } footer: {
                                Text("此前在旅程页关闭的建议都会保留在这里，随时可以收进旅程或左滑恢复首页推荐。")
                            }
                        }
                    }
                }
            }
            .navigationTitle("系统发现的旅程（\(allItems.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !activeItems.isEmpty {
                        Button("全部收下") {
                            Haptics.success()
                            for item in activeItems { onSave(item) }
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.selection()
                        dismiss()
                    }
                }
            }
        }
    }

    private func discoveredRow(_ item: TripFinder.DiscoveredTrip) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.headline)
                Text("\(Formatters.dayTitle(item.startDate)) · \(item.days) 天")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !item.cities.isEmpty {
                    Text(item.cities.prefix(4).joined(separator: " · "))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button("收进旅程") {
                Haptics.medium()
                onSave(item)
            }
            .buttonStyle(.bordered)
            .tint(.blue)
            .controlSize(.small)
        }
    }
}

// MARK: - Memory + Disk Persistent Snapshot Cache

private final class TripSnapshotCache {
    static let shared = TripSnapshotCache()
    private let memory = NSCache<NSString, UIImage>()
    private let diskDir: URL

    private init() {
        memory.countLimit = 40
        memory.totalCostLimit = 40 * 1024 * 1024
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        diskDir = caches.appendingPathComponent("TripMapSnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    func clearMemory() {
        memory.removeAllObjects()
    }

    private func fileURL(for key: String) -> URL {
        let safe = key.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return diskDir.appendingPathComponent("\(safe).jpg")
    }

    func memoryImage(for key: String) -> UIImage? {
        memory.object(forKey: key as NSString)
    }

    func loadFromDisk(for key: String) -> UIImage? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url), let img = UIImage(data: data) else { return nil }
        memory.setObject(img, forKey: key as NSString)
        return img
    }

    func save(_ image: UIImage, for key: String) {
        memory.setObject(image, forKey: key as NSString)
        let url = fileURL(for: key)
        DispatchQueue.global(qos: .utility).async {
            if let data = image.jpegData(compressionQuality: 0.82) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

private struct TripSnapshotMapView: View {
    let cacheKey: String
    let coordinates: [CLLocationCoordinate2D]
    let routePoints: [CLLocationCoordinate2D]
    let dark: Bool

    @State private var snapshotImage: UIImage?

    init(cacheKey: String, coordinates: [CLLocationCoordinate2D], routePoints: [CLLocationCoordinate2D], dark: Bool) {
        self.cacheKey = cacheKey
        self.coordinates = coordinates
        self.routePoints = routePoints
        self.dark = dark
        _snapshotImage = State(initialValue: TripSnapshotCache.shared.memoryImage(for: cacheKey))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let img = snapshotImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: dark
                            ? [Color(red: 0.08, green: 0.11, blue: 0.20), Color(red: 0.13, green: 0.17, blue: 0.28)]
                            : [Color(red: 0.86, green: 0.91, blue: 0.95), Color(red: 0.92, green: 0.95, blue: 0.97)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .task(id: cacheKey) {
                if snapshotImage != nil { return }
                if let mem = TripSnapshotCache.shared.memoryImage(for: cacheKey) {
                    snapshotImage = mem
                    return
                }
                let keyCopy = cacheKey
                if let disk = await Task.detached(priority: .userInitiated, operation: {
                    TripSnapshotCache.shared.loadFromDisk(for: keyCopy)
                }).value {
                    snapshotImage = disk
                    return
                }
                let size = CGSize(width: max(geo.size.width, 220), height: max(geo.size.height, 120))
                if let rendered = await renderSnapshot(size: size) {
                    TripSnapshotCache.shared.save(rendered, for: cacheKey)
                    snapshotImage = rendered
                }
            }
        }
    }

    private func renderSnapshot(size: CGSize) async -> UIImage? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let allCoords = (coordinates + routePoints).filter {
            CLLocationCoordinate2DIsValid($0) && $0.latitude.isFinite && $0.longitude.isFinite
        }
        guard !allCoords.isEmpty else { return nil }
        let lats = allCoords.map(\.latitude), lons = allCoords.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return nil }
        let centerLat = max(-85, min(85, (minLat + maxLat) / 2))
        let centerLon = max(-180, min(180, (minLon + maxLon) / 2))

        let options = MKMapSnapshotter.Options()
        options.size = size
        options.scale = UIScreen.main.scale
        options.mapType = .mutedStandard
        options.pointOfInterestFilter = .excludingAll
        options.traitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection.current,
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        ])
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
            span: MKCoordinateSpan(
                latitudeDelta: min(max((maxLat - minLat) * 2.1, dark ? 2.4 : 0.35), 110),
                longitudeDelta: min(max((maxLon - minLon) * 2.1, dark ? 3.0 : 0.35), 160)
            )
        )

        let snapshotter = MKMapSnapshotter(options: options)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                snapshotter.start(with: DispatchQueue.global(qos: .userInitiated)) { snapshot, _ in
                    guard let snapshot else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let img = UIGraphicsImageRenderer(size: size).image { ctx in
                        snapshot.image.draw(at: .zero)
                        let cg = ctx.cgContext

                        if routePoints.count >= 2 {
                            cg.setStrokeColor(UIColor.systemBlue.withAlphaComponent(0.85).cgColor)
                            cg.setLineWidth(2.6)
                            cg.setLineCap(.round)
                            cg.setLineJoin(.round)
                            cg.beginPath()
                            for (idx, c) in routePoints.enumerated() {
                                let pt = snapshot.point(for: c)
                                if idx == 0 { cg.move(to: pt) } else { cg.addLine(to: pt) }
                            }
                            cg.strokePath()
                        }

                        for c in coordinates {
                            let pt = snapshot.point(for: c)
                            if dark {
                                let colors = [UIColor.systemOrange.withAlphaComponent(0.65).cgColor, UIColor.systemOrange.withAlphaComponent(0).cgColor] as CFArray
                                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                                    cg.drawRadialGradient(grad, startCenter: pt, startRadius: 2, endCenter: pt, endRadius: 16, options: [])
                                }
                                UIColor(red: 1.0, green: 0.94, blue: 0.72, alpha: 1).setFill()
                                cg.fillEllipse(in: CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9))
                            } else {
                                UIColor.white.setFill()
                                cg.fillEllipse(in: CGRect(x: pt.x - 5.5, y: pt.y - 5.5, width: 11, height: 11))
                                UIColor.systemOrange.setFill()
                                cg.fillEllipse(in: CGRect(x: pt.x - 3.8, y: pt.y - 3.8, width: 7.6, height: 7.6))
                            }
                        }
                    }
                    continuation.resume(returning: img)
                }
            }
        } onCancel: {
            snapshotter.cancel()
        }
    }
}

// MARK: - Unified Single-Card Red-Header Calendar Badge (Matches Original DateBadge)

private struct TripCalendarBadge: View {
    let start: Date
    let end: Date

    private var lastDay: Date {
        max(start, end.addingTimeInterval(-1))
    }

    private var monthText: String {
        let cal = Calendar.current
        let m1 = cal.component(.month, from: start)
        let m2 = cal.component(.month, from: lastDay)
        return m1 == m2 ? "\(m1)月" : "\(m1)月–\(m2)月"
    }

    private var dayRangeText: String {
        let cal = Calendar.current
        let d1 = cal.component(.day, from: start)
        let d2 = cal.component(.day, from: lastDay)
        let sameMonth = cal.isDate(start, equalTo: lastDay, toGranularity: .month)
        return (d1 == d2 && sameMonth) ? "\(d1)" : "\(d1)–\(d2)"
    }

    private var yearText: String {
        String(Calendar.current.component(.year, from: start))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(monthText)
                .font(.caption2.weight(.heavy))
                .foregroundColor(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color(red: 0.90, green: 0.24, blue: 0.24))

            VStack(spacing: 1) {
                Text(dayRangeText)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(.black)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text(yearText)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(.black.opacity(0.55))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(Color.white)
        }
        .frame(minWidth: 66, maxWidth: 82)
        .background(Color.white)
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
    }
}

// MARK: - 1:1 Original TripDetailView (PhotoStack + Map + 2x2 Metrics + Inline Notes + Postcard + Every Day Cards)

struct TripDetailView: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let trip: Trip
    private let expectedPhotoCount: Int
    private let previewPhotos: [UIImage]
    private enum SheetKind {
        case gallery
        case postcard
        case edit
        case split
        case merge
        case share(URL)
    }

    private struct ActiveSheet: Identifiable {
        let id = UUID()
        let kind: SheetKind
    }

    @State private var showFullMap = false
    @State private var showDeleteConfirm = false
    @State private var activeSheet: ActiveSheet?
    @State private var tripAssets: [PHAsset]
    @State private var hasLoadedAssets: Bool
    @State private var isEnrichingTripPOIs = false
    @State private var enrichResultText: String?

    init(trip: Trip) {
        self.trip = trip
        let pKey = OriginalTripCardView.photoCacheKey(for: trip)
        if let cachedAssets = TripDetailAssetsCache.shared.get(pKey) {
            _tripAssets = State(initialValue: cachedAssets)
            _hasLoadedAssets = State(initialValue: true)
            expectedPhotoCount = cachedAssets.count
            previewPhotos = []
        } else if let cardCached = TripCardPhotoCache.shared.get(pKey) {
            _tripAssets = State(initialValue: [])
            _hasLoadedAssets = State(initialValue: false)
            expectedPhotoCount = cardCached.count
            previewPhotos = cardCached.photos
        } else {
            _tripAssets = State(initialValue: [])
            _hasLoadedAssets = State(initialValue: false)
            expectedPhotoCount = 0
            previewPhotos = []
        }
    }

    private var currentTrip: Trip {
        store.trips.first { $0.id == trip.id } ?? trip
    }

    private var chunks: [TrackChunk] { store.chunks(for: currentTrip) }
    private var stays: [Stay] { store.stays(for: currentTrip) }
    private var allPoints: [TrackPoint] { chunks.flatMap(\.points) }
    private var totalDistance: Double {
        chunks.reduce(0.0) { $0 + $1.distance }
    }
    private var climb: Double { TrackPoint.elevationGain(of: allPoints) }
    private var countries: [String] { stays.compactMap(\.countryCode).removingDuplicates() }

    private var unnamedPlaceStaysCount: Int {
        // 必须与 PlaceTagger.retagTripStaysWithPOI 的准入条件一致，否则按钮上的数字和实际处理条数对不上。
        stays.filter { PlaceTagger.needsTripPOIEnrichment($0) }.count
    }

    private var tripDays: [(day: Date, stays: [Stay])] {
        let cal = Calendar.current
        let startDay = cal.startOfDay(for: currentTrip.startDate)
        let endDate = currentTrip.endDate ?? Date()
        let lastDay = cal.startOfDay(for: max(currentTrip.startDate, endDate.addingTimeInterval(-1)))
        var result: [(Date, [Stay])] = []
        var cursor = startDay
        while cursor <= lastDay {
            let next = cal.date(byAdding: .day, value: 1, to: cursor) ?? cursor.addingTimeInterval(86_400)
            let dayStays = stays.filter { $0.arrival < next && ($0.departure ?? Date()) > cursor }
            result.append((cursor, dayStays))
            cursor = next
        }
        return result
    }

    var body: some View {
        let activeTrip = currentTrip
        let tripChunks = chunks
        let tripStays = stays
        ScrollView {
            // 使用普通 VStack 替代 LazyVStack，彻底避免 iOS 16 下从地点详情 Sheet 返回后 ScrollView 变空白的系统布局 Bug
            VStack(alignment: .leading, spacing: 18) {
                if isEnrichingTripPOIs, let prog = tagger.progressText {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.85)
                        Text(prog)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else if let enrichResultText {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text(enrichResultText)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                // 1. 照片扇形叠放区（支持外层缓存预占位零闪跳 + 点击展开两排全部照片）
                if !tripAssets.isEmpty {
                    TripPhotoStack(assets: tripAssets, tripTitle: activeTrip.title) {
                        activeSheet = ActiveSheet(kind: .gallery)
                    }
                } else if !hasLoadedAssets && expectedPhotoCount > 0 {
                    TripPhotoStackPlaceholder(count: expectedPhotoCount, previewImages: previewPhotos)
                }

                // 2. 路线地图卡片 + 查看地图（历史旅程使用高清静态快照缓存，实时记录态隔离到独立子视图避免重绘导航栏）
                Button {
                    showFullMap = true
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        if activeTrip.isActive {
                            TripDetailLiveMapPreview(
                                tripID: activeTrip.id,
                                chunks: tripChunks,
                                stays: tripStays
                            )
                            .allowsHitTesting(false)
                        } else if !tripChunks.isEmpty || !tripStays.isEmpty {
                            TripSnapshotMapView(
                                cacheKey: "detail-v2-\(activeTrip.id.uuidString)-\(tripStays.count)-\(tripChunks.count)-\(colorScheme == .dark)",
                                coordinates: Array(tripStays.prefix(60).map { $0.coordinate.onMap }),
                                routePoints: Array(tripChunks.prefix(12).flatMap { $0.points.simplified(tolerance: 45).map { $0.coordinate.onMap } }),
                                dark: colorScheme == .dark
                            )
                        } else {
                            Color(.secondarySystemGroupedBackground)
                        }

                        if tripChunks.isEmpty && tripStays.isEmpty {
                            Rectangle().fill(.ultraThinMaterial)
                            Label(activeTrip.isActive ? "出发后轨迹会出现在这里" : "这段时间没有轨迹", systemImage: "map")
                                .font(.headline)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Label("地图", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(12)
                        }
                    }
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                }
                .buttonStyle(PressableStyle())

                // 3. 2x2 指标网格（距离 / 用时 / 地点 / 国家与地区）
                if activeTrip.isRecording {
                    TripDetailRecordingMetricsGrid(
                        trip: activeTrip,
                        baseDistance: totalDistance,
                        climb: climb
                    )
                } else {
                    MetricGrid2x2 {
                        MetricTile(title: "距离", value: Self.cnDistance(totalDistance), symbol: "point.topleft.down.curvedto.point.filled.bottomright.up", tint: .blue)
                    } topRight: {
                        MetricTile(title: "用时", value: "\(max(1, tripDays.count)) 天", symbol: "clock.fill", tint: .orange)
                    } bottomLeft: {
                        MetricTile(title: "地点", value: "\(stays.count)", symbol: "mappin.and.ellipse", tint: .pink)
                    } bottomRight: {
                        MetricTile(
                            title: "国家与地区",
                            value: countries.isEmpty ? "—" : countries.map { CountryText.flag(for: $0) }.joined(),
                            symbol: "flag.fill",
                            tint: .red
                        )
                    }
                }

                // 4. 备注（详情页仅只读展示，点击右上角「···」进入编辑页面修改）
                VStack(alignment: .leading, spacing: 10) {
                    Text("备注")
                        .font(.title3.bold())
                        .padding(.horizontal, 4)

                    let trimmedNotes = activeTrip.notes.trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(trimmedNotes.isEmpty ? "暂无备注，可在编辑页面添加" : trimmedNotes)
                        .font(.body)
                        .foregroundColor(trimmedNotes.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }

                // 5. 旅行明信片卡片（1:1 原版 PostcardInvite 样式）
                if !activeTrip.isActive && !stays.isEmpty {
                    Button {
                        Haptics.light()
                        activeSheet = ActiveSheet(kind: .postcard)
                    } label: {
                        HStack(spacing: 14) {
                            TripSnapshotMapView(
                                cacheKey: "postcard-\(activeTrip.id.uuidString)-\(stays.count)",
                                coordinates: Array(stays.prefix(15).map { $0.coordinate.onMap }),
                                routePoints: Array(chunks.prefix(4).flatMap { $0.points.simplified(tolerance: 60).map { $0.coordinate.onMap } }),
                                dark: false
                            )
                            .frame(width: 78, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white, lineWidth: 2.5))
                            .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                            .rotationEffect(.degrees(-3))

                            VStack(alignment: .leading, spacing: 3) {
                                Text("旅行明信片")
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                Text("做成一张明信片，分享出去，或寄给一年后的自己。")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    }
                    .buttonStyle(PressableStyle())
                }

                // 6. 每一天（按天分组卡片 + 当天轨迹 + 圆形缩略图地点行）
                if !activeTrip.isRecording && !stays.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("每一天")
                                .font(.title3.bold())
                            Spacer()
                            Text("\(tripDays.count) 天")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 4)

                        ForEach(Array(tripDays.enumerated()), id: \.offset) { index, entry in
                            VStack(alignment: .leading, spacing: 0) {
                                NavigationLink {
                                    DayDetailPage(date: entry.day)
                                } label: {
                                    HStack(spacing: 8) {
                                        Text("第 \(index + 1) 天")
                                            .font(.headline)
                                            .foregroundColor(.primary)
                                        Text(Self.daySubtitle(entry.day))
                                            .font(.subheadline)
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Label("当天轨迹", systemImage: "calendar")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundColor(.blue)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 13)
                                }
                                .buttonStyle(.plain)

                                if entry.stays.isEmpty {
                                    Text("这一天没有停留记录")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 16)
                                        .padding(.bottom, 14)
                                } else {
                                    ForEach(entry.stays) { stay in
                                        Button {
                                            RootModalRouter.shared.presentStay(stay)
                                        } label: {
                                            TripDayStayRow(stay: stay)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.bottom, 6)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("\(activeTrip.coverEmoji) \(activeTrip.title)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        #if DEBUG
        .debugPerfTrackPage("旅程详情")
        #endif
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        Haptics.selection()
                        activeSheet = ActiveSheet(kind: .edit)
                    } label: {
                        Label("编辑", systemImage: "pencil")
                    }

                    if !activeTrip.isRecording && !activeTrip.isActive && activeTrip.duration >= 3600 {
                        Button {
                            Haptics.selection()
                            activeSheet = ActiveSheet(kind: .split)
                        } label: {
                            Label("切割旅程", systemImage: "scissors")
                        }
                    }

                    if !activeTrip.isRecording && store.trips.filter({ !$0.isRecording }).count >= 2 {
                        Button {
                            Haptics.selection()
                            activeSheet = ActiveSheet(kind: .merge)
                        } label: {
                            Label("与其他旅程合并", systemImage: "arrow.triangle.merge")
                        }
                    }

                    Button {
                        Haptics.selection()
                        activeSheet = ActiveSheet(kind: .postcard)
                    } label: {
                        Label("旅行明信片", systemImage: "photo.artframe")
                    }

                    if unnamedPlaceStaysCount > 0 {
                        Button {
                            Haptics.selection()
                            isEnrichingTripPOIs = true
                            enrichResultText = nil
                            let ids = stays.map(\.id)
                            Task {
                                let count = await tagger.retagTripStaysWithPOI(stayIDs: ids)
                                isEnrichingTripPOIs = false
                                enrichResultText = count > 0 ? "已补全 \(count) 个具体地点名称" : "未能匹配到更多附近商户"
                                try? await Task.sleep(nanoseconds: 3_000_000_000)
                                enrichResultText = nil
                            }
                        } label: {
                            Label("补全地点名（\(unnamedPlaceStaysCount)）", systemImage: "mappin.and.ellipse")
                        }
                        .disabled(isEnrichingTripPOIs || tagger.isTagging)
                    }

                    Button {
                        if let url = GPXExporter.export(
                            chunks: chunks,
                            stays: stays,
                            privacyZones: store.privacyZones,
                            filename: "\(activeTrip.title).gpx"
                        ) {
                            activeSheet = ActiveSheet(kind: .share(url))
                        }
                    } label: {
                        Label("导出 GPX", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label(activeTrip.isRecording ? "删除记录" : "删除旅程", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 30, height: 30)
                }
            }
        }
        .sheet(item: $activeSheet, onDismiss: { activeSheet = nil }) { sheet in
            switch sheet.kind {
            case .gallery:
                TripPhotoGallerySheet(title: activeTrip.title, subtitle: activeTrip.dateRangeText, assets: tripAssets)
            case .postcard:
                TripPostcardSheet(trip: activeTrip, stays: stays, chunks: chunks, assets: tripAssets)
            case .edit:
                EditTripSheet(trip: activeTrip)
            case .split:
                SplitTripSheet(trip: activeTrip)
            case .merge:
                MergeTripsSheet(initialTripID: activeTrip.id)
            case .share(let url):
                SystemShareSheet(items: [url])
            }
        }
        .fullScreenCover(isPresented: $showFullMap) {
            TripDetailFullMapSheet(
                tripID: activeTrip.id,
                chunks: tripChunks,
                stays: tripStays,
                onClose: { showFullMap = false }
            )
        }
        .background {
            TripDetailDeleteDialog(
                tripID: activeTrip.id,
                isPresented: $showDeleteConfirm,
                onDeleted: { dismiss() }
            )
        }
        .task(id: "\(activeTrip.id.uuidString)-\(activeTrip.startDate.timeIntervalSince1970)-\(activeTrip.endDate?.timeIntervalSince1970 ?? 0)-\(StintPhotoFetcher.locatedOnly)") {
            await loadTripPhotos(activeTrip)
        }
    }

    private func loadTripPhotos(_ trip: Trip) async {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            hasLoadedAssets = true
            return
        }
        let pKey = OriginalTripCardView.photoCacheKey(for: trip)
        let tripCoords = stays.map(\.coordinate)
        let assets = await TripPhotoFetcher.fetchAssets(from: trip.startDate, to: trip.endDate ?? Date(), nearCoordinates: tripCoords)
        // 取消时不能写缓存（原因同上）。
        if !Task.isCancelled { TripDetailAssetsCache.shared.set(assets, for: pKey) }
        tripAssets = assets
        hasLoadedAssets = true
        if let cached = TripCardPhotoCache.shared.get(pKey), cached.count != assets.count {
            TripCardPhotoCache.shared.remove(pKey)
        }
    }


    private static func cnDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            let km = meters / 1000.0
            if km >= 10 {
                let s = NumberFormatter.localizedString(from: NSNumber(value: Int(km.rounded())), number: .decimal)
                return "\(s) 公里"
            }
            return String(format: "%.1f 公里", km)
        }
        return "\(Int(meters.rounded())) 米"
    }

    private static func daySubtitle(_ date: Date) -> String {
        Formatters.string(date, format: "M月d日 EEE")
    }
}

private final class TripAssetThumbnailCache {
    static let shared = TripAssetThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()
    private init() {
        cache.countLimit = 120
        cache.totalCostLimit = 35 * 1024 * 1024
    }

    func clearMemory() {
        cache.removeAllObjects()
    }

    func get(_ id: String) -> UIImage? {
        cache.object(forKey: id as NSString)
    }

    func set(_ image: UIImage, for id: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: id as NSString, cost: max(1, cost))
    }
}

private struct TripAssetThumbnail: View {
    let asset: PHAsset
    let side: CGFloat
    @State private var image: UIImage?

    init(asset: PHAsset, side: CGFloat) {
        self.asset = asset
        self.side = side
        _image = State(initialValue: TripAssetThumbnailCache.shared.get(asset.localIdentifier))
    }

    var body: some View {
        ZStack {
            Color(.tertiarySystemFill)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .clipped()
        .task(id: asset.localIdentifier) {
            if image != nil { return }
            if let cached = TripAssetThumbnailCache.shared.get(asset.localIdentifier) {
                image = cached
                return
            }
            let scale = UIScreen.main.scale
            if let loaded = await TripPhotoFetcher.thumbnail(for: asset, side: side * scale) {
                TripAssetThumbnailCache.shared.set(loaded, for: asset.localIdentifier)
                withAnimation(.easeOut(duration: 0.18)) {
                    image = loaded
                }
            }
        }
    }
}

/// 详情页首帧占位（利用外层卡片已缓存数量与缩略图锁定高度，避免异步拉取完成时下方地图突然下跳）
private struct TripPhotoStackPlaceholder: View {
    let count: Int
    let previewImages: [UIImage]

    private let card = CGSize(width: 112, height: 136)

    var body: some View {
        let shownCount = min(max(previewImages.count, min(count, 6)), 6)
        let step: CGFloat = shownCount > 1
            ? min(44, (UIScreen.main.bounds.width - 40 - card.width - 86) / CGFloat(shownCount - 1))
            : 0
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("照片")
                    .font(.title3.bold())
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 4)

            HStack(alignment: .center, spacing: 0) {
                ZStack(alignment: .leading) {
                    ForEach((0..<shownCount).reversed(), id: \.self) { index in
                        let angle = shownCount > 1 ? Double(index % 2 == 0 ? -1 : 1) * Double(min(index, 3)) * 2.5 : 0
                        Group {
                            if index < previewImages.count {
                                Image(uiImage: previewImages[index])
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                Color(.tertiarySystemFill)
                            }
                        }
                        .frame(width: card.width, height: card.height)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.92), lineWidth: 2))
                        .rotationEffect(.degrees(angle))
                        .offset(x: CGFloat(index) * step, y: CGFloat(index % 2) * 4)
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                        .zIndex(Double(shownCount - index))
                    }
                }
                .frame(
                    width: card.width + step * CGFloat(max(shownCount - 1, 0)),
                    height: card.height + 10,
                    alignment: .leading
                )

                Spacer(minLength: 12)

                if count > 1 {
                    VStack(spacing: 3) {
                        Image(systemName: "square.grid.2x2")
                            .font(.body.weight(.semibold))
                        Text(count > shownCount ? "+\(count - shownCount)" : "\(count) 张")
                            .font(.caption.weight(.bold).monospacedDigit())
                    }
                    .foregroundColor(.blue)
                    .frame(width: 60, height: 60)
                    .background(Color.blue.opacity(0.12), in: Circle())
                }
            }
        }
    }
}

/// 1:1 复刻原项目 PhotoStack：入场扇形叠放动画 + 点击右侧图标/照片堆平滑展开为两排横向滚动全部照片 + 全部/收起
private struct TripPhotoStack: View {
    let assets: [PHAsset]
    let tripTitle: String
    let openAll: () -> Void

    @State private var expanded = false
    @State private var pileAppeared = false
    @Namespace private var photoSpace

    private let card = CGSize(width: 112, height: 136)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("照片")
                    .font(.title3.bold())
                Text("\(assets.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
                if expanded {
                    Button("全部") {
                        Haptics.selection()
                        openAll()
                    }
                    .font(.subheadline.weight(.semibold))
                    Button("收起") {
                        Haptics.light()
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                            expanded = false
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.leading, 10)
                }
            }
            .padding(.horizontal, 4)

            if expanded {
                spread
            } else {
                pile
            }
        }
    }

    private var pile: some View {
        let shown = Array(assets.prefix(6))
        let canExpand = assets.count > 1
        let step: CGFloat = shown.count > 1
            ? min(44, (UIScreen.main.bounds.width - 40 - card.width - 86) / CGFloat(shown.count - 1))
            : 0
        return Button {
            if canExpand {
                Haptics.light()
                withAnimation(.spring(response: 0.55, dampingFraction: 0.78)) {
                    expanded = true
                }
            } else {
                presentLightbox(at: 0)
            }
        } label: {
            HStack(alignment: .center, spacing: 0) {
                ZStack(alignment: .leading) {
                    ForEach(Array(shown.enumerated()).reversed(), id: \.element.localIdentifier) { index, asset in
                        let targetAngle = shown.count > 1 ? Double(index % 2 == 0 ? -1 : 1) * Double(min(index, 3)) * 2.5 : 0
                        thumb(asset, size: card)
                            .rotationEffect(.degrees(pileAppeared ? targetAngle : 0))
                            .offset(
                                x: pileAppeared ? CGFloat(index) * step : 0,
                                y: pileAppeared ? CGFloat(index % 2) * 4 : 16
                            )
                            .scaleEffect(pileAppeared ? 1.0 : 0.82)
                            .opacity(pileAppeared ? 1.0 : 0.0)
                            .shadow(color: .black.opacity(0.20), radius: 6, y: 3)
                            .zIndex(Double(shown.count - index))
                            .animation(
                                .spring(response: 0.48, dampingFraction: 0.78)
                                    .delay(Double(index) * 0.05),
                                value: pileAppeared
                            )
                    }
                }
                .frame(
                    width: card.width + step * CGFloat(max(shown.count - 1, 0)),
                    height: card.height + 10,
                    alignment: .leading
                )
                .compositingGroup()

                Spacer(minLength: 12)

                if canExpand {
                    VStack(spacing: 3) {
                        Image(systemName: "square.grid.2x2")
                            .font(.body.weight(.semibold))
                        Text(assets.count > shown.count ? "+\(assets.count - shown.count)" : "\(assets.count) 张")
                            .font(.caption.weight(.bold).monospacedDigit())
                    }
                    .foregroundColor(.blue)
                    .frame(width: 60, height: 60)
                    .background(Color.blue.opacity(0.12), in: Circle())
                    .scaleEffect(pileAppeared ? 1.0 : 0.85)
                    .opacity(pileAppeared ? 1.0 : 0.0)
                    .animation(.spring(response: 0.45, dampingFraction: 0.8).delay(0.12), value: pileAppeared)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onAppear {
            guard !pileAppeared else { return }
            pileAppeared = true
        }
    }

    private var spread: some View {
        let side: CGFloat = 108
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(
                rows: [GridItem(.fixed(side), spacing: 6), GridItem(.fixed(side), spacing: 6)],
                spacing: 6
            ) {
                ForEach(Array(assets.enumerated()), id: \.element.localIdentifier) { idx, asset in
                    Button {
                        presentLightbox(at: idx)
                    } label: {
                        thumb(asset, size: CGSize(width: side, height: side))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: side * 2 + 10)
    }

    private func thumb(_ asset: PHAsset, size: CGSize) -> some View {
        TripAssetThumbnail(asset: asset, side: max(size.width, size.height))
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.92), lineWidth: 2))
            .matchedGeometryEffect(id: asset.localIdentifier, in: photoSpace)
    }

    private func presentLightbox(at index: Int) {
        let items = assets.map { asset in
            PhotoPreviewItem(
                id: asset.localIdentifier,
                assetID: asset.localIdentifier,
                thumbnail: TripAssetThumbnailCache.shared.get(asset.localIdentifier) ?? UIImage(),
                caption: tripTitle
            )
        }
        PhotoLightboxPresenter.present(items: items, startIndex: index)
    }
}

private struct TripPhotoGallerySheet: View {
    let title: String
    let subtitle: String
    let assets: [PHAsset]
    @Environment(\.dismiss) private var dismiss

    private var byDay: [(day: Date, assets: [PHAsset])] {
        Dictionary(grouping: assets) { Calendar.current.startOfDay(for: $0.creationDate ?? .distantPast) }
            .map { ($0.key, $0.value) }
            .sorted { $0.day < $1.day }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4, pinnedViews: .sectionHeaders) {
                    ForEach(byDay, id: \.day) { dayGroup in
                        Section {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                                ForEach(dayGroup.assets, id: \.localIdentifier) { asset in
                                    Button {
                                        if let idx = assets.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) {
                                            let items = assets.map { a in
                                                PhotoPreviewItem(
                                                    id: a.localIdentifier,
                                                    assetID: a.localIdentifier,
                                                    thumbnail: TripAssetThumbnailCache.shared.get(a.localIdentifier) ?? UIImage(),
                                                    caption: title
                                                )
                                            }
                                            PhotoLightboxPresenter.present(items: items, startIndex: idx)
                                        }
                                    } label: {
                                        Color.clear
                                            .aspectRatio(1, contentMode: .fit)
                                            .overlay(
                                                TripAssetThumbnail(asset: asset, side: 140)
                                            )
                                            .clipped()
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        } header: {
                            HStack {
                                Text(Self.dayHeader(dayGroup.day))
                                    .font(.headline)
                                Spacer()
                                Text("\(dayGroup.assets.count)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.bar)
                        }
                    }
                }
            }
            .navigationTitle("\(title) · \(subtitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
        }
    }

    private static func dayHeader(_ date: Date) -> String {
        Formatters.string(date, format: "M月d日 EEEE")
    }
}

private struct TripDayStayRow: View {
    let stay: Stay
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @State private var thumb: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    Circle().fill(stay.categoryDisplayTint.opacity(0.14))
                    PlaceIcon(category: stay.category, categoryRaw: stay.categoryRaw, isLandmark: stay.isLandmark, size: 22)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(stay.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                let timeStr: String = {
                    if let dep = stay.departure {
                        return "\(Formatters.timeHM(stay.arrival)) – \(Formatters.timeHM(dep))"
                    }
                    return Formatters.timeHM(stay.arrival)
                }()
                Text([stay.city, timeStr].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .task(id: stay.id) {
            let items = await StintPhotoFetcher.shared.stayPhotoItems(for: stay)
            thumb = items.first?.thumbnail
        }
    }
}



struct EditTripSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    private static let emojiChoices = [
        "🧭", "🏔️", "🏝️", "🏙️", "✈️", "🚗", "🧳", "🚆", "🏕️", "🍜", "📷", "🌸", "🍁", "❄️"
    ]

    private enum FocusField: Hashable {
        case title, notes
    }

    let trip: Trip
    @State private var title: String
    @State private var coverEmoji: String
    @State private var startDate: Date
    @State private var endDate: Date
    @State private var notes: String
    @FocusState private var focusedField: FocusField?

    init(trip: Trip) {
        self.trip = trip
        _title = State(initialValue: trip.title)
        _coverEmoji = State(initialValue: trip.coverEmoji)
        _startDate = State(initialValue: trip.startDate)
        _endDate = State(initialValue: trip.endDate ?? trip.startDate)
        _notes = State(initialValue: trip.notes)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("名称")
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.secondary)
                                .padding(.leading, 12)

                            VStack(spacing: 0) {
                                TextField("输入旅程名称", text: $title)
                                    .font(.body)
                                    .focused($focusedField, equals: .title)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 14)

                                Divider().padding(.leading, 16)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12) {
                                        ForEach(Self.emojiChoices, id: \.self) { emoji in
                                            let selected = coverEmoji == emoji
                                            Button {
                                                Haptics.selection()
                                                coverEmoji = emoji
                                            } label: {
                                                Text(emoji)
                                                    .font(.system(size: 26))
                                                    .frame(width: 46, height: 46)
                                                    .background(
                                                        selected ? Color.blue.opacity(0.16) : Color.clear,
                                                        in: Circle()
                                                    )
                                                    .overlay(
                                                        Circle()
                                                            .stroke(selected ? Color.blue : Color.clear, lineWidth: 1.8)
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                }
                            }
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .id("topSection")

                        VStack(alignment: .leading, spacing: 8) {
                            Text("时间")
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.secondary)
                                .padding(.leading, 12)

                            VStack(spacing: 0) {
                                DatePicker("开始", selection: $startDate, displayedComponents: [.date, .hourAndMinute])
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)

                                Divider().padding(.leading, 16)

                                DatePicker("结束", selection: $endDate, in: startDate..., displayedComponents: [.date, .hourAndMinute])
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                            }
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("备注")
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.secondary)
                                .padding(.leading, 12)

                            TextEditor(text: $notes)
                                .focused($focusedField, equals: .notes)
                                .frame(minHeight: 120)
                                .padding(10)
                                .scrollContentBackground(.hidden)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .id("notesSection")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, focusedField == .notes ? 100 : 28)
                    .animation(.easeInOut(duration: 0.25), value: focusedField)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(Color(.systemGroupedBackground))
                .onChange(of: focusedField) { field in
                    if field == .notes {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                scrollProxy.scrollTo("notesSection", anchor: .bottom)
                            }
                        }
                    } else if field == nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                scrollProxy.scrollTo("topSection", anchor: .top)
                            }
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                    }
                    .fontWeight(.semibold)
                }
            }
            .navigationTitle("编辑旅程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .frame(width: 32, height: 32)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        var updated = trip
                        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedTitle.isEmpty { updated.title = trimmedTitle }
                        updated.coverEmoji = coverEmoji
                        updated.startDate = startDate
                        updated.endDate = max(startDate, endDate)
                        updated.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
                        Haptics.success()
                        dismiss()
                        PresentationScheduler.afterDismiss {
                            store.upsertTrip(updated)
                        }
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.blue, in: Circle())
                    }
                }
            }
            .onChange(of: startDate) { newStart in
                if endDate < newStart { endDate = newStart }
            }
        }
        .presentationDragIndicator(.visible)
    }
}

struct NewRecordingSheet: View {
    @EnvironmentObject private var engine: LocationEngine
    @Environment(\.dismiss) private var dismiss

    @State private var activity: ActivityType = .walking
    @State private var title = ""

    private var defaultPlaceholder: String {
        "\(activity.title) · \(Formatters.string(Date(), format: "M月d日 HH:mm"))"
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.primary)
                        .frame(width: 36, height: 36)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)

                Spacer()

                Text("开始记录")
                    .font(.headline)

                Spacer()

                Button {
                    Haptics.medium()
                    let finalTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    engine.beginRecording(activity: activity, title: finalTitle.isEmpty ? defaultPlaceholder : finalTitle)
                    dismiss()
                } label: {
                    Image(systemName: "record.circle")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.white)
                        .frame(width: 38, height: 38)
                        .background(Color.blue, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(ActivityType.allCases) { item in
                        let selected = activity == item
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.18)) {
                                activity = item
                            }
                        } label: {
                            VStack(spacing: 8) {
                                ZStack {
                                    Circle()
                                        .fill(selected ? Color.orange : Color.orange.opacity(0.16))
                                        .frame(width: 58, height: 58)
                                    Image(systemName: item.symbol)
                                        .font(.system(size: 24, weight: .semibold))
                                        .foregroundColor(selected ? .white : .orange)
                                }
                                Text(item.title)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                                    .foregroundColor(selected ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 18)
                .padding(.horizontal, 8)

                Divider().padding(.horizontal, 16)

                TextField(defaultPlaceholder, text: $title)
                    .font(.body)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 15)
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.horizontal, 16)

            Text("手动记录使用更高的定位精度，和全天自动记录互不影响。结束后保存在“旅程”页的“记录”里。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // 毛玻璃 + 只清容器底色。不能用 WaySheetMediumEnforcer：它会把 detents 强制成
            // [.medium()]，340pt 的固定高度会被改掉（用户可见行为变化）。
            // 不清容器底色的话，iOS 16.0/16.1 的系统实色底会把模糊完全盖住。
            WayFrostedSheetBackground()
                .ignoresSafeArea()
            WaySheetClearBackgroundEnforcer().allowsHitTesting(false)
        }
        .presentationDetents([.height(340), .medium])
        .presentationDragIndicator(.visible)
    }
}

struct NewTripSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var startDate = Calendar.current.date(byAdding: .day, value: -3, to: Date()) ?? Date()
    @State private var endDate = Date()
    @State private var notes = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("旅程信息") {
                    TextField("旅程名称（如：杭州 3 日游）", text: $title)
                    DatePicker("开始日期", selection: $startDate, displayedComponents: .date)
                    DatePicker("结束日期", selection: $endDate, in: startDate..., displayedComponents: .date)
                }
                Section("备注") {
                    TextField("写点回忆…", text: $notes)
                }
            }
            .navigationTitle("新建旅程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let cal = Calendar.current
                        let s = cal.startOfDay(for: startDate)
                        let e = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: endDate)) ?? endDate
                        let name = title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "未命名旅程"
                        let savedNotes = notes
                        Haptics.success()
                        dismiss()
                        PresentationScheduler.afterDismiss {
                            store.upsertTrip(Trip(title: name, startDate: s, endDate: e, notes: savedNotes, coverEmoji: "🧳"))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 1:1 Upstream Travel Postcard (4 Templates + 3D Flip + Handwritten Back + Stamp Postmark + Dual-Side Share)

private struct TripPostcardDesign: Codable, Equatable {
    enum Template: String, Codable, CaseIterable, Identifiable {
        case classic, film, editorial, vintage
        var id: String { rawValue }

        var name: String {
            switch self {
            case .classic: return "经典"
            case .film: return "胶片"
            case .editorial: return "留白"
            case .vintage: return "复古"
            }
        }
    }

    enum Hand: String, Codable, CaseIterable, Identifiable {
        case pen, brush, serif, typewriter
        var id: String { rawValue }

        var name: String {
            switch self {
            case .pen: return "钢笔"
            case .brush: return "楷书"
            case .serif: return "宋体"
            case .typewriter: return "打字机"
            }
        }

        var chinese: String {
            switch self {
            case .pen: return "HanziPenSC-W3"
            case .brush: return "STKaitiSC-Regular"
            case .serif: return "STSongti-SC-Regular"
            case .typewriter: return "PingFangSC-Light"
            }
        }

        var latin: String {
            switch self {
            case .pen: return "BradleyHandITCTT-Bold"
            case .brush: return "SnellRoundhand"
            case .serif: return "Georgia-Italic"
            case .typewriter: return "AmericanTypewriter"
            }
        }

        func font(for text: String, size: CGFloat) -> Font {
            let cjk = text.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) }
            let scale: CGFloat = !cjk && self == .brush ? 1.25 : 1
            return .custom(cjk ? chinese : latin, fixedSize: size * scale)
        }
    }

    enum Ink: String, Codable, CaseIterable, Identifiable {
        case navy, black, brick, forest
        var id: String { rawValue }

        var color: Color {
            switch self {
            case .navy: return Color(red: 0.16, green: 0.20, blue: 0.40)
            case .black: return Color(red: 0.13, green: 0.13, blue: 0.14)
            case .brick: return Color(red: 0.62, green: 0.20, blue: 0.16)
            case .forest: return Color(red: 0.14, green: 0.36, blue: 0.27)
            }
        }
    }

    var template: Template = .classic
    var hand: Hand = .pen
    var ink: Ink = .navy
    var photoID: String? = nil
    var zoom: CGFloat = 1
    var shiftWidth: CGFloat = 0
    var shiftHeight: CGFloat = 0

    var shift: CGSize {
        get { CGSize(width: shiftWidth, height: shiftHeight) }
        set { shiftWidth = newValue.width; shiftHeight = newValue.height }
    }

    private static func key(_ tripID: UUID) -> String { "wt16.postcard.design.\(tripID.uuidString)" }

    static func saved(for tripID: UUID) -> TripPostcardDesign? {
        UserDefaults.standard.data(forKey: key(tripID)).flatMap { try? JSONDecoder().decode(TripPostcardDesign.self, from: $0) }
    }

    func save(for tripID: UUID) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key(tripID))
        }
    }
}

private struct TripPostcardContent {
    var title: String
    var subtitle: String
    var image: UIImage?
    var message: String
    var postmark: PassportStamp
    var countryCode: String?
    var sent: Date
    var design = TripPostcardDesign()

    static func make(trip: Trip, stays: [Stay], chunks: [TrackChunk]) -> TripPostcardContent {
        let visited = stays.filter { $0.category != .airport && $0.category != .transport }
        let named = (visited.isEmpty ? stays : visited).compactMap(\.city).filter { !$0.isEmpty }
        let counts = Dictionary(named.map { ($0, 1) }, uniquingKeysWith: +)
        let city = counts.max { $0.value < $1.value }?.key ?? trip.title
        let code = stays.first { $0.city == city }?.countryCode ?? stays.first?.countryCode
        let coordStay = stays.first { $0.city == city } ?? stays.first
        let stamp = PassportStamp(
            id: "postmark.\(trip.id.uuidString)",
            kind: .city,
            date: trip.startDate,
            countryCode: code,
            city: city,
            latitude: coordStay?.latitude ?? 0,
            longitude: coordStay?.longitude ?? 0
        )
        let distance = chunks.filter { $0.mode != .flying }.reduce(0.0) { $0 + $1.distance }
        let cities = named.removingDuplicates()
        let memorable = visited.filter(\.isLandmark).max { $0.duration < $1.duration }
            ?? visited.filter { $0.category != .hotel && $0.category != .home && $0.city != nil }.max { $0.duration < $1.duration }
        var lines = [trip.dateRangeText]
        if distance > 500 {
            lines.append("走过 \(Formatters.distance(distance))")
        }
        if cities.count > 1 {
            lines.append(cities.prefix(4).joined(separator: " → "))
        }
        if let memorable {
            lines.append("最难忘的是\(memorable.displayName)。")
        }
        let savedMessage = UserDefaults.standard.string(forKey: "wt16.postcard.msg.\(trip.id.uuidString)")
        return TripPostcardContent(
            title: city,
            subtitle: trip.dateRangeText,
            image: nil,
            message: savedMessage?.nilIfEmpty ?? lines.joined(separator: "\n"),
            postmark: stamp,
            countryCode: code,
            sent: Date(),
            design: TripPostcardDesign.saved(for: trip.id) ?? TripPostcardDesign()
        )
    }
}

private struct TripPostcardPhotoChoice: Identifiable, Equatable {
    let id: String
    let asset: PHAsset?

    static let route = TripPostcardPhotoChoice(id: "route", asset: nil)
    static let pickedFile = TripPostcardPhotoChoice(id: "file", asset: nil)

    static func == (lhs: TripPostcardPhotoChoice, rhs: TripPostcardPhotoChoice) -> Bool { lhs.id == rhs.id }

    static func customFileURL(for tripID: UUID) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("postcard-\(tripID.uuidString).jpg")
    }
}

@MainActor
private enum TripPostcardHandFonts {
    private static var asked: Set<String> = []

    static func isReady(_ name: String) -> Bool { UIFont(name: name, size: 12) != nil }

    static func fetch(_ name: String) async -> Bool {
        if isReady(name) { return true }
        guard asked.insert(name).inserted else { return false }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: name] as CFDictionary)
        return await withCheckedContinuation { continuation in
            var done = false
            let lock = NSLock()
            func finish(_ ok: Bool) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                continuation.resume(returning: ok)
            }
            // [第一轮修复] 检查匹配返回值并增加超时兜底，防止离线或字体不可用时 Continuation 永久挂起导致明信片字迹切换无响应
            let started = CTFontDescriptorMatchFontDescriptorsWithProgressHandler([descriptor] as CFArray, nil) { state, _ in
                if state == .didFinish { finish(UIFont(name: name, size: 12) != nil) }
                if state == .didFailWithError { finish(false) }
                return true
            }
            if !started {
                finish(false)
            } else {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.0) {
                    finish(UIFont(name: name, size: 12) != nil)
                }
            }
        }
    }
}

private struct TripPostcardCardView: View {
    let content: TripPostcardContent
    @Binding var flipped: Bool
    var recipient: String = "一年后的我"
    var editing: Binding<TripPostcardDesign>? = nil

    var body: some View {
        ZStack {
            TripPostcardFrontView(content: content, editing: flipped ? nil : editing)
                .modifier(TripPostcardFaceUp(angle: flipped ? 180 : 0))
            TripPostcardBackView(content: content, recipient: recipient)
                .modifier(TripPostcardFaceUp(angle: flipped ? 0 : -180))
        }
        .aspectRatio(1.5, contentMode: .fit)
        .animation(.spring(response: 0.72, dampingFraction: 0.78), value: flipped)
        .contentShape(Rectangle())
        .onTapGesture {
            Haptics.light()
            flipped.toggle()
        }
    }
}

private struct TripPostcardFaceUp: ViewModifier, Animatable {
    var angle: Double
    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        content
            .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            .opacity(abs(angle) < 90 ? 1 : 0)
    }
}

private struct TripPostcardFramedPhoto: View {
    let image: UIImage?
    let design: TripPostcardDesign
    var editing: Binding<TripPostcardDesign>?
    var tone: TripPostcardDesign.Template = .classic

    @GestureState private var drag = CGSize.zero
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.size
            let zoom = min(max(design.zoom * pinch, 1), 4)
            let shift = Self.clamp(
                CGSize(
                    width: design.shift.width + drag.width / max(frame.width, 1),
                    height: design.shift.height + drag.height / max(frame.height, 1)
                ),
                zoom: zoom,
                image: image?.size,
                frame: frame
            )
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: frame.width, height: frame.height)
                        .scaleEffect(zoom)
                        .offset(x: shift.width * frame.width, y: shift.height * frame.height)
                        .modifier(Tone(template: tone))
                } else {
                    Color(red: 0.90, green: 0.88, blue: 0.84)
                }
            }
            .frame(width: frame.width, height: frame.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(editing == nil ? nil : adjust(frame: frame))
        }
    }

    private func adjust(frame: CGSize) -> some Gesture {
        let move = DragGesture(minimumDistance: 6)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                guard let editing else { return }
                let moved = CGSize(
                    width: editing.wrappedValue.shift.width + value.translation.width / max(frame.width, 1),
                    height: editing.wrappedValue.shift.height + value.translation.height / max(frame.height, 1)
                )
                editing.wrappedValue.shift = Self.clamp(moved, zoom: editing.wrappedValue.zoom, image: image?.size, frame: frame)
            }
        let zoom = MagnificationGesture()
            .updating($pinch) { value, state, _ in state = value }
            .onEnded { value in
                guard let editing else { return }
                let nextZoom = min(max(editing.wrappedValue.zoom * value, 1), 4)
                editing.wrappedValue.zoom = nextZoom
                editing.wrappedValue.shift = Self.clamp(editing.wrappedValue.shift, zoom: nextZoom, image: image?.size, frame: frame)
            }
        return move.simultaneously(with: zoom)
    }

    static func clamp(_ shift: CGSize, zoom: CGFloat, image: CGSize?, frame: CGSize) -> CGSize {
        guard let image, image.width > 0, image.height > 0, frame.width > 0, frame.height > 0 else { return .zero }
        let fill = max(frame.width / image.width, frame.height / image.height)
        let spareX = (image.width * fill * zoom - frame.width) / 2 / frame.width
        let spareY = (image.height * fill * zoom - frame.height) / 2 / frame.height
        return CGSize(
            width: min(max(shift.width, -spareX), spareX),
            height: min(max(shift.height, -spareY), spareY)
        )
    }

    private struct Tone: ViewModifier {
        let template: TripPostcardDesign.Template
        func body(content: Content) -> some View {
            switch template {
            case .vintage:
                content.saturation(0.55).contrast(0.92).brightness(0.02)
                    .overlay(Rectangle().fill(Color(red: 0.75, green: 0.50, blue: 0.25).opacity(0.22)).blendMode(.multiply))
            case .film:
                content.saturation(0.9)
                    .overlay(Rectangle().fill(Color(red: 1.0, green: 0.60, blue: 0.20).opacity(0.06)).blendMode(.softLight))
            default:
                content
            }
        }
    }
}

private struct TripPostcardFrontView: View {
    let content: TripPostcardContent
    var editing: Binding<TripPostcardDesign>? = nil

    private let paper = Color(red: 0.99, green: 0.98, blue: 0.96)
    private let ink = Color(red: 0.13, green: 0.13, blue: 0.15)

    var body: some View {
        GeometryReader { proxy in
            let unit = proxy.size.width / 360
            Group {
                switch content.design.template {
                case .classic: classic(unit)
                case .film: film(unit)
                case .editorial: editorial(unit)
                case .vintage: vintage(unit)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(RoundedRectangle(cornerRadius: 10 * unit, style: .continuous))
            .shadow(color: .black.opacity(0.20), radius: 12, y: 6)
        }
    }

    private func photo(_ tone: TripPostcardDesign.Template = .classic) -> TripPostcardFramedPhoto {
        TripPostcardFramedPhoto(image: content.image, design: editing?.wrappedValue ?? content.design, editing: editing, tone: tone)
    }

    private var latin: Bool { Self.latin(content.title) }

    private func classic(_ unit: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            photo()
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: -4 * unit) {
                Text("Greetings from")
                    .font(.custom("SnellRoundhand-Bold", fixedSize: 24 * unit))
                Text(Self.lettering(content.title))
                    .font(latin ? .custom("AvenirNextCondensed-Heavy", fixedSize: 52 * unit) : .system(size: 46 * unit, weight: .black))
                    .lineLimit(1).minimumScaleFactor(0.4)
                    .shadow(color: .black.opacity(0.35), radius: 0, x: 2 * unit, y: 2 * unit)
                Text(content.subtitle)
                    .font(.system(size: 11 * unit, weight: .semibold))
                    .opacity(0.85)
                    .padding(.top, 8 * unit)
            }
            .foregroundColor(.white)
            .padding(18 * unit)
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 4 * unit, style: .continuous))
        .padding(9 * unit)
        .background(paper)
    }

    private func film(_ unit: CGFloat) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                photo(.film)
                Text(Self.filmDate(content.postmark.date))
                    .font(.system(size: 11 * unit, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.55, blue: 0.20))
                    .shadow(color: Color(red: 1.0, green: 0.40, blue: 0.10).opacity(0.8), radius: 2 * unit)
                    .padding(10 * unit)
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 2 * unit, style: .continuous))
            HStack(alignment: .lastTextBaseline) {
                Text(content.title)
                    .font(latin ? .custom("Didot-Italic", fixedSize: 24 * unit) : .system(size: 20 * unit, weight: .medium, design: .serif))
                    .lineLimit(1).minimumScaleFactor(0.5)
                Spacer(minLength: 8 * unit)
                Text(content.subtitle)
                    .font(.system(size: 9 * unit, weight: .medium, design: .monospaced))
                    .opacity(0.55)
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
            .foregroundColor(ink)
            .frame(height: 44 * unit)
            .padding(.horizontal, 4 * unit)
        }
        .padding([.horizontal, .top], 12 * unit)
        .padding(.bottom, 2 * unit)
        .background(paper)
    }

    private func editorial(_ unit: CGFloat) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text("WAYTRACE")
                    .font(.system(size: 7 * unit, weight: .semibold))
                    .tracking(2.5 * unit)
                    .opacity(0.5)
                Spacer()
                Text(content.title)
                    .font(latin ? .custom("Didot", fixedSize: 30 * unit) : .system(size: 26 * unit, weight: .semibold, design: .serif))
                    .lineLimit(3).minimumScaleFactor(0.45)
                Rectangle().fill(ink.opacity(0.6)).frame(width: 22 * unit, height: 1).padding(.vertical, 9 * unit)
                Text(Self.coordinates(content.postmark))
                    .font(.system(size: 7.5 * unit, weight: .medium, design: .monospaced))
                    .opacity(0.6)
                Text(content.subtitle)
                    .font(.system(size: 8 * unit, weight: .medium))
                    .opacity(0.6)
                    .lineLimit(2).minimumScaleFactor(0.7)
                    .padding(.top, 3 * unit)
            }
            .foregroundColor(ink)
            .padding(.vertical, 18 * unit)
            .padding(.leading, 18 * unit)
            .padding(.trailing, 12 * unit)
            .frame(width: 128 * unit, alignment: .leading)
            photo()
                .padding([.vertical, .trailing], 14 * unit)
        }
        .background(Color(red: 0.96, green: 0.95, blue: 0.92))
    }

    private func vintage(_ unit: CGFloat) -> some View {
        ZStack {
            photo(.vintage)
            RadialGradient(
                colors: [.clear, Color(red: 0.25, green: 0.15, blue: 0.05).opacity(0.45)],
                center: .center,
                startRadius: 90 * unit,
                endRadius: 260 * unit
            )
            .allowsHitTesting(false)
            ZStack {
                RoundedRectangle(cornerRadius: 3 * unit).stroke(paper.opacity(0.9), lineWidth: 1.4 * unit).padding(12 * unit)
                RoundedRectangle(cornerRadius: 2 * unit).stroke(paper.opacity(0.7), lineWidth: 0.6 * unit).padding(16 * unit)
                VStack(spacing: 4 * unit) {
                    Text("漫迹 · \(String(Calendar.current.component(.year, from: content.postmark.date)))")
                        .font(.custom("Copperplate", fixedSize: 9 * unit))
                        .tracking(2 * unit)
                    Text(Self.lettering(content.title))
                        .font(latin ? .custom("Copperplate-Bold", fixedSize: 38 * unit) : .system(size: 36 * unit, weight: .heavy, design: .serif))
                        .tracking(latin ? 2 * unit : 6 * unit)
                        .lineLimit(1).minimumScaleFactor(0.4)
                }
                .foregroundColor(paper)
                .shadow(color: .black.opacity(0.5), radius: 3 * unit, y: 1 * unit)
                .padding(.horizontal, 28 * unit)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 30 * unit)
            }
            .allowsHitTesting(false)
        }
    }

    static func latin(_ text: String) -> Bool { text.unicodeScalars.allSatisfy { $0.value < 0x0250 || $0 == " " } }
    static func lettering(_ text: String) -> String { latin(text) ? text.uppercased() : text }

    static func filmDate(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "'%02d %2d %02d", (c.year ?? 0) % 100, c.month ?? 0, c.day ?? 0)
    }

    static func coordinates(_ stamp: PassportStamp) -> String {
        guard stamp.latitude != 0 || stamp.longitude != 0 else { return "" }
        return String(
            format: "%.2f°%@  %.2f°%@",
            abs(stamp.latitude), stamp.latitude >= 0 ? "N" : "S",
            abs(stamp.longitude), stamp.longitude >= 0 ? "E" : "W"
        )
    }
}

private struct TripPostcardBackView: View {
    let content: TripPostcardContent
    let recipient: String

    private let line = Color(red: 0.80, green: 0.76, blue: 0.68)
    private var ink: Color { content.design.ink.color }

    private static let sentFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    var body: some View {
        GeometryReader { proxy in
            let unit = proxy.size.width / 360
            let hand = content.design.hand
            ZStack(alignment: .topLeading) {
                Color(red: 0.98, green: 0.96, blue: 0.91)
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 8 * unit) {
                        Text(content.message)
                            .font(hand.font(for: content.message, size: (hand == .typewriter ? 11.5 : 13) * unit))
                            .foregroundColor(ink)
                            .lineSpacing(4 * unit)
                            .minimumScaleFactor(0.6)
                            .rotationEffect(.degrees(hand == .typewriter ? 0 : -1.2), anchor: .topLeading)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        Text("— 漫迹 · \(Self.sentFormatter.string(from: content.sent))")
                            .font(hand.font(for: "漫迹", size: 9.5 * unit))
                            .foregroundColor(ink.opacity(0.65))
                    }
                    .padding(16 * unit)
                    .frame(width: proxy.size.width * 0.56)

                    Rectangle().fill(line).frame(width: 1).padding(.vertical, 18 * unit)

                    VStack(alignment: .trailing, spacing: 0) {
                        TripPostageStampView(countryCode: content.countryCode, year: Calendar.current.component(.year, from: content.sent))
                            .frame(width: 58 * unit, height: 70 * unit)
                        Spacer()
                        VStack(alignment: .leading, spacing: 4 * unit) {
                            Text("TO")
                                .font(.custom("AvenirNextCondensed-DemiBold", fixedSize: 9 * unit))
                                .foregroundColor(ink.opacity(0.5))
                            Text(recipient)
                                .font(hand.font(for: recipient, size: 14 * unit))
                                .foregroundColor(ink)
                                .lineLimit(1).minimumScaleFactor(0.6)
                                .frame(height: 20 * unit, alignment: .bottom)
                            Rectangle().fill(line).frame(height: 0.8)
                            Rectangle().fill(line).frame(height: 0.8).padding(.top, 18 * unit)
                        }
                    }
                    .padding(14 * unit)
                }

                StampArtView(stamp: content.postmark)
                    .environment(\.colorScheme, .light)
                    .frame(width: 92 * unit, height: 92 * unit)
                    .rotationEffect(.degrees(-14))
                    .opacity(0.88)
                    .position(x: proxy.size.width * 0.74, y: 58 * unit)

                TripPostcardCancellation()
                    .stroke(Color.black.opacity(0.32), lineWidth: 1.2)
                    .frame(width: 70 * unit, height: 26 * unit)
                    .position(x: proxy.size.width * 0.62, y: 58 * unit)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10 * unit, style: .continuous))
            .shadow(color: .black.opacity(0.20), radius: 12, y: 6)
        }
    }
}

private struct TripPostcardCancellation: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for row in 0..<4 {
            let y = rect.minY + rect.height * CGFloat(row) / 3
            path.move(to: CGPoint(x: rect.minX, y: y))
            for x in stride(from: rect.minX, through: rect.maxX, by: 2) {
                path.addLine(to: CGPoint(x: x, y: y + 2.5 * sin((x - rect.minX) / 6)))
            }
        }
        return path
    }
}

private struct TripPostageStampView: View {
    let countryCode: String?
    let year: Int

    var body: some View {
        GeometryReader { proxy in
            let unit = proxy.size.width / 58
            ZStack {
                TripPerforatedShape(radius: 2.2 * unit)
                    .fill(Color.white, style: FillStyle(eoFill: true))
                    .shadow(color: .black.opacity(0.15), radius: 1)
                VStack(spacing: 2 * unit) {
                    Text(countryCode.map { CountryText.flag(for: $0) } ?? "🌏")
                        .font(.system(size: 22 * unit))
                    Text("漫迹")
                        .font(.system(size: 7 * unit, weight: .bold))
                    Text(String(year))
                        .font(.system(size: 7 * unit, weight: .bold, design: .monospaced))
                }
                .foregroundColor(Color(red: 0.50, green: 0.12, blue: 0.16))
                .frame(width: proxy.size.width - 10 * unit, height: proxy.size.height - 10 * unit)
                .background(Color(red: 0.98, green: 0.90, blue: 0.82))
            }
        }
    }
}

private struct TripPerforatedShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        let step = radius * 3
        for x in stride(from: rect.minX + step / 2, to: rect.maxX, by: step) {
            path.addEllipse(in: CGRect(x: x - radius, y: rect.minY - radius, width: radius * 2, height: radius * 2))
            path.addEllipse(in: CGRect(x: x - radius, y: rect.maxY - radius, width: radius * 2, height: radius * 2))
        }
        for y in stride(from: rect.minY + step / 2, to: rect.maxY, by: step) {
            path.addEllipse(in: CGRect(x: rect.minX - radius, y: y - radius, width: radius * 2, height: radius * 2))
            path.addEllipse(in: CGRect(x: rect.maxX - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }
        return path
    }
}

private struct TripPostcardSheet: View {
    let trip: Trip
    let stays: [Stay]
    let chunks: [TrackChunk]
    let assets: [PHAsset]

    @Environment(\.dismiss) private var dismiss
    @State private var content: TripPostcardContent?
    @State private var design = TripPostcardDesign()
    @State private var flipped = false
    @State private var message = ""
    @State private var recipient = "一年后的我"
    @State private var photos: [TripPostcardPhotoChoice] = []
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var pickedItem: PhotosPickerItem?
    private struct PostcardShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    @State private var loadingPhotoID: String?
    @State private var fontsReady = 0
    @State private var shareItem: PostcardShareItem?
    @State private var sentToFuture = false
    @State private var sendingAnim = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let content {
                        TripPostcardCardView(
                            content: current(content),
                            flipped: $flipped,
                            recipient: recipient,
                            editing: $design
                        )
                        .id(fontsReady)
                        .padding(.horizontal, 20)
                        .scaleEffect(sendingAnim ? 0.35 : 1)
                        .rotationEffect(.degrees(sendingAnim ? -10 : 0))
                        .offset(y: sendingAnim ? -500 : 0)
                        .opacity(sendingAnim ? 0 : 1)
                    } else {
                        ProgressView()
                            .frame(height: 220)
                    }

                    Picker("正反面", selection: $flipped) {
                        Text("正面").tag(false)
                        Text("背面").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)

                    if flipped {
                        backEditor
                    } else {
                        frontEditor
                    }

                    actionButtons
                }
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("旅行明信片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await prepare()
            }
            .onChange(of: design.photoID) { _ in
                design.save(for: trip.id)
                Task { await loadSelectedPhoto() }
            }
            .onChange(of: design.template) { _ in design.save(for: trip.id) }
            .onChange(of: design.hand) { _ in
                design.save(for: trip.id)
                Task { await fetchFont() }
            }
            .onChange(of: design.ink) { _ in design.save(for: trip.id) }
            .onChange(of: design.zoom) { _ in design.save(for: trip.id) }
            .onChange(of: design.shiftWidth) { _ in design.save(for: trip.id) }
            .onChange(of: message) { newVal in
                UserDefaults.standard.set(newVal, forKey: "wt16.postcard.msg.\(trip.id.uuidString)")
            }
            .onChange(of: pickedItem) { _ in
                Task { await usePickedPhoto() }
            }
            .sheet(item: $shareItem) { item in
                SystemShareSheet(items: [item.url])
            }
        }
    }

    private var frontEditor: some View {
        VStack(alignment: .leading, spacing: 18) {
            editorSection("样式") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(TripPostcardDesign.Template.allCases) { template in
                            templateTile(template)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }

            editorSection("正面配图") {
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            PhotosPicker(selection: $pickedItem, matching: .images) {
                                VStack(spacing: 4) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.title3)
                                    Text("相册")
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundColor(.blue)
                                .frame(width: 66, height: 66)
                                .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            ForEach(photos) { photo in
                                photoTile(photo)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    Text("可在明信片上单指拖动、双指缩放调整画面构图")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 20)
                }
            }
        }
    }

    private var backEditor: some View {
        VStack(alignment: .leading, spacing: 18) {
            editorSection("写点什么") {
                TextEditor(text: $message)
                    .frame(minHeight: 96)
                    .padding(10)
                    .scrollContentBackground(.hidden)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 20)
            }

            editorSection("字迹") {
                HStack(spacing: 10) {
                    ForEach(TripPostcardDesign.Hand.allCases) { hand in
                        let selected = design.hand == hand
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) { design.hand = hand }
                        } label: {
                            Text(hand.name)
                                .font(hand.font(for: hand.name, size: 15))
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .foregroundColor(selected ? .white : design.ink.color)
                                .background(
                                    selected ? design.ink.color : Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .id("\(hand.rawValue)-\(fontsReady)")
                    }
                }
                .padding(.horizontal, 20)
            }

            editorSection("墨水") {
                HStack(spacing: 14) {
                    ForEach(TripPostcardDesign.Ink.allCases) { ink in
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) { design.ink = ink }
                        } label: {
                            Circle()
                                .fill(ink.color)
                                .frame(width: 28, height: 28)
                                .padding(4)
                                .overlay(Circle().stroke(design.ink == ink ? ink.color : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var actionButtons: some View {
        VStack(spacing: 10) {
            Button {
                Haptics.medium()
                exportDualSidePostcard()
            } label: {
                Label("分享高清明信片（正反面）", systemImage: "square.and.arrow.up")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(content == nil)

            Button {
                scheduleForNextYear()
            } label: {
                Label(sentToFuture ? "已寄出，一年后送达" : "寄给一年后的自己", systemImage: sentToFuture ? "checkmark.circle.fill" : "paperplane.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(.bordered)
            .disabled(content == nil || sentToFuture)
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private func editorSection<Content: View>(_ title: String, @ViewBuilder body: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .padding(.horizontal, 20)
            body()
        }
    }

    private func templateTile(_ template: TripPostcardDesign.Template) -> some View {
        let selected = design.template == template
        return Button {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.22)) { design.template = template }
        } label: {
            VStack(spacing: 6) {
                if let content {
                    var sample = current(content)
                    let _ = { sample.design.template = template }()
                    TripPostcardFrontView(content: sample)
                        .frame(width: 120, height: 80)
                        .allowsHitTesting(false)
                }
                Text(template.name)
                    .font(.caption.weight(selected ? .bold : .medium))
                    .foregroundColor(selected ? .primary : .secondary)
            }
            .padding(4)
            .overlay(alignment: .top) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? Color.orange : .clear, lineWidth: 2.5)
                    .frame(width: 128, height: 88)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func photoTile(_ photo: TripPostcardPhotoChoice) -> some View {
        let selected = (design.photoID ?? photos.first?.id) == photo.id
        return Button {
            guard !selected else { return }
            Haptics.selection()
            design.zoom = 1
            design.shift = .zero
            design.photoID = photo.id
        } label: {
            ZStack {
                if let thumb = thumbnails[photo.id] {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Color(.tertiarySystemFill)
                }
                if photo.id == TripPostcardPhotoChoice.route.id {
                    Image(systemName: "point.topleft.down.curvedto.point.filled.bottomright.up")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .padding(5)
                        .background(Color.black.opacity(0.4), in: Circle())
                }
                if loadingPhotoID == photo.id {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: 66, height: 66)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? Color.orange : .clear, lineWidth: 2.5)
            )
        }
        .buttonStyle(.plain)
        .task(id: photo.id) { await loadThumb(for: photo) }
    }

    private func current(_ base: TripPostcardContent) -> TripPostcardContent {
        var copy = base
        copy.message = message
        copy.design = design
        return copy
    }

    private func prepare() async {
        let made = TripPostcardContent.make(trip: trip, stays: stays, chunks: chunks)
        design = made.design
        message = made.message
        content = made
        sentToFuture = UserDefaults.standard.bool(forKey: "wt16.postcard.sent.\(trip.id.uuidString)")

        var choices: [TripPostcardPhotoChoice] = []
        let favs = assets.filter(\.isFavorite)
        let ordered = favs + assets.filter { !$0.isFavorite }
        for asset in ordered.prefix(12) {
            choices.append(TripPostcardPhotoChoice(id: "asset:\(asset.localIdentifier)", asset: asset))
        }
        choices.append(.route)
        if FileManager.default.fileExists(atPath: TripPostcardPhotoChoice.customFileURL(for: trip.id).path) {
            choices.insert(.pickedFile, at: 0)
        }
        photos = choices
        await loadSelectedPhoto()
        await fetchFont()
    }

    private func loadThumb(for photo: TripPostcardPhotoChoice) async {
        guard thumbnails[photo.id] == nil else { return }
        if let asset = photo.asset {
            if let img = await TripPhotoFetcher.thumbnail(for: asset, side: 180) {
                thumbnails[photo.id] = img
            }
        } else if photo.id == TripPostcardPhotoChoice.pickedFile.id {
            if let data = try? Data(contentsOf: TripPostcardPhotoChoice.customFileURL(for: trip.id)),
               let img = UIImage(data: data) {
                thumbnails[photo.id] = img
            }
        } else {
            if let img = await renderRouteBackdrop(size: CGSize(width: 240, height: 160)) {
                thumbnails[photo.id] = img
            }
        }
    }

    private func loadSelectedPhoto() async {
        let id = design.photoID ?? photos.first?.id ?? TripPostcardPhotoChoice.route.id
        loadingPhotoID = id
        defer { loadingPhotoID = nil }

        var loaded: UIImage?
        if id.hasPrefix("asset:") {
            let localID = String(id.dropFirst(6))
            if let asset = assets.first(where: { $0.localIdentifier == localID })
                ?? PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject {
                loaded = await TripPhotoFetcher.thumbnail(for: asset, side: 1400)
            }
        } else if id == TripPostcardPhotoChoice.pickedFile.id {
            if let data = try? Data(contentsOf: TripPostcardPhotoChoice.customFileURL(for: trip.id)) {
                loaded = UIImage(data: data)
            }
        }
        if loaded == nil {
            loaded = await renderRouteBackdrop(size: CGSize(width: 900, height: 600))
        }
        if var cur = content {
            cur.image = loaded
            content = cur
        }
    }

    private func usePickedPhoto() async {
        guard let pickedItem, let data = try? await pickedItem.loadTransferable(type: Data.self),
              let scaled = ImageDecoder.downsample(data: data, maxPixelSize: 1800) else { return }
        let url = TripPostcardPhotoChoice.customFileURL(for: trip.id)
        try? scaled.jpegData(compressionQuality: 0.88)?.write(to: url, options: .atomic)
        thumbnails[TripPostcardPhotoChoice.pickedFile.id] = scaled
        if !photos.contains(.pickedFile) {
            photos.insert(.pickedFile, at: 0)
        }
        design.zoom = 1
        design.shift = .zero
        if design.photoID == TripPostcardPhotoChoice.pickedFile.id {
            await loadSelectedPhoto()
        } else {
            design.photoID = TripPostcardPhotoChoice.pickedFile.id
        }
        self.pickedItem = nil
    }

    private func fetchFont() async {
        let name = design.hand.chinese
        guard !TripPostcardHandFonts.isReady(name) else { return }
        if await TripPostcardHandFonts.fetch(name) {
            fontsReady &+= 1
        }
    }

    private func renderRouteBackdrop(size: CGSize) async -> UIImage? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let coords = stays.prefix(20).map { $0.coordinate.onMap }
        let routePts = chunks.filter { $0.mode != .flying }.prefix(6).flatMap { $0.points.simplified(tolerance: 40).map { $0.coordinate.onMap } }
        let all = (coords + routePts).filter {
            CLLocationCoordinate2DIsValid($0) && $0.latitude.isFinite && $0.longitude.isFinite
        }
        guard !all.isEmpty else { return nil }
        let lats = all.map(\.latitude), lons = all.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return nil }
        let centerLat = max(-85, min(85, (minLat + maxLat) / 2))
        let centerLon = max(-180, min(180, (minLon + maxLon) / 2))

        let options = MKMapSnapshotter.Options()
        options.size = size
        options.scale = 2
        options.mapType = .mutedStandard
        options.pointOfInterestFilter = .excludingAll
        options.traitCollection = UITraitCollection(userInterfaceStyle: .light)
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
            span: MKCoordinateSpan(
                latitudeDelta: min(max((maxLat - minLat) * 2.0, 0.25), 110),
                longitudeDelta: min(max((maxLon - minLon) * 2.0, 0.25), 160)
            )
        )
        let snapshotter = MKMapSnapshotter(options: options)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                snapshotter.start(with: DispatchQueue.global(qos: .userInitiated)) { snapshot, _ in
                    guard let snapshot else {
                        cont.resume(returning: nil)
                        return
                    }
                    let img = UIGraphicsImageRenderer(size: size).image { ctx in
                        snapshot.image.draw(at: .zero)
                        let cg = ctx.cgContext
                        if routePts.count >= 2 {
                            cg.setStrokeColor(UIColor.systemOrange.withAlphaComponent(0.9).cgColor)
                            cg.setLineWidth(3.5)
                            cg.setLineCap(.round)
                            cg.setLineJoin(.round)
                            cg.beginPath()
                            for (idx, c) in routePts.enumerated() {
                                let pt = snapshot.point(for: c)
                                if idx == 0 { cg.move(to: pt) } else { cg.addLine(to: pt) }
                            }
                            cg.strokePath()
                        }
                        for c in coords {
                            let pt = snapshot.point(for: c)
                            UIColor.white.setFill()
                            cg.fillEllipse(in: CGRect(x: pt.x - 6, y: pt.y - 6, width: 12, height: 12))
                            UIColor.systemOrange.setFill()
                            cg.fillEllipse(in: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8))
                        }
                    }
                    cont.resume(returning: img)
                }
            }
        } onCancel: {
            snapshotter.cancel()
        }
    }

    @MainActor
    private func exportDualSidePostcard() {
        guard let content else { return }
        let payload = current(content)
        let dualView = VStack(spacing: 24) {
            TripPostcardFrontView(content: payload)
                .aspectRatio(1.5, contentMode: .fit)
            TripPostcardBackView(content: payload, recipient: recipient)
                .aspectRatio(1.5, contentMode: .fit)
        }
        .padding(28)
        .frame(width: 420)
        .background(Color(red: 0.93, green: 0.91, blue: 0.87))
        .environment(\.colorScheme, .light)

        let renderer = ImageRenderer(content: dualView)
        renderer.scale = 3
        guard let uiImage = renderer.uiImage else { return }
        let safeName = trip.title.replacingOccurrences(of: "/", with: "-")
        Task.detached(priority: .userInitiated) {
            guard let data = uiImage.pngData() else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Waytrace-Postcard-\(safeName).png")
            try? data.write(to: url, options: .atomic)
            await MainActor.run {
                shareItem = PostcardShareItem(url: url)
            }
        }
    }

    private func scheduleForNextYear() {
        guard !sentToFuture else { return }
        Task {
            if !flipped {
                flipped = true
                try? await Task.sleep(nanoseconds: 650_000_000)
            }
            Haptics.medium()
            withAnimation(.easeIn(duration: 0.55)) { sendingAnim = true }
            try? await Task.sleep(nanoseconds: 600_000_000)
            let cal = Calendar.current
            var deliver = cal.date(byAdding: .year, value: 1, to: Date()) ?? Date().addingTimeInterval(365 * 86400)
            deliver = cal.date(bySettingHour: 10, minute: 0, second: 0, of: deliver) ?? deliver
            let notif = UNMutableNotificationContent()
            notif.title = "一年前的你寄来一张明信片"
            notif.body = "来自「\(trip.title)」。"
            notif.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(deliver.timeIntervalSinceNow, 60), repeats: false)
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "wt16.postcard.\(trip.id.uuidString)", content: notif, trigger: trigger))
            UserDefaults.standard.set(true, forKey: "wt16.postcard.sent.\(trip.id.uuidString)")
            Haptics.success()
            withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) {
                sentToFuture = true
                sendingAnim = false
                flipped = false
            }
        }
    }
}

// MARK: - Trips Calendar Sheet (City Names per Day + +N Overflow + Frosted Glass + Swipe + Native Wheel)

private struct TripsCalendarSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let onSelectTrip: (Trip) -> Void
    let onSelectDay: (Date) -> Void

    @State private var displayedMonth: Date
    @State private var showingMonthYearPicker = false
    /// 常住城市（设置里填）：日历标签优先显示非常住地
    @AppStorage("wt16.profile.homeCity") private var homeCity: String = ""
    /// 月份翻页用原生分页：中间页永远是当前月，左右两页是上/下月
    @State private var page: MonthPage = .current

    private enum MonthPage: Int, Hashable {
        case previous, current, next
    }

    private let cal = Calendar.current
    private let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    init(onSelectTrip: @escaping (Trip) -> Void, onSelectDay: @escaping (Date) -> Void) {
        self.onSelectTrip = onSelectTrip
        self.onSelectDay = onSelectDay
        let start = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: Date())) ?? Date()
        _displayedMonth = State(initialValue: start)
    }

    private var currentMonthStart: Date {
        cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date()
    }

    private var canGoNextMonth: Bool {
        displayedMonth < currentMonthStart
    }

    private var previousMonth: Date {
        cal.date(byAdding: .month, value: -1, to: displayedMonth) ?? displayedMonth
    }

    /// 已经是最新月时返回 nil，右侧页直接复用当前月
    private var nextMonth: Date? {
        guard let next = cal.date(byAdding: .month, value: 1, to: displayedMonth), next <= currentMonthStart else { return nil }
        return next
    }

    private var monthTitle: String {
        Formatters.string(displayedMonth, format: "yyyy年M月")
    }

    /// 固定 42 格（6 行 × 7 列），防止不同天数月份高度抖动
    private func daysInGrid(for month: Date) -> [Date?] {
        guard let range = cal.range(of: .day, in: .month, for: month),
              let firstDay = cal.date(from: cal.dateComponents([.year, .month], from: month)) else {
            return Array(repeating: nil, count: 42)
        }
        let firstWeekday = cal.component(.weekday, from: firstDay)
        var items: [Date?] = Array(repeating: nil, count: firstWeekday - 1)
        for day in range {
            if let d = cal.date(byAdding: .day, value: day - 1, to: firstDay) {
                items.append(d)
            }
        }
        if items.count < 42 {
            items.append(contentsOf: Array(repeating: nil, count: 42 - items.count))
        }
        return items
    }

    private struct DaySummary {
        var cities: [String]
        var trip: Trip?
    }

    private static func shortCityName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 3 && trimmed.hasSuffix("市") {
            return String(trimmed.dropLast())
        }
        return trimmed
    }

    private func monthDaySummaries(for month: Date) -> [Date: DaySummary] {
        guard let monthEnd = cal.date(byAdding: .month, value: 1, to: month),
              let lastMonthDay = cal.date(byAdding: .day, value: -1, to: monthEnd) else { return [:] }

        var map: [Date: DaySummary] = [:]

        // 1. 收集每天到访城市（去重并保持时间顺序）
        let monthStays = store.stays
            .filter { ($0.departure ?? Date()) >= month && $0.arrival < monthEnd }
            .sorted { $0.arrival < $1.arrival }

        for stay in monthStays {
            let dep = stay.departure ?? Date()
            let clampedStart = max(cal.startOfDay(for: stay.arrival), month)
            let clampedEnd = min(cal.startOfDay(for: dep), lastMonthDay)
            let rawCity = stay.city?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? stay.region?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let short = rawCity.map(Self.shortCityName)
            var day = clampedStart
            while day <= clampedEnd {
                var entry = map[day] ?? DaySummary(cities: [], trip: nil)
                if let short, !short.isEmpty, !entry.cities.contains(short) {
                    entry.cities.append(short)
                }
                map[day] = entry
                guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }

        // 2. 关联已保存的非运动旅程，高亮旅行日并支持一键进入对应旅程
        let savedTrips = store.trips.filter { !$0.isRecording }
        for trip in savedTrips {
            let tripEnd = max(trip.startDate, (trip.endDate ?? Date()).addingTimeInterval(-1))
            guard tripEnd >= month && trip.startDate < monthEnd else { continue }
            let clampedStart = max(cal.startOfDay(for: trip.startDate), month)
            let clampedEnd = min(cal.startOfDay(for: tripEnd), lastMonthDay)
            var day = clampedStart
            while day <= clampedEnd {
                var entry = map[day] ?? DaySummary(cities: [], trip: nil)
                if entry.trip == nil { entry.trip = trip }
                map[day] = entry
                guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }

        // 非常住地优先：把常住城市挪到列表末尾（标签行只显示第一个城市 + 其余数量），
        // 这样周末出门没生成旅程的那天显示的是「非常住地+1」而不是「常住地+1」
        let home = Self.shortCityName(homeCity)
        if !home.isEmpty {
            for (day, var entry) in map {
                if let idx = entry.cities.firstIndex(of: home), idx != entry.cities.count - 1 {
                    entry.cities.append(entry.cities.remove(at: idx))
                    map[day] = entry
                }
            }
        }

        return map
    }

    private func monthGrid(for month: Date) -> some View {
        let summaries = monthDaySummaries(for: month)
        let todayStart = cal.startOfDay(for: Date())
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(daysInGrid(for: month).enumerated()), id: \.offset) { _, day in
                if let day {
                    let dayStart = cal.startOfDay(for: day)
                    let isFuture = dayStart > todayStart
                    let isTodayCell = dayStart == todayStart
                    let summary = isFuture ? nil : summaries[dayStart]
                    let isTripDay = summary?.trip != nil

                    Button {
                        Haptics.selection()
                        if let matchedTrip = summary?.trip {
                            onSelectTrip(matchedTrip)
                        } else {
                            onSelectDay(day)
                        }
                        dismiss()
                    } label: {
                        VStack(spacing: 2) {
                            ZStack {
                                if isTodayCell || isTripDay {
                                    Circle()
                                        .fill(Color.accentColor.opacity(0.18))
                                        .frame(width: 30, height: 30)
                                }
                                Text("\(cal.component(.day, from: day))")
                                    .font(.system(size: 17, weight: (isTodayCell || isTripDay) ? .semibold : .regular, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(
                                        isFuture ? Color(.quaternaryLabel) :
                                        ((isTodayCell || isTripDay) ? .accentColor : .primary)
                                    )
                            }
                            .frame(height: 30)

                            cityTagRow(cities: summary?.cities ?? [], isTripDay: isTripDay)
                                .frame(height: 16)
                        }
                        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isFuture)
                } else {
                    Color.clear.frame(height: 48)
                }
            }
        }
        .padding(.horizontal, 8)
    }

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)

        VStack(spacing: 10) {
            ZStack {
                Text("旅程日历")
                    .font(.headline)
                    .foregroundColor(.primary)
                HStack {
                    Button("本月") {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            displayedMonth = currentMonthStart
                            showingMonthYearPicker = false
                        }
                    }
                    .font(.body)
                    Spacer()
                    Button("完成") {
                        Haptics.selection()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                }
            }
            .frame(height: 36)
            .padding(.horizontal, 18)
            .padding(.top, 14)

            HStack {
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showingMonthYearPicker.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(monthTitle)
                            .font(.title3.bold())
                            .foregroundColor(.primary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.accentColor)
                            .rotationEffect(.degrees(showingMonthYearPicker ? 90 : 0))
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                HStack(spacing: 22) {
                    Button {
                        shiftMonth(by: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.accentColor)
                    }
                    Button {
                        shiftMonth(by: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.body.weight(.semibold))
                            .foregroundColor(canGoNextMonth ? .accentColor : Color(.quaternaryLabel))
                    }
                    .disabled(!canGoNextMonth)
                }
            }
            .frame(height: 30)
            .padding(.horizontal, 18)

            Group {
                if showingMonthYearPicker {
                    NativeYearMonthWheelPicker(displayedMonth: $displayedMonth, minYear: 1970, maxDate: Date())
                        .frame(height: 216)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    VStack(spacing: 8) {
                        LazyVGrid(columns: columns, spacing: 0) {
                            ForEach(weekdays, id: \.self) { w in
                                Text(w)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.secondary.opacity(0.8))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .frame(height: 16)
                        .padding(.horizontal, 8)

                        // 原生分页：月份网格跟着手指滑动，松手后整月翻过去
                        TabView(selection: $page) {
                            monthGrid(for: previousMonth)
                                .tag(MonthPage.previous)
                            monthGrid(for: displayedMonth)
                                .tag(MonthPage.current)
                            monthGrid(for: nextMonth ?? displayedMonth)
                                .tag(MonthPage.next)
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .frame(height: 308)
                        .onChange(of: page) { newValue in
                            guard newValue != .current else { return }
                            let target = newValue == .next ? nextMonth : previousMonth
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                if let target { displayedMonth = target }
                                page = .current
                            }
                            Haptics.selection()
                        }
                    }
                }
            }
            .frame(height: 332, alignment: .top)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            Rectangle()
                .fill(.thinMaterial)
                .ignoresSafeArea()
            FrostedSheetBackdrop().allowsHitTesting(false)
        }
        .presentationDetents([.height(450)])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private func cityTagRow(cities: [String], isTripDay: Bool) -> some View {
        if cities.isEmpty {
            Color.clear
        } else if cities.count == 1 {
            Text(cities[0])
                .font(.system(size: 11.5, weight: isTripDay ? .semibold : .medium))
                .foregroundColor(isTripDay ? .accentColor : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 2)
        } else {
            HStack(spacing: 1.5) {
                Text(cities[0])
                    .font(.system(size: 10, weight: isTripDay ? .semibold : .medium))
                    .foregroundColor(isTripDay ? .accentColor : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("+\(cities.count - 1)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(isTripDay ? .accentColor : .secondary)
                    .fixedSize()
            }
            .padding(.horizontal, 1.5)
        }
    }

    private func shiftMonth(by delta: Int) {
        guard let next = cal.date(byAdding: .month, value: delta, to: displayedMonth), next <= currentMonthStart else { return }
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.2)) {
            displayedMonth = next
        }
    }
}

// MARK: - Isolated Engine Subviews (Zero NavigationStack Cascade Redraw)

private struct TripsPlusMenuButton: View {
    @EnvironmentObject private var engine: LocationEngine
    @Binding var isMenuOpen: Bool
    let discoveredCount: Int
    let canMergeTrips: Bool
    let onNewTrip: () -> Void
    let onOpenDiscovered: () -> Void
    let onMergeTrips: () -> Void
    let onNewRecording: () -> Void

    var body: some View {
        // ⚠️ 旧实现是系统 `Menu`：它打开时点到旅程卡片会**同时**响应卡片的 NavigationLink，
        // 用户想「点别处关闭菜单」结果直接进了详情页。系统 Menu 的遮罩无法吞掉下层手势，
        // 要满足「点卡片外都只关闭菜单」，只能换成自定义下拉 + 全屏遮罩（见 TripsView 的 scrim）。
        // 菜单面板本身不放在这里：它必须渲染在全屏遮罩**之上**，否则会被遮罩盖住。
        Button {
            Haptics.selection()
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                isMenuOpen.toggle()
            }
        } label: {
            WayToolbarPlusLabel()
        }
        .accessibilityLabel("新建、发现或合并旅程")
    }
}

/// 加号下拉菜单面板。必须叠在全屏遮罩之上渲染（遮罩负责吞掉下层手势）。
private struct TripsPlusMenuPanel: View {
    @EnvironmentObject private var engine: LocationEngine
    let discoveredCount: Int
    let canMergeTrips: Bool
    let onNewTrip: () -> Void
    let onOpenDiscovered: () -> Void
    let onMergeTrips: () -> Void
    let onNewRecording: () -> Void
    let onClose: () -> Void

    private var menuItems: [(title: String, symbol: String, enabled: Bool, action: () -> Void)] {
        var items: [(String, String, Bool, () -> Void)] = [
            ("新旅程", "suitcase", true, onNewTrip),
            (discoveredCount > 0 ? "系统发现的旅程（\(discoveredCount)）" : "系统发现的旅程", "sparkles", true, onOpenDiscovered)
        ]
        if canMergeTrips {
            items.append(("合并旅程", "arrow.triangle.merge", true, onMergeTrips))
        }
        items.append(("开始记录", "record.circle", engine.activeTripID == nil, onNewRecording))
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(menuItems.enumerated()), id: \.offset) { index, item in
                if index == menuItems.count - 1 && menuItems.count > 2 {
                    Divider().padding(.vertical, 4)
                }
                Button {
                    Haptics.selection()
                    onClose()
                    item.action()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 22)
                        Text(item.title)
                            .font(.body)
                        Spacer(minLength: 0)
                    }
                    .foregroundColor(item.enabled ? .primary : .secondary)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .disabled(!item.enabled)
            }
        }
        .frame(minWidth: 232)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 8)
        )
        .fixedSize(horizontal: true, vertical: true)
    }
}

private struct TripsActiveRecordingBanner: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine

    var body: some View {
        if let active = engine.activeTrip {
            let chunks = store.chunks(for: active)
            let dist = chunks.reduce(0.0) { $0 + $1.distance } + TrackPoint.distance(of: engine.pendingPoints)
            HStack(spacing: 12) {
                PulsingDot(color: .orange)
                Text(active.coverEmoji).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在记录：\(active.title)").font(.subheadline.weight(.semibold))
                    Text("\(Formatters.distance(dist)) · \(Formatters.duration(active.duration))")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("结束") { engine.endActiveRecording() }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }
}

private struct TripDetailLiveMapPreview: View {
    @EnvironmentObject private var engine: LocationEngine
    let tripID: UUID
    let chunks: [TrackChunk]
    let stays: [Stay]

    var body: some View {
        DayRouteMapView(
            chunks: chunks,
            pendingPoints: engine.activeTripID == tripID ? engine.pendingPoints : [],
            stays: stays,
            currentLocation: engine.currentLocation
        )
    }
}

private struct TripDetailRecordingMetricsGrid: View {
    @EnvironmentObject private var engine: LocationEngine
    let trip: Trip
    let baseDistance: Double
    let climb: Double

    private var totalDistance: Double {
        baseDistance + (engine.activeTripID == trip.id ? TrackPoint.distance(of: engine.pendingPoints) : 0)
    }

    private static func cnDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            let km = meters / 1000.0
            if km >= 10 {
                let s = NumberFormatter.localizedString(from: NSNumber(value: Int(km.rounded())), number: .decimal)
                return "\(s) 公里"
            }
            return String(format: "%.1f 公里", km)
        }
        return "\(Int(meters.rounded())) 米"
    }

    var body: some View {
        MetricGrid2x2 {
            MetricTile(title: "距离", value: Self.cnDistance(totalDistance), symbol: "point.topleft.down.curvedto.point.filled.bottomright.up", tint: .blue)
        } topRight: {
            MetricTile(title: "用时", value: Formatters.duration(trip.duration), symbol: "clock.fill", tint: .orange)
        } bottomLeft: {
            MetricTile(title: "配速", value: Formatters.pace(distance: totalDistance, duration: trip.duration), symbol: "speedometer", tint: .green)
        } bottomRight: {
            MetricTile(title: "爬升", value: "\(Int(climb.rounded())) m", symbol: "mountain.2.fill", tint: .brown)
        }
    }
}

private struct TripDetailFullMapSheet: View {
    @EnvironmentObject private var engine: LocationEngine
    let tripID: UUID
    let chunks: [TrackChunk]
    let stays: [Stay]
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            DayRouteMapView(
                chunks: chunks,
                pendingPoints: engine.activeTripID == tripID ? engine.pendingPoints : [],
                stays: stays,
                currentLocation: engine.currentLocation
            )
            .ignoresSafeArea()
            HStack(spacing: 10) {
                Button {
                    Haptics.selection()
                    AppOrientationLock.toggleOrientation()
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.primary)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("切换横竖屏")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.primary)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding()
        }
        .allowLandscapeOrientation()
    }
}

private struct TripDetailDeleteDialog: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    let tripID: UUID
    @Binding var isPresented: Bool
    let onDeleted: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .confirmationDialog("确定删除这条记录吗？底层轨迹点不会被删除。", isPresented: $isPresented, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if engine.activeTripID == tripID { engine.endActiveRecording() }
                    store.deleteTrip(id: tripID)
                    onDeleted()
                }
                Button("取消", role: .cancel) {}
            }
    }
}

