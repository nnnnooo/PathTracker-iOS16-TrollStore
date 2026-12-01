import SwiftUI
import CoreLocation
import CoreMotion

struct TodayView: View {
    @Binding var showingSettings: Bool
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @EnvironmentObject private var tagger: PlaceTagger

    @AppStorage("wt16.timeline.newestFirst") private var newestFirst = true
    @AppStorage("wt16.reunion.dismissedKey") private var dismissedReunionKey = ""
    /// 「那年今日」总开关（关闭入口统一放在设置页）
    @AppStorage("wt16.onThisDay.enabled") private var showOnThisDay = true
    /// 「那年今日」折叠状态（使用 @State 保证展开/收起事务内丝滑动画，同时持久化到 UserDefaults）
    @State private var onThisDayCollapsed: Bool = UserDefaults.standard.bool(forKey: "wt16.onThisDay.collapsed")
    private enum ActiveSheet: Identifiable {
        case datePicker
        case newRecording
        case stay(Stay)
        case move([TrackChunk])

        var id: String {
            switch self {
            case .datePicker: return "datePicker"
            case .newRecording: return "newRecording"
            case .stay(let s): return "stay-\(s.id.uuidString)"
            case .move(let cs):
                let firstID = cs.first?.id.uuidString ?? "empty"
                return "move-\(firstID)-\(cs.count)"
            }
        }
    }

    @State private var selectedDate = Date()
    @State private var activeSheet: ActiveSheet?
    @State private var showFullScreenMap = false
    @State private var dayShareCardURL: URL?
    @State private var daySteps: Int?
    @State private var dayGPXShareItem: GPXShareItem?
    @State private var showNoTrackAlert = false
    /// 点击顶部状态胶囊展开详细状态说明（递增触发计数，保证每次点击必弹）
    @State private var statusPopoverTrigger = 0
    /// 点击小屏地图右上角定位按钮时递增（用于休眠态单次飞回）
    @State private var mapCenterUserToken = 0
    /// 苹果地图同款蓝点跟随开关（拖动地图自动解除）
    @State private var isFollowingUser = false

    private var isToday: Bool { Calendar.current.isDateInToday(selectedDate) }
    private var todayKey: String { LocationDiagnostics.currentDayKey() }
    private var dayChunks: [TrackChunk] { store.chunks(on: selectedDate) }
    private var dayStays: [Stay] { store.stays(on: selectedDate) }
    private var onThisDayMemories: [MemoriesEngine.OnThisDayMemory] {
        MemoriesEngine.onThisDay(date: selectedDate, stays: store.stays)
    }
    private var reunionMoment: MemoriesEngine.ReunionMoment? {
        isToday ? MemoriesEngine.reunion(todayStays: dayStays, allStays: store.stays) : nil
    }
    private var dayDistance: Double {
        let saved = dayChunks.reduce(0) { $0 + $1.distance }
        let live = isToday ? TrackPoint.distance(of: engine.pendingPoints) : 0
        return saved + live
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if isToday {
                        trackingStatusCard
                        if let reunion = reunionMoment, dismissedReunionKey != todayKey {
                            reunionCard(reunion)
                        }
                        if showOnThisDay, !onThisDayMemories.isEmpty {
                            onThisDaySection
                        }
                    }

                    mapCard
                    metricsBar
                    timelineSection

                    if !dayChunks.isEmpty || !dayStays.isEmpty {
                        shareDaySection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, isToday ? 24 : 76)
            }
            .scrollIndicators(.hidden)
            .background(Color(.systemGroupedBackground))
            .simultaneousGesture(
                DragGesture(minimumDistance: 35)
                    .onEnded { value in
                        let dx = value.translation.width, dy = value.translation.height
                        guard abs(dx) > 90, abs(dx) > abs(dy) * 2 else { return }
                        shift(by: dx > 0 ? -1 : 1)
                    }
            )
            .overlay(alignment: .bottom) {
                if !isToday {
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
                    HStack(spacing: 14) {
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
                    HStack(spacing: 12) {
                        if engine.activeTrip == nil {
                            Button {
                                activeSheet = .newRecording
                            } label: {
                                Image(systemName: "record.circle")
                                    .foregroundColor(.orange)
                            }
                        }
                        Button {
                            activeSheet = .datePicker
                        } label: {
                            Image(systemName: "calendar")
                        }
                        ProfileToolbarButton(showingSettings: $showingSettings)
                    }
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .datePicker:
                    TodayCalendarSheet(selectedDate: $selectedDate)
                case .newRecording:
                    NewRecordingSheet()
                case .stay(let stay):
                    StayDetailSheet(stay: stay)
                case .move(let chunks):
                    MoveDetailSheet(chunks: chunks)
                }
            }
            .sheet(item: $dayGPXShareItem) { item in
                GPXActivityShareSheet(items: [item.url])
            }
            .alert("当天暂无可导出的地面实测轨迹", isPresented: $showNoTrackAlert) {
                Button("好的", role: .cancel) {}
            } message: {
                Text("地铁段与断档补出来的直线段已自动排除，只导出真实贴地的轨迹与飞行轨迹。")
            }
            .fullScreenCover(isPresented: $showFullScreenMap) {
                FullScreenDayMapView(
                    date: selectedDate,
                    chunks: dayChunks,
                    stays: dayStays,
                    pendingPoints: isToday ? engine.pendingPoints : [],
                    currentLocation: isToday ? engine.currentLocation : nil,
                    onClose: { showFullScreenMap = false }
                )
                .environmentObject(store)
            }
            .onChange(of: selectedDate) { _ in
                dayShareCardURL = nil
                dayGPXShareItem = nil
                if case .move = activeSheet { activeSheet = nil }
                if case .stay = activeSheet { activeSheet = nil }
            }
            .task(id: Calendar.current.startOfDay(for: selectedDate)) {
                await loadSteps(for: selectedDate)
            }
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
        let pedometer = CMPedometer()
        let steps: Int? = await withCheckedContinuation { cont in
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                cont.resume(returning: data?.numberOfSteps.intValue)
            }
        }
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
                .controlSize(.small)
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
                            Image(systemName: "moon.zzz.fill")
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

                GPSSignalBadge(location: engine.currentLocation)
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
                        .frame(width: 30, height: 30)
                }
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
        if engine.precision == .battery {
            return TrackingStatusPresentation(
                shortTitle: "省电待机",
                fullTitle: "省电模式 · 待机守候",
                detail: "不常驻连续 GPS，仅靠系统到访、活跃地点围栏与显著位置变化低功耗记录。",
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
        let settleMins = engine.precision == .precise ? 8 : 4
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

    private var mapCard: some View {
        ZStack(alignment: .bottomLeading) {
            DayRouteMapView(
                chunks: dayChunks,
                pendingPoints: isToday ? engine.pendingPoints : [],
                stays: dayStays,
                currentLocation: isToday ? engine.currentLocation : nil,
                isSleeping: isToday && engine.isSleeping,
                sleepingStayID: isToday ? engine.openStay?.id : nil,
                isFollowingUser: $isFollowingUser,
                centerOnUserToken: mapCenterUserToken
            )
            .id(Calendar.current.startOfDay(for: selectedDate))

            if dayChunks.isEmpty && dayStays.isEmpty && (!isToday || engine.pendingPoints.isEmpty) {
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
                HStack {
                    Button {
                        showFullScreenMap = true
                    } label: {
                        Label("查看地图", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 8)

                    if isToday && engine.isSleeping {
                        Label(engine.isShortRangePatrol ? "短距巡检" : (engine.isSettled ? "围栏休眠中" : "省电待机"), systemImage: engine.isShortRangePatrol ? "dot.radiowaves.left.and.right" : "moon.zzz.fill")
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

            if isToday && (engine.currentLocation != nil || engine.openStay != nil || !engine.pendingPoints.isEmpty) {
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

    private enum TimelineEntry: Identifiable {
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

    private static func isEarlier(_ lhs: TimelineEntry, _ rhs: TimelineEntry) -> Bool {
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

    private var timelineEntries: [TimelineEntry] {
        let sorted = (dayStays.map { TimelineEntry.stay($0) } + dayChunks.map { TimelineEntry.move([$0]) })
            .sorted(by: Self.isEarlier)
        var merged: [TimelineEntry] = []
        for entry in sorted {
            if case .move(let chunks) = entry,
               let last = merged.last,
               case .move(let previous) = last,
               let previousMode = previous.first?.mode,
               let currentMode = chunks.first?.mode,
               previousMode == currentMode,
               let prevEnd = previous.last?.endDate,
               let currStart = chunks.first?.startDate,
               currStart.timeIntervalSince(prevEnd) >= -60,
               currStart.timeIntervalSince(prevEnd) <= 15 * 60 {
                merged[merged.count - 1] = .move(previous + chunks)
            } else {
                merged.append(entry)
            }
        }
        return newestFirst ? Array(merged.reversed()) : merged
    }

    private var timelineSection: some View {
        let entries = timelineEntries
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("时间线").font(.title3.bold())
                Spacer()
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
                            TimelineStayRow(
                                stay: stay,
                                dayStays: dayStays,
                                showsCity: stay.city != prevStay?.city,
                                day: selectedDate,
                                isFirst: isFirst,
                                isLast: isLast,
                                isPrivate: store.isCoordinatePrivate(stay.coordinate),
                                nextIsMove: nextIsMove
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { activeSheet = .stay(stay) }
                        case .move(let chunks):
                            let prevIsMove = index > 0 && entries[index - 1].isMove
                            let nextIsMove = index + 1 < entries.count && entries[index + 1].isMove
                            Button { activeSheet = .move(chunks) } label: {
                                TimelineMoveRow(
                                    chunks: chunks,
                                    isFirst: isFirst,
                                    isLast: isLast,
                                    prevIsMove: prevIsMove,
                                    nextIsMove: nextIsMove
                                )
                            }
                            .buttonStyle(PressableStyle())
                        }
                    }
                }
            }
        }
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
                        Text("\(onThisDayMemories.count) 条回忆")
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
                        ForEach(onThisDayMemories) { mem in
                            OnThisDayMemoryCard(memory: mem)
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
            .disabled(dayChunks.isEmpty)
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
            fileName: GPXExporter.dayFileName(selectedDate, prefix: "Waytrace")
        ) else {
            showNoTrackAlert = true
            return
        }
        dayGPXShareItem = GPXShareItem(url: url)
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

private struct TimelineStayRow: View {
    let stay: Stay
    let dayStays: [Stay]
    var showsCity: Bool = true
    let day: Date
    let isFirst: Bool
    let isLast: Bool
    let isPrivate: Bool
    var nextIsMove: Bool = false

    @State private var photos: [PhotoPreviewItem] = []
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    private var isHere: Bool { stay.departure == nil }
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
            // Left margin 24h times: departure (or "现在") in bold primary on top, arrival in gray caption below
            VStack(alignment: .trailing, spacing: 1) {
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
            .monospacedDigit()
            .lineLimit(1)
            .frame(width: TimelineRail.times, alignment: .trailing)
            .padding(.top, 10)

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
                    if stay.isFromPhotos {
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
                        if isHere {
                            HStack(spacing: 5) {
                                PulsingDot(color: tint)
                                Text("现在").font(.caption.weight(.semibold))
                            }
                            .foregroundColor(tint)
                        } else if stay.tagState != .pending {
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
                                        PhotoLightboxPresenter.present(items: photos, startIndex: idx)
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
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(tint.opacity(0.06)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(isHere ? tint.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: isHere ? 1.2 : 0.75)
                    )
                    .shadow(color: .black.opacity(0.045), radius: 5, y: 2)
            )
            .padding(.leading, TimelineRail.beforeCard)
            .padding(.bottom, nextIsMove ? 0 : 10)
        }
        .task(id: stay.id) {
            photos = await StintPhotoFetcher.shared.stayPhotoItems(for: stay, among: dayStays)
        }
    }

    private var meta: Text? {
        if stay.tagState == .pending {
            return Text("正在识别地点…").foregroundColor(.secondary)
        }
        var rest: [String] = []
        if showsCity, let city = stay.city, !city.isEmpty { rest.append(city) }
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
    let chunks: [TrackChunk]
    let isFirst: Bool
    let isLast: Bool
    var prevIsMove: Bool = false
    var nextIsMove: Bool = false

    private var mode: MovementMode { chunks.first?.mode ?? .unknown }
    private var totalDistance: Double { chunks.reduce(0) { $0 + $1.distance } }
    private var totalDuration: TimeInterval { chunks.reduce(0) { $0 + $1.duration } }

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: TimelineRail.times + TimelineRail.afterTimes)
            TimelineRailLine(
                color: mode.color.opacity(0.75),
                width: 3,
                dashed: mode == .subway,
                fadesIn: isFirst,
                fadesOut: isLast
            )
            HStack(spacing: 8) {
                Image(systemName: mode.symbol)
                    .font(.caption.weight(.bold))
                    .foregroundColor(mode.color)
                    .frame(width: 24, height: 24)
                    .background(mode.color.opacity(0.14), in: Circle())
                Text(mode.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.primary)
                    .fixedSize()
                Text("\(Formatters.distance(totalDistance)) · \(Formatters.duration(totalDuration))")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                MiniRouteSketchView(points: chunks.flatMap(\.points), tint: mode.color)
                    .frame(width: 44, height: 30)
            }
            .padding(.leading, TimelineRail.beforeCard + 12)
            .padding(.trailing, 14)
            .padding(.top, prevIsMove ? 3 : 8)
            .padding(.bottom, nextIsMove ? 3 : 8)
        }
        .frame(minHeight: (prevIsMove || nextIsMove) ? 36 : 44)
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

private struct TimelineNowRing: View {
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let wave = (sin(t * (Double.pi / 1.4)) + 1.0) * 0.5
            Circle()
                .fill(color.opacity(0.14 + 0.22 * wave))
                .frame(width: 38, height: 38)
                .scaleEffect(0.92 + 0.34 * wave)
                .blur(radius: 4.0 + 2.5 * wave)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Detail Sheets (Move & Stay)

private struct MoveDetailSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let chunks: [TrackChunk]
    @State private var selectedMode: MovementMode
    @State private var showDeleteConfirm = false
    @State private var mapResetToken = 0

    init(chunks: [TrackChunk]) {
        self.chunks = chunks
        _selectedMode = State(initialValue: chunks.first?.mode ?? .unknown)
    }

    private var orderedChunks: [TrackChunk] {
        chunks.sorted { $0.startDate < $1.startDate }
    }
    private var startDate: Date { orderedChunks.first?.startDate ?? Date() }
    private var endDate: Date { orderedChunks.last?.endDate ?? startDate }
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
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: date)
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
                    // 1. 圆角路线地图卡片 + 右上角复位按钮
                    ZStack(alignment: .topTrailing) {
                        DayRouteMapView(
                            chunks: previewChunks,
                            pendingPoints: [],
                            stays: mapEndpointStays,
                            currentLocation: nil
                        )
                        .id("\(selectedMode.rawValue)-\(mapResetToken)")
                        .frame(height: 245)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                        Button {
                            Haptics.selection()
                            mapResetToken &+= 1
                        } label: {
                            Image(systemName: "location")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                                .frame(width: 38, height: 38)
                                .background(.ultraThinMaterial, in: Circle())
                                .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                        }
                        .padding(12)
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
                            metricRow("距离", Self.cnDistance(totalDistance))
                            Divider().padding(.leading, 16)
                            metricRow("用时", Self.cnDuration(totalDuration))
                            Divider().padding(.leading, 16)
                            metricRow("平均速度", Self.cnSpeed(averageSpeed))
                            Divider().padding(.leading, 16)
                            metricRow("最高速度", Self.cnSpeed(maxSpeed))
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    // 4. 出行方式卡片（带图标跳转二级页）
                    VStack(alignment: .leading, spacing: 6) {
                        NavigationLink {
                            MovementModePickerView(selectedMode: $selectedMode)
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
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Text("如果识别错了，可以在这里改正。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.leading, 12)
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
            .navigationTitle("\(selectedMode.title) · \(Self.cnDistance(totalDistance))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        if selectedMode != (chunks.first?.mode ?? selectedMode) {
                            for chunk in chunks {
                                store.updateChunkMode(id: chunk.id, mode: selectedMode)
                            }
                            Haptics.success()
                        } else {
                            Haptics.selection()
                        }
                        dismiss()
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
                    for chunk in chunks {
                        store.deleteChunk(id: chunk.id)
                    }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
        }
        .presentationDragIndicator(.visible)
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
        .walking, .running, .cycling, .automotive, .subway, .flying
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
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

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

// MARK: - Custom Calendar Sheet with Category Color Dots (+N Overflow)

private struct TodayCalendarSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss
    @Binding var selectedDate: Date

    @State private var displayedMonth: Date
    @State private var showingMonthYearPicker = false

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

    private var monthTitle: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月"
        return f.string(from: displayedMonth)
    }

    private var daysInGrid: [Date?] {
        guard let range = cal.range(of: .day, in: .month, for: displayedMonth),
              let firstDay = cal.date(from: cal.dateComponents([.year, .month], from: displayedMonth)) else {
            return []
        }
        let firstWeekday = cal.component(.weekday, from: firstDay)
        var items: [Date?] = Array(repeating: nil, count: firstWeekday - 1)
        for day in range {
            if let d = cal.date(byAdding: .day, value: day - 1, to: firstDay) {
                items.append(d)
            }
        }
        return items
    }

    private var monthDayDots: [Date: [Color]] {
        guard let monthEnd = cal.date(byAdding: .month, value: 1, to: displayedMonth) else { return [:] }
        var stayCatsByDay: [Date: [(key: String, color: Color)]] = [:]

        for stay in store.stays {
            let dep = stay.departure ?? Date()
            guard dep >= displayedMonth && stay.arrival < monthEnd else { continue }
            let clampedStart = max(cal.startOfDay(for: stay.arrival), displayedMonth)
            let clampedEnd = min(cal.startOfDay(for: dep), cal.date(byAdding: .day, value: -1, to: monthEnd) ?? displayedMonth)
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
            guard chunk.endDate >= displayedMonth && chunk.startDate < monthEnd else { continue }
            let day = cal.startOfDay(for: chunk.startDate)
            guard day >= displayedMonth && day < monthEnd else { continue }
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
        let dotsMap = monthDayDots
        let todayStart = cal.startOfDay(for: Date())
        let selectedStart = cal.startOfDay(for: selectedDate)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)

        NavigationStack {
            VStack(spacing: 14) {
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
                .padding(.horizontal, 20)
                .padding(.top, 8)

                if showingMonthYearPicker {
                    DatePicker(
                        "选择月份",
                        selection: Binding(
                            get: { displayedMonth },
                            set: { newDate in
                                let start = cal.date(from: cal.dateComponents([.year, .month], from: newDate)) ?? newDate
                                displayedMonth = min(start, currentMonthStart)
                            }
                        ),
                        in: ...Date(),
                        displayedComponents: [.date]
                    )
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .frame(height: 220)
                    .padding(.horizontal, 16)
                } else {
                    LazyVGrid(columns: columns, spacing: 0) {
                        ForEach(weekdays, id: \.self) { w in
                            Text(w)
                                .font(.caption.weight(.medium))
                                .foregroundColor(.secondary.opacity(0.75))
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.horizontal, 12)

                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(Array(daysInGrid.enumerated()), id: \.offset) { _, day in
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
                                    VStack(spacing: 4) {
                                        ZStack {
                                            if isSelected {
                                                Circle()
                                                    .fill(Color.accentColor.opacity(0.15))
                                                    .frame(width: 36, height: 36)
                                            }
                                            Text("\(cal.component(.day, from: day))")
                                                .font(.system(size: 18, weight: isSelected ? .semibold : .regular, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundColor(
                                                    isFuture ? Color(.quaternaryLabel) :
                                                    (isSelected || isTodayCell ? .accentColor : .primary)
                                                )
                                        }
                                        .frame(height: 36)

                                        dayDotsRow(colors: colors)
                                            .frame(height: 10)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isFuture)
                            } else {
                                Color.clear.frame(height: 50)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                }

                Spacer(minLength: 0)
            }
            .navigationTitle("选择日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("今天") {
                        Haptics.selection()
                        selectedDate = Date()
                        dismiss()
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
        .presentationDetents([.height(470), .large])
        .presentationDragIndicator(.visible)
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


