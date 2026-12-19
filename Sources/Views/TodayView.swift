import SwiftUI
import CoreLocation
import CoreMotion
import UniformTypeIdentifiers

/// 时间线上的一条：停留，或一段交通（可能由多段同方式切片合并而来）。
enum TimelineEntry: Identifiable {
    case stay(Stay)
    case move([TrackChunk])

    var id: String {
        switch self {
        case .stay(let s): return "s-\(s.id.uuidString)"
        case .move(let cs):
            let firstID = cs.first?.id.uuidString ?? "empty"
            return "c-\(firstID)-\(cs.count)"
        }
    }

    var sortDate: Date {
        switch self {
        case .stay(let s): return s.arrival
        case .move(let cs): return cs.first?.startDate ?? Date.distantPast
        }
    }

    var endDate: Date {
        switch self {
        case .stay(let s): return s.departure ?? Date.distantFuture
        case .move(let cs): return cs.last?.endDate ?? Date.distantPast
        }
    }

    var isMove: Bool {
        if case .move = self { return true }
        return false
    }
}

/// 时间线条目的拼装。今天页时间线与停留详情页共用同一套口径，
/// 保证「照片挂在哪条停留 / 哪段交通上」两边判定一致。
enum TimelineBuilder {
    static func isEarlier(_ lhs: TimelineEntry, _ rhs: TimelineEntry) -> Bool {
        let lEnd = lhs.endDate
        let rEnd = rhs.endDate
        if abs(lEnd.timeIntervalSince(rEnd)) > 90 {
            return lEnd < rEnd
        }
        switch (lhs, rhs) {
        case (.stay(let s), .move(let cs)):
            let end = cs.last?.endDate ?? s.arrival
            let dep = s.departure ?? Date.distantFuture
            return abs(end.timeIntervalSince(dep)) <= abs(end.timeIntervalSince(s.arrival))
        case (.move(let cs), .stay(let s)):
            let end = cs.last?.endDate ?? s.arrival
            let dep = s.departure ?? Date.distantFuture
            return abs(end.timeIntervalSince(s.arrival)) < abs(end.timeIntervalSince(dep))
        default:
            return lhs.sortDate < rhs.sortDate
        }
    }

    /// 按时间升序的时间线条目：看不见的碎片轨迹不展示，同方式、同来源且首尾相接的切片合并成一条。
    static func entries(chunks: [TrackChunk], stays: [Stay]) -> [TimelineEntry] {
        let visibleChunks = chunks.filter {
            $0.endDate >= $0.startDate
                && ($0.mode == .flying || $0.distance >= 15 || (!$0.hasTrack && $0.duration >= 60))
        }
        let sorted = (stays.map { TimelineEntry.stay($0) } + visibleChunks.map { TimelineEntry.move([$0]) })
            .sorted(by: isEarlier)
        var merged: [TimelineEntry] = []
        for entry in sorted {
            if case .move(let chunks) = entry,
               let last = merged.last,
               case .move(let previous) = last,
               let previousMode = previous.first?.mode,
               let currentMode = chunks.first?.mode,
               previousMode == currentMode,
               // 不同来源的轨迹不自动连成一段（导入的行车记录仪 ≠ app 自己记录的），
               // 历史数据来源为空时按原逻辑合并
               TrackChunkSource.isSame(previous.first?.sourceRaw, chunks.first?.sourceRaw),
               let prevEnd = previous.last?.endDate,
               let currStart = chunks.first?.startDate,
               currStart.timeIntervalSince(prevEnd) >= -60,
               currStart.timeIntervalSince(prevEnd) <= 15 * 60 {
                merged[merged.count - 1] = .move(previous + chunks)
            } else {
                merged.append(entry)
            }
        }
        return merged
    }

    /// 时间线上每条交通段的时间范围与轨迹点（照片归属用：照片要离这段交通的轨迹点足够近才算沿途拍的）。
    static func moveSpans(chunks: [TrackChunk], stays: [Stay]) -> [StintPhotoFetcher.MoveSpan] {
        entries(chunks: chunks, stays: stays).compactMap { entry in
            guard case .move(let cs) = entry,
                  let s = cs.map(\.startDate).min(),
                  let e = cs.map(\.endDate).max() else { return nil }
            let dist = cs.reduce(0) { $0 + $1.distance }
            return StintPhotoFetcher.MoveSpan(id: entry.id, start: s, end: e, distance: dist, points: cs.flatMap(\.points))
        }
    }
}

struct TodayView: View {
    @Binding var showingSettings: Bool
    var isTabActive: Bool = true
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @EnvironmentObject private var tagger: PlaceTagger

    /// 顶栏加号 / 日历的点击热区：上下各外扩 12pt、左右各 6pt。
    /// 两个按钮间距只有 14pt，四周一律外扩 12pt 会让热区重叠 10pt，
    /// 点正中间必中加号、点不到日历。
    private static let toolbarHitShape = HitShape(horizontal: 6, vertical: 12)

    /// 用 `Path` 拼出「横向、纵向外扩量不同」的矩形热区。
    /// `InsettableShape.inset(by:)` 只接受单一 `CGFloat`，链式调用还会让类型推断超时。
    private struct HitShape: Shape {
        let horizontal: CGFloat
        let vertical: CGFloat

        func path(in rect: CGRect) -> Path {
            Path(CGRect(
                x: rect.minX - horizontal,
                y: rect.minY - vertical,
                width: rect.width + horizontal * 2,
                height: rect.height + vertical * 2
            ))
        }
    }


    @AppStorage("wt16.timeline.newestFirst") private var newestFirst = true
    @AppStorage("wt16.reunion.dismissedKey") private var dismissedReunionKey = ""
    /// 「那年今日」总开关（关闭入口统一放在设置页）
    @AppStorage("wt16.onThisDay.enabled") private var showOnThisDay = true
    /// 「那年今日」折叠状态（使用 @State 保证展开/收起事务内丝滑动画，同时持久化到 UserDefaults）
    @State private var onThisDayCollapsed: Bool = UserDefaults.standard.bool(forKey: "wt16.onThisDay.collapsed")
    private enum ActiveSheet: Identifiable {
        case datePicker
        case newRecording
        case addVisit
        case move([TrackChunk])
        case gpxShare(GPXShareItem)
        case mergeStays

        var id: String {
            switch self {
            case .datePicker: return "datePicker"
            case .newRecording: return "newRecording"
            case .addVisit: return "addVisit"
            case .move(let cs):
                let firstID = cs.first?.id.uuidString ?? "empty"
                return "move-\(firstID)-\(cs.count)"
            case .gpxShare(let item): return "gpx-\(item.id.uuidString)"
            case .mergeStays: return "mergeStays"
            }
        }
    }

    @State private var selectedDate = Date()
    @State private var activeSheet: ActiveSheet?
    @State private var showFullScreenMap = false
    @State private var startsFullScreenReplay = false
    @State private var dayShareCardURL: URL?
    @State private var daySteps: Int?
    @State private var showNoTrackAlert = false
    /// 点击顶部状态胶囊展开详细状态说明（递增触发计数，保证每次点击必弹）
    @State private var statusPopoverTrigger = 0
    /// 点击小屏地图右上角定位按钮时递增（用于休眠态单次飞回）
    @State private var mapCenterUserToken = 0
    /// 苹果地图同款蓝点跟随开关（拖动地图自动解除）
    @State private var isFollowingUser = false
    /// 时间线多选模式：停留与交通段都能勾选，支持按类型全选；「合并停留」收进这里
    @State private var isSelecting = false
    @State private var selectedStayIDs: Set<UUID> = []
    /// 交通段按 chunk 记录（一条时间线交通段可能由多段同方式 chunk 合并而来）
    @State private var selectedChunkIDs: Set<UUID> = []
    @State private var showBatchModeDialog = false
    @State private var showBatchDeleteConfirm = false
    @State private var cachedOnThisDayMemories: [MemoriesEngine.OnThisDayMemory] = []
    @State private var cachedReunionMoment: MemoriesEngine.ReunionMoment?

    private var isToday: Bool { Calendar.current.isDateInToday(selectedDate) }
    private var todayKey: String { LocationDiagnostics.currentDayKey() }
    private var dayChunks: [TrackChunk] {
        store.chunks(on: selectedDate).filter { $0.endDate >= $0.startDate }
    }
    private var dayStays: [Stay] { store.stays(on: selectedDate) }
    private var memoriesTaskKey: String {
        // 「那年今日」与「久别重逢」仅在查看今天时展示，历史日期不再反复触发全量扫描
        isToday ? "today-\(todayKey)-\(store.stays.count)" : "history"
    }
    /// 仅保留属于今天的实时缓冲点；休眠期若不足 2 点则忽略，彻底避免昨天的残留尾点在今天地图拉出蓝虚线
    private var todayPendingPoints: [TrackPoint] {
        guard isToday else { return [] }
        let startOfToday = Calendar.current.startOfDay(for: Date())
        let todayPts = engine.pendingPoints.filter { $0.timestamp >= startOfToday }
        if engine.isSleeping && todayPts.count < 2 { return [] }
        return todayPts
    }
    private var dayDistance: Double {
        let saved = dayChunks.reduce(0) { $0 + $1.distance }
        let live = TrackPoint.distance(of: todayPendingPoints)
        return saved + live
    }
    private var isDebugSimActive: Bool {
        #if DEBUG
        return isToday && (engine.debugSimStatus != nil || engine.debugJoystickActive)
        #else
        return false
        #endif
    }

    private var isDebugWalkerActive: Bool {
        #if DEBUG
        return isToday && engine.debugJoystickActive
        #else
        return false
        #endif
    }

    private var debugWalkerIsMoving: Bool {
        #if DEBUG
        return engine.debugJoystickMoving
        #else
        return false
        #endif
    }

    private var debugWalkerSpeed: Double {
        #if DEBUG
        return engine.debugJoystickSpeedKmh
        #else
        return 0
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Color.clear
                        .frame(height: 0)
                        .id("todayScrollTop")

                    if isToday {
                        trackingStatusCard
                        if let reunion = cachedReunionMoment, dismissedReunionKey != todayKey {
                            reunionCard(reunion)
                        }
                        if showOnThisDay, !cachedOnThisDayMemories.isEmpty {
                            onThisDaySection
                        }
                    }

                    mapCard
                    #if DEBUG
                    if isToday {
                        DebugLocationSimulatorBar(onOpenJoystickMap: {
                            showFullScreenMap = true
                        })
                        DebugDiagnosticsCard(isActive: isTabActive)
                    }
                    #endif
                    metricsBar
                    timelineSection

                    if !dayChunks.isEmpty || !dayStays.isEmpty {
                        shareDaySection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, (isToday && !isSelecting) ? 24 : 84)
            }
            .scrollIndicators(.hidden)
            .background(Color(.systemGroupedBackground))
            .onChange(of: selectedDate) { _ in
                scrollProxy.scrollTo("todayScrollTop", anchor: .top)
            }
            .simultaneousGesture(
                // [第一轮修复] 收紧左右滑切天手势阈值并排除弹窗开启态，避免横向滚动「那年今日」或时间线照片条时误触发切天导致按钮点击失效
                DragGesture(minimumDistance: 48)
                    .onEnded { value in
                        guard !isSelecting, activeSheet == nil, !showFullScreenMap else { return }
                        let dx = value.translation.width, dy = value.translation.height
                        guard abs(dx) > 120, abs(dx) > abs(dy) * 2.8 else { return }
                        shift(by: dx > 0 ? -1 : 1)
                    }
            )
            .overlay(alignment: .bottom) {
                if isSelecting {
                    HStack(spacing: 8) {
                        selectionActionButton(title: "改方式", symbol: "arrow.triangle.2.circlepath", isEnabled: !selectedChunkIDs.isEmpty) {
                            Haptics.selection()
                            showBatchModeDialog = true
                        }
                        selectionActionButton(title: "合并", symbol: "arrow.triangle.merge", isEnabled: selectedStayIDs.count >= 2) {
                            Haptics.medium()
                            activeSheet = .mergeStays
                        }
                        selectionActionButton(title: "删除", symbol: "trash", isEnabled: !selectedStayIDs.isEmpty || !selectedChunkIDs.isEmpty, isDestructive: true) {
                            Haptics.warning()
                            showBatchDeleteConfirm = true
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !isToday {
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
                            selectedDate = Date()
                        }
                    } label: {
                        Label("回到今天", systemImage: "arrow.uturn.forward")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    }
                    .padding(.bottom, 12)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 12) {
                        Button {
                            shift(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.body.weight(.semibold))
                        }
                        Button {
                            shift(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.body.weight(.semibold))
                        }
                        .disabled(isToday)
                        // 「开始记录」放在左右切换的右边（靠标题一侧），不在最左。
                        if engine.activeTrip == nil && !startPromptShowing {
                            Button {
                                activeSheet = .newRecording
                            } label: {
                                Image(systemName: "record.circle")
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                }

                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(Formatters.dayTitle(selectedDate))
                            .font(.headline)
                        Text(Formatters.weekdaySubtitle(selectedDate))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .fixedSize()
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    // ⚠️ 这里不能用 `Button`：SwiftUI 的 Button 在导航栏工具项里会自带内边距，
                    // 实测加号→日历空隙 25~27pt、日历→头像 14~17pt（差 70%，肉眼明显）。
                    // 试过 label padding / offset / contentShape / 改 HStack spacing / 合成单个 HStack，
                    // 全部被工具项重排覆盖。改用 `onTapGesture` + 裸图标后，布局才完全由 HStack 决定。
                    HStack(spacing: 14) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.accentColor)
                            // 热区只上下外扩 12pt、左右各 6pt：两个按钮间距只有 14pt，
                            // 四周都外扩 12pt 会让热区重叠 10pt，点正中间必中加号、点不到日历。
                            .contentShape(Self.toolbarHitShape)
                            .onTapGesture {
                                Haptics.selection()
                                activeSheet = .addVisit
                            }
                            .accessibilityLabel("补录")
                            .accessibilityAddTraits(.isButton)
                        Image(systemName: "calendar")
                            // 脱离 Button 后不再自动继承 accentColor，会变成黑色，必须显式指定。
                            .foregroundColor(.accentColor)
                            .contentShape(Self.toolbarHitShape)
                            .onTapGesture {
                                Haptics.selection()
                                activeSheet = .datePicker
                            }
                            .accessibilityLabel("选择日期")
                            .accessibilityAddTraits(.isButton)
                        ProfileToolbarButton(showingSettings: $showingSettings)
                    }
                }
            }
            .sheet(item: $activeSheet, onDismiss: { activeSheet = nil }) { sheet in
                switch sheet {
                case .datePicker:
                    TodayCalendarSheet(selectedDate: $selectedDate)
                case .newRecording:
                    NewRecordingSheet()
                case .addVisit:
                    AddVisitSheet(initialDate: selectedDate)
                case .move(let chunks):
                    MoveDetailSheet(chunks: chunks)
                case .gpxShare(let item):
                    GPXActivityShareSheet(items: [item.url])
                case .mergeStays:
                    MergeStaysSheet(
                        stays: dayStays.filter { selectedStayIDs.contains($0.id) },
                        onMerged: { merged, removedIDs in
                            engine.syncOpenStayAfterMerge(mergedStay: merged, removedIDs: removedIDs)
                            exitSelectionMode()
                        }
                    )
                    .environmentObject(store)
                }
            }
            .alert("当天暂无可导出的地面实测轨迹", isPresented: $showNoTrackAlert) {
                Button("好的", role: .cancel) {}
            } message: {
                Text("地铁段与断档补出来的直线段已自动排除，只导出真实贴地的轨迹与飞行轨迹。")
            }
            .confirmationDialog("改成哪种交通方式？", isPresented: $showBatchModeDialog, titleVisibility: .visible) {
                ForEach(MovementMode.allCases, id: \.rawValue) { mode in
                    Button(mode.title) { applyBatchMode(mode) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已选 \(selectedCounts.moves) 条交通记录")
            }
            .confirmationDialog("确定删除所选内容吗？", isPresented: $showBatchDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) { deleteSelectedItems() }
                Button("取消", role: .cancel) {}
            } message: {
                // 只选 1 条时 deleteSelectedItems() 不会建快照，文案不能照旧承诺「自动留一份本地快照」
                let willBackup = selectedCounts.stays + selectedCounts.moves >= 2
                Text(willBackup
                     ? "将删除 \(selectedCounts.stays) 个停留与 \(selectedCounts.moves) 条交通记录。删除前会自动留一份本地快照，可在设置里恢复。"
                     : "将删除 \(selectedCounts.stays) 个停留与 \(selectedCounts.moves) 条交通记录。删除后无法恢复。")
            }
            .fullScreenCover(isPresented: $showFullScreenMap) {
                FullScreenDayMapView(
                    date: selectedDate,
                    chunks: dayChunks,
                    stays: dayStays,
                    pendingPoints: todayPendingPoints,
                    currentLocation: isToday ? engine.currentLocation : nil,
                    showDebugSimulator: true,
                    isDebugSimulating: isDebugSimActive,
                    startsReplay: startsFullScreenReplay,
                    onClose: {
                        startsFullScreenReplay = false
                        showFullScreenMap = false
                    }
                )
                .environmentObject(store)
                .environmentObject(engine)
            }
            .onChange(of: selectedDate) { _ in
                dayShareCardURL = nil
                isSelecting = false
                selectedStayIDs.removeAll()
                selectedChunkIDs.removeAll()
                switch activeSheet {
                case .move, .gpxShare, .mergeStays:
                    activeSheet = nil
                default:
                    break
                }
            }
            .task(id: Calendar.current.startOfDay(for: selectedDate)) {
                try? await Task.sleep(nanoseconds: 120_000_000) // audit-ignore: 步数查询防抖延迟，非弹窗接力
                guard !Task.isCancelled else { return }
                await loadSteps(for: selectedDate)
            }
            .task(id: memoriesTaskKey) {
                guard isToday else { return }
                let date = selectedDate
                let allStays = store.stays
                let todayStays = store.stays(on: date)
                let (memories, reunion) = await Task.detached(priority: .utility) {
                    let m = MemoriesEngine.onThisDay(date: date, stays: allStays)
                    let r = MemoriesEngine.reunion(todayStays: todayStays, allStays: allStays)
                    return (m, r)
                }.value
                guard !Task.isCancelled else { return }
                cachedOnThisDayMemories = memories
                cachedReunionMoment = reunion
            }
            }
        }
    }

    private static let sharedPedometer = CMPedometer()

    private final class PedometerOnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private func loadSteps(for date: Date) async {
        guard CMPedometer.isStepCountingAvailable() else {
            daySteps = nil
            return
        }
        let cal = Calendar.current
        let start = cal.startOfDay(for: date)
        let now = Date()
        let end = cal.isDateInToday(date) ? now : (cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400))
        guard now.timeIntervalSince(start) <= 7.5 * 86_400 else {
            daySteps = nil
            return
        }
        let steps: Int? = await withCheckedContinuation { cont in
            let flag = PedometerOnceFlag()
            Self.sharedPedometer.queryPedometerData(from: start, to: end) { data, _ in
                if flag.claim() { cont.resume(returning: data?.numberOfSteps.intValue) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4.0) {
                if flag.claim() { cont.resume(returning: nil) }
            }
        }
        // ⚠️ `withCheckedContinuation` 一定会 resume，取消拦不住它。
        // 翻日期时旧 task 被取消后若仍写 @State，会把上一天的步数盖到新选中的日期上。
        guard !Task.isCancelled else { return }
        guard Calendar.current.isDate(date, inSameDayAs: selectedDate) else { return }
        daySteps = steps
    }

    private func shift(by days: Int) {
        guard let next = Calendar.current.date(byAdding: .day, value: days, to: selectedDate),
              next <= Date() else { return }
        activeSheet = nil
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.22)) {
            selectedDate = next
        }
    }

    /// 当天卡片区域已展示大型「开始记录」按钮时，顶部导航栏不再重复显示第二个开始记录图标
    private var startPromptShowing: Bool {
        isToday && engine.activeTrip == nil && !engine.isLockedByShortcut && !engine.isPaused && !engine.isEnabled
    }

    // MARK: - Tracking Status Card (Upstream Capsule & Cards)

    @ViewBuilder
    private var trackingStatusCard: some View {
        if let active = engine.activeTrip {
            HStack(spacing: 12) {
                PulsingDot(color: .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(active.coverEmoji) \(active.title)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("\(active.activity?.title ?? "记录中") · \(Formatters.duration(ctx.date.timeIntervalSince(active.startDate))) · \(Formatters.distance(dayDistance))")
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    Haptics.medium()
                    engine.endActiveRecording()
                } label: {
                    Label("结束", systemImage: "stop.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else if engine.isLockedByShortcut {
            HStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.title2)
                    .foregroundColor(.indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已锁定当前停留点").font(.subheadline.weight(.semibold))
                    Text("后台定位已完全关闭（零耗电），当前停留持续计时，恢复后无缝合并。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button("恢复") {
                    Haptics.medium()
                    withAnimation { engine.resumeFromShortcutLock() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else if engine.isChargingLockedNow {
            HStack(spacing: 12) {
                Image(systemName: "battery.100.bolt")
                    .font(.title2)
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("充电锁定保护中").font(.subheadline.weight(.semibold))
                    Text("正在充电且处于当前停留点，已冻结停留防止漂移；拔线或检测到乘车自动解除。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button("解锁") {
                    Haptics.medium()
                    withAnimation { engine.setChargingLockSuppressed(true) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else if engine.isPaused {
            HStack(spacing: 12) {
                Image(systemName: "pause.circle.fill")
                    .font(.title2)
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已暂停记录").font(.subheadline.weight(.semibold))
                    Text(engine.isPausedIndefinitely ? "不记录，也不使用定位。想继续时点“继续”。" : "将在 \(engine.pausedUntil.map(Formatters.timeHM) ?? "") 自动恢复。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button("继续") {
                    Haptics.medium()
                    withAnimation { engine.resume() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else if !engine.isEnabled {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: "record.circle")
                        .font(.title2)
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("想记录时再记录").font(.subheadline.weight(.semibold))
                        Text("现在没有在记录，也不会使用你的位置。").font(.footnote).foregroundColor(.secondary)
                    }
                    Spacer()
                }
                HStack(spacing: 10) {
                    Button {
                        Haptics.medium()
                        activeSheet = .newRecording
                    } label: {
                        Label("开始记录", systemImage: "record.circle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    Button("全天自动") {
                        Haptics.medium()
                        if engine.authorization == .notDetermined { engine.requestWhenInUse() }
                        engine.isEnabled = true
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else if !engine.hasAlwaysPermission {
            HStack(spacing: 12) {
                Image(systemName: engine.hasAnyPermission ? "location.circle.fill" : "location.slash.fill")
                    .font(.title2)
                    .foregroundColor(engine.hasAnyPermission ? .yellow : .red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.hasAnyPermission ? "仅在使用时记录" : "需要位置权限")
                        .font(.subheadline.weight(.semibold))
                    Text(engine.hasAnyPermission ? "建议在位置权限中选「始终」，锁屏也能完整记录，且灵动岛不会一直挂着定位图标。" : "允许后才能记录每日足迹。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button(engine.hasAnyPermission ? "更改" : "允许") {
                    if engine.authorization == .notDetermined { engine.requestWhenInUse() }
                    else { engine.requestAlways() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            let status = currentStatusPresentation
            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    statusPopoverTrigger &+= 1
                } label: {
                    HStack(spacing: 6) {
                        if status.isSleeping {
                            Image(systemName: status.symbol)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(status.tint)
                        } else {
                            PulsingDot(color: status.tint)
                        }
                        Text(status.shortTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(
                    AlwaysPopoverAnchor(trigger: statusPopoverTrigger, width: 268) {
                        statusPopoverContent(status)
                    }
                )

                Menu {
                    Section("记录模式") {
                        ForEach(LocationEngine.Precision.allCases) { mode in
                            Button {
                                Haptics.selection()
                                engine.precision = mode
                            } label: {
                                if engine.precision == mode {
                                    Label(mode.title, systemImage: "checkmark")
                                } else {
                                    Text(mode.title)
                                }
                            }
                        }
                    }
                } label: {
                    Text(engine.precision.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                GPSSignalBadge(
                    location: engine.currentLocation,
                    isBatteryMode: engine.precision == .stayOnly || engine.precision == .battery,
                    onRefresh: { engine.probeSignalNow() }
                )
                Spacer(minLength: 4)

                if tagger.isTagging {
                    Text(tagger.progressText ?? "识别地点(\(tagger.pendingCount))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else if let open = engine.openStay {
                    let liveStay = store.stays.first(where: { $0.id == open.id }) ?? open
                    Label(liveStay.displayName, systemImage: "mappin.circle.fill")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Menu {
                    Section("暂停记录") {
                        Button("暂停，直到我继续") {
                            Haptics.medium()
                            engine.pause(until: nil)
                        }
                        Button("暂停 1 小时") {
                            Haptics.medium()
                            engine.pause(until: Date().addingTimeInterval(3600))
                        }
                        Button("暂停 3 小时") {
                            Haptics.medium()
                            engine.pause(until: Date().addingTimeInterval(3 * 3600))
                        }
                        Button("暂停到明天早上") {
                            Haptics.medium()
                            let cal = Calendar.current
                            let todayStart = cal.startOfDay(for: Date())
                            let tomorrow = cal.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86_400)
                            engine.pause(until: tomorrow.addingTimeInterval(7 * 3600))
                        }
                    }
                } label: {
                    Image(systemName: "pause.circle")
                        .font(.title3)
                        .foregroundColor(.secondary)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .padding(.vertical, -4)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        }
    }

    private func statusPopoverContent(_ status: TrackingStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: status.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(status.tint)
                Text(status.fullTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer(minLength: 4)
                Text(engine.currentAccuracyLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            Text(status.detail)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if engine.activeFenceCount > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "circle.dashed")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(status.tint)
                    Text("已挂载 \(engine.activeFenceCount) 个地理围栏")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 268, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private struct TrackingStatusPresentation {
        let shortTitle: String
        let fullTitle: String
        let detail: String
        let symbol: String
        let tint: Color
        let isSleeping: Bool
    }

    private var currentStatusPresentation: TrackingStatusPresentation {
        if engine.isChargingLockedNow {
            return TrackingStatusPresentation(
                shortTitle: "充电锁定",
                fullTitle: "充电锁定保护中",
                detail: "设备正在充电且处于当前停留点，已冻结停留防止漂移；拔掉充电线或检测到乘车时自动解除。",
                symbol: "battery.100.bolt",
                tint: .orange,
                isSleeping: true
            )
        }
        if engine.isSettled {
            if engine.isShortRangePatrol {
                return TrackingStatusPresentation(
                    shortTitle: "短距巡检",
                    fullTitle: "围栏休眠 · 短距防漏",
                    detail: "正在 \(engine.currentActiveFenceRadiusLabel) 内保持 100m 低功耗巡检，走出近距离范围会自动唤醒连续定位。",
                    symbol: "dot.radiowaves.left.and.right",
                    tint: .teal,
                    isSleeping: true
                )
            }
            return TrackingStatusPresentation(
                shortTitle: "休眠中",
                fullTitle: "围栏休眠中",
                detail: "连续 GPS 已关闭，正在 \(engine.currentActiveFenceRadiusLabel) 地理围栏内低功耗守候，离开当前范围后会自动唤醒记录。",
                symbol: "moon.zzz.fill",
                tint: .indigo,
                isSleeping: true
            )
        }
        if engine.precision == .stayOnly {
            return TrackingStatusPresentation(
                shortTitle: "仅停留",
                fullTitle: "仅停留模式 · 零轨迹守候",
                detail: "零 GPS 轨迹采点，仅靠系统到访与地理围栏记录停留，到达新地点后事后反查协处理器生成交通段。",
                symbol: "mappin.and.ellipse",
                tint: .indigo,
                isSleeping: true
            )
        }
        if engine.precision == .battery && !engine.isUpdatingGPS {
            return TrackingStatusPresentation(
                shortTitle: "省电待机",
                fullTitle: "省电模式 · 围栏守候",
                detail: "静止时关闭 GPS，离开围栏后以百米级低功耗粗采点记录大致路线轮廓。",
                symbol: "moon.zzz.fill",
                tint: .indigo,
                isSleeping: true
            )
        }
        if engine.activity == .starting {
            return TrackingStatusPresentation(
                shortTitle: "定位中",
                fullTitle: "正在获取定位",
                detail: "已启动定位服务，正在等待首个有效位置信号。",
                symbol: "location.fill",
                tint: .teal,
                isSleeping: false
            )
        }
        if engine.activity == .moving && engine.isAdaptiveCruise {
            return TrackingStatusPresentation(
                shortTitle: "巡航中",
                fullTitle: "正在记录 · 巡航省电",
                detail: "检测到稳定移动，均衡模式已自动降为百米级精度以节省电量。",
                symbol: "figure.walk.motion",
                tint: .green,
                isSleeping: false
            )
        }
        if engine.activity == .moving {
            return TrackingStatusPresentation(
                shortTitle: "移动中",
                fullTitle: "正在记录 · 移动中",
                detail: "连续 GPS 运行中，正在实时记录你的移动轨迹。",
                symbol: "location.north.line.fill",
                tint: .green,
                isSleeping: false
            )
        }
        if engine.precision == .continuous {
            return TrackingStatusPresentation(
                shortTitle: "持续记录",
                fullTitle: "持续模式 · 永不休眠",
                detail: "类似世界迷雾，5 米高精度 GPS 全天候常开不休眠，适合自驾插电或全程不漏街记录（耗电较高）。",
                symbol: "location.north.line.fill",
                tint: .orange,
                isSleeping: false
            )
        }
        let settleMins = engine.precision == .precise ? 8 : (engine.precision == .battery ? 3 : 4)
        return TrackingStatusPresentation(
            shortTitle: "已停留",
            fullTitle: "已停留 · 等待休眠",
            detail: "检测到你已停下，持续静止约 \(settleMins) 分钟后将自动关闭 GPS 进入围栏休眠。",
            symbol: "mappin.circle.fill",
            tint: .green,
            isSleeping: false
        )
    }

    // MARK: - Map Card

    /// 命中活跃地点规则的停留统一画在规则位置上：同一地点的多次到访不再出现两个标记
    private var dayStayDisplayCoordinates: [UUID: CLLocationCoordinate2D] {
        var result: [UUID: CLLocationCoordinate2D] = [:]
        for stay in dayStays {
            if let rule = store.placeRule(for: stay) { result[stay.id] = rule.coordinate }
        }
        return result
    }

    private var mapCard: some View {
        ZStack(alignment: .bottomLeading) {
            DayRouteMapView(
                chunks: dayChunks,
                pendingPoints: todayPendingPoints,
                stays: dayStays,
                stayDisplayCoordinates: dayStayDisplayCoordinates,
                currentLocation: isToday ? engine.currentLocation : nil,
                dayKey: Calendar.current.startOfDay(for: selectedDate),
                useFlatElevation: true,
                isSleeping: isToday && engine.isSleeping,
                sleepingStayID: isToday ? engine.openStay?.id : nil,
                isFollowingUser: $isFollowingUser,
                centerOnUserToken: mapCenterUserToken,
                isDebugSimulating: isDebugSimActive,
                isDebugWalker: isDebugWalkerActive,
                debugWalkerMoving: debugWalkerIsMoving,
                debugWalkerSpeedKmh: debugWalkerSpeed,
                showsCompass: false
            )

            if dayChunks.isEmpty && dayStays.isEmpty && todayPendingPoints.isEmpty {
                Button {
                    showFullScreenMap = true
                } label: {
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial)
                        Label("这一天还没有轨迹", systemImage: "map")
                            .font(.headline)
                            .foregroundColor(.secondary)
                    }
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 8) {
                    Button {
                        startsFullScreenReplay = false
                        showFullScreenMap = true
                    } label: {
                        Label("地图", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if dayChunks.contains(where: \.hasTrack) {
                        Button {
                            Haptics.selection()
                            startsFullScreenReplay = true
                            showFullScreenMap = true
                        } label: {
                            Label("回放", systemImage: "play.fill")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 8)

                    if isToday && engine.isSleeping {
                        Label(engine.isShortRangePatrol ? "短距巡检" : (engine.isSettled ? "围栏休眠中" : (engine.precision == .stayOnly ? "仅停留" : "省电待机")), systemImage: engine.isShortRangePatrol ? "dot.radiowaves.left.and.right" : "moon.zzz.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(engine.isShortRangePatrol ? .teal : .indigo)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .allowsHitTesting(false)
                    }
                }
                .padding(12)
            }

            if isToday && (engine.currentLocation != nil || engine.openStay != nil || !todayPendingPoints.isEmpty) {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            Haptics.selection()
                            isFollowingUser.toggle()
                            if isFollowingUser {
                                mapCenterUserToken &+= 1
                            }
                        } label: {
                            Image(systemName: isFollowingUser ? "location.fill" : "location")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(isFollowingUser ? .white : .accentColor)
                                .frame(width: 36, height: 36)
                                .background(
                                    isFollowingUser ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.ultraThinMaterial),
                                    in: Circle()
                                )
                                .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isFollowingUser ? "停止跟随当前位置" : "跟随当前位置")
                    }
                    Spacer()
                }
                .padding(12)
            }
        }
        .frame(height: 250)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: - 3-Column Metrics Bar

    private var metricsBar: some View {
        HStack(spacing: 0) {
            if let steps = daySteps {
                dayFigure(value: NumberFormatter.localizedString(from: NSNumber(value: steps), number: .decimal), label: "步", symbol: "shoeprints.fill", tint: .orange)
                Divider().frame(height: 34)
                dayFigure(value: Formatters.distance(dayDistance), label: "移动", symbol: "figure.walk", tint: .green)
                Divider().frame(height: 34)
                dayFigure(value: "\(dayStays.count)", label: "个地点", symbol: "mappin.and.ellipse", tint: .pink)
            } else {
                dayFigure(value: Formatters.distance(dayDistance), label: "移动", symbol: "point.topleft.down.curvedto.point.bottomright.up", tint: .blue)
                Divider().frame(height: 34)
                dayFigure(value: "\(dayStays.count)", label: "个地点", symbol: "mappin.and.ellipse", tint: .pink)
                Divider().frame(height: 34)
                dayFigure(value: "\(dayChunks.count)", label: "段行程", symbol: "figure.walk", tint: .green)
            }
        }
        .padding(.vertical, 12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func dayFigure(value: String, label: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(.title3, design: .rounded).weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            HStack(spacing: 3) {
                Image(systemName: symbol).foregroundColor(tint)
                Text(label).foregroundColor(.secondary)
            }
            .font(.caption.weight(.medium))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Upstream Rail Timeline

    private var timelineEntries: [TimelineEntry] {
        let merged = TimelineBuilder.entries(chunks: dayChunks, stays: dayStays)
        return newestFirst ? Array(merged.reversed()) : merged
    }

    private var timelineSection: some View {
        let entries = timelineEntries
        // 带轨迹点：照片要离这段交通的轨迹点足够近才算「沿途拍的」，同一时间两段行程重叠时不会挂错
        let dayMoveSpans = TimelineBuilder.moveSpans(chunks: dayChunks, stays: dayStays)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if isSelecting {
                    Text("已选择 \(selectedEntryCount(in: entries)) 项")
                        .font(.title3.bold())
                        .monospacedDigit()
                    Spacer()
                    selectAllMenu(entries: entries)
                    Button("完成") {
                        Haptics.selection()
                        exitSelectionMode()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                } else {
                    Text("时间线").font(.title3.bold())
                    Spacer()
                    if !entries.isEmpty {
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isSelecting = true
                                selectedStayIDs.removeAll()
                                selectedChunkIDs.removeAll()
                            }
                        } label: {
                            Label("选择", systemImage: "checklist")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    if !entries.isEmpty {
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.25)) { newestFirst.toggle() }
                        } label: {
                            Label(newestFirst ? "最新在前" : "最早在前", systemImage: "arrow.up.arrow.down")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 4)

            if entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "figure.walk.departure")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text(isToday ? "今天的故事刚刚开始" : "没有记录")
                        .font(.headline)
                    Text(isToday ? "带着手机出发吧，停留超过几分钟的地方会出现在这里。" : "这一天没有记录到轨迹或停留。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let isFirst = index == 0
                        let isLast = index == entries.count - 1
                        switch entry {
                        case .stay(let stay):
                            let prevStay: Stay? = entries[0..<index].reversed().compactMap {
                                if case .stay(let s) = $0 { return s }
                                return nil
                            }.first
                            if index > 0, case .stay = entries[index - 1] {
                                HStack(spacing: 0) {
                                    Color.clear.frame(width: TimelineRail.times + TimelineRail.afterTimes)
                                    TimelineRailLine(dashed: true)
                                    Spacer()
                                }
                                .frame(height: 12)
                            }
                            let nextIsMove: Bool = {
                                guard index + 1 < entries.count else { return false }
                                if case .move = entries[index + 1] { return true }
                                return false
                            }()
                            let row = TimelineStayRow(
                                stay: stay,
                                dayStays: dayStays,
                                dayMoves: dayMoveSpans,
                                showsCity: (stay.cityDistrictText ?? stay.city) != (prevStay?.cityDistrictText ?? prevStay?.city),
                                day: selectedDate,
                                isFirst: isFirst,
                                isLast: isLast,
                                isPrivate: store.isCoordinatePrivate(stay.coordinate),
                                nextIsMove: nextIsMove,
                                isSelectionMode: isSelecting,
                                isSelected: selectedStayIDs.contains(stay.id)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if isSelecting {
                                    Haptics.selection()
                                    if selectedStayIDs.contains(stay.id) {
                                        selectedStayIDs.remove(stay.id)
                                    } else {
                                        selectedStayIDs.insert(stay.id)
                                    }
                                } else {
                                    RootModalRouter.shared.presentStay(stay)
                                }
                            }
                            if isSelecting {
                                row
                            } else {
                                // 长按停留：改类型（多选模式下不挂菜单，避免和勾选冲突）
                                row.contextMenu { stayTypeMenu(for: stay) }
                            }
                        case .move(let chunks):
                            let prevIsMove = index > 0 && entries[index - 1].isMove
                            let nextIsMove = index + 1 < entries.count && entries[index + 1].isMove
                            let row = Button {
                                if isSelecting {
                                    Haptics.selection()
                                    toggleMoveSelection(chunks)
                                } else {
                                    activeSheet = .move(chunks)
                                }
                            } label: {
                                TimelineMoveRow(
                                    moveID: entry.id,
                                    chunks: chunks,
                                    dayStays: dayStays,
                                    peerMoves: dayMoveSpans,
                                    isFirst: isFirst,
                                    isLast: isLast,
                                    prevIsMove: prevIsMove,
                                    nextIsMove: nextIsMove,
                                    isSelectionMode: isSelecting,
                                    isSelected: isMoveEntrySelected(chunks)
                                )
                            }
                            .buttonStyle(PressableStyle())
                            if isSelecting {
                                row
                            } else {
                                // 长按交通段：改交通方式（多选模式下不挂菜单，避免和勾选冲突）
                                row.contextMenu {
                                    ForEach(MovementMode.allCases, id: \.rawValue) { mode in
                                        Button {
                                            applyMoveMode(mode, to: chunks)
                                        } label: {
                                            Label(mode.title, systemImage: mode.symbol)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Timeline Multi-Select

    /// 一条交通段（可能由多段同方式 chunk 合并而来）是否整条被选中
    private func isMoveEntrySelected(_ chunks: [TrackChunk]) -> Bool {
        !chunks.isEmpty && chunks.allSatisfy { selectedChunkIDs.contains($0.id) }
    }

    private func toggleMoveSelection(_ chunks: [TrackChunk]) {
        let ids = chunks.map(\.id)
        if isMoveEntrySelected(chunks) {
            selectedChunkIDs.subtract(ids)
        } else {
            selectedChunkIDs.formUnion(ids)
        }
    }

    /// 已选条目数（停留 + 交通段，按时间线条目计，不是按 chunk 计）
    private func selectedEntryCount(in entries: [TimelineEntry]) -> Int {
        var count = 0
        for entry in entries {
            switch entry {
            case .stay(let s):
                if selectedStayIDs.contains(s.id) { count += 1 }
            case .move(let cs):
                if isMoveEntrySelected(cs) { count += 1 }
            }
        }
        return count
    }

    /// 弹窗文案用的已选条目数
    private var selectedCounts: (stays: Int, moves: Int) {
        var stays = 0
        var moves = 0
        for entry in timelineEntries {
            switch entry {
            case .stay(let s):
                if selectedStayIDs.contains(s.id) { stays += 1 }
            case .move(let cs):
                if isMoveEntrySelected(cs) { moves += 1 }
            }
        }
        return (stays, moves)
    }

    private struct MoveModeGroup: Identifiable {
        let mode: MovementMode
        let chunkLists: [[TrackChunk]]
        var id: String { mode.rawValue }
        var entryCount: Int { chunkLists.count }
        var chunkIDs: Set<UUID> { Set(chunkLists.flatMap { $0.map(\.id) }) }
    }

    /// 当天出现的交通方式及其时间线条目（供「按类型全选」使用）
    private func moveModeGroups(in entries: [TimelineEntry]) -> [MoveModeGroup] {
        var map: [MovementMode: [[TrackChunk]]] = [:]
        for entry in entries {
            guard case .move(let cs) = entry, let mode = cs.first?.mode else { continue }
            map[mode, default: []].append(cs)
        }
        return MovementMode.allCases.compactMap { mode in
            guard let lists = map[mode], !lists.isEmpty else { return nil }
            return MoveModeGroup(mode: mode, chunkLists: lists)
        }
    }

    private func moveEntries(in entries: [TimelineEntry]) -> [[TrackChunk]] {
        entries.compactMap { entry in
            if case .move(let cs) = entry { return cs } else { return nil }
        }
    }

    private func selectAllMenu(entries: [TimelineEntry]) -> some View {
        let stayIDs = Set(dayStays.map(\.id))
        let moves = moveEntries(in: entries)
        let moveIDs = Set(moves.flatMap { $0.map(\.id) })
        let groups = moveModeGroups(in: entries)
        return Menu {
            Button {
                Haptics.selection()
                selectedStayIDs = stayIDs
                selectedChunkIDs = moveIDs
            } label: {
                Label("全选全部", systemImage: "checklist")
            }
            if !stayIDs.isEmpty {
                Button {
                    Haptics.selection()
                    selectedStayIDs = stayIDs
                } label: {
                    Label("全选停留（\(stayIDs.count)）", systemImage: "mappin.and.ellipse")
                }
            }
            if !moves.isEmpty {
                Button {
                    Haptics.selection()
                    selectedChunkIDs = moveIDs
                } label: {
                    Label("全选交通段（\(moves.count)）", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                }
            }
            if !groups.isEmpty {
                Divider()
                ForEach(groups) { group in
                    Button {
                        Haptics.selection()
                        selectedChunkIDs.formUnion(group.chunkIDs)
                    } label: {
                        Label("全选\(group.mode.title)（\(group.entryCount)）", systemImage: group.mode.symbol)
                    }
                }
            }
            Divider()
            Button {
                Haptics.selection()
                selectedStayIDs.removeAll()
                selectedChunkIDs.removeAll()
            } label: {
                Label("取消全选", systemImage: "xmark.circle")
            }
        } label: {
            Label("全选", systemImage: "chevron.down.circle")
                .font(.subheadline)
                .foregroundColor(.accentColor)
        }
    }

    @ViewBuilder
    private func selectionActionButton(
        title: String,
        symbol: String,
        isEnabled: Bool,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // 固定 13pt：多选栏是三个按钮并排，跟随系统字号放大就会把文字挤成「改交…」
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    isEnabled ? (isDestructive ? Color.red : Color.accentColor) : Color(.tertiarySystemFill),
                    in: Capsule()
                )
                .foregroundColor(isEnabled ? .white : .secondary)
        }
        .disabled(!isEnabled)
    }

    private func exitSelectionMode() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isSelecting = false
            selectedStayIDs.removeAll()
            selectedChunkIDs.removeAll()
        }
    }

    /// 批量把选中的轨迹段改成同一种交通方式
    private func applyBatchMode(_ mode: MovementMode) {
        let ids = selectedChunkIDs
        guard !ids.isEmpty else { return }
        Haptics.success()
        for id in ids {
            store.updateChunkMode(id: id, mode: mode)
        }
        exitSelectionMode()
    }

    // MARK: - 时间线长按改类型

    /// 长按交通段：把这条记录里的所有切片改成同一种交通方式
    private func applyMoveMode(_ mode: MovementMode, to chunks: [TrackChunk]) {
        guard !chunks.isEmpty else { return }
        let changed = chunks.filter { $0.mode != mode }
        if changed.isEmpty {
            Haptics.selection()
            return
        }
        Haptics.success()
        for chunk in changed {
            store.updateChunkMode(id: chunk.id, mode: mode)
        }
    }

    /// 长按停留：类型菜单（常用类型 + 更多类型 + 清除类型），只改这一条记录
    @ViewBuilder
    private func stayTypeMenu(for stay: Stay) -> some View {
        let prefs = PlaceCategoryPreferences.shared
        let hasType = stay.categoryRaw != nil || stay.isLandmark
        ForEach(prefs.pinnedEntries) { entry in
            Button {
                applyStayType(entry.kindRawValue.map(PlaceTypeSelection.kind) ?? .raw(entry.id), to: stay)
            } label: {
                HStack {
                    Label(entry.title, systemImage: entry.symbol)
                    if stay.categoryRaw == entry.id {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
        PlaceCategoryMoreMenu(currentRaw: stay.categoryRaw) { selection in
            applyStayType(selection, to: stay)
        }
        Divider()
        Button(role: hasType ? .destructive : nil) {
            applyStayType(.kind(StayDetailSheet.PlaceKind.none.rawValue), to: stay)
        } label: {
            HStack {
                Label(hasType ? "清除类型" : "无类型", systemImage: "minus.circle")
                if !hasType {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    /// 只改这一条停留的类型（与详情页「仅修改这一次」同一口径）：
    /// 内置类型沿用详情页的顺带改名规则，原生类型只改类型不改名；附近历史记录不动。
    private func applyStayType(_ selection: PlaceTypeSelection, to stay: Stay) {
        let latest = store.stays.first(where: { $0.id == stay.id }) ?? stay
        switch selection {
        case .kind(let rawValue):
            guard let kind = StayDetailSheet.PlaceKind(rawValue: rawValue) else { return }
            let prevKind = Self.resolveStayKind(latest)
            var cleanedName = (latest.customName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if kind != prevKind && !prevKind.defaultName.isEmpty && cleanedName == prevKind.defaultName {
                cleanedName = ""
            }
            let finalName = cleanedName.isEmpty ? (kind.defaultName.nilIfEmpty ?? nil) : cleanedName
            store.updateSingleStay(
                latest,
                to: finalName,
                categoryRaw: kind == .none ? nil : kind.rawValue,
                updateCategory: true,
                note: latest.note
            )
        case .raw(let rawValue):
            store.updateSingleStay(latest, to: latest.customName, categoryRaw: rawValue, updateCategory: true, note: latest.note)
        }
        Haptics.success()
    }

    private static func resolveStayKind(_ stay: Stay) -> StayDetailSheet.PlaceKind {
        if let raw = stay.categoryRaw, let matched = StayDetailSheet.PlaceKind(rawValue: raw) {
            return matched
        }
        return stay.isLandmark ? .sight : .none
    }

    /// 批量删除选中的停留与轨迹段（删除前留一份本地快照）
    private func deleteSelectedItems() {
        let stayIDs = selectedStayIDs
        let chunkIDs = selectedChunkIDs
        guard !stayIDs.isEmpty || !chunkIDs.isEmpty else { return }
        Haptics.success()
        if stayIDs.count + chunkIDs.count >= 2 {
            store.createAutoBackup(reason: .beforeBatchDelete, skipIfEmpty: true)
        }
        if !stayIDs.isEmpty {
            store.deleteStays(ids: stayIDs, createAutoBackup: false)
            for id in stayIDs {
                engine.handleDeletedStay(id: id)
            }
        }
        for id in chunkIDs {
            store.deleteChunk(id: id)
        }
        exitSelectionMode()
    }

    // MARK: - Reunion & On This Day & Share

    private func reunionCard(_ reunion: MemoriesEngine.ReunionMoment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("久别重逢 · \(reunion.placeName)")
                    .font(.subheadline.weight(.semibold))
                Text("距离上次来到这里已经过去 \(reunion.daysSinceLastVisit) 天（上次：\(Formatters.dayTitle(reunion.lastVisitDate))），这是第 \(reunion.totalVisits) 次到访。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    dismissedReunionKey = todayKey
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color(.tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭久别重逢提醒")
        }
        .padding(14)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var onThisDaySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.selection()
                withAnimation(.spring(response: 0.35, dampingFraction: 0.84)) {
                    onThisDayCollapsed.toggle()
                }
                UserDefaults.standard.set(onThisDayCollapsed, forKey: "wt16.onThisDay.collapsed")
            } label: {
                HStack(spacing: 8) {
                    Text("那年今日")
                        .font(.headline)
                        .foregroundColor(.primary)
                    if onThisDayCollapsed {
                        Text("\(cachedOnThisDayMemories.count) 条回忆")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .transition(.opacity)
                    }
                    Spacer()
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(onThisDayCollapsed ? 180 : 0))
                        .frame(width: 26, height: 26)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(onThisDayCollapsed ? "展开那年今日" : "折叠那年今日")

            if !onThisDayCollapsed {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(cachedOnThisDayMemories) { mem in
                            NavigationLink {
                                DayDetailPage(date: mem.stay.arrival)
                            } label: {
                                OnThisDayMemoryCard(memory: mem)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .top)),
                    removal: .opacity.combined(with: .move(edge: .top))
                ))
            }
        }
        .clipped()
    }

    private var shareDaySection: some View {
        VStack(spacing: 8) {
            if let url = dayShareCardURL {
                ShareLink(item: url) {
                    Label("分享今日足迹卡片", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    let cities = dayStays.compactMap(\.city).removingDuplicates()
                    dayShareCardURL = ShareCardGenerator.renderDayCard(
                        title: Formatters.dayTitle(selectedDate),
                        subtitle: Formatters.weekdaySubtitle(selectedDate),
                        distance: dayDistance,
                        stayCount: dayStays.count,
                        cities: cities,
                        chunks: dayChunks,
                        privacyZones: store.privacyZones
                    )
                } label: {
                    Label("生成今日足迹分享卡片", systemImage: "photo.artframe")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            Button {
                Haptics.selection()
                exportDayGPX()
            } label: {
                Label("导出当天 GPX", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!dayChunks.contains(where: \.hasTrack))
        }
        .padding(.top, 4)
    }

    /// 导出当天 GPX：自动跳过地铁段与断档补线，只保留真实地面轨迹（飞行轨迹照常导出）
    private func exportDayGPX() {
        let groundChunks = GPXExporter.exportableChunks(dayChunks)
        guard !groundChunks.isEmpty else {
            showNoTrackAlert = true
            return
        }
        guard let url = GPXExporter.exportGPX(
            chunks: groundChunks,
            stays: dayStays,
            fileName: GPXExporter.dayFileName(selectedDate, prefix: "Waytrace")
        ) else {
            showNoTrackAlert = true
            return
        }
        activeSheet = .gpxShare(GPXShareItem(url: url))
    }
}

// MARK: - Upstream Timeline Rail Subviews (Two-line Compact Cards + Room Around Spine)

private enum TimelineRail {
    static let times: CGFloat = 62
    static let afterTimes: CGFloat = 4
    static let width: CGFloat = 40
    static let beforeCard: CGFloat = 8
}

private struct TimelineRailLine: View {
    var color: Color = Color.secondary.opacity(0.22)
    var width: CGFloat = 2
    var dashed: Bool = false
    var fadesIn: Bool = false
    var fadesOut: Bool = false

    var body: some View {
        GeometryReader { proxy in
            Path {
                $0.move(to: CGPoint(x: proxy.size.width / 2, y: 0))
                $0.addLine(to: CGPoint(x: proxy.size.width / 2, y: proxy.size.height))
            }
            .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round, dash: dashed ? [2, 5] : []))
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: fadesIn ? .clear : .black, location: 0),
                        .init(color: .black, location: fadesIn ? 0.35 : 0),
                        .init(color: .black, location: fadesOut ? 0.65 : 1),
                        .init(color: fadesOut ? .clear : .black, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .frame(width: TimelineRail.width)
    }
}

/// 供 `onPartial` 这类非结构化回调读取「外层 task 是否已取消」的标志。
/// ⚠️ 在 `Task { @MainActor in … }` 内部读 `Task.isCancelled` 恒为 false ——
/// 那是一个**新建的非结构化任务**，永远不会继承外层 task 的取消，
/// 于是闸门形同虚设，每批缩略图仍会往已销毁视图的 `@State photos` 写入。
private final class TaskCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

private struct TimelineStayRow: View {
    let stay: Stay
    let dayStays: [Stay]
    /// 当天时间线上的交通段（带轨迹点）：照片时间落在某段交通里就归交通，不再被停留的 ±120 秒抢走
    var dayMoves: [StintPhotoFetcher.MoveSpan] = []
    var showsCity: Bool = true
    let day: Date
    let isFirst: Bool
    let isLast: Bool
    let isPrivate: Bool
    var nextIsMove: Bool = false
    var isSelectionMode: Bool = false
    var isSelected: Bool = false

    @State private var photos: [PhotoPreviewItem] = []
    /// 照片是否已经查完。徽章必须以缩略图为准（见 `showsPhotoBadge`），
    /// 但加载完成前不能把徽章判成「没有」，否则会先消失再出现。
    @State private var photosLoaded = false
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    private var isHere: Bool { stay.departure == nil }
    private var isInstantPhotoStay: Bool {
        stay.isFromPhotos && stay.duration <= 60
    }
    /// 照片徽章与缩略图必须同源：徽章原先读持久化的 `stay.isFromPhotos`（永远为真），
    /// 缩略图读每次重算的 `photos`，于是照片被删 / 权限被关 / 归属判给交通段时，
    /// 表现为「有徽章、下面一张照片都没有」。这里以缩略图为准，查完才判定。
    private var showsPhotoBadge: Bool {
        guard stay.isFromPhotos else { return false }
        return photosLoaded ? !photos.isEmpty : true
    }
    private var tint: Color { stay.categoryDisplayTint }

    private var kindLabel: String? {
        let _ = categoryPrefs.overrides.count + categoryPrefs.customCategories.count
        return stay.categoryDisplayTitle
    }

    private func dayOffset(of target: Date) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: day), to: cal.startOfDay(for: target)).day ?? 0
    }

    @ViewBuilder
    private func timeWithDayBadge(_ date: Date, font: Font, color: Color) -> some View {
        let offset = dayOffset(of: date)
        HStack(alignment: .center, spacing: 3) {
            if offset != 0 {
                Text(offset > 0 ? "+\(offset)" : "\(offset)")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 1)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .fixedSize()
            }
            Text(Formatters.timeHM(date))
                .font(font)
                .foregroundColor(color)
                .fixedSize()
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Left margin 24h times: departure (or "现在") in bold primary on top, arrival in gray caption below; single-photo stay shows only one timestamp
            VStack(alignment: .trailing, spacing: 1) {
                if isInstantPhotoStay {
                    timeWithDayBadge(stay.arrival, font: .subheadline.weight(.semibold), color: .primary)
                } else {
                    if let dep = stay.departure {
                        timeWithDayBadge(dep, font: .subheadline.weight(.semibold), color: .primary)
                    } else {
                        Text("现在")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .fixedSize()
                    }
                    timeWithDayBadge(stay.arrival, font: .caption, color: .secondary)
                        .padding(.top, 2)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .frame(width: TimelineRail.times, alignment: .trailing)
            .padding(.top, isInstantPhotoStay ? 16 : 10)

            // Center rail + node (with breathing room on both sides)
            ZStack(alignment: .top) {
                TimelineRailLine(fadesIn: isFirst, fadesOut: isLast && !isHere)
                ZStack {
                    if isHere {
                        TimelineNowRing(color: tint)
                    } else {
                        Circle()
                            .fill(Color(.systemGroupedBackground))
                            .frame(width: 32, height: 32)
                    }
                    PlaceIcon(category: stay.category, categoryRaw: stay.categoryRaw, isLandmark: stay.isLandmark, size: 26)
                        .shadow(color: isHere ? tint.opacity(0.24) : .clear, radius: 5, x: 0, y: 0)
                }
                .frame(width: 32, height: 32)
                .overlay(alignment: .bottomTrailing) {
                    if showsPhotoBadge {
                        Image(systemName: "photo.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(Color.pink))
                            .overlay(Circle().stroke(Color(.systemGroupedBackground), lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                    }
                }
                .padding(.top, 11)
            }
            .padding(.leading, TimelineRail.afterTimes)

            // Right two-line compact card
            HStack(alignment: .center, spacing: 10) {
                if isSelectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(isSelected ? .accentColor : Color(.tertiaryLabel))
                }
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        // 心情图标是自定义 View，用 firstTextBaseline 会被按底边对齐而显得偏高，改为中心对齐
                        HStack(alignment: .center, spacing: 6) {
                            Text(stay.displayName)
                                .font(.headline)
                                .lineLimit(1)
                            if let moodRaw = stay.moodRaw, let mood = StayMood(rawValue: moodRaw) {
                                AnimatedMoodEmoji(mood: mood, size: 18, isAnimated: false)
                            }
                            if stay.isLandmark {
                                Image(systemName: "star.fill").font(.caption2).foregroundColor(.yellow)
                            }
                            if isPrivate {
                                Image(systemName: "eye.slash.fill").font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer(minLength: 6)
                            if !isHere && !isInstantPhotoStay && stay.tagState != .pending {
                                Text(Formatters.duration(stay.duration))
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                                    .fixedSize()
                            }
                        }
                        if let meta {
                            meta
                                .font(.footnote)
                                .lineLimit(1)
                        }
                    }
                    if let note = stay.note, !note.isEmpty {
                        Text(note)
                            .font(.subheadline)
                            .foregroundColor(.primary.opacity(0.85))
                            .lineLimit(4)
                    }
                    if !photos.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Array(photos.enumerated()), id: \.element.id) { idx, item in
                                    Image(uiImage: item.thumbnail)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 68, height: 68)
                                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                        .onTapGesture {
                                            if !isSelectionMode {
                                                PhotoLightboxPresenter.present(items: photos, startIndex: idx)
                                            }
                                        }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.10) : tint.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(
                                isSelected ? Color.accentColor : (isHere ? tint.opacity(0.45) : Color.primary.opacity(0.08)),
                                lineWidth: (isSelected || isHere) ? 1.4 : 0.75
                            )
                    )
                    .shadow(color: .black.opacity(0.045), radius: 5, y: 2)
            )
            .padding(.leading, TimelineRail.beforeCard)
            .padding(.bottom, nextIsMove ? 0 : 10)
        }
        .task(id: "\(stay.id.uuidString)|\(StintPhotoFetcher.staysKey(dayStays))|\(StintPhotoFetcher.movesKey(dayMoves))") {
            photos = []
            photosLoaded = false
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            // 分批渐进：每批缩略图出来就先显示，不用等 36 张全部拉完
            let cancelFlag = TaskCancelFlag()
            await withTaskCancellationHandler {
                let items = await StintPhotoFetcher.shared.stayPhotoItems(for: stay, among: dayStays, moves: dayMoves) { partial in
                    guard !cancelFlag.isCancelled else { return }
                    Task { @MainActor in
                        guard !cancelFlag.isCancelled else { return }
                        photos = partial
                    }
                }
                // 取消时 actor 不写缓存，但仍会把旧结果返回；这里必须再挡一次，不能让旧结果盖掉新一轮任务。
                guard !cancelFlag.isCancelled, !Task.isCancelled else { return }
                photos = items
                photosLoaded = true
            } onCancel: {
                cancelFlag.cancel()
            }
        }
    }

    private var meta: Text? {
        if stay.tagState == .pending {
            return Text("正在识别地点…").foregroundColor(.secondary)
        }
        var rest: [String] = []
        if showsCity, let area = stay.cityDistrictText ?? stay.city, !area.isEmpty { rest.append(area) }
        if isHere { rest.append("已停留 \(Formatters.duration(stay.duration))") }
        let tail = rest.joined(separator: " · ")
        switch (kindLabel, tail.isEmpty) {
        case (nil, true): return nil
        case (nil, false): return Text(tail).foregroundColor(.secondary)
        case (let kind?, true): return Text(kind).fontWeight(.medium).foregroundColor(tint)
        case (let kind?, false):
            return Text(kind).fontWeight(.medium).foregroundColor(tint) + Text(" · \(tail)").foregroundColor(.secondary)
        }
    }
}

private struct TimelineMoveRow: View {
    let moveID: String
    let chunks: [TrackChunk]
    var dayStays: [Stay] = []
    var peerMoves: [StintPhotoFetcher.MoveSpan] = []
    let isFirst: Bool
    let isLast: Bool
    var prevIsMove: Bool = false
    var nextIsMove: Bool = false
    var isSelectionMode: Bool = false
    var isSelected: Bool = false
    @State private var photos: [PhotoPreviewItem] = []

    private var mode: MovementMode { chunks.first?.mode ?? .unknown }
    private var totalDistance: Double { chunks.reduce(0) { $0 + $1.distance } }
    private var totalDuration: TimeInterval { chunks.reduce(0) { $0 + $1.duration } }
    private var hasTrack: Bool { chunks.contains(where: \.hasTrack) }
    private var moveStart: Date? { chunks.map(\.startDate).min() }
    private var moveEnd: Date? { chunks.map(\.endDate).max() }
    private var photoTaskKey: String {
        // 带上停留与交通段的时间签名：停留时间改过之后，这段交通该显示哪些照片会变
        "\(moveID)|\(chunks.map(\.id.uuidString).joined())|\(StintPhotoFetcher.staysKey(dayStays))|\(StintPhotoFetcher.movesKey(peerMoves))"
    }

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: TimelineRail.times + TimelineRail.afterTimes)
            TimelineRailLine(
                color: mode.color.opacity(0.75),
                width: 3,
                dashed: mode == .subway || !hasTrack,
                fadesIn: isFirst,
                fadesOut: isLast
            )
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if isSelectionMode {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundColor(isSelected ? .accentColor : Color(.tertiaryLabel))
                    }
                    Image(systemName: mode.symbol)
                        .font(.caption.weight(.bold))
                        .foregroundColor(mode.color)
                        .frame(width: 24, height: 24)
                        .background(mode.color.opacity(0.14), in: Circle())
                    Text(Formatters.duration(totalDuration))
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    if hasTrack {
                        MiniRouteSketchView(points: chunks.flatMap(\.points), tint: mode.color)
                            .frame(width: 44, height: 30)
                    }
                }
                if !photos.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 7) {
                            ForEach(Array(photos.enumerated()), id: \.element.id) { idx, item in
                                Image(uiImage: item.thumbnail)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .onTapGesture {
                                        if !isSelectionMode {
                                            PhotoLightboxPresenter.present(items: photos, startIndex: idx)
                                        }
                                    }
                            }
                        }
                    }
                }
            }
            .padding(.leading, TimelineRail.beforeCard + 12)
            .padding(.trailing, 14)
            .padding(.top, prevIsMove ? 3 : 8)
            .padding(.bottom, nextIsMove ? 3 : 8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.clear)
            )
        }
        .frame(minHeight: (prevIsMove || nextIsMove) ? 36 : 44)
        .task(id: photoTaskKey) {
            photos = []
            guard let s = moveStart, let e = moveEnd else { return }
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            // 分批渐进：每批缩略图出来就先显示；取消后旧批次回调不能再写回 photos。
            // ⚠️ 不能在 `Task { @MainActor in }` 里读 Task.isCancelled：那属于这个新建任务，恒为 false。
            let cancelFlag = TaskCancelFlag()
            await withTaskCancellationHandler {
                let items = await StintPhotoFetcher.shared.movePhotoItems(
                    from: s,
                    to: e,
                    title: mode.title,
                    excluding: dayStays,
                    moveID: moveID,
                    among: peerMoves
                ) { partial in
                    guard !cancelFlag.isCancelled else { return }
                    Task { @MainActor in
                        guard !cancelFlag.isCancelled else { return }
                        photos = partial
                    }
                }
                // 同上：取消后的旧结果不能再写回。
                guard !cancelFlag.isCancelled, !Task.isCancelled else { return }
                photos = items
            } onCancel: {
                cancelFlag.cancel()
            }
        }
    }
}

private struct MiniRouteSketchView: View {
    let points: [TrackPoint]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard points.count >= 2 else { return }
            let step = max(1, points.count / 40)
            let sampled = stride(from: 0, to: points.count, by: step).map { points[$0] }
            let lats = sampled.map(\.latitude), lons = sampled.map(\.longitude)
            guard let minLat = lats.min(), let maxLat = lats.max(),
                  let minLon = lons.min(), let maxLon = lons.max() else { return }
            let spanLat = max(maxLat - minLat, 0.0005)
            let spanLon = max(maxLon - minLon, 0.0005)
            let pad: CGFloat = 5
            let w = size.width - pad * 2, h = size.height - pad * 2
            let mapped = sampled.map { pt -> CGPoint in
                let x = pad + CGFloat((pt.longitude - minLon) / spanLon) * w
                let y = pad + CGFloat(1.0 - (pt.latitude - minLat) / spanLat) * h
                return CGPoint(x: x, y: y)
            }
            var path = Path()
            path.addLines(mapped)
            context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            if let first = mapped.first {
                context.fill(Path(ellipseIn: CGRect(x: first.x - 2.5, y: first.y - 2.5, width: 5, height: 5)), with: .color(.white))
                context.stroke(Path(ellipseIn: CGRect(x: first.x - 2.5, y: first.y - 2.5, width: 5, height: 5)), with: .color(tint), lineWidth: 1.5)
            }
            if let last = mapped.last {
                context.fill(Path(ellipseIn: CGRect(x: last.x - 2.5, y: last.y - 2.5, width: 5, height: 5)), with: .color(tint))
            }
        }
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// 纯 CoreAnimation 驱动的当前停留双重呼吸光晕（零 SwiftUI 动画事务、零 CPU 占用）
private struct TimelineNowRing: UIViewRepresentable {
    let color: Color

    func makeUIView(context: Context) -> GlowView {
        let v = GlowView()
        v.applyColor(UIColor(color))
        return v
    }

    func updateUIView(_ uiView: GlowView, context: Context) {
        uiView.applyColor(UIColor(color))
    }

    final class GlowView: UIView {
        private let haloLayer = CALayer()
        private let rippleLayer = CALayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            clipsToBounds = false
            layer.addSublayer(rippleLayer)
            layer.addSublayer(haloLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var intrinsicContentSize: CGSize { CGSize(width: 44, height: 44) }

        func applyColor(_ uiColor: UIColor) {
            haloLayer.backgroundColor = uiColor.withAlphaComponent(0.32).cgColor
            haloLayer.shadowColor = uiColor.cgColor
            haloLayer.shadowOpacity = 0.55
            haloLayer.shadowRadius = 7
            haloLayer.shadowOffset = .zero

            rippleLayer.backgroundColor = uiColor.withAlphaComponent(0.38).cgColor
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let side: CGFloat = 32
            let rect = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
            haloLayer.frame = rect
            haloLayer.cornerRadius = side / 2
            rippleLayer.frame = rect
            rippleLayer.cornerRadius = side / 2
            startPulseIfNeeded()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                startPulseIfNeeded()
            } else {
                haloLayer.removeAnimation(forKey: "wt16.nowHalo")
                rippleLayer.removeAnimation(forKey: "wt16.nowRipple")
            }
        }

        private func startPulseIfNeeded() {
            guard !UIAccessibility.isReduceMotionEnabled else {
                haloLayer.removeAnimation(forKey: "wt16.nowHalo")
                rippleLayer.removeAnimation(forKey: "wt16.nowRipple")
                rippleLayer.opacity = 0
                return
            }
            guard window != nil else { return }
            if haloLayer.animation(forKey: "wt16.nowHalo") == nil {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 0.94
                scale.toValue = 1.24

                let opacity = CABasicAnimation(keyPath: "opacity")
                opacity.fromValue = 0.35
                opacity.toValue = 0.95

                let group = CAAnimationGroup()
                group.animations = [scale, opacity]
                group.duration = 1.5
                group.autoreverses = true
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                group.isRemovedOnCompletion = false
                haloLayer.add(group, forKey: "wt16.nowHalo")
            }
            if rippleLayer.animation(forKey: "wt16.nowRipple") == nil {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 0.95
                scale.toValue = 1.68

                let opacity = CABasicAnimation(keyPath: "opacity")
                opacity.fromValue = 0.58
                opacity.toValue = 0.0

                let group = CAAnimationGroup()
                group.animations = [scale, opacity]
                group.duration = 1.8
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                group.isRemovedOnCompletion = false
                rippleLayer.add(group, forKey: "wt16.nowRipple")
            }
        }
    }
}

// MARK: - Detail Sheets (Move & Stay)

private struct MoveDetailSheet: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @Environment(\.dismiss) private var dismiss

    let chunks: [TrackChunk]
    @State private var selectedMode: MovementMode
    @State private var showDeleteConfirm = false
    @State private var movePhotos: [PhotoPreviewItem] = []
    @State private var showMoveFullScreen = false
    @State private var showModePicker = false

    init(chunks: [TrackChunk]) {
        self.chunks = chunks
        _selectedMode = State(initialValue: chunks.first?.mode ?? .unknown)
    }

    /// Sheet 打开时传入的 chunks 只是快照；后台分类、编辑、撤销都会改 store。
    /// 按原 chunk ID 从当前数据重建。后台分类会把一个切片拆成多段并全部换成新 ID，
    /// 所以必须沿 DataStore 记录的拆分关系找回后继，否则会把仍在的行程误判成已删除而清空照片。
    private func liveChunks(in current: [TrackChunk]) -> [TrackChunk] {
        var byID: [UUID: TrackChunk] = [:]
        for chunk in chunks {
            for successor in store.successorChunks(of: chunk.id, in: current) {
                byID[successor.id] = successor
            }
        }
        return byID.values.sorted { $0.startDate < $1.startDate }
    }

    private var orderedChunks: [TrackChunk] {
        chunks.sorted { $0.startDate < $1.startDate }
    }
    private var startDate: Date { orderedChunks.first?.startDate ?? Date() }
    private var endDate: Date { orderedChunks.last?.endDate ?? startDate }
    private var hasTrack: Bool { orderedChunks.contains(where: \.hasTrack) }
    private var totalDistance: Double { orderedChunks.reduce(0) { $0 + $1.distance } }
    private var totalDuration: TimeInterval { orderedChunks.reduce(0) { $0 + $1.duration } }
    private var averageSpeed: Double { totalDuration > 0 ? totalDistance / totalDuration : 0 }
    private var maxSpeed: Double { orderedChunks.map(\.maxSpeed).max() ?? averageSpeed }
    private var previewChunks: [TrackChunk] {
        orderedChunks.map { chunk in
            var copy = chunk
            copy.modeRaw = selectedMode.rawValue
            return copy
        }
    }

    private var firstPointLocation: CLLocation? {
        orderedChunks.first?.points.first?.location
    }

    private var lastPointLocation: CLLocation? {
        orderedChunks.last?.points.last?.location
    }

    private var departureStay: Stay? {
        // 直接从全量 stays 按 ±30 分钟窗口匹配，兼容午夜 23:55 离开、00:02 才开始记轨迹的跨天场景
        let matching = store.stays.filter { stay in
            let refTime = stay.departure ?? stay.arrival
            guard refTime <= startDate.addingTimeInterval(600),
                  abs(refTime.timeIntervalSince(startDate)) <= 1800 else { return false }
            if let firstLoc = firstPointLocation {
                let maxDist = max(store.placeRule(for: stay)?.radius ?? 150, 350)
                guard stay.location.distance(from: firstLoc) <= maxDist else { return false }
            }
            return true
        }
        return matching.min { lhs, rhs in
            abs((lhs.departure ?? lhs.arrival).timeIntervalSince(startDate)) < abs((rhs.departure ?? rhs.arrival).timeIntervalSince(startDate))
        }
    }

    private var arrivalStay: Stay? {
        let matching = store.stays.filter { stay in
            guard stay.arrival >= endDate.addingTimeInterval(-600),
                  abs(stay.arrival.timeIntervalSince(endDate)) <= 1800 else { return false }
            if let lastLoc = lastPointLocation {
                let maxDist = max(store.placeRule(for: stay)?.radius ?? 150, 350)
                guard stay.location.distance(from: lastLoc) <= maxDist else { return false }
            }
            return true
        }
        return matching.min { lhs, rhs in
            abs(lhs.arrival.timeIntervalSince(endDate)) < abs(rhs.arrival.timeIntervalSince(endDate))
        }
    }

    private var mapEndpointStays: [Stay] {
        var result: [Stay] = []
        if let dep = departureStay { result.append(dep) }
        if let arr = arrivalStay, !result.contains(where: { $0.id == arr.id }) { result.append(arr) }
        return result
    }

    private var departurePlaceName: String {
        departureStay?.displayName ?? "出发"
    }

    private var arrivalPlaceName: String {
        arrivalStay?.displayName ?? "到达"
    }

    private var isCrossDay: Bool {
        !Calendar.current.isDate(startDate, inSameDayAs: endDate)
    }

    private func formattedEndpointTime(_ date: Date) -> String {
        guard isCrossDay else { return Formatters.timeHM(date) }
        return Formatters.string(date, format: "M月d日 HH:mm")
    }

    private static func cnDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f公里", meters / 1000)
        }
        return "\(Int(meters.rounded()))米"
    }

    private static func cnSpeed(_ metersPerSecond: Double) -> String {
        String(format: "%.1f公里/时", max(0, metersPerSecond) * 3.6)
    }

    private static func cnDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int(seconds / 60))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return hours > 0 ? "\(days)天 \(hours)小时" : "\(days)天"
        } else if hours > 0 {
            return minutes > 0 ? "\(hours)小时\(minutes)分" : "\(hours)小时"
        }
        return "\(minutes)分钟"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 1. 圆角路线地图卡片（无轨迹的仅停留交通段不显示空地图）
                    if hasTrack {
                        ZStack(alignment: .topTrailing) {
                            DayRouteMapView( // audit-ignore: 移动详情弹窗切换交通方式预览专用
                                chunks: previewChunks,
                                pendingPoints: [],
                                stays: mapEndpointStays,
                                currentLocation: nil,
                                showsCompass: false
                            )
                            .id(selectedMode.rawValue)
                            .frame(height: 245)
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                            Button {
                                Haptics.selection()
                                showMoveFullScreen = true
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                    .frame(width: 38, height: 38)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("全屏查看地图")
                            .padding(12)
                        }
                    }

                    // 2. 起止地点时间轴卡片
                    HStack(alignment: .top, spacing: 12) {
                        VStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 8, height: 8)
                                .padding(.top, 6)
                            Rectangle()
                                .fill(Color(.separator))
                                .frame(width: 1.5, height: 28)
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(departurePlaceName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                Text(formattedEndpointTime(startDate))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(arrivalPlaceName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                Text(formattedEndpointTime(endDate))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    // 3. 数据卡片
                    VStack(alignment: .leading, spacing: 8) {
                        Text("数据")
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)

                        VStack(spacing: 0) {
                            if hasTrack {
                                metricRow("距离", Self.cnDistance(totalDistance))
                                Divider().padding(.leading, 16)
                            }
                            metricRow("用时", Self.cnDuration(totalDuration))
                            if hasTrack {
                                Divider().padding(.leading, 16)
                                metricRow("平均速度", Self.cnSpeed(averageSpeed))
                                Divider().padding(.leading, 16)
                                metricRow("最高速度", Self.cnSpeed(maxSpeed))
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    // 4. 出行方式卡片（带图标跳转二级页）
                    VStack(alignment: .leading, spacing: 6) {
                        // 用普通按钮 + navigationDestination 代替 NavigationLink：
                        // 实测 NavigationLink 那一行的命中区域和视觉位置对不上（要往下偏才点得到），
                        // 普通按钮配合显式 contentShape 可以保证整行都是命中区域。
                        Button {
                            Haptics.selection()
                            showModePicker = true
                        } label: {
                            HStack(spacing: 10) {
                                Text("出行方式")
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: selectedMode.symbol)
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.blue)
                                Text(selectedMode.title)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(Color(.tertiaryLabel))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())

                        Text("如果识别错了，可以在这里改正。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)
                    }

                    // 4.5 沿途拍的照片
                    if !movePhotos.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("沿途拍的照片 \(movePhotos.count)")
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.secondary)
                                .padding(.leading, 12)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 10) {
                                    ForEach(Array(movePhotos.enumerated()), id: \.element.id) { idx, item in
                                        Image(uiImage: item.thumbnail)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 82, height: 82)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            .onTapGesture {
                                                PhotoLightboxPresenter.present(items: movePhotos, startIndex: idx)
                                            }
                                    }
                                }
                                .padding(14)
                            }
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                    }

                    // 5. 删除这段轨迹卡片
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            showDeleteConfirm = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "trash")
                                    .font(.body)
                                    .foregroundColor(.red)
                                Text("删除这组轨迹")
                                    .font(.body)
                                    .foregroundColor(.red)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Text("适合删除 GPS 漂移产生的乱线。停留记录不受影响。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .task(id: "\(chunks.map(\.id.uuidString).joined())|\(store.chunksRevision)|\(StintPhotoFetcher.staysKey(store.stays(on: startDate)))") {
                let live = liveChunks(in: store.chunks)
                guard !live.isEmpty else {
                    guard !Task.isCancelled else { return }
                    movePhotos = []
                    return
                }
                let liveStart = live.map(\.startDate).min() ?? startDate
                let liveEnd = live.map(\.endDate).max() ?? liveStart
                let liveDistance = live.reduce(0) { $0 + $1.distance }
                let dayStays = store.stays(on: liveStart)
                // 带轨迹点：照片要离这段轨迹足够近才算沿途拍的，避免挂到同一时间的另一段行程上
                let selfSpan = StintPhotoFetcher.MoveSpan(
                    id: "self",
                    start: liveStart,
                    end: liveEnd,
                    distance: liveDistance,
                    points: live.flatMap(\.points)
                )
                let items = await StintPhotoFetcher.shared.movePhotoItems(
                    from: liveStart,
                    to: liveEnd,
                    title: selectedMode.title,
                    excluding: dayStays,
                    moveID: "self",
                    among: [selfSpan]
                )
                guard !Task.isCancelled else { return }
                movePhotos = items
            }
            .navigationTitle(hasTrack ? "\(selectedMode.title) · \(Self.cnDistance(totalDistance))" : "\(selectedMode.title) · \(Self.cnDuration(totalDuration))")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showModePicker) {
                MovementModePickerView(selectedMode: $selectedMode)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        let targetChunks = chunks
                        let targetMode = selectedMode
                        let changed = targetMode != (targetChunks.first?.mode ?? targetMode)
                        if changed {
                            Haptics.success()
                        } else {
                            Haptics.selection()
                        }
                        dismiss()
                        if changed {
                            PresentationScheduler.afterDismiss {
                                for chunk in targetChunks {
                                    store.updateChunkMode(id: chunk.id, mode: targetMode)
                                }
                            }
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
            .confirmationDialog("确定删除这组轨迹吗？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    let targetChunks = chunks
                    Haptics.success()
                    PresentationScheduler.afterDismiss {
                        dismiss()
                        PresentationScheduler.afterDismiss {
                            for chunk in targetChunks {
                                store.deleteChunk(id: chunk.id)
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
        .presentationDragIndicator(.visible)
        .fullScreenCover(isPresented: $showMoveFullScreen) {
            // 传预览副本（未确认的交通方式），因此必须只读：全屏的「撤销」会把快照整段写回数据库。
            FullScreenDayMapView(
                date: startDate,
                chunks: previewChunks,
                stays: mapEndpointStays,
                pendingPoints: [],
                currentLocation: nil,
                allowsEditing: false,
                onClose: { showMoveFullScreen = false }
            )
            .environmentObject(store)
            .environmentObject(engine)
        }
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.body)
                .foregroundColor(.primary)
            Spacer()
            Text(value)
                .font(.body.monospacedDigit())
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

private struct MovementModePickerView: View {
    @Binding var selectedMode: MovementMode
    @Environment(\.dismiss) private var dismiss

    private static let selectableModes: [MovementMode] = [
        .walking, .running, .cycling, .automotive, .subway, .train, .flying
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(Self.selectableModes.enumerated()), id: \.element) { idx, mode in
                    Button {
                        Haptics.selection()
                        selectedMode = mode
                        dismiss()
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: mode.symbol)
                                .font(.title3)
                                .foregroundColor(.blue)
                                .frame(width: 28, alignment: .center)
                            Text(mode.title)
                                .font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                            if selectedMode == mode {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.blue)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        // 整行都可点：显式给满宽和最小高度，并让按钮本身的命中区域也是整行，
                        // 避免出现"要点到下一行边缘才生效"的命中偏移
                        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())

                    if idx < Self.selectableModes.count - 1 {
                        Divider().padding(.leading, 58)
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.top, 16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("出行方式")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Custom Calendar Sheet with Frosted Glass, Fixed 6-Row Layout, Swipe & Native Wheel

private struct TodayCalendarSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss
    @Binding var selectedDate: Date

    @State private var displayedMonth: Date
    @State private var showingMonthYearPicker = false
    /// 月份翻页用原生分页：中间页永远是当前月，左右两页是上/下月，滑到头就整体平移一格
    @State private var page: MonthPage = .current

    private enum MonthPage: Int, Hashable {
        case previous, current, next
    }

    private let cal = Calendar.current
    private let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    init(selectedDate: Binding<Date>) {
        _selectedDate = selectedDate
        let start = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: selectedDate.wrappedValue)) ?? selectedDate.wrappedValue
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

    /// 已经是最新月时返回 nil，右侧页直接复用当前月（滑过去也看不出变化）
    private var nextMonth: Date? {
        guard let next = cal.date(byAdding: .month, value: 1, to: displayedMonth), next <= currentMonthStart else { return nil }
        return next
    }

    private var monthTitle: String {
        Formatters.string(displayedMonth, format: "yyyy年M月")
    }

    /// 固定补齐 42 格（6 行 × 7 列），确保不同天数的月份高度完全一致，年月标题永不上下跳动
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

    private func monthDayDots(for month: Date) -> [Date: [Color]] {
        guard let monthEnd = cal.date(byAdding: .month, value: 1, to: month) else { return [:] }
        var stayCatsByDay: [Date: [(key: String, color: Color)]] = [:]

        for stay in store.stays {
            let dep = stay.departure ?? Date()
            guard dep >= month && stay.arrival < monthEnd else { continue }
            let clampedStart = max(cal.startOfDay(for: stay.arrival), month)
            let clampedEnd = min(cal.startOfDay(for: dep), cal.date(byAdding: .day, value: -1, to: monthEnd) ?? month)
            var day = clampedStart
            let key = stay.isLandmark ? "landmark" : "cat_\(stay.categoryRaw ?? "other")"
            let color = stay.categoryDisplayTint
            while day <= clampedEnd {
                var list = stayCatsByDay[day, default: []]
                if !list.contains(where: { $0.key == key }) {
                    list.append((key, color))
                    stayCatsByDay[day] = list
                }
                guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }

        for chunk in store.chunks {
            guard chunk.endDate >= month && chunk.startDate < monthEnd else { continue }
            let day = cal.startOfDay(for: chunk.startDate)
            guard day >= month && day < monthEnd else { continue }
            if stayCatsByDay[day] == nil {
                var list = stayCatsByDay[day, default: []]
                let key = "move_\(chunk.mode.rawValue)"
                if !list.contains(where: { $0.key == key }) {
                    list.append((key, chunk.mode.color))
                    stayCatsByDay[day] = list
                }
            }
        }

        return stayCatsByDay.mapValues { $0.map(\.color) }
    }

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)

        VStack(spacing: 10) {
            ZStack {
                Text("选择日期")
                    .font(.headline)
                    .foregroundColor(.primary)
                HStack {
                    Button("今天") {
                        Haptics.selection()
                        selectedDate = Date()
                        dismiss()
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
                        .padding(.horizontal, 10)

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
                        .frame(height: 284)
                        .onChange(of: page) { newValue in
                            guard newValue != .current else { return }
                            let target = newValue == .next ? nextMonth : previousMonth
                            // 滑到上/下月后把中间页内容换成那一月，再无动画跳回中间页：画面完全一致，可以无限翻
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
            .frame(height: 308, alignment: .top)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            Rectangle()
                .fill(.thinMaterial)
                .ignoresSafeArea()
            FrostedSheetBackdrop().allowsHitTesting(false)
        }
        .presentationDetents([.height(426)])
        .presentationDragIndicator(.visible)
    }

    private func monthGrid(for month: Date) -> some View {
        let dotsMap = monthDayDots(for: month)
        let todayStart = cal.startOfDay(for: Date())
        let selectedStart = cal.startOfDay(for: selectedDate)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(daysInGrid(for: month).enumerated()), id: \.offset) { _, day in
                if let day {
                    let dayStart = cal.startOfDay(for: day)
                    let isFuture = dayStart > todayStart
                    let isSelected = dayStart == selectedStart
                    let isTodayCell = dayStart == todayStart
                    let colors = isFuture ? [] : (dotsMap[dayStart] ?? [])

                    Button {
                        Haptics.selection()
                        selectedDate = day
                        dismiss()
                    } label: {
                        VStack(spacing: 2) {
                            ZStack {
                                if isSelected {
                                    Circle()
                                        .fill(Color.accentColor.opacity(0.18))
                                        .frame(width: 32, height: 32)
                                }
                                Text("\(cal.component(.day, from: day))")
                                    .font(.system(size: 17, weight: isSelected ? .semibold : .regular, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(
                                        isFuture ? Color(.quaternaryLabel) :
                                        (isSelected || isTodayCell ? .accentColor : .primary)
                                    )
                            }
                            .frame(height: 32)

                            dayDotsRow(colors: colors)
                                .frame(height: 10)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isFuture)
                } else {
                    Color.clear.frame(height: 44)
                }
            }
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private func dayDotsRow(colors: [Color]) -> some View {
        if colors.isEmpty {
            Color.clear
        } else if colors.count <= 4 {
            HStack(spacing: 2.5) {
                ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                    Circle()
                        .fill(color)
                        .frame(width: 5.5, height: 5.5)
                }
            }
        } else {
            HStack(spacing: 2) {
                ForEach(Array(colors.prefix(3).enumerated()), id: \.offset) { _, color in
                    Circle()
                        .fill(color)
                        .frame(width: 5.5, height: 5.5)
                }
                Text("+" + "\(colors.count - 3)")
                    .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
                    .fixedSize()
            }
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

// MARK: - Manual Stay Merge Sheet (Rond-style)

private struct MergeStaysSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let stays: [Stay]
    let onMerged: (Stay, Set<UUID>) -> Void

    @State private var selectedPlaceStayID: UUID
    @State private var selectedCategoryRaw: String?
    @State private var selectedIsLandmark: Bool

    private var orderedStays: [Stay] {
        stays.sorted { $0.arrival < $1.arrival }
    }

    private var distinctPlaceOptions: [Stay] {
        var seen = Set<String>()
        var result: [Stay] = []
        for stay in orderedStays {
            let key = stay.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if seen.insert(key).inserted {
                result.append(stay)
            }
        }
        return result
    }

    private struct CategoryChoice: Identifiable, Hashable {
        let id: String
        let rawValue: String?
        let isLandmark: Bool
        let title: String
        let category: PlaceCategory
    }

    private var distinctCategoryOptions: [CategoryChoice] {
        var seen = Set<String>()
        var result: [CategoryChoice] = []
        for stay in orderedStays {
            let key = stay.isLandmark ? "__landmark__" : (stay.categoryRaw ?? "__other__")
            if seen.insert(key).inserted {
                result.append(CategoryChoice(
                    id: key,
                    rawValue: stay.categoryRaw,
                    isLandmark: stay.isLandmark,
                    title: stay.categoryDisplayTitle,
                    category: stay.category
                ))
            }
        }
        return result
    }

    init(stays: [Stay], onMerged: @escaping (Stay, Set<UUID>) -> Void) {
        let sorted = stays.sorted { $0.arrival < $1.arrival }
        self.stays = sorted
        self.onMerged = onMerged
        // 默认优先选中停留时长最长的那条作为地点与类型参考
        let primary = sorted.max(by: { $0.duration < $1.duration }) ?? sorted.first
        _selectedPlaceStayID = State(initialValue: primary?.id ?? UUID())
        _selectedCategoryRaw = State(initialValue: primary?.categoryRaw)
        _selectedIsLandmark = State(initialValue: primary?.isLandmark ?? false)
    }

    private var mergedArrival: Date {
        orderedStays.map(\.arrival).min() ?? Date()
    }

    private var mergedDeparture: Date? {
        if orderedStays.contains(where: { $0.departure == nil }) { return nil }
        return orderedStays.compactMap(\.departure).max()
    }

    private var mergedDuration: TimeInterval {
        max(0, (mergedDeparture ?? Date()).timeIntervalSince(mergedArrival))
    }

    private var selectedPlaceStay: Stay? {
        orderedStays.first(where: { $0.id == selectedPlaceStayID }) ?? orderedStays.first
    }

    private var previewTint: Color {
        selectedIsLandmark
            ? PlaceCategory.displayTint(forRawValue: "sight")
            : PlaceCategory.displayTint(forRawValue: selectedCategoryRaw)
    }

    private var previewCategoryTitle: String {
        selectedIsLandmark
            ? PlaceCategory.displayTitle(forRawValue: "sight")
            : PlaceCategory.displayTitle(forRawValue: selectedCategoryRaw)
    }

    private func timeRangeText(arrival: Date, departure: Date?) -> String {
        let start = Formatters.timeHM(arrival)
        let end = departure.map(Formatters.timeHM) ?? "现在"
        return "\(start) – \(end)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. 待合并列表
                    VStack(alignment: .leading, spacing: 8) {
                        Text("待合并 (\(orderedStays.count))")
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)

                        VStack(spacing: 0) {
                            ForEach(Array(orderedStays.enumerated()), id: \.element.id) { idx, stay in
                                HStack(spacing: 12) {
                                    PlaceIcon(
                                        category: stay.category,
                                        categoryRaw: stay.categoryRaw,
                                        isLandmark: stay.isLandmark,
                                        size: 28
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(stay.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(timeRangeText(arrival: stay.arrival, departure: stay.departure))
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                    Text(Formatters.duration(stay.duration))
                                        .font(.caption.weight(.medium).monospacedDigit())
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color(.tertiarySystemFill), in: Capsule())
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)

                                if idx < orderedStays.count - 1 {
                                    Divider().padding(.leading, 54)
                                }
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    // 2. 合并预览
                    VStack(alignment: .leading, spacing: 8) {
                        Text("合并预览")
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)

                        HStack(spacing: 12) {
                            PlaceIcon(
                                category: PlaceCategory(rawValue: selectedCategoryRaw),
                                categoryRaw: selectedCategoryRaw,
                                isLandmark: selectedIsLandmark,
                                size: 32
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(selectedPlaceStay?.displayName ?? "未知地点")
                                    .font(.headline)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(previewCategoryTitle)
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(previewTint)
                                    Text("·")
                                        .foregroundColor(.secondary)
                                    Text(timeRangeText(arrival: mergedArrival, departure: mergedDeparture))
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(Formatters.duration(mergedDuration))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundColor(previewTint)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(previewTint.opacity(0.14), in: Capsule())
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(previewTint.opacity(0.32), lineWidth: 1)
                        )
                    }

                    // 3. 选择地点
                    VStack(alignment: .leading, spacing: 8) {
                        Text("选择地点")
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)

                        VStack(spacing: 0) {
                            ForEach(Array(distinctPlaceOptions.enumerated()), id: \.element.id) { idx, option in
                                let isPicked = (selectedPlaceStayID == option.id)
                                Button {
                                    Haptics.selection()
                                    selectedPlaceStayID = option.id
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                            .font(.body)
                                            .foregroundColor(isPicked ? .accentColor : Color(.tertiaryLabel))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(option.displayName)
                                                .font(.body)
                                                .foregroundColor(.primary)
                                                .lineLimit(1)
                                            if let sub = option.street ?? option.subtitle {
                                                Text(sub)
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if idx < distinctPlaceOptions.count - 1 {
                                    Divider().padding(.leading, 44)
                                }
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    // 4. 选择活动 / 地点类型
                    VStack(alignment: .leading, spacing: 8) {
                        Text("选择活动")
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)

                        VStack(spacing: 0) {
                            ForEach(Array(distinctCategoryOptions.enumerated()), id: \.element.id) { idx, choice in
                                let isPicked = (selectedIsLandmark == choice.isLandmark && selectedCategoryRaw == choice.rawValue)
                                Button {
                                    Haptics.selection()
                                    selectedCategoryRaw = choice.rawValue
                                    selectedIsLandmark = choice.isLandmark
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                            .font(.body)
                                            .foregroundColor(isPicked ? .accentColor : Color(.tertiaryLabel))
                                        PlaceIcon(
                                            category: choice.category,
                                            categoryRaw: choice.rawValue,
                                            isLandmark: choice.isLandmark,
                                            size: 24
                                        )
                                        Text(choice.title)
                                            .font(.body)
                                            .foregroundColor(.primary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Divider().padding(.leading, 44)
                            }

                            Menu {
                                ForEach(PlaceCategoryGroup.allCases) { group in
                                    Menu(group.title) {
                                        ForEach(group.options) { opt in
                                            Button {
                                                Haptics.selection()
                                                selectedCategoryRaw = opt.id
                                                selectedIsLandmark = (opt.id == "sight" || opt.id == "MKPOICategoryLandmark")
                                            } label: {
                                                Label(opt.title, systemImage: opt.symbol)
                                            }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.body)
                                        .foregroundColor(.accentColor)
                                    Text("选择其他类型…")
                                        .font(.body)
                                        .foregroundColor(.accentColor)
                                    Spacer()
                                    Text(previewCategoryTitle)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("合并到访记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("合并") {
                        let ids = Set(orderedStays.map(\.id))
                        let preferredStayID = selectedPlaceStayID
                        let preferredCat = selectedCategoryRaw
                        let preferredLandmark = selectedIsLandmark
                        let callback = onMerged
                        Haptics.success()
                        dismiss()
                        PresentationScheduler.afterDismiss {
                            if let result = store.mergeStays(
                                ids: ids,
                                preferredPlaceStayID: preferredStayID,
                                preferredCategoryRaw: preferredCat,
                                preferredIsLandmark: preferredLandmark
                            ) {
                                callback(result.merged, result.removedIDs)
                            }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(orderedStays.count < 2)
                }
            }
        }
        .presentationDragIndicator(.visible)
    }
}

#if DEBUG
/// 仅 Xcode Debug 调试包可见的快捷定位模拟器栏（直接放在地图下方与全屏地图底部，实时观察地图变化）
struct DebugLocationSimulatorBar: View {
    @EnvironmentObject private var engine: LocationEngine
    var isFloating: Bool = false
    var onOpenJoystickMap: (() -> Void)? = nil

    @State private var showingGPXImporter = false
    @State private var selectedReplaySpeed: LocationEngine.DebugGPXReplaySpeed = .turbo60x

    private static let gpxContentTypes: [UTType] = {
        var types: [UTType] = [.xml, .data]
        if let gpx = UTType(filenameExtension: "gpx") {
            types.insert(gpx, at: 0)
        }
        return types
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "ladybug.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.orange)
                Text("DEBUG 模拟")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.secondary)
                if let status = engine.debugSimStatus {
                    Text(status)
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if engine.debugSimStatus != nil {
                    Button("停止") {
                        Haptics.light()
                        engine.debugStopSimulation()
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.red)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    simButton(engine.debugJoystickActive ? "摇杆进行中" : "虚拟摇杆", symbol: "gamecontroller.fill", tint: .red) {
                        Haptics.medium()
                        if !engine.debugJoystickActive {
                            engine.debugStartJoystick()
                        }
                        onOpenJoystickMap?()
                    }
                    Menu {
                        Button {
                            selectedReplaySpeed = .turbo60x
                            showingGPXImporter = true
                        } label: {
                            Label("60x 倍速回放（边看光标动画）", systemImage: "hare.fill")
                        }
                        Button {
                            selectedReplaySpeed = .instant
                            showingGPXImporter = true
                        } label: {
                            Label("极速回放（几秒跑完一整天）", systemImage: "bolt.fill")
                        }
                        Button {
                            selectedReplaySpeed = .fast10x
                            showingGPXImporter = true
                        } label: {
                            Label("10x 慢速观察", systemImage: "tortoise.fill")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.badge.gearshape.fill")
                                .font(.caption2.weight(.semibold))
                            Text("GPX回放")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundColor(.teal)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.teal.opacity(0.14), in: Capsule())
                    }
                    simButton("走走停停", symbol: "figure.walk.motion", tint: .green) {
                        Haptics.medium()
                        engine.debugStartStopAndGoSimulation()
                    }
                    simButton("220m飞点", symbol: "bolt.horizontal.fill", tint: .orange) {
                        Haptics.light()
                        engine.debugInjectGPSDrift(distanceMeters: 220, accuracy: 12)
                    }
                    simButton("160m漂移", symbol: "antenna.radiowaves.left.and.right", tint: .purple) {
                        Haptics.light()
                        engine.debugInjectGPSDrift(distanceMeters: 160, accuracy: 160)
                    }
                    simButton("乱序旧点", symbol: "clock.arrow.2.circlepath", tint: .blue) {
                        Haptics.light()
                        engine.debugInjectOutOfOrderPoint()
                    }
                    simButton("围栏漂移", symbol: "circle.dashed", tint: .indigo) {
                        Haptics.light()
                        engine.debugSimulateRuleFenceDrift()
                    }
                }
            }
        }
        .fileImporter(isPresented: $showingGPXImporter, allowedContentTypes: Self.gpxContentTypes) { result in
            if case .success(let url) = result {
                Haptics.medium()
                engine.debugReplayGPX(from: url, speed: selectedReplaySpeed)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            isFloating
                ? AnyShapeStyle(.ultraThinMaterial)
                : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 0.8)
        )
        .shadow(color: isFloating ? Color.black.opacity(0.14) : .clear, radius: 8, y: 3)
    }

    private func simButton(_ title: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .foregroundColor(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 仅 Xcode Debug 调试包可见的实时耗电与定位诊断概览卡片（直接展示关键指标，点击进详情页）
struct DebugDiagnosticsCard: View {
    @EnvironmentObject private var engine: LocationEngine
    var isActive: Bool = true

    private static let eventTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        if isActive {
            TimelineView(.periodic(from: .now, by: 3)) { _ in
                cardContent(snap: engine.liveDiagnosticsPreview())
            }
        } else {
            // 切到其他 Tab 时暂停周期刷新，彻底消除后台 Tab 每 2 秒唤醒重绘
            cardContent(snap: engine.liveDiagnosticsPreview())
        }
    }

    private func cardContent(snap: LocationDiagnostics) -> some View {
            NavigationLink {
                LocationDiagnosticsView()
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.batteryblock.fill")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.green)
                        Text("耗电诊断")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.primary)
                        Spacer(minLength: 4)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 6, height: 6)
                            Text(statusTitle)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(statusColor)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(Color(.tertiaryLabel))
                    }

                    HStack(spacing: 0) {
                        miniMetric(title: "GPS 累计", value: shortDuration(snap.gpsActiveSeconds), tint: snap.gpsActiveSeconds > 0 ? .orange : .primary)
                        Divider().frame(height: 24)
                        miniMetric(title: "休眠累计", value: shortDuration(snap.settledSeconds), tint: .green)
                        Divider().frame(height: 24)
                        miniMetric(title: "回调/存点", value: "\(snap.totalLocationCallbacks)/\(snap.totalSavedPoints)", tint: .blue)
                        Divider().frame(height: 24)
                        miniMetric(title: "围栏/唤醒", value: "\(engine.activeFenceCount)/\(snap.fenceExitCount)", tint: .indigo)
                    }

                    HStack(spacing: 6) {
                        Text("精度 \(engine.currentAccuracyLabel) · 过滤 \(engine.currentDistanceFilterLabel)")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("暂停 \(snap.systemPauseCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                    }

                    if let latest = snap.recentEvents.first {
                        HStack(spacing: 5) {
                            Text(Self.eventTimeFormatter.string(from: latest.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(Color(.tertiaryLabel))
                            Text("[\(latest.kind)]")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.orange)
                            Text(latest.detail)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.green.opacity(0.22), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
    }

    private var statusTitle: String {
        if engine.isLockedByShortcut { return "已锁定(0耗电)" }
        if engine.isChargingLockedNow { return "充电锁定中" }
        if engine.isUpdatingGPS { return "GPS 运行中" }
        if engine.isShortRangePatrol { return "短距巡检中" }
        if engine.isSettled { return "围栏休眠中" }
        return "低功耗"
    }

    private var statusColor: Color {
        if engine.isLockedByShortcut { return .indigo }
        if engine.isChargingLockedNow { return .orange }
        if engine.isUpdatingGPS { return .orange }
        if engine.isShortRangePatrol { return .teal }
        if engine.isSettled { return .green }
        return .secondary
    }

    private func miniMetric(title: String, value: String, tint: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundColor(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func shortDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        let mins = total / 60
        if mins < 60 { return "\(mins)m" }
        let hrs = mins / 60
        let rem = mins % 60
        return rem == 0 ? "\(hrs)h" : "\(hrs)h\(rem)m"
    }
}
#endif


