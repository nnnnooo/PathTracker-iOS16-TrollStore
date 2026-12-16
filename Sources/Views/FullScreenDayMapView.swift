import SwiftUI
import MapKit
import UIKit

// MARK: - 展平后的点位

/// 展平后的单个轨迹点：保留所属切片与切片内下标，便于回写数据库。
struct EditablePointItem: Identifiable {
    let chunkID: UUID
    let pointIndex: Int
    let globalIndex: Int
    let point: TrackPoint
    let mode: MovementMode

    var id: Int { globalIndex }

    /// 中国区渲染用 GCJ-02
    var coordinateOnMap: CLLocationCoordinate2D { point.coordinate.onMap }
}

// MARK: - 取消区偏好

private struct CancelZoneKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

// MARK: - SwiftUI ⇄ UIKit 桥接

/// 让 SwiftUI 侧（摇杆拖动按钮）可以直接操作地图上的拖动流程。
/// 用 class 而不是 struct，保证取消区等实时值不会因为视图重建而滞后一拍。
final class DayMapBridge: ObservableObject {
    weak var coordinator: EditableDayTrackMapView.Coordinator?
    /// 取消区（全局屏幕坐标，已外扩 10pt 容错）
    var cancelZone: CGRect = .zero
}

// MARK: - 全屏每日地图（浏览 + 编辑）

struct FullScreenDayMapView: View {
    let date: Date
    let chunks: [TrackChunk]
    let stays: [Stay]
    let pendingPoints: [TrackPoint]
    let currentLocation: CLLocation?
    var showDebugSimulator: Bool = false
    var isDebugSimulating: Bool = false
    var startsReplay: Bool = false
    /// 只读模式：不提供「编辑轨迹点」入口。
    /// 预览态（未确认的交通方式）传入时必须只读，否则撤销会把预览值写回数据库。
    var allowsEditing: Bool = true
    var onClose: () -> Void

    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine

    /// 展平后的点位（构造时算一次，避免 body 里反复解码压缩包）
    private let items: [EditablePointItem]
    private let maxSpeedKmh: Double

    @StateObject private var bridge = DayMapBridge()
    @StateObject private var replay = RouteReplay()

    @State private var isEditing = false
    @State private var showBrowseDots = false
    @State private var selectedIndex: Int?
    @State private var focusToken = 0
    @State private var resetToken = 0
    @State private var locateUserToken = 0
    @State private var isFollowingUser = false
    @State private var isFollowingReplay = false
    @State private var replayFollowToken = 0
    @State private var showSpeedPicker = false
    @State private var dragMode = false
    @State private var isDragging = false
    @State private var isOverCancel = false
    @State private var cancelZoneGlobalFrame: CGRect = .zero
    private struct UndoSnapshot {
        let affectedIDs: Set<UUID>
        let beforeChunks: [TrackChunk]
    }
    @State private var undoStack: [UndoSnapshot] = []
    @State private var multiSelect = false
    @State private var markedForDeletion = Set<Int>()
    @State private var listExpanded = true

    // 摇杆拖动（按住按钮滑动，手指不遮挡地图点位）
    @State private var joystickActive = false
    @State private var joystickMoved = false
    /// 长按满 0.28s 已激活（高亮 + 缩放反馈，此时才允许滑动微调）
    @State private var joystickHeld = false
    /// 长按结束后的短时间窗内忽略 TapGesture，避免同时触发「直接拖动」开关
    @State private var suppressJoystickTap = false

    init(
        date: Date,
        chunks: [TrackChunk],
        stays: [Stay],
        pendingPoints: [TrackPoint],
        currentLocation: CLLocation?,
        showDebugSimulator: Bool = false,
        isDebugSimulating: Bool = false,
        startsReplay: Bool = false,
        allowsEditing: Bool = true,
        onClose: @escaping () -> Void
    ) {
        self.date = date
        self.chunks = chunks
        self.stays = stays
        self.pendingPoints = pendingPoints
        self.currentLocation = currentLocation
        self.showDebugSimulator = showDebugSimulator
        self.isDebugSimulating = isDebugSimulating
        self.startsReplay = startsReplay
        self.allowsEditing = allowsEditing
        self.onClose = onClose

        var flat: [EditablePointItem] = []
        var global = 0
        var fastest = 0.0
        for chunk in chunks {
            let points = chunk.points
            let mode = chunk.mode
            for (idx, point) in points.enumerated() {
                flat.append(EditablePointItem(chunkID: chunk.id, pointIndex: idx, globalIndex: global, point: point, mode: mode))
                global += 1
                if point.speed.isFinite, point.speed >= 0, point.speed < 90 {
                    fastest = max(fastest, point.speed)
                }
            }
        }
        for point in pendingPoints where point.speed.isFinite && point.speed >= 0 && point.speed < 90 {
            fastest = max(fastest, point.speed)
        }
        self.items = flat
        self.maxSpeedKmh = fastest * 3.6
    }

    // MARK: 统计

    private var isToday: Bool { Calendar.current.isDateInToday(date) }

    private var totalPoints: Int {
        chunks.reduce(0) { $0 + $1.pointCount } + pendingPoints.count
    }

    private var totalDistance: Double {
        var sum = chunks.reduce(0) { $0 + $1.distance }
        if pendingPoints.count >= 2 {
            sum += TrackPoint.distance(of: pendingPoints)
        }
        return sum
    }

    private var movingDuration: TimeInterval {
        var sum = chunks.reduce(0) { $0 + $1.duration }
        if pendingPoints.count >= 2,
           let first = pendingPoints.first,
           let last = pendingPoints.last {
            sum += max(0, last.timestamp.timeIntervalSince(first.timestamp))
        }
        return sum
    }

    private var averageKmh: Double {
        guard movingDuration > 0 else { return 0 }
        return totalDistance / movingDuration * 3.6
    }

    private var distanceText: String {
        if totalDistance >= 1000 {
            return String(format: "%.2f", totalDistance / 1000) + " 千米"
        }
        return String(format: "%.0f", totalDistance) + " 米"
    }

    private var currentItem: EditablePointItem? {
        guard let selectedIndex else { return nil }
        return items.first { $0.globalIndex == selectedIndex }
    }

    private var currentPosition: Int {
        guard let selectedIndex,
              let idx = items.firstIndex(where: { $0.globalIndex == selectedIndex }) else { return 0 }
        return idx + 1
    }

    /// 浏览态默认只看轨迹线；进入编辑自动显示原始落点
    private var showsDots: Bool { isEditing || showBrowseDots }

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

    private var isDebugTapToMoveActive: Bool {
        #if DEBUG
        return isToday && engine.debugJoystickActive && engine.debugJoystickTapToMoveEnabled
        #else
        return false
        #endif
    }

    private var debugJoystickTargetCoord: CLLocationCoordinate2D? {
        #if DEBUG
        return isToday && engine.debugJoystickActive ? engine.debugJoystickTarget : nil
        #else
        return nil
        #endif
    }

    // MARK: Body

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                mapLayer
                rightButtons
                    .padding(.top, 10)
                    .padding(.trailing, 14)
            }
            .overlay(alignment: .topLeading) {
                if !isEditing {
                    hud
                        .padding(.top, 10)
                        .padding(.leading, 14)
                }
            }
            .overlay(alignment: .bottom) {
                if !isEditing {
                    VStack(alignment: .leading, spacing: 8) {
                        if replay.isActive {
                            replaySliderBar
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        #if DEBUG
                        if isToday && showDebugSimulator {
                            if engine.debugJoystickActive {
                                DebugJoystickOverlay(isFollowingUser: $isFollowingUser) {
                                    locateUserToken += 1
                                }
                            } else {
                                DebugLocationSimulatorBar(isFloating: true)
                            }
                        }
                        #endif
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .animation(.easeInOut(duration: 0.25), value: replay.isActive)
                } else {
                    editingBottom(geo: geo)
                }
            }
        }
        .task(id: chunks.count) {
            replay.load(chunks)
            if startsReplay, replay.hasRoute, !replay.isActive {
                try? await Task.sleep(nanoseconds: 650_000_000)
                if !Task.isCancelled { replay.toggle() }
            }
        }
        .onChange(of: reachedStayCount) { count in
            if replay.isActive && count > 0 { Haptics.light() }
        }
        .onDisappear { replay.stop() }
        .allowLandscapeOrientation()
    }

    private var reachedStayCount: Int {
        guard let clock = replay.clock else { return 0 }
        return stays.filter { $0.arrival <= clock }.count
    }

    private var displayedChunks: [TrackChunk] {
        guard let clock = replay.clock else { return chunks }
        return chunks.compactMap { chunk -> TrackChunk? in
            if chunk.endDate <= clock { return chunk }
            guard chunk.startDate <= clock else { return nil }
            let pts = chunk.points
            var kept = pts.filter { $0.timestamp <= clock }
            if let next = pts.first(where: { $0.timestamp > clock }), let prev = kept.last {
                let span = max(next.timestamp.timeIntervalSince(prev.timestamp), 0.001)
                let t = max(0, min(1, clock.timeIntervalSince(prev.timestamp) / span))
                let tip = TrackPoint(
                    latitude: prev.latitude + (next.latitude - prev.latitude) * t,
                    longitude: prev.longitude + (next.longitude - prev.longitude) * t,
                    altitude: prev.altitude + (next.altitude - prev.altitude) * t,
                    speed: prev.speed,
                    accuracy: prev.accuracy,
                    timestamp: clock
                )
                kept.append(tip)
            }
            guard kept.count >= 2 else { return nil }
            return TrackChunk(id: chunk.id, points: kept, mode: chunk.mode, tripID: chunk.tripID, sourceRaw: chunk.sourceRaw)
        }
    }

    private var displayedStays: [Stay] {
        guard let clock = replay.clock else { return stays }
        return stays.filter { $0.arrival <= clock }
    }

    /// 命中活跃地点规则的停留统一画在规则位置上：同一地点的多次到访不再在地图上出现两个标记
    private var stayDisplayCoordinates: [UUID: CLLocationCoordinate2D] {
        var result: [UUID: CLLocationCoordinate2D] = [:]
        for stay in displayedStays {
            if let rule = store.placeRule(for: stay) { result[stay.id] = rule.coordinate }
        }
        return result
    }

    private var replayHeadCoordinate: CLLocationCoordinate2D? {
        guard replay.isActive else { return nil }
        return displayedChunks.last?.points.last?.coordinate.onMap ?? displayedStays.last?.coordinate.onMap
    }

    private var replaySliderBar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.selection()
                replay.toggle()
            } label: {
                Image(systemName: replay.isPlaying ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.accentColor)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)

            Slider(value: Binding(get: { replay.progress }, set: { replay.seek(to: $0) }))

            Text(Formatters.timeHM(replay.date(at: replay.progress)))
                .font(.caption.weight(.semibold).monospacedDigit())
                .frame(minWidth: 40, alignment: .trailing)

            Button {
                Haptics.selection()
                isFollowingReplay.toggle()
                if isFollowingReplay {
                    isFollowingUser = false
                    replayFollowToken += 1
                }
            } label: {
                Image(systemName: isFollowingReplay ? "location.north.fill" : "location.north")
                    .font(.caption.weight(.bold))
                    .foregroundColor(isFollowingReplay ? .white : .primary)
                    .frame(width: 26, height: 26)
                    .background(
                        isFollowingReplay ? Color.accentColor : Color(.tertiarySystemFill),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFollowingReplay ? "停止跟随回放" : "跟随回放进度")

            Button {
                Haptics.selection()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
                    showSpeedPicker.toggle()
                }
            } label: {
                HStack(spacing: 2) {
                    Text(replay.speedLabel)
                        .font(.caption.weight(.bold).monospacedDigit())
                    Image(systemName: showSpeedPicker ? "chevron.down" : "chevron.up")
                        .font(.system(size: 8, weight: .bold))
                }
                .foregroundColor(showSpeedPicker ? .white : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(showSpeedPicker ? Color.accentColor : Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("选择回放倍速")

            Button {
                Haptics.selection()
                showSpeedPicker = false
                isFollowingReplay = false
                replay.stop()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
        .overlay(alignment: .topTrailing) {
            if showSpeedPicker {
                HStack(spacing: 4) {
                    ForEach(RouteReplay.speedChoices, id: \.self) { choice in
                        let selected = abs(replay.speed - choice) < 0.01
                        Button {
                            Haptics.selection()
                            replay.setSpeed(choice)
                            withAnimation(.easeOut(duration: 0.16)) {
                                showSpeedPicker = false
                            }
                        } label: {
                            Text(RouteReplay.label(for: choice))
                                .font(.caption.weight(selected ? .bold : .semibold).monospacedDigit())
                                .foregroundColor(selected ? .white : .primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(selected ? Color.accentColor : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.7))
                .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
                .offset(y: -44)
                .transition(.scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
    }

    private var mapLayer: some View {
        EditableDayTrackMapView(
            items: items,
            chunks: displayedChunks,
            stays: displayedStays,
            stayDisplayCoordinates: stayDisplayCoordinates,
            pendingPoints: replay.isActive ? [] : pendingPoints,
            selectedIndex: isEditing ? selectedIndex : nil,
            focusToken: focusToken,
            resetToken: resetToken,
            locateUserToken: locateUserToken,
            isFollowingUser: $isFollowingUser,
            replayHeadCoordinate: replayHeadCoordinate,
            isFollowingReplay: $isFollowingReplay,
            replayFollowToken: replayFollowToken,
            currentLocation: currentLocation,
            isEditable: isEditing,
            showsDots: showsDots,
            dragModeEnabled: isEditing && dragMode,
            bridge: bridge,
            showsUserLocation: currentLocation != nil && !isDebugSimulating,
            isDebugSimulating: isDebugSimulating,
            isDebugWalker: isDebugWalkerActive,
            debugWalkerMoving: debugWalkerIsMoving,
            debugWalkerSpeedKmh: debugWalkerSpeed,
            isDebugTapToMove: isDebugTapToMoveActive,
            debugTargetCoordinate: debugJoystickTargetCoord,
            onDebugTapCoordinate: { gpsCoord in
                #if DEBUG
                Haptics.medium()
                engine.debugTeleportJoystick(to: gpsCoord)
                #endif
            },
            onSelect: { index in
                // 浏览模式严格只读
                guard isEditing else { return }
                selectedIndex = index
                Haptics.selection()
            },
            onDragBegan: { index in
                selectedIndex = index
                isDragging = true
                isOverCancel = false
                Haptics.medium()
            },
            onDragMoved: { _, overCancel in
                guard overCancel != isOverCancel else { return }
                isOverCancel = overCancel
                if overCancel {
                    Haptics.warning()
                } else {
                    Haptics.light()
                }
            },
            onDragEnded: { index, coordinate, cancelled in
                isDragging = false
                isOverCancel = false
                joystickActive = false
                joystickMoved = false
                joystickHeld = false
                guard !cancelled else {
                    // 松手落在取消区：直接还原，不写库、不压撤销栈
                    Haptics.light()
                    return
                }
                commitDrag(globalIndex: index, mapCoordinate: coordinate)
            }
        )
        .ignoresSafeArea()
    }

    // MARK: 右上按钮

    private var rightButtons: some View {
        VStack(alignment: .trailing, spacing: isEditing ? 12 : 9) {
            if isEditing {
                circleButton("checkmark", label: "完成", tint: .accentColor) { finishEditing() }
                // 撤销始终占位，栈空时置灰，避免按钮消失后误触「完成」
                circleButton("arrow.uturn.backward", label: "撤销", enabled: !undoStack.isEmpty) { undo() }
            } else {
                if replay.hasRoute {
                    circleButton(
                        replay.isPlaying ? "pause.fill" : "play.fill",
                        label: replay.isPlaying ? "暂停回放" : "回放今日路线",
                        tint: replay.isActive ? Color.accentColor : Color.primary
                    ) {
                        replay.toggle()
                    }
                }
                if allowsEditing, !items.isEmpty {
                    circleButton("pencil", label: "编辑轨迹点") {
                        replay.stop()
                        startEditing()
                    }
                }
                circleButton(
                    showBrowseDots ? "circle.hexagongrid.fill" : "circle.hexagongrid",
                    label: showBrowseDots ? "隐藏原始落点" : "显示原始落点",
                    tint: showBrowseDots ? Color.accentColor : Color.primary
                ) {
                    showBrowseDots.toggle()
                }
                if currentLocation != nil {
                    Button {
                        Haptics.selection()
                        isFollowingUser.toggle()
                        if isFollowingUser {
                            isFollowingReplay = false
                            locateUserToken += 1
                        }
                    } label: {
                        Image(systemName: isFollowingUser ? "location.fill" : "location")
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(isFollowingUser ? .white : .accentColor)
                            .frame(width: 38, height: 38)
                            .background(
                                isFollowingUser ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.ultraThinMaterial),
                                in: Circle()
                            )
                    }
                    .accessibilityLabel(isFollowingUser ? "停止跟随当前位置" : "跟随当前位置")
                }
                circleButton("viewfinder", label: "复位全景") {
                    isFollowingUser = false
                    isFollowingReplay = false
                    resetToken += 1
                }
                circleButton("rotate.right", label: "切换横竖屏") {
                    AppOrientationLock.toggleOrientation()
                }
                circleButton("xmark", label: "关闭") { onClose() }
            }
        }
    }

    private func circleButton(
        _ symbol: String,
        label: String,
        tint: Color = .primary,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.bold))
                .foregroundColor(tint)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    // MARK: 左下角 HUD

    private var stayLine: Text {
        Text("停留点 ").font(.caption).foregroundColor(.secondary) +
        Text("\(stays.count)").font(.caption.weight(.bold).monospacedDigit()).foregroundColor(.accentColor) +
        Text(" 个").font(.caption).foregroundColor(.secondary)
    }

    private var pointsLine: Text {
        Text(isToday ? "今日已记录 " : "当日已记录 ").font(.caption).foregroundColor(.secondary) +
        Text("\(totalPoints)")
            .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
            .foregroundColor(.accentColor) +
        Text(" 个轨迹点").font(.caption).foregroundColor(.secondary)
    }

    private var distanceLine: Text {
        Text("总距离 ").font(.caption).foregroundColor(.secondary) +
        Text(distanceText)
            .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
            .foregroundColor(.accentColor)
    }

    private var speedLine: Text {
        Text("均速 ").font(.caption2).foregroundColor(.secondary) +
        Text(String(format: "%.1f", averageKmh)).font(.caption.weight(.semibold).monospacedDigit()).foregroundColor(.primary) +
        Text(" km/h · 最高 ").font(.caption2).foregroundColor(.secondary) +
        Text(String(format: "%.1f", maxSpeedKmh)).font(.caption.weight(.semibold).monospacedDigit()).foregroundColor(.primary) +
        Text(" km/h").font(.caption2).foregroundColor(.secondary)
    }

    private var hud: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "mappin.circle.fill")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                stayLine
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())

            VStack(alignment: .leading, spacing: 5) {
                pointsLine
                distanceLine
                speedLine
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
    }

    // MARK: 编辑面板

    private func editingBottom(geo: GeometryProxy) -> some View {
        VStack(spacing: 10) {
            ZStack {
                // 导航卡片始终挂在层级里（拖动时只是隐藏），
                // 否则「按住拖动点位」按钮被移出视图会直接中断手势。
                pointNavCard
                    .opacity(isDragging ? 0 : 1)

                if isDragging {
                    dragCancelCard
                        .transition(.opacity)
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: CancelZoneKey.self, value: proxy.frame(in: .global))
                }
            )

            if listExpanded {
                pointListPanel(height: max(190, geo.size.height * 0.34))
            } else {
                collapsedBar
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .onPreferenceChange(CancelZoneKey.self) { newValue in
            let expanded = newValue.insetBy(dx: -10, dy: -10)
            if expanded != cancelZoneGlobalFrame {
                cancelZoneGlobalFrame = expanded
            }
            bridge.cancelZone = expanded
        }
    }

    private var pointNavCard: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                navArrow("chevron.left") { step(-1) }

                VStack(spacing: 2) {
                    if let item = currentItem {
                        Text("\(Self.stamp(item.point.timestamp))   \(currentPosition)/\(items.count)")
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                            .foregroundColor(.primary)
                        Text("\(String(format: "%.1f", item.point.speed * 3.6)) km/h · 海拔 \(String(format: "%.1f", item.point.altitude)) 米 · ±\(Int(item.point.accuracy.rounded())) 米")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    } else {
                        Text("轻点地图上的轨迹点开始编辑")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)

                navArrow("chevron.right") { step(1) }
            }

            HStack(spacing: 10) {
                dragPill

                miniButton("trash", tint: .red, label: "删除该点") { deleteCurrent() }
                miniButton("scope", tint: .accentColor, label: "聚焦到该点") { focusToken += 1 }
                miniButton("xmark", tint: .secondary, label: "取消选中") {
                    selectedIndex = nil
                    multiSelect = false
                    markedForDeletion.removeAll()
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
        .onChange(of: selectedIndex) { newValue in
            // 没有选中点时「直接拖动」必然无法关闭，这里兜底自动复位
            guard newValue == nil else { return }
            dragMode = false
            joystickHeld = false
            joystickActive = false
            joystickMoved = false
        }
    }

    /// 双模式拖动入口：
    /// - 按住 0.28s 后滑动 → 摇杆微调（手指停在按钮上，不遮挡地图点位）
    /// - 轻点（< 0.28s） → 切换「地图直接拖动」模式
    private var dragPill: some View {
        HStack(spacing: 5) {
            Image(systemName: pillSymbol)
            Text(pillTitle)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.caption.weight(.semibold))
        .foregroundColor(pillForeground)
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        // 填满左侧到三个圆形按钮之间的空白，面积更大也更好按住
        .frame(maxWidth: .infinity)
        .background(pillBackground, in: Capsule())
        .contentShape(Capsule())
        .scaleEffect(joystickHeld ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.16), value: joystickHeld)
        .gesture(joystickGesture)
        .simultaneousGesture(TapGesture().onEnded { handleShortTap() })
        .onDisappear {
            joystickHeld = false
            joystickActive = false
            joystickMoved = false
            suppressJoystickTap = false
            bridge.coordinator?.mapView?.isScrollEnabled = true
        }
        .allowsHitTesting(selectedIndex != nil)
        .opacity(selectedIndex == nil ? 0.45 : 1)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(dragMode ? "关闭直接拖动，改回按住微调" : "按住滑动微调点位，轻点开启地图直接拖动")
    }

    private var pillTitle: String {
        if joystickHeld { return "滑动以微调点位" }
        return dragMode ? "直接拖动已开启" : "按住拖动点位"
    }

    private var pillSymbol: String {
        if joystickHeld || dragMode { return "hand.draw.fill" }
        return "hand.draw"
    }

    private var pillForeground: Color {
        (joystickHeld || dragMode) ? .white : .primary
    }

    private var pillBackground: Color {
        if joystickHeld { return Color.accentColor }
        return dragMode ? Color.orange : Color(UIColor.tertiarySystemFill)
    }

    /// 长按 0.28s 激活 + 直接拖动切换，两个互斥入口
    private var joystickGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.28, maximumDistance: 20)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .onChanged { value in
                switch value {
                case .first(let succeeded):
                    guard succeeded else { return }
                    activateJoystickHold()
                case .second(let succeeded, let drag):
                    guard succeeded else { return }
                    activateJoystickHold()
                    guard let drag else { return }
                    guard isEditing, let index = selectedIndex else { return }
                    if !joystickActive {
                        joystickActive = true
                        joystickMoved = false
                        bridge.coordinator?.beginJoystickDrag(globalIndex: index, startGlobal: drag.startLocation)
                    }
                    if hypot(drag.translation.width, drag.translation.height) > 3 {
                        joystickMoved = true
                    }
                    bridge.coordinator?.updateJoystickDrag(global: drag.location)
                @unknown default:
                    break
                }
            }
            .onEnded { _ in
                let wasActive = joystickActive
                let moved = joystickMoved
                joystickActive = false
                joystickMoved = false
                joystickHeld = false
                if wasActive {
                    // 只按没滑：复原，不写库
                    bridge.coordinator?.endJoystickDrag(cancelled: !moved)
                }
                // 长按松手后短时间内屏蔽轻点，避免顺带切换「直接拖动」
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    suppressJoystickTap = false
                }
            }
    }

    private func activateJoystickHold() {
        guard !joystickHeld else { return }
        joystickHeld = true
        suppressJoystickTap = true
        // 按满 0.28s 的瞬间给一次明显震动，明确「已激活，可以滑了」
        Haptics.medium()
    }

    private func handleShortTap() {
        guard isEditing, selectedIndex != nil else { return }
        guard !suppressJoystickTap, !joystickHeld, !joystickActive else { return }
        Haptics.selection()
        dragMode.toggle()
    }

    private var dragCancelCard: some View {
        VStack(spacing: 5) {
            Image(systemName: isOverCancel ? "arrow.uturn.backward.circle.fill" : "hand.point.up.left.fill")
                .font(.title3)
            Text(isOverCancel ? "松手取消本次挪动" : "松手后将保存新位置")
                .font(.subheadline.weight(.bold))
            Text(isOverCancel ? "松手后将恢复到原始位置" : "把手指拖到这张卡片上松手即可取消")
                .font(.caption2)
                .opacity(0.9)
        }
        .foregroundColor(.white)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(
            (isOverCancel ? Color.red : Color.orange),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 4)
    }

    private var collapsedBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "list.bullet")
                .font(.caption)
            Text("轨迹点列表")
                .font(.caption.weight(.semibold))
            Spacer(minLength: 0)
            Text("\(items.count) 个点")
                .font(.caption2)
                .foregroundColor(.secondary)
            Image(systemName: "chevron.up")
                .font(.caption2.weight(.bold))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.2)) { listExpanded = true }
        }
    }

    private func pointListPanel(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    Haptics.selection()
                    multiSelect.toggle()
                    if !multiSelect { markedForDeletion.removeAll() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: multiSelect ? "checkmark.circle.fill" : "checklist")
                        Text(multiSelect ? "取消多选" : "多选")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(multiSelect ? Color.accentColor : Color.primary)
                }

                if multiSelect {
                    Button {
                        deleteMarked()
                    } label: {
                        Text("删除所选(\(markedForDeletion.count))")
                            .font(.caption.weight(.bold))
                            .foregroundColor(markedForDeletion.isEmpty ? Color.secondary : Color.red)
                    }
                    .disabled(markedForDeletion.isEmpty)
                }

                Spacer(minLength: 0)

                Text("\(items.count) 个点")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) { listExpanded = false }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            pointRow(item)
                            Divider().padding(.leading, 14)
                        }
                    }
                    .padding(.bottom, 6)
                }
                .onChange(of: selectedIndex) { newValue in
                    guard let newValue else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
            }
        }
        .frame(height: height)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)
    }

    private func pointRow(_ item: EditablePointItem) -> some View {
        let isSelected = (selectedIndex == item.globalIndex)
        let isMarked = markedForDeletion.contains(item.globalIndex)

        return Button {
            if multiSelect {
                if isMarked {
                    markedForDeletion.remove(item.globalIndex)
                } else {
                    markedForDeletion.insert(item.globalIndex)
                }
                Haptics.selection()
            } else {
                selectedIndex = item.globalIndex
                focusToken += 1
                Haptics.selection()
            }
        } label: {
            HStack(spacing: 8) {
                if multiSelect {
                    Image(systemName: isMarked ? "checkmark.circle.fill" : "circle")
                        .font(.footnote)
                        .foregroundColor(isMarked ? Color.red : Color.secondary)
                }
                Circle()
                    .fill(item.mode.color)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Self.clock(item.point.timestamp))  (\(String(format: "%.5f", item.point.latitude))°, \(String(format: "%.5f", item.point.longitude))°)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("\(String(format: "%.1f", item.point.speed * 3.6)) km/h · 海拔 \(String(format: "%.1f", item.point.altitude)) 米 · ±\(Int(item.point.accuracy.rounded())) 米")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item.globalIndex)
    }

    private func navArrow(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: 34, height: 34)
                .background(Color(UIColor.tertiarySystemFill), in: Circle())
        }
        .disabled(items.isEmpty)
    }

    private func miniButton(_ symbol: String, tint: Color, label: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(tint)
                .frame(width: 34, height: 34)
                .background(Color(UIColor.tertiarySystemFill), in: Circle())
        }
        .disabled(selectedIndex == nil)
        .opacity(selectedIndex == nil ? 0.45 : 1)
        .accessibilityLabel(label)
    }

    // MARK: 编辑动作

    private func startEditing() {
        isEditing = true
        dragMode = false
        multiSelect = false
        markedForDeletion.removeAll()
        selectedIndex = nil
        listExpanded = true
        isDragging = false
        isOverCancel = false
    }

    private func finishEditing() {
        isEditing = false
        dragMode = false
        multiSelect = false
        markedForDeletion.removeAll()
        selectedIndex = nil
        undoStack.removeAll()
        isDragging = false
        isOverCancel = false
        joystickActive = false
        joystickMoved = false
        joystickHeld = false
        suppressJoystickTap = false
    }

    private func pushUndo(for affectedIDs: Set<UUID>) {
        let before = chunks.filter { affectedIDs.contains($0.id) }
        undoStack.append(UndoSnapshot(affectedIDs: affectedIDs, beforeChunks: before))
        if undoStack.count > 40 { undoStack.removeFirst() }
    }

    private func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        // 仅回滚本次编辑涉及的切片，绝不误删编辑期间后台新录制的轨迹段
        let beforeIDs = Set(snapshot.beforeChunks.map { $0.id })
        for id in snapshot.affectedIDs.subtracting(beforeIDs) {
            store.deleteChunk(id: id)
        }
        if !snapshot.beforeChunks.isEmpty {
            store.insertChunksBatch(snapshot.beforeChunks)
        }
        selectedIndex = nil
        markedForDeletion.removeAll()
        Haptics.light()
    }

    private func commitDrag(globalIndex: Int, mapCoordinate: CLLocationCoordinate2D) {
        guard let item = items.first(where: { $0.globalIndex == globalIndex }) else { return }
        pushUndo(for: [item.chunkID])
        // 地图坐标是 GCJ-02，必须转回 WGS-84 再入库
        store.updateTrackPoint(chunkID: item.chunkID, pointIndex: item.pointIndex, newCoordinate: mapCoordinate.asGPS)
        Haptics.success()
    }

    private func step(_ delta: Int) {
        guard !items.isEmpty else { return }
        let nextIndex: Int
        if let current = items.firstIndex(where: { $0.globalIndex == selectedIndex }) {
            nextIndex = min(max(0, current + delta), items.count - 1)
        } else {
            nextIndex = delta < 0 ? items.count - 1 : 0
        }
        selectedIndex = items[nextIndex].globalIndex
        focusToken += 1
        Haptics.selection()
    }

    private func deleteCurrent() {
        guard let selectedIndex,
              let item = items.first(where: { $0.globalIndex == selectedIndex }) else { return }
        pushUndo(for: [item.chunkID])
        store.deleteTrackPoints([item.chunkID: Set([item.pointIndex])])
        self.selectedIndex = nil
        Haptics.medium()
    }

    private func deleteMarked() {
        guard !markedForDeletion.isEmpty else { return }
        var grouped: [UUID: Set<Int>] = [:]
        for globalIndex in markedForDeletion {
            guard let item = items.first(where: { $0.globalIndex == globalIndex }) else { continue }
            grouped[item.chunkID, default: []].insert(item.pointIndex)
        }
        guard !grouped.isEmpty else { return }
        pushUndo(for: Set(grouped.keys))
        store.deleteTrackPoints(grouped)
        markedForDeletion.removeAll()
        multiSelect = false
        selectedIndex = nil
        Haptics.medium()
    }

    // MARK: 时间格式

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static func clock(_ date: Date) -> String { clockFormatter.string(from: date) }
    private static func stamp(_ date: Date) -> String { stampFormatter.string(from: date) }
}

// MARK: - 单 overlay 高性能绘制

final class DayTrackOverlay: NSObject, MKOverlay {
    struct Line {
        let coords: [CLLocationCoordinate2D]
        let color: UIColor
        let dashed: Bool
        let width: CGFloat
    }

    struct DotRun {
        let range: Range<Int>
        let color: UIColor
    }

    let lines: [Line]
    let dots: [CLLocationCoordinate2D]
    /// 每段轨迹点在 `dots` 里的下标范围与对应线段颜色，用于「首尾点必画」与逐段抽稀
    let dotRuns: [DotRun]
    /// 当前选中的点：无论多密都必须画出来
    var emphasizedCoordinate: CLLocationCoordinate2D?
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect

    init(lines: [Line], dots: [CLLocationCoordinate2D], dotRuns: [DotRun]) {
        self.lines = lines
        self.dots = dots
        self.dotRuns = dotRuns

        var rect = MKMapRect.null
        var anchor = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        for line in lines {
            for coord in line.coords {
                let mapPoint = MKMapPoint(coord)
                rect = rect.union(MKMapRect(x: mapPoint.x, y: mapPoint.y, width: 0, height: 0))
                anchor = coord
            }
        }
        for coord in dots {
            let mapPoint = MKMapPoint(coord)
            rect = rect.union(MKMapRect(x: mapPoint.x, y: mapPoint.y, width: 1, height: 1))
            anchor = coord
        }
        if rect.isNull {
            rect = MKMapRect(x: 0, y: 0, width: 1, height: 1)
        } else if rect.isEmpty {
            rect = rect.insetBy(dx: -1, dy: -1)
        }
        self.boundingMapRect = rect
        self.coordinate = anchor
        super.init()
    }
}

final class DayTrackOverlayRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let track = overlay as? DayTrackOverlay else { return }

        context.setLineCap(.round)
        context.setLineJoin(.round)

        for line in track.lines where line.coords.count >= 2 {
            let path = CGMutablePath()
            var prevCoord: CLLocationCoordinate2D?
            for coord in line.coords {
                let point = self.point(for: MKMapPoint(coord))
                if let prev = prevCoord, abs(coord.longitude - prev.longitude) <= 180.0 {
                    path.addLine(to: point)
                } else {
                    path.move(to: point)
                }
                prevCoord = coord
            }
            context.addPath(path)
            context.setStrokeColor(line.color.cgColor)
            context.setLineWidth(max(0.4, line.width / zoomScale))
            if line.dashed {
                context.setLineDash(phase: 0, lengths: [6 / zoomScale, 6 / zoomScale])
            } else {
                context.setLineDash(phase: 0, lengths: [])
            }
            context.strokePath()
        }

        // 原始落点：屏幕视觉半径固定 3.8pt，颜色与所属线段出行方式匹配 + 细白描边；
        // 按「屏幕像素间距」自适应抽稀，避免几千个点糊成一条白线，放大后逐颗显现。
        guard !track.dots.isEmpty else { return }
        let radius = 3.8 / zoomScale
        let cullRect = mapRect.insetBy(dx: -radius * 3, dy: -radius * 3)
        let borderWidth = max(0.6, 1.0 / zoomScale)
        let strokeColor = UIColor.white.cgColor
        /// 相邻两颗落点在屏幕上的最小间距（pt），留出清晰空隙
        let minScreenGap: CGFloat = 10.0

        let runs = track.dotRuns.isEmpty
            ? [DayTrackOverlay.DotRun(range: 0..<track.dots.count, color: .systemBlue)]
            : track.dotRuns
        let emphasized = track.emphasizedCoordinate

        context.setLineWidth(borderWidth)
        context.setStrokeColor(strokeColor)

        for run in runs where !run.range.isEmpty {
            let lastIndex = run.range.upperBound - 1
            let fillColor = run.color.cgColor
            var lastDrawnPoint: CGPoint?
            for index in run.range {
                let coord = track.dots[index]
                let mapPoint = MKMapPoint(coord)
                guard cullRect.contains(mapPoint) else { continue }
                let point = self.point(for: mapPoint)

                // 首尾点与当前选中点必画，其余按 10pt 屏幕间距抽稀
                let isEdge = (index == run.range.lowerBound || index == lastIndex)
                let isEmphasized: Bool = {
                    guard let emphasized else { return false }
                    return abs(emphasized.latitude - coord.latitude) < 1e-9
                        && abs(emphasized.longitude - coord.longitude) < 1e-9
                }()

                if !isEdge && !isEmphasized, let last = lastDrawnPoint {
                    let screenDist = hypot(point.x - last.x, point.y - last.y) * zoomScale
                    guard screenDist >= minScreenGap else { continue }
                }

                let rect = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
                context.setFillColor(fillColor)
                context.fillEllipse(in: rect)
                context.strokeEllipse(in: rect)
                lastDrawnPoint = point
            }
        }
    }
}

// MARK: - 选中点标注

final class SelectedPointAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var label: String

    init(coordinate: CLLocationCoordinate2D, label: String) {
        self.coordinate = coordinate
        self.label = label
        super.init()
    }
}

final class SelectedPointAnnotationView: MKAnnotationView {
    private let bubble = UILabel()
    private let dot = UIView()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 96, height: 46)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        canShowCallout = false

        bubble.frame = CGRect(x: 8, y: 0, width: 80, height: 20)
        bubble.textAlignment = .center
        bubble.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        bubble.textColor = .white
        bubble.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        bubble.layer.cornerRadius = 6
        bubble.layer.masksToBounds = true
        addSubview(bubble)

        dot.frame = CGRect(x: 41, y: 32, width: 14, height: 14)
        dot.backgroundColor = .white
        dot.layer.cornerRadius = 7
        dot.layer.borderWidth = 2.5
        dot.layer.borderColor = UIColor.black.cgColor
        addSubview(dot)

        // 圆点中心对齐坐标点
        centerOffset = CGPoint(x: 0, y: -16)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(bounds.width, 96)
        let height = max(bounds.height, 46)
        bubble.frame = CGRect(x: (width - 80) / 2, y: 0, width: 80, height: 20)
        dot.frame = CGRect(x: (width - 14) / 2, y: height - 14, width: 14, height: 14)
        centerOffset = CGPoint(x: 0, y: 7 - height / 2)
    }

    func apply(text: String) {
        bubble.text = text
    }
}

// MARK: - 可编辑地图

struct EditableDayTrackMapView: UIViewRepresentable {
    let items: [EditablePointItem]
    let chunks: [TrackChunk]
    let stays: [Stay]
    /// 命中活跃地点规则的停留统一画在规则位置上，避免同一地点的多次到访出现两个标记
    let stayDisplayCoordinates: [UUID: CLLocationCoordinate2D]
    let pendingPoints: [TrackPoint]
    let selectedIndex: Int?
    let focusToken: Int
    let resetToken: Int
    let locateUserToken: Int
    @Binding var isFollowingUser: Bool
    let replayHeadCoordinate: CLLocationCoordinate2D?
    @Binding var isFollowingReplay: Bool
    let replayFollowToken: Int
    let currentLocation: CLLocation?
    /// 浏览模式为 false 时，地图上任何选中/拖动交互都会被拒绝
    let isEditable: Bool
    /// 是否绘制原始落点
    let showsDots: Bool
    let dragModeEnabled: Bool
    let bridge: DayMapBridge
    let showsUserLocation: Bool
    let isDebugSimulating: Bool
    let isDebugWalker: Bool
    let debugWalkerMoving: Bool
    let debugWalkerSpeedKmh: Double
    let isDebugTapToMove: Bool
    let debugTargetCoordinate: CLLocationCoordinate2D?
    let onDebugTapCoordinate: (CLLocationCoordinate2D) -> Void
    let onSelect: (Int) -> Void
    let onDragBegan: (Int) -> Void
    let onDragMoved: (CLLocationCoordinate2D, Bool) -> Void
    let onDragEnded: (Int, CLLocationCoordinate2D, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .realistic)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsScale = false
        map.isZoomEnabled = true
        map.isScrollEnabled = true
        map.isRotateEnabled = false
        map.isPitchEnabled = false

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        map.addGestureRecognizer(tap)

        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        press.minimumPressDuration = 0.28
        press.allowableMovement = .greatestFiniteMagnitude
        press.delegate = context.coordinator
        map.addGestureRecognizer(press)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        map.addGestureRecognizer(pan)

        context.coordinator.mapView = map
        context.coordinator.bridge = bridge
        bridge.coordinator = context.coordinator
        return map
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        map.delegate = nil
        map.showsUserLocation = false
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        coordinator.mapView = nil
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.mapView = map
        coordinator.bridge = bridge
        bridge.coordinator = coordinator

        if map.showsUserLocation != showsUserLocation {
            map.showsUserLocation = showsUserLocation
        }
        #if DEBUG
        coordinator.syncDebugCursor(
            map: map,
            active: isDebugSimulating,
            coordinate: currentLocation?.coordinate.onMap,
            isWalker: isDebugWalker,
            speedKmh: debugWalkerSpeedKmh,
            isMoving: debugWalkerMoving,
            accuracyMeters: isDebugWalker ? (currentLocation?.horizontalAccuracy ?? 0) : 0,
            targetCoordinate: debugTargetCoordinate?.onMap
        )
        #endif

        if coordinator.draggingIndex == nil {
            let shouldScroll = !(isEditable && dragModeEnabled)
            if map.isScrollEnabled != shouldScroll {
                map.isScrollEnabled = shouldScroll
            }
        }

        let signature = currentSignature()
        if coordinator.lastBuildSignature != signature {
            coordinator.lastBuildSignature = signature
            coordinator.rebuildBase(
                map: map,
                chunks: chunks,
                stays: stays,
                pendingPoints: pendingPoints,
                showsDots: showsDots
            )
        }

        if !coordinator.didFitInitialRegion {
            coordinator.didFitInitialRegion = true
            coordinator.fitAll(map: map, items: items, stays: stays, pendingPoints: pendingPoints, currentLocation: currentLocation, animated: false)
            coordinator.lastResetToken = resetToken
            coordinator.lastLocateUserToken = locateUserToken
        } else if resetToken != coordinator.lastResetToken {
            coordinator.lastResetToken = resetToken
            if map.userTrackingMode != .none {
                map.setUserTrackingMode(.none, animated: false)
            }
            coordinator.fitAll(map: map, items: items, stays: stays, pendingPoints: pendingPoints, currentLocation: currentLocation, animated: true)
        } else if isFollowingUser {
            #if DEBUG
            if isDebugSimulating {
                if let loc = currentLocation, CLLocationCoordinate2DIsValid(loc.coordinate.onMap) {
                    if locateUserToken != coordinator.lastLocateUserToken {
                        coordinator.lastLocateUserToken = locateUserToken
                        let region = MKCoordinateRegion(center: loc.coordinate.onMap, latitudinalMeters: 900, longitudinalMeters: 900)
                        map.setRegion(region, animated: true)
                    } else {
                        map.setCenter(loc.coordinate.onMap, animated: true)
                    }
                }
            } else if map.showsUserLocation {
                if map.userTrackingMode != .follow {
                    map.setUserTrackingMode(.follow, animated: true)
                }
            } else if locateUserToken != coordinator.lastLocateUserToken {
                coordinator.lastLocateUserToken = locateUserToken
                if let loc = currentLocation, CLLocationCoordinate2DIsValid(loc.coordinate.onMap) {
                    let region = MKCoordinateRegion(center: loc.coordinate.onMap, latitudinalMeters: 1000, longitudinalMeters: 1000)
                    map.setRegion(region, animated: true)
                }
                DispatchQueue.main.async { isFollowingUser = false }
            }
            #else
            if map.showsUserLocation {
                if map.userTrackingMode != .follow {
                    map.setUserTrackingMode(.follow, animated: true)
                }
            } else if locateUserToken != coordinator.lastLocateUserToken {
                coordinator.lastLocateUserToken = locateUserToken
                if let loc = currentLocation, CLLocationCoordinate2DIsValid(loc.coordinate.onMap) {
                    let region = MKCoordinateRegion(center: loc.coordinate.onMap, latitudinalMeters: 1000, longitudinalMeters: 1000)
                    map.setRegion(region, animated: true)
                }
                DispatchQueue.main.async { isFollowingUser = false }
            }
            #endif
        } else if isFollowingReplay, let head = replayHeadCoordinate, CLLocationCoordinate2DIsValid(head) {
            if map.userTrackingMode != .none {
                map.setUserTrackingMode(.none, animated: false)
            }
            coordinator.followReplay(head: head, map: map, forceZoomToken: replayFollowToken)
        } else if map.userTrackingMode != .none {
            map.setUserTrackingMode(.none, animated: false)
        }

        coordinator.syncSelection(map: map, selectedIndex: selectedIndex, items: items)

        if focusToken != coordinator.lastFocusToken {
            coordinator.lastFocusToken = focusToken
            if let selectedIndex {
                coordinator.centerOnPoint(selectedIndex, map: map, animated: true)
            }
        }
    }

    private func currentSignature() -> String {
        var hasher = Hasher()
        hasher.combine(items.count)
        hasher.combine(stays.count)
        hasher.combine(pendingPoints.count)
        hasher.combine(showsDots)
        hasher.combine(isEditable)
        hasher.combine(showsUserLocation)
        for chunk in chunks {
            hasher.combine(chunk.id)
            hasher.combine(chunk.modeRaw)
            hasher.combine(chunk.pointCount)
            hasher.combine(SafeNumber.int(chunk.distance, rounding: .toNearestOrAwayFromZero))
        }
        for item in items {
            hasher.combine(item.point.latitude)
            hasher.combine(item.point.longitude)
        }
        // 停留标注的实际落点（命中规则时是规则圆心）也要进签名：改了地点规则圆心后图钉要跟着挪过去
        for stay in stays {
            hasher.combine(stay.id)
            let c = stayDisplayCoordinates[stay.id] ?? stay.coordinate
            hasher.combine(c.latitude)
            hasher.combine(c.longitude)
        }
        return String(hasher.finalize())
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: EditableDayTrackMapView
        weak var mapView: MKMapView?
        weak var bridge: DayMapBridge?

        var lastBuildSignature = ""
        var didFitInitialRegion = false
        var lastFocusToken = -1
        var lastResetToken = -1
        var lastLocateUserToken = -1
        var lastReplayFollowToken = -1
        private var lastReplayPanTime: TimeInterval = 0
        private(set) var draggingIndex: Int?

        private var draggingCoordinate: CLLocationCoordinate2D?
        private var lastCancelState = false
        private var selectionAnnotation: SelectedPointAnnotation?
        private var tempOverlays: [MKPolyline] = []
        private var trackOverlay: DayTrackOverlay?
        private var stayAnnotations: [UUID: StayAnnotation] = [:]
        #if DEBUG
        private var debugCursorAnnotation: DebugCursorAnnotation?
        private var debugAccuracyCircle: DebugAccuracyCircle?
        private var debugTargetAnnotation: MKPointAnnotation?
        private var debugTargetLine: StyledPolyline?

        func syncDebugCursor(
            map: MKMapView,
            active: Bool,
            coordinate: CLLocationCoordinate2D?,
            isWalker: Bool = false,
            speedKmh: Double = 0,
            isMoving: Bool = false,
            accuracyMeters: Double = 0,
            targetCoordinate: CLLocationCoordinate2D? = nil
        ) {
            guard active, let coord = coordinate, CLLocationCoordinate2DIsValid(coord) else {
                if let existing = debugCursorAnnotation {
                    map.removeAnnotation(existing)
                    debugCursorAnnotation = nil
                }
                if let circle = debugAccuracyCircle {
                    map.removeOverlay(circle)
                    debugAccuracyCircle = nil
                }
                if let targetAnn = debugTargetAnnotation {
                    map.removeAnnotation(targetAnn)
                    debugTargetAnnotation = nil
                }
                if let line = debugTargetLine {
                    map.removeOverlay(line)
                    debugTargetLine = nil
                }
                return
            }
            if let existing = debugCursorAnnotation {
                existing.isWalker = isWalker
                existing.speedKmh = speedKmh
                existing.isMoving = isMoving
                UIView.animate(withDuration: 0.35) {
                    existing.coordinate = coord
                }
                if let view = map.view(for: existing) as? DebugCursorAnnotationView {
                    view.applyStyle(from: existing)
                }
            } else {
                let ann = DebugCursorAnnotation(coordinate: coord, isWalker: isWalker, speedKmh: speedKmh, isMoving: isMoving)
                debugCursorAnnotation = ann
                map.addAnnotation(ann)
            }
            if let oldCircle = debugAccuracyCircle {
                map.removeOverlay(oldCircle)
                debugAccuracyCircle = nil
            }
            if isWalker, accuracyMeters > 0 {
                let circle = DebugAccuracyCircle(center: coord, radius: accuracyMeters)
                circle.strokeUIColor = accuracyMeters <= 15 ? .systemGreen : (accuracyMeters <= 45 ? .systemYellow : (accuracyMeters <= 150 ? .systemOrange : .systemRed))
                debugAccuracyCircle = circle
                map.addOverlay(circle)
            }

            if let oldLine = debugTargetLine {
                map.removeOverlay(oldLine)
                debugTargetLine = nil
            }
            if isWalker, let target = targetCoordinate, CLLocationCoordinate2DIsValid(target) {
                if let existingTarget = debugTargetAnnotation {
                    existingTarget.coordinate = target
                } else {
                    let ann = MKPointAnnotation()
                    ann.coordinate = target
                    ann.title = "目标位置"
                    debugTargetAnnotation = ann
                    map.addAnnotation(ann)
                }
                var pts = [coord, target]
                let line = StyledPolyline(coordinates: &pts, count: 2)
                line.color = .systemOrange
                line.isDashed = true
                line.lineWidth = 2.5
                debugTargetLine = line
                map.addOverlay(line, level: .aboveLabels)
            } else if let targetAnn = debugTargetAnnotation {
                map.removeAnnotation(targetAnn)
                debugTargetAnnotation = nil
            }
        }
        #endif

        // 摇杆拖动基准
        private var joystickBaseWindowPoint: CGPoint?
        private var joystickStartGlobal: CGPoint?
        /// 拖动目标点最近一次的全局屏幕位置（取消区判定统一用它）
        private var lastPointWindow: CGPoint?

        init(parent: EditableDayTrackMapView) {
            self.parent = parent
            super.init()
        }

        // MARK: 手势

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let map = mapView, draggingIndex == nil else { return }
            let point = gesture.location(in: map)
            #if DEBUG
            if !parent.isEditable && parent.isDebugTapToMove {
                let mapCoord = map.convert(point, toCoordinateFrom: map)
                parent.onDebugTapCoordinate(mapCoord.asGPS)
                return
            }
            #endif
            // 浏览模式严格只读，不响应选中
            guard parent.isEditable else { return }
            guard let index = nearestIndex(to: point, map: map, maxDistance: 36) else { return }
            parent.onSelect(index)
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard parent.isEditable, let map = mapView else { return }
            switch gesture.state {
            case .began:
                guard draggingIndex == nil else { return }
                let point = gesture.location(in: map)
                guard let index = nearestIndex(to: point, map: map, maxDistance: 48) else { return }
                beginDrag(index: index, coordinate: coordinate(at: point, map: map), map: map)
            case .changed:
                guard draggingIndex != nil else { return }
                let point = gesture.location(in: map)
                applyDragUpdate(
                    coordinate: coordinate(at: point, map: map),
                    globalPoint: gesture.location(in: nil),
                    map: map
                )
            case .ended, .cancelled, .failed:
                guard draggingIndex != nil else { return }
                endDrag(map: map, fallbackGlobalPoint: gesture.location(in: nil))
            default:
                break
            }
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard parent.isEditable, parent.dragModeEnabled, let map = mapView else { return }
            switch gesture.state {
            case .began:
                guard draggingIndex == nil else { return }
                let point = gesture.location(in: map)
                guard let index = nearestIndex(to: point, map: map, maxDistance: 54) else { return }
                beginDrag(index: index, coordinate: coordinate(at: point, map: map), map: map)
            case .changed:
                guard draggingIndex != nil else { return }
                let point = gesture.location(in: map)
                applyDragUpdate(
                    coordinate: coordinate(at: point, map: map),
                    globalPoint: gesture.location(in: nil),
                    map: map
                )
            case .ended, .cancelled, .failed:
                guard draggingIndex != nil else { return }
                endDrag(map: map, fallbackGlobalPoint: gesture.location(in: nil))
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UITapGestureRecognizer {
                #if DEBUG
                if !parent.isEditable && parent.isDebugTapToMove { return true }
                #endif
                return parent.isEditable
            }
            if gestureRecognizer is UILongPressGestureRecognizer {
                return parent.isEditable
            }
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let map = mapView else {
                return true
            }
            guard parent.isEditable, parent.dragModeEnabled, parent.selectedIndex != nil else { return false }
            let point = pan.location(in: map)
            return nearestIndex(to: point, map: map, maxDistance: 54) != nil
        }

        // MARK: 摇杆拖动（按住按钮滑动）

        func beginJoystickDrag(globalIndex: Int, startGlobal: CGPoint) {
            guard parent.isEditable,
                  let map = mapView,
                  draggingIndex == nil,
                  let item = parent.items.first(where: { $0.globalIndex == globalIndex }) else { return }

            let screenPoint = map.convert(item.coordinateOnMap, toPointTo: map)
            joystickBaseWindowPoint = map.convert(screenPoint, to: nil)
            joystickStartGlobal = startGlobal
            beginDrag(index: globalIndex, coordinate: item.coordinateOnMap, map: map)
        }

        func updateJoystickDrag(global: CGPoint) {
            guard let map = mapView,
                  draggingIndex != nil,
                  let base = joystickBaseWindowPoint,
                  let start = joystickStartGlobal else { return }

            let targetWindow = CGPoint(
                x: base.x + (global.x - start.x),
                y: base.y + (global.y - start.y)
            )
            let targetInMap = map.convert(targetWindow, from: nil)
            let coord = map.convert(targetInMap, toCoordinateFrom: map)
            // 摇杆模式下手指始终停在按钮上，取消区必须按「目标点落点」判定
            applyDragUpdate(coordinate: coord, globalPoint: targetWindow, map: map)
        }

        func endJoystickDrag(cancelled: Bool = false) {
            guard let map = mapView, draggingIndex != nil else { return }
            joystickBaseWindowPoint = nil
            joystickStartGlobal = nil
            endDrag(map: map, fallbackGlobalPoint: lastPointWindow ?? .zero, forceCancel: cancelled)
        }

        // MARK: 拖动

        private func beginDrag(index: Int, coordinate: CLLocationCoordinate2D, map: MKMapView) {
            draggingIndex = index
            draggingCoordinate = coordinate
            lastCancelState = false
            lastPointWindow = map.convert(map.convert(coordinate, toPointTo: map), to: nil)
            map.isScrollEnabled = false
            let label = parent.items.first(where: { $0.globalIndex == index }).map { Self.clockText(for: $0) } ?? ""
            setSelectionAnnotation(coordinate: coordinate, label: label)
            rebuildTempOverlays(map: map)
            parent.onDragBegan(index)
        }

        /// 统一入口：地图直接拖动与摇杆拖动都走这里。
        /// globalPoint 传的是「拖动目标点此刻的全局屏幕位置」，
        /// 这样两种交互的取消区判定完全一致。
        private func applyDragUpdate(coordinate: CLLocationCoordinate2D, globalPoint: CGPoint, map: MKMapView) {
            guard draggingIndex != nil else { return }
            draggingCoordinate = coordinate
            lastPointWindow = globalPoint
            selectionAnnotation?.coordinate = coordinate
            rebuildTempOverlays(map: map)

            let overCancel = isInCancelZone(globalPoint)
            lastCancelState = overCancel
            parent.onDragMoved(coordinate, overCancel)
        }

        private func endDrag(map: MKMapView, fallbackGlobalPoint: CGPoint, forceCancel: Bool = false) {
            guard let index = draggingIndex else { return }
            let coordinate = draggingCoordinate
            // 松手瞬间用全局坐标重新判定一次，避免最后一次 changed 未送达
            let shouldCancel = forceCancel || isInCancelZone(lastPointWindow ?? fallbackGlobalPoint)

            clearTempOverlays(map: map)
            draggingIndex = nil
            draggingCoordinate = nil
            joystickBaseWindowPoint = nil
            joystickStartGlobal = nil
            lastPointWindow = nil
            lastCancelState = false
            map.isScrollEnabled = !(parent.isEditable && parent.dragModeEnabled)

            let original = parent.items.first(where: { $0.globalIndex == index })?.coordinateOnMap

            if shouldCancel {
                selectionAnnotation?.coordinate = original ?? coordinate ?? map.centerCoordinate
                parent.onDragEnded(index, original ?? coordinate ?? map.centerCoordinate, true)
            } else if let coordinate {
                selectionAnnotation?.coordinate = coordinate
                parent.onDragEnded(index, coordinate, false)
            } else {
                selectionAnnotation?.coordinate = original ?? map.centerCoordinate
                parent.onDragEnded(index, original ?? map.centerCoordinate, true)
            }
        }

        /// 取消区判定：使用 bridge 里的实时帧（全局坐标，已外扩 10pt）
        private func isInCancelZone(_ point: CGPoint) -> Bool {
            guard let zone = bridge?.cancelZone, zone.width > 1, zone.height > 1 else { return false }
            return zone.contains(point)
        }

        private func rebuildTempOverlays(map: MKMapView) {
            clearTempOverlays(map: map)
            guard let index = draggingIndex,
                  let coordinate = draggingCoordinate,
                  let position = parent.items.firstIndex(where: { $0.globalIndex == index }) else { return }
            let currentChunkID = parent.items[position].chunkID

            var coords: [CLLocationCoordinate2D] = []
            if position > 0, parent.items[position - 1].chunkID == currentChunkID {
                coords.append(parent.items[position - 1].coordinateOnMap)
            }
            coords.append(coordinate)
            if position + 1 < parent.items.count, parent.items[position + 1].chunkID == currentChunkID {
                coords.append(parent.items[position + 1].coordinateOnMap)
            }
            guard coords.count >= 2 else { return }

            var line = coords
            let polyline = StyledPolyline(coordinates: &line, count: line.count)
            polyline.color = UIColor.systemOrange
            polyline.isDashed = true
            polyline.lineWidth = 3
            map.addOverlay(polyline, level: .aboveLabels)
            tempOverlays.append(polyline)
        }

        private func clearTempOverlays(map: MKMapView) {
            guard !tempOverlays.isEmpty else { return }
            map.removeOverlays(tempOverlays)
            tempOverlays.removeAll()
        }

        // MARK: 绘制

        func rebuildBase(
            map: MKMapView,
            chunks: [TrackChunk],
            stays: [Stay],
            pendingPoints: [TrackPoint],
            showsDots: Bool
        ) {
            clearTempOverlays(map: map)

            var lines: [DayTrackOverlay.Line] = []
            var dots: [CLLocationCoordinate2D] = []
            var dotRuns: [DayTrackOverlay.DotRun] = []
            var previousLast: (point: TrackPoint, source: String?)?

            for chunk in chunks {
                let points = chunk.points
                guard !points.isEmpty else { continue }
                var coords = points.map { $0.coordinate.onMap }
                // 写入时相邻两段已不再共用边界点，这里把上一段的末点接到本段线头：
                // 时间上紧挨着的两段（同来源、间隔 ≤ 60 秒）在地图上仍然连成一条线；
                // 中间隔了停留或断档的保持断开。
                if let previous = previousLast,
                   let first = points.first,
                   TrackChunkSource.isSame(previous.source, chunk.sourceRaw) {
                    let gap = first.timestamp.timeIntervalSince(previous.point.timestamp)
                    let moved = previous.point.latitude != first.latitude || previous.point.longitude != first.longitude
                    if gap >= -1, gap <= 60, moved {
                        coords.insert(previous.point.coordinate.onMap, at: 0)
                    }
                }
                if let last = points.last { previousLast = (last, chunk.sourceRaw) }
                let color = chunk.mode.uiColor
                lines.append(DayTrackOverlay.Line(
                    coords: coords,
                    color: color,
                    dashed: chunk.mode == .subway || chunk.mode == .flying,
                    width: 4.5
                ))
                if showsDots {
                    let start = dots.count
                    dots.append(contentsOf: points.map { $0.coordinate.onMap })
                    dotRuns.append(DayTrackOverlay.DotRun(range: start..<dots.count, color: color))
                }
            }

            if pendingPoints.count >= 2 {
                let coords = pendingPoints.map { $0.coordinate.onMap }
                lines.append(DayTrackOverlay.Line(coords: coords, color: .systemBlue, dashed: false, width: 4.5))
                if showsDots {
                    let start = dots.count
                    dots.append(contentsOf: coords)
                    dotRuns.append(DayTrackOverlay.DotRun(range: start..<dots.count, color: .systemBlue))
                }
            }

            let oldTrack = trackOverlay
            if !lines.isEmpty || !dots.isEmpty {
                let overlay = DayTrackOverlay(lines: lines, dots: dots, dotRuns: dotRuns)
                if let selected = parent.selectedIndex,
                   let item = parent.items.first(where: { $0.globalIndex == selected }) {
                    overlay.emphasizedCoordinate = item.coordinateOnMap
                }
                map.addOverlay(overlay, level: .aboveRoads)
                trackOverlay = overlay
            } else {
                trackOverlay = nil
            }
            if let oldTrack {
                map.removeOverlay(oldTrack)
            }

            // 增量更新停留标注，回放期间不重复移除/添加未变化的停留点，避免气泡指针闪烁
            let newIDs = Set(stays.map(\.id))
            let staleIDs = stayAnnotations.keys.filter { !newIDs.contains($0) }
            if !staleIDs.isEmpty {
                let toRemove = staleIDs.compactMap { stayAnnotations.removeValue(forKey: $0) }
                map.removeAnnotations(toRemove)
            }
            var toAdd: [StayAnnotation] = []
            var toReplace: [StayAnnotation] = []
            for stay in stays {
                let display = parent.stayDisplayCoordinates[stay.id]
                if let existing = stayAnnotations[stay.id] {
                    // 落点变了（改了地点规则圆心 / 停留质心收敛）必须重画：标注的 coordinate 是 init 时定死的
                    let expected = (display ?? stay.coordinate).onMap
                    guard existing.coordinate.latitude != expected.latitude
                        || existing.coordinate.longitude != expected.longitude else { continue }
                    stayAnnotations.removeValue(forKey: stay.id)
                    toReplace.append(existing)
                }
                let ann = StayAnnotation(stay: stay, displayCoordinate: display)
                stayAnnotations[stay.id] = ann
                toAdd.append(ann)
            }
            if !toReplace.isEmpty {
                map.removeAnnotations(toReplace)
            }
            if !toAdd.isEmpty {
                map.addAnnotations(toAdd)
            }
        }

        func fitAll(map: MKMapView, items: [EditablePointItem], stays: [Stay], pendingPoints: [TrackPoint], currentLocation: CLLocation?, animated: Bool) {
            var coords = items.map { $0.coordinateOnMap }
            coords.append(contentsOf: pendingPoints.map { $0.coordinate.onMap })
            coords.append(contentsOf: stays.map { $0.coordinate.onMap })
            if let loc = currentLocation {
                coords.append(loc.coordinate.onMap)
            }
            guard let region = MKCoordinateRegion.safeFitting(coords, paddingFactor: 1.5, minDelta: 0.006) else { return }
            // 中国区苹果地图使用高德 2D 平面墨卡托底图，竖屏最大缩放跨度约 80°~90° 经度；
            // 若当天含跨太平洋/跨洲航线（经度跨度 > 80°），强行居中会卡在空海洋中，
            // 优先聚焦到最新停留点附近的地面实测轨迹簇，让用户第一眼看到清晰路线。
            if region.span.longitudeDelta > 80.0 {
                let anchor = currentLocation?.coordinate.onMap
                    ?? pendingPoints.last?.coordinate.onMap
                    ?? stays.last?.coordinate.onMap
                    ?? items.last?.coordinateOnMap
                if let anchor {
                    let groundCoords = items
                        .filter { $0.mode != .flying }
                        .map { $0.coordinateOnMap }
                        + pendingPoints.map { $0.coordinate.onMap }
                        + stays.map { $0.coordinate.onMap }
                    let localCluster = groundCoords.filter {
                        abs($0.latitude - anchor.latitude) < 15.0 && abs($0.longitude - anchor.longitude) < 20.0
                    }
                    if let localRegion = MKCoordinateRegion.safeFitting(localCluster.isEmpty ? [anchor] : localCluster, paddingFactor: 1.5, minDelta: 0.008) {
                        applyRegionWithSafeInsets(localRegion, to: map, animated: animated)
                        return
                    }
                }
            }
            applyRegionWithSafeInsets(region, to: map, animated: animated)
        }

        private func applyRegionWithSafeInsets(_ region: MKCoordinateRegion, to map: MKMapView, animated: Bool) {
            let topLeft = CLLocationCoordinate2D(
                latitude: min(85, region.center.latitude + region.span.latitudeDelta / 2),
                longitude: max(-180, region.center.longitude - region.span.longitudeDelta / 2)
            )
            let bottomRight = CLLocationCoordinate2D(
                latitude: max(-85, region.center.latitude - region.span.latitudeDelta / 2),
                longitude: min(180, region.center.longitude + region.span.longitudeDelta / 2)
            )
            let p1 = MKMapPoint(topLeft)
            let p2 = MKMapPoint(bottomRight)
            let rect = MKMapRect(
                x: min(p1.x, p2.x),
                y: min(p1.y, p2.y),
                width: max(1, abs(p2.x - p1.x)),
                height: max(1, abs(p2.y - p1.y))
            )
            let insets = UIEdgeInsets(top: 150, left: 32, bottom: 96, right: 60)
            map.setVisibleMapRect(rect, edgePadding: insets, animated: animated)
        }

        func followReplay(head: CLLocationCoordinate2D, map: MKMapView, forceZoomToken: Int) {
            let now = CACurrentMediaTime()
            if forceZoomToken != lastReplayFollowToken {
                lastReplayFollowToken = forceZoomToken
                lastReplayPanTime = now
                let curSpan = map.region.span
                if curSpan.latitudeDelta > 0.06 || curSpan.longitudeDelta > 0.06 {
                    let region = MKCoordinateRegion(center: head, span: MKCoordinateSpan(latitudeDelta: 0.035, longitudeDelta: 0.035))
                    map.setRegion(region, animated: true)
                } else {
                    map.setCenter(head, animated: true)
                }
                return
            }
            guard now - lastReplayPanTime >= 0.16 else { return }
            let pt = map.convert(head, toPointTo: map)
            let distFromCenter = hypot(pt.x - map.bounds.midX, pt.y - map.bounds.midY)
            if distFromCenter > 10 {
                lastReplayPanTime = now
                map.setCenter(head, animated: true)
            }
        }

        /// 编辑态把目标点放到「上方可见地图区域」的纵向中央，
        /// 避免被中部操作卡片与底部点位列表遮住。
        func centerOnPoint(_ index: Int, map: MKMapView, animated: Bool) {
            guard let item = parent.items.first(where: { $0.globalIndex == index }) else { return }
            let coord = item.coordinateOnMap
            guard parent.isEditable else {
                map.setCenter(coord, animated: animated)
                return
            }
            let span = map.region.span
            let latOffset = max(0.00002, span.latitudeDelta * 0.24)
            let target = CLLocationCoordinate2D(
                latitude: coord.latitude - latOffset,
                longitude: coord.longitude
            )
            map.setCenter(target, animated: animated)
        }

        func syncSelection(map: MKMapView, selectedIndex: Int?, items: [EditablePointItem]) {
            guard draggingIndex == nil else { return }

            let emphasized = selectedIndex.flatMap { index in
                items.first(where: { $0.globalIndex == index })?.coordinateOnMap
            }
            updateEmphasizedDot(map: map, coordinate: emphasized)

            guard let selectedIndex,
                  let item = items.first(where: { $0.globalIndex == selectedIndex }) else {
                if let annotation = selectionAnnotation {
                    map.removeAnnotation(annotation)
                    selectionAnnotation = nil
                }
                return
            }

            if let annotation = selectionAnnotation {
                annotation.coordinate = item.coordinateOnMap
                annotation.label = Self.clockText(for: item)
                if let view = map.view(for: annotation) as? SelectedPointAnnotationView {
                    view.apply(text: annotation.label)
                }
            } else {
                let annotation = SelectedPointAnnotation(coordinate: item.coordinateOnMap, label: Self.clockText(for: item))
                selectionAnnotation = annotation
                map.addAnnotation(annotation)
            }
        }

        /// 抽稀绘制时，选中点必须无条件画出来，所以把它的坐标同步给 overlay 并触发重绘
        private func updateEmphasizedDot(map: MKMapView, coordinate: CLLocationCoordinate2D?) {
            guard let overlay = map.overlays.compactMap({ $0 as? DayTrackOverlay }).first else { return }
            let changed: Bool
            switch (overlay.emphasizedCoordinate, coordinate) {
            case (nil, nil):
                changed = false
            case let (old?, new?):
                changed = abs(old.latitude - new.latitude) > 1e-9 || abs(old.longitude - new.longitude) > 1e-9
            default:
                changed = true
            }
            guard changed else { return }
            overlay.emphasizedCoordinate = coordinate
            map.renderer(for: overlay)?.setNeedsDisplay()
        }

        private func setSelectionAnnotation(coordinate: CLLocationCoordinate2D, label: String) {
            if let annotation = selectionAnnotation {
                annotation.coordinate = coordinate
                annotation.label = label
            } else {
                let annotation = SelectedPointAnnotation(coordinate: coordinate, label: label)
                selectionAnnotation = annotation
                mapView?.addAnnotation(annotation)
            }
        }

        // MARK: 工具

        private func nearestIndex(to point: CGPoint, map: MKMapView, maxDistance: CGFloat) -> Int? {
            var bestIndex: Int?
            var bestDistance = maxDistance
            for item in parent.items {
                let projected = map.convert(item.coordinateOnMap, toPointTo: map)
                let distance = hypot(projected.x - point.x, projected.y - point.y)
                if distance <= bestDistance {
                    bestDistance = distance
                    bestIndex = item.globalIndex
                }
            }
            return bestIndex
        }

        private func coordinate(at point: CGPoint, map: MKMapView) -> CLLocationCoordinate2D {
            map.convert(point, toCoordinateFrom: map)
        }

        private static let clockFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return f
        }()

        private static func clockText(for item: EditablePointItem) -> String {
            clockFormatter.string(from: item.point.timestamp)
        }

        // MARK: MKMapViewDelegate

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            guard parent.isFollowingReplay else { return }
            let userInteracted = mapView.subviews.first?.gestureRecognizers?.contains(where: {
                $0.state == .began || $0.state == .changed
            }) ?? false
            if userInteracted {
                DispatchQueue.main.async {
                    self.parent.isFollowingReplay = false
                }
            }
        }

        func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
            if mode == .none, parent.isFollowingUser {
                DispatchQueue.main.async {
                    self.parent.isFollowingUser = false
                }
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            #if DEBUG
            if let circle = overlay as? DebugAccuracyCircle {
                let r = MKCircleRenderer(circle: circle)
                r.fillColor = circle.strokeUIColor.withAlphaComponent(0.12)
                r.strokeColor = circle.strokeUIColor.withAlphaComponent(0.65)
                r.lineWidth = 1.5
                return r
            }
            #endif
            if let track = overlay as? DayTrackOverlay {
                return DayTrackOverlayRenderer(overlay: track)
            }
            if let polyline = overlay as? StyledPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = polyline.color
                renderer.lineWidth = polyline.lineWidth
                renderer.lineCap = .round
                renderer.lineJoin = .round
                if polyline.isDashed { renderer.lineDashPattern = [6, 6] }
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            #if DEBUG
            if let debugAnn = annotation as? DebugCursorAnnotation {
                let id = "debugCursor"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? DebugCursorAnnotationView)
                    ?? DebugCursorAnnotationView(annotation: debugAnn, reuseIdentifier: id)
                view.annotation = debugAnn
                view.applyStyle(from: debugAnn)
                return view
            }
            #endif
            if let selected = annotation as? SelectedPointAnnotation {
                let identifier = "selectedPoint"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? SelectedPointAnnotationView)
                    ?? SelectedPointAnnotationView(annotation: selected, reuseIdentifier: identifier)
                view.annotation = selected
                view.apply(text: selected.label)
                return view
            }
            if let stayAnnotation = annotation as? StayAnnotation {
                let identifier = "stayPin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: stayAnnotation, reuseIdentifier: identifier)
                view.annotation = stayAnnotation
                view.markerTintColor = UIColor(stayAnnotation.stay.categoryDisplayTint)
                view.glyphImage = UIImage(systemName: stayAnnotation.stay.categoryDisplaySymbol)
                view.canShowCallout = true
                view.displayPriority = .defaultHigh
                return view
            }
            return nil
        }
    }
}

