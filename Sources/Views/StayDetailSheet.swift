import SwiftUI
import MapKit
import CoreLocation
import UIKit

/// Rond-inspired Stay Detail Sheet (iOS 16 compatible):
/// - No separate edit page: tap Category, Place Name, or Time directly to edit.
/// - Top Rond-style map with active radius circle + floating category badge; tap map to open PlaceRule adjustment page.
/// - Top-right `...` menu holds Hide in Share/Export and Delete.
struct StayDetailSheet: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger
    @EnvironmentObject private var engine: LocationEngine
    @Environment(\.dismiss) private var dismiss

    let stay: Stay
    var showsDayLink: Bool = false
    /// 从地点到访清单（已在 PlaceRuleEditorSheet 内）打开时禁用再次弹出地点选项，防止循环多层 Sheet 嵌套
    var allowsPlaceRuleEdit: Bool = true

    private enum SheetKind {
        case noteComposer
        case renamePlace
        case adjustTime
        case placeRule
        case splitStay
        #if DEBUG
        case debugRawAppleData
        #endif
    }

    private struct ActiveSheet: Identifiable {
        let id = UUID()
        let kind: SheetKind
    }

    private struct PendingPlaceUpdate: Identifiable {
        let id = UUID()
        let stay: Stay
        let nearbyCount: Int
        let name: String?
        let categoryRaw: String?
        let updateCategory: Bool
        let coordinate: CLLocationCoordinate2D?
        let street: String?
        let placeName: String?
    }

    private enum ActiveDialog: Identifiable {
        case deleteStay
        case confirmScope(PendingPlaceUpdate)
        case gcj02ToWgs84(Stay, CLLocationCoordinate2D, Double)

        var id: String {
            switch self {
            case .deleteStay: return "deleteStay"
            case .confirmScope(let p): return "scope.\(p.id.uuidString)"
            case .gcj02ToWgs84(let s, _, _): return "gcj02.\(s.id.uuidString)"
            }
        }

        var title: String {
            switch self {
            case .deleteStay: return "删除这条停留记录？"
            case .confirmScope: return "是否同步更新附近历史记录？"
            case .gcj02ToWgs84: return "火星坐标纠偏（GCJ-02 → WGS-84）"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var activeDialog: ActiveDialog?
    @State private var pendingRenameCandidate: (stay: Stay, candidate: PlaceCandidate)?
    @State private var photos: [PhotoPreviewItem] = []
    @State private var calendarExportMessage: String?
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared

    enum PlaceKind: String, CaseIterable, Identifiable {
        case none, home, work, school, restaurant, cafe, mall, hotel, sight
        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: return "无类型"
            case .sight: return "景点"
            case .home: return "家"
            case .school: return "学校"
            case .work: return "公司"
            case .mall: return "商场"
            case .restaurant: return "餐厅"
            case .cafe: return "咖啡厅"
            case .hotel: return "酒店"
            }
        }

        var defaultName: String {
            switch self {
            case .home: return "家"
            case .school: return "学校"
            case .work: return "公司"
            default: return ""
            }
        }

        var symbol: String {
            switch self {
            case .none: return "minus.circle"
            case .sight: return "binoculars.fill"
            case .home: return "house.fill"
            case .school: return "graduationcap.fill"
            case .work: return "briefcase.fill"
            case .mall: return "bag.fill"
            case .restaurant: return "fork.knife"
            case .cafe: return "cup.and.saucer.fill"
            case .hotel: return "bed.double.fill"
            }
        }
    }

    private var liveStay: Stay {
        store.stays.first(where: { $0.id == stay.id }) ?? stay
    }

    var body: some View {
        let current = liveStay
        let rule = store.placeRule(for: current)
        let activeRadius = rule?.radius ?? 150
        let showsRadiusCircle = !(current.isFromPhotos && rule == nil)
        let ruleIsActive = rule?.isActive ?? true
        // ⚠️ 圆心只有在「这条规则确实就是本停留的规则」时才取规则坐标。
        // 原实现无条件 `rule?.coordinate`：停留点落进邻居规则半径（纯距离兜底）时，
        // 详情页的蓝圈就画在**另一个地点**上 —— 用户看到的正是「圈在之前标记过的地方，而不是我实际停留的位置」。
        // 半径与活跃状态仍取规则值（那确实是影响本停留的规则），只有圆心必须落在这条停留自己身上。
        let mapCenter = rule.flatMap { PlaceMatch.sameDisplayName(stay: current, rule: $0) ? $0.coordinate : nil }
            ?? current.coordinate
        let isPrivate = store.isCoordinatePrivate(current.coordinate)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    rondMapHeader(current, centerCoordinate: mapCenter, radius: activeRadius, showsRadius: showsRadiusCircle, isActive: ruleIsActive)

                    rondCoreEditableCard(current)
                        .padding(.horizontal, 16)

                    if let rule {
                        ruleStatusPill(rule)
                            .padding(.horizontal, 16)
                    }

                    if !photos.isEmpty {
                        takenHereCard
                            .padding(.horizontal, 16)
                    }

                    momentCard(current)
                        .padding(.horizontal, 16)

                    skyCard(current)
                        .padding(.horizontal, 16)

                    if showsDayLink {
                        dayRouteLinkCard(current)
                            .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 30)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(Self.headerDateTitle(current.arrival))
            #if DEBUG
            .debugPerfTrackPage("停留详情")
            #endif
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    UIKitToolbarCloseButton {
                        Haptics.selection()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        if allowsPlaceRuleEdit {
                            Button {
                                Haptics.selection()
                                activeSheet = ActiveSheet(kind: .placeRule)
                            } label: {
                                Label("调整地点选项", systemImage: "scope")
                            }
                        }

                        Button {
                            let item = MKMapItem(placemark: MKPlacemark(coordinate: current.coordinate.onMap))
                            item.name = current.displayName
                            item.openInMaps()
                        } label: {
                            Label("在“地图”中打开", systemImage: "map")
                        }

                        Button {
                            Haptics.selection()
                            Task {
                                _ = await tagger.retagWithPOI(stayID: current.id)
                            }
                        } label: {
                            Label("重新识别地点", systemImage: "arrow.clockwise")
                        }
                        .disabled(tagger.isTagging)

                        // 识别错了（一条停留其实去了两个地方）时拆成两条：外沿时间不动，拆完再单独改地点
                        if let dep = current.departure, dep.timeIntervalSince(current.arrival) >= StaySplitSheet.minPartDuration * 2 {
                            Button {
                                Haptics.selection()
                                activeSheet = ActiveSheet(kind: .splitStay)
                            } label: {
                                Label("分割停留", systemImage: "scissors")
                            }
                        }

                        if ChinaCoordinates.isInMainland(current.coordinate) {
                            Button {
                                Haptics.selection()
                                let corrected = current.coordinate.asGPS
                                let offset = CLLocation(latitude: current.latitude, longitude: current.longitude)
                                    .distance(from: CLLocation(latitude: corrected.latitude, longitude: corrected.longitude))
                                activeDialog = .gcj02ToWgs84(current, corrected, offset)
                            } label: {
                                Text("火星坐标纠偏")
                                Text("GCJ-02 → WGS-84")
                                Image(systemName: "location.north.line")
                            }
                        }

                        #if DEBUG
                        Button {
                            Haptics.selection()
                            activeSheet = ActiveSheet(kind: .debugRawAppleData)
                        } label: {
                            Label("查看苹果原始返回数据", systemImage: "ladybug")
                        }
                        #endif

                        if CalendarExportService.shared.showActionInStayDetail, current.departure != nil {
                            Button {
                                Haptics.selection()
                                Task { @MainActor in
                                    let result = await CalendarExportService.shared.exportSingleStay(current)
                                    if result.success { Haptics.success() }
                                    calendarExportMessage = result.message
                                }
                            } label: {
                                Label("导出至日历", systemImage: "calendar.badge.plus")
                            }
                        }

                        Divider()

                        Button {
                            togglePrivacyZone(for: current)
                        } label: {
                            Label(
                                isPrivate ? "取消分享/导出时隐藏" : "分享和导出时隐藏这里",
                                systemImage: isPrivate ? "eye" : "eye.slash"
                            )
                        }

                        Divider()

                        Button(role: .destructive) {
                            activeDialog = .deleteStay
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                    }
                }
            }
            .sheet(item: $activeSheet, onDismiss: {
                activeSheet = nil
                if let pending = pendingRenameCandidate {
                    pendingRenameCandidate = nil
                    PresentationScheduler.whenReady {
                        requestPlaceUpdate(
                            for: pending.stay,
                            name: pending.candidate.name,
                            categoryRaw: pending.candidate.replacesLocation ? pending.candidate.categoryRaw : pending.stay.categoryRaw,
                            updateCategory: pending.candidate.replacesLocation,
                            coordinate: pending.candidate.replacesLocation ? pending.candidate.coordinate : nil,
                            street: pending.candidate.replacesLocation ? pending.candidate.street : nil,
                            placeName: pending.candidate.replacesLocation ? pending.candidate.name : nil
                        )
                    }
                }
            }) { sheet in
                switch sheet.kind {
                case .noteComposer:
                    StayNoteComposerSheet(stay: current) { savedNote, savedMood in
                        var updated = current
                        updated.note = savedNote.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        updated.moodRaw = savedMood?.rawValue
                        store.upsertStay(updated)
                        Haptics.success()
                    }
                case .renamePlace:
                    StayChangePlaceSheet(stay: current) { candidate in
                        pendingRenameCandidate = (current, candidate)
                    }
                case .adjustTime:
                    StayTimeAdjustSheet(stay: current) { newArrival, newDeparture in
                        var updated = current
                        updated.arrival = newArrival
                        updated.departure = newDeparture
                        store.upsertStay(updated)
                        Haptics.success()
                    }
                case .placeRule:
                    // ⚠️ 必须把本页已经算好的 `rule` 传进去。
                    // 详情页的「活跃地点 / 已关闭自动吸附」状态条显示的就是 `rule`，
                    // 而编辑器原先不收 explicitRuleID、会用 `store.placeRule(for:)` 再反查一次；
                    // 反查在两条规则半径重叠、或停留被邻居规则认领时可能得到**另一条**规则，
                    // 于是「页面上显示的是 A、点进去编辑的却是 B」，在 B 里保存还会改写 A 的名称与本停留的坐标。
                    // 传 ID 后编辑器按 ID 加载，与本页显示的规则严格一致。
                    PlaceRuleEditorSheet(stay: current, explicitRuleID: rule?.id)
                case .splitStay:
                    StaySplitSheet(stay: current) { splitDate, first, second in
                        splitStay(current, at: splitDate, first: first, second: second)
                    }
                #if DEBUG
                case .debugRawAppleData:
                    DebugAppleRawDataSheet(stay: current)
                #endif
                }
            }
            .confirmationDialog(
                activeDialog?.title ?? "",
                isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
                titleVisibility: .visible,
                presenting: activeDialog
            ) { dialog in
                switch dialog {
                case .deleteStay:
                    Button("删除", role: .destructive) {
                        let targetID = current.id
                        activeDialog = nil
                        Haptics.success()
                        // 先等 confirmationDialog 退场完成再关闭 StayDetailSheet，退场后再写库刷新，避免三者同帧死锁
                        PresentationScheduler.afterDismiss {
                            dismiss()
                            PresentationScheduler.afterDismiss {
                                store.deleteStay(id: targetID)
                                engine.handleDeletedStay(id: targetID)
                            }
                        }
                    }
                case .confirmScope(let pending):
                    Button("仅修改这一次") {
                        store.updateSingleStay(
                            pending.stay,
                            to: pending.name,
                            categoryRaw: pending.categoryRaw,
                            updateCategory: pending.updateCategory,
                            note: pending.stay.note,
                            coordinate: pending.coordinate,
                            street: pending.street,
                            placeName: pending.placeName
                        )
                        activeDialog = nil
                        Haptics.success()
                    }
                    Button("同时更新附近 \(pending.nearbyCount) 条历史记录") {
                        store.renameNearby(
                            pending.stay,
                            to: pending.name,
                            categoryRaw: pending.categoryRaw,
                            updateCategory: pending.updateCategory,
                            note: pending.stay.note,
                            coordinate: pending.coordinate,
                            street: pending.street,
                            placeName: pending.placeName
                        )
                        activeDialog = nil
                        Haptics.success()
                    }
                case .gcj02ToWgs84(let targetStay, let corrected, _):
                    Button("纠偏并重新识别地点") {
                        activeDialog = nil
                        applyGCJ02Correction(for: targetStay, to: corrected, retag: true)
                    }
                    Button("仅纠偏坐标（保留名称）") {
                        activeDialog = nil
                        applyGCJ02Correction(for: targetStay, to: corrected, retag: false)
                    }
                }
                Button("取消", role: .cancel) { activeDialog = nil }
            } message: { dialog in
                switch dialog {
                case .deleteStay:
                    Text("轨迹会保留，只删除这个地点的停留记录。")
                case .confirmScope(let pending):
                    Text("附近已有 \(pending.nearbyCount) 条历史到访记录。若只是本次识别到了相邻地点，请选择「仅修改这一次」，避免改动历史记录。")
                case .gcj02ToWgs84(_, _, let offsetMeters):
                    Text("将该停留点坐标从火星坐标反解为标准 WGS-84（预计偏移约 \(Int(offsetMeters.rounded())) 米）。仅用于修复国内手动补定位或火星坐标导入偏移，请勿对已正常的记录重复纠偏。")
                }
            }
            .alert("导出至日历", isPresented: Binding(
                get: { calendarExportMessage != nil },
                set: { if !$0 { calendarExportMessage = nil } }
            )) {
                Button("好的", role: .cancel) { calendarExportMessage = nil }
            } message: {
                Text(calendarExportMessage ?? "")
            }
            .task(id: "\(current.id.uuidString)|\(store.placesRevision)|\(store.chunksRevision)") {
                let dayStays = store.stays(on: current.arrival)
                // 与今天页时间线同一口径：照片时间落在某段交通里就归交通，落在停留的到达~离开区间内才归停留
                let dayMoves = TimelineBuilder.moveSpans(chunks: store.chunks(on: current.arrival), stays: dayStays)
                let items = await StintPhotoFetcher.shared.stayPhotoItems(for: current, among: dayStays, moves: dayMoves)
                // 任务被取消后仍可能拿到旧结果，不能再写回状态覆盖新一轮任务。
                guard !Task.isCancelled else { return }
                photos = items
            }
        }
    }

    // MARK: - Rond Top Map Header + Floating Category Badge

    private func rondMapHeader(_ current: Stay, centerCoordinate: CLLocationCoordinate2D, radius: Double, showsRadius: Bool, isActive: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack(alignment: .topTrailing) {
                RondStayRadiusMapView(
                    coordinate: centerCoordinate,
                    title: current.displayName,
                    subtitle: Self.regionSubtitle(current),
                    radius: radius,
                    showsRadius: showsRadius,
                    isActive: isActive,
                    driftPoints: [],
                    isInteractive: false
                )
                .frame(height: 256)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard allowsPlaceRuleEdit else { return }
                    Haptics.selection()
                    activeSheet = ActiveSheet(kind: .placeRule)
                }

                // Subtle hint pill indicating map opens PlaceRule adjustment
                if allowsPlaceRuleEdit {
                    HStack(spacing: 4) {
                        Image(systemName: "scope")
                            .font(.caption2.weight(.semibold))
                        Text(showsRadius ? "\(Int(radius.rounded()))米 · 调整" : "调整位置")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                    .foregroundColor(.primary.opacity(0.82))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 12)
                    .padding(.trailing, 14)
                    .allowsHitTesting(false)
                }
            }
            .padding(.bottom, 26)

            // Floating circular category badge overlapping bottom-right of map (Rond signature)
            ZStack {
                Circle()
                    .fill((current.categoryRaw == nil && !current.isLandmark) ? Color(.systemGray) : current.categoryDisplayTint)
                    .frame(width: 66, height: 66)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
                Image(systemName: current.isLandmark ? "star.fill" : PlaceCategory.displaySymbol(forRawValue: current.categoryRaw))
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundColor(.white)
            }
            .padding(.trailing, 20)
            .allowsHitTesting(false)
        }
    }

    // MARK: - Rond Core Directly-Editable Card (Category / Place Name / Time)

    private func rondCoreEditableCard(_ current: Stay) -> some View {
        let hasExplicitCategory = current.categoryRaw != nil || current.isLandmark
        let kindDisplayTitle: String = {
            if !hasExplicitCategory { return "无类型" }
            return current.categoryDisplayTitle
        }()

        return VStack(spacing: 0) {
            // Row 1: Category (Direct inline Menu picker with clear/remove option)
            Menu {
                // 第一层：用户在「设置 → 常用地点类型」里自定义的常用项
                ForEach(categoryPrefs.pinnedEntries) { entry in
                    Button {
                        applyPinnedEntry(entry, for: current)
                    } label: {
                        HStack {
                            Label(entry.title, systemImage: entry.symbol)
                            if current.categoryRaw == entry.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                PlaceCategoryMoreMenu(currentRaw: current.categoryRaw) { selection in
                    switch selection {
                    case .kind(let rawValue):
                        if let kind = PlaceKind(rawValue: rawValue) {
                            applyCategoryChange(kind, for: current)
                        }
                    case .raw(let rawValue):
                        applyCategoryRawChange(rawValue, for: current)
                    }
                }
                Divider()
                Button(role: hasExplicitCategory ? .destructive : nil) {
                    applyCategoryChange(.none, for: current)
                } label: {
                    HStack {
                        Label(hasExplicitCategory ? "清除类型" : "无类型", systemImage: "minus.circle")
                        if !hasExplicitCategory {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            } label: {
                HStack(spacing: 14) {
                    rondRowIcon(hasExplicitCategory ? PlaceCategory.displaySymbol(forRawValue: current.categoryRaw) : "tag")
                    Text(kindDisplayTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundColor(hasExplicitCategory ? .primary : .secondary)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 15)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().padding(.leading, 66)

            // Row 2: Place Name (Tap to rename directly)
            Button {
                Haptics.selection()
                activeSheet = ActiveSheet(kind: .renamePlace)
            } label: {
                HStack(spacing: 14) {
                    rondRowIcon("location.fill")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(current.displayName)
                            .font(.headline)
                            .foregroundColor(.primary)
                            .lineLimit(2)
                        let sub = Self.regionSubtitle(current)
                        if !sub.isEmpty {
                            Text(sub)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().padding(.leading, 66)

            // Row 3: Arrival & Departure Time (Tap to open Rond-style Adjust Date & Time sheet)
            Button {
                Haptics.selection()
                activeSheet = ActiveSheet(kind: .adjustTime)
            } label: {
                HStack(spacing: 14) {
                    rondRowIcon("calendar")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Self.rondTimeRangeText(current))
                            .font(.headline.monospacedDigit())
                            .foregroundColor(.primary)
                            .multilineTextAlignment(.leading)
                        Text(Formatters.duration(current.duration))
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Image(systemName: "clock")
                        .font(.body)
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func rondRowIcon(_ symbol: String) -> some View {
        ZStack {
            Circle()
                .fill(Color(.tertiarySystemFill))
                .frame(width: 36, height: 36)
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.secondary)
        }
    }

    private func ruleStatusPill(_ rule: PlaceRule) -> some View {
        Button {
            guard allowsPlaceRuleEdit else { return }
            Haptics.selection()
            activeSheet = ActiveSheet(kind: .placeRule)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(rule.isActive ? Color.green : Color.secondary)
                    .frame(width: 8, height: 8)
                Text(rule.isActive ? "活跃地点" : "已关闭自动吸附")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                Text("半径 \(Int(rule.radius))m · 最短 \(rule.minDwellMinutes) 分钟")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
                if allowsPlaceRuleEdit {
                    Text("调整")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.accentColor)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!allowsPlaceRuleEdit)
    }

    // MARK: - Secondary Cards (Photos, Mood Note, Sky, Day Link)

    private func cardHeader(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.medium))
            .foregroundColor(.secondary)
            .padding(.leading, 12)
    }

    private var takenHereCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            cardHeader("在这里拍的照片 \(photos.count)")
            StayDetailPhotoStrip(photos: photos)
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func momentCard(_ current: Stay) -> some View {
        let mood = current.moodRaw.flatMap(StayMood.init)
        let noteText = current.note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.selection()
                activeSheet = ActiveSheet(kind: .noteComposer)
            } label: {
                if mood != nil || noteText != nil {
                    HStack(alignment: .center, spacing: 12) {
                        if let mood {
                            AnimatedMoodEmoji(mood: mood, size: 34, isAnimated: true)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            if let noteText {
                                Text(noteText)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if let mood {
                                Text(mood.title)
                                    .font(.body.weight(.medium))
                                    .foregroundColor(.primary)
                            }
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "square.and.pencil")
                            .font(.subheadline)
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    HStack {
                        Text("记录心情")
                            .font(.body)
                            .foregroundColor(.secondary)
                        Spacer()
                        Image(systemName: "square.and.pencil")
                            .font(.subheadline)
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 15)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func skyCard(_ current: Stay) -> some View {
        let sun = SkyAstronomy.sunInfo(date: current.arrival, lat: current.latitude, lon: current.longitude)
        let moon = SkyAstronomy.moonPhase(for: current.arrival)
        let end = current.departure ?? current.arrival
        let caughtSunset: String? = {
            guard let sunsetDate = sun.sunsetDate else { return nil }
            if current.arrival <= sunsetDate && end >= sunsetDate {
                return "日落 \(sun.sunsetText) 时，你正在这里"
            }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 8) {
            cardHeader("那天的天空")
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "sunrise.fill")
                        .foregroundColor(.orange)
                        .frame(width: 24, alignment: .center)
                    Text("日出 – 日落")
                        .foregroundColor(.primary)
                    Spacer()
                    Text(sun.rangeText)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)

                if let caughtSunset {
                    Divider().padding(.leading, 50)
                    HStack(spacing: 10) {
                        Image(systemName: "sunset.fill")
                            .foregroundColor(.orange)
                            .frame(width: 24, alignment: .center)
                        Text(caughtSunset)
                            .font(.subheadline)
                            .foregroundColor(.orange)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                Divider().padding(.leading, 50)
                HStack(spacing: 10) {
                    Image(systemName: moon.symbol)
                        .foregroundColor(.blue)
                        .frame(width: 24, alignment: .center)
                    Text("那晚的月亮")
                        .foregroundColor(.primary)
                    Spacer()
                    Text("\(moon.name) · \(moon.illuminationPercent)%")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func dayRouteLinkCard(_ current: Stay) -> some View {
        NavigationLink {
            DayDetailPage(date: current.arrival)
        } label: {
            HStack {
                Label("查看这一天的轨迹", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.body.weight(.semibold))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Direct Actions

    private static func resolveKind(of stay: Stay) -> PlaceKind {
        if let raw = stay.categoryRaw, let matched = PlaceKind(rawValue: raw) {
            return matched
        }
        return stay.isLandmark ? .sight : .none
    }

    private func requestPlaceUpdate(
        for current: Stay,
        name: String?,
        categoryRaw: String?,
        updateCategory: Bool,
        coordinate: CLLocationCoordinate2D? = nil,
        street: String? = nil,
        placeName: String? = nil
    ) {
        let nearbyCount = store.nearbyOtherStaysCount(for: current)
        if nearbyCount > 0 {
            activeDialog = .confirmScope(PendingPlaceUpdate(
                stay: current,
                nearbyCount: nearbyCount,
                name: name,
                categoryRaw: categoryRaw,
                updateCategory: updateCategory,
                coordinate: coordinate,
                street: street,
                placeName: placeName
            ))
        } else {
            store.updateSingleStay(
                current,
                to: name,
                categoryRaw: categoryRaw,
                updateCategory: updateCategory,
                note: current.note,
                coordinate: coordinate,
                street: street,
                placeName: placeName
            )
            Haptics.success()
        }
    }

    private func applyCategoryChange(_ newKind: PlaceKind, for current: Stay) {
        let prevKind = Self.resolveKind(of: current)
        var cleanedName = (current.customName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if newKind != prevKind && !prevKind.defaultName.isEmpty && cleanedName == prevKind.defaultName {
            cleanedName = ""
        }
        let finalName = cleanedName.isEmpty ? (newKind.defaultName.nilIfEmpty ?? nil) : cleanedName
        let catRaw: String? = newKind == .none ? nil : newKind.rawValue
        requestPlaceUpdate(for: current, name: finalName, categoryRaw: catRaw, updateCategory: true)
    }

    /// 应用「更多类型」里选择的苹果原生类型（只改类型，不改名称）
    private func applyCategoryRawChange(_ rawValue: String, for current: Stay) {
        requestPlaceUpdate(for: current, name: current.customName, categoryRaw: rawValue, updateCategory: true)
    }

    /// 应用第一层菜单里的常用类型（内置类型走改名逻辑，原生类型只改类型）
    private func applyPinnedEntry(_ entry: PlaceTypeEntry, for current: Stay) {
        if let kindRaw = entry.kindRawValue, let kind = PlaceKind(rawValue: kindRaw) {
            applyCategoryChange(kind, for: current)
        } else {
            applyCategoryRawChange(entry.id, for: current)
        }
    }

    private func applyGCJ02Correction(for current: Stay, to corrected: CLLocationCoordinate2D, retag: Bool) {
        guard CLLocationCoordinate2DIsValid(corrected),
              corrected.latitude.isFinite,
              corrected.longitude.isFinite else { return }
        var updated = store.stays.first(where: { $0.id == current.id }) ?? current
        updated.latitude = corrected.latitude
        updated.longitude = corrected.longitude
        let hasCustomName = updated.customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        var matchedRule = false
        if retag && !hasCustomName {
            if let rule = store.activePlaceRule(containing: updated.location) {
                store.applyKnownName(to: &updated, preferredRule: rule)
                matchedRule = true
            } else {
                updated.placeName = nil
                updated.street = nil
                updated.tagState = .pending
            }
        }
        store.upsertStay(updated)
        Haptics.success()
        if retag && !hasCustomName && !matchedRule {
            let stayID = updated.id
            Task {
                _ = await tagger.retagWithPOI(stayID: stayID)
            }
        }
    }

    /// 把一条停留按分割点拆成两条（参考 Rond「划分为多活动」）。
    ///
    /// - 第一段沿用原记录：ID、照片、备注都不动，只是离开时间收到分割点；
    /// - 第二段是同内容的新记录：到达时间从分割点开始，离开时间保持原值；
    /// - 两段的外沿时间不变，所以分割后不需要再手动改时间；
    /// - 地点与类型可以在分割页就地改（`first` / `second`），不改就沿用原记录。
    private func splitStay(
        _ target: Stay,
        at splitDate: Date,
        first: StaySplitSheet.PartOverride,
        second: StaySplitSheet.PartOverride
    ) {
        guard let departure = target.departure else { return }
        let total = departure.timeIntervalSince(target.arrival)
        guard total >= StaySplitSheet.minPartDuration * 2,
              splitDate.timeIntervalSince(target.arrival) >= StaySplitSheet.minPartDuration,
              departure.timeIntervalSince(splitDate) >= StaySplitSheet.minPartDuration else {
            Haptics.warning()
            return
        }
        let ratio = SafeNumber.unit(splitDate.timeIntervalSince(target.arrival) / total)
        let firstSamples = min(max(1, SafeNumber.int(Double(target.sampleCount) * ratio)), max(1, target.sampleCount - 1))

        var part1 = target
        part1.departure = splitDate
        part1.sampleCount = firstSamples
        applySplitOverride(first, to: &part1)
        var part2 = target
        part2.id = UUID()
        part2.arrival = splitDate
        part2.sampleCount = max(1, target.sampleCount - firstSamples)
        applySplitOverride(second, to: &part2)

        // 两条记录首尾相接（不重叠），用批量写入避免触发重叠清理逻辑
        guard store.updateStaysBatch([part1, part2]) else {
            Haptics.warning()
            return
        }
        Haptics.success()
    }

    /// 把分割页里选的地点/类型落到这一段上
    private func applySplitOverride(_ override: StaySplitSheet.PartOverride, to stay: inout Stay) {
        if let place = override.place {
            stay.customName = place.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            stay.isUserLabeled = true
            if place.replacesLocation {
                stay.latitude = place.coordinate.latitude
                stay.longitude = place.coordinate.longitude
                if let street = place.street, !street.isEmpty { stay.street = street }
                stay.placeName = place.name
            }
        }
        if override.categoryChosen {
            stay.categoryRaw = override.categoryRaw
            stay.isLandmark = override.isLandmark
            if override.categoryRaw != nil { stay.isUserLabeled = true }
        }
    }

    private func togglePrivacyZone(for current: Stay) {
        if let existing = store.privacyZone(containing: current.coordinate) {
            store.deletePrivacyZone(id: existing.id)
        } else {
            store.upsertPrivacyZone(PrivacyZone(
                name: current.displayName,
                latitude: current.latitude,
                longitude: current.longitude,
                radius: 300
            ))
        }
        Haptics.selection()
    }

    // MARK: - Formatters

    private static func headerDateTitle(_ date: Date) -> String {
        Formatters.string(date, format: "M月d日 EEE")
    }

    private static func regionSubtitle(_ stay: Stay) -> String {
        let cityPart = stay.cityDistrictText ?? stay.city
        let tailPart: String? = {
            if let street = stay.street?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               street != stay.displayName {
                return street
            }
            return stay.district == nil ? (stay.region ?? stay.country) : nil
        }()
        let parts = [cityPart, tailPart]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            .removingDuplicates()
        if parts.isEmpty { return stay.subtitle ?? "" }
        return parts.joined(separator: " ")
    }

    private static func rondTimeRangeText(_ stay: Stay) -> String {
        let startStr = Formatters.string(stay.arrival, format: "M月d日 HH:mm")
        guard let dep = stay.departure else {
            return "\(startStr) – 现在"
        }
        if Calendar.current.isDate(stay.arrival, inSameDayAs: dep) {
            return "\(startStr) – \(Formatters.timeHM(dep))"
        }
        return "\(startStr) – \(Formatters.string(dep, format: "M月d日 HH:mm"))"
    }
}

// MARK: - Rond-style Change Place Sheet (Nearby Places + Live POI Search + Pick on Map)

struct PlaceCandidate: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String
    let street: String?
    let coordinate: CLLocationCoordinate2D
    let categoryRaw: String?
    let distanceMeters: Double?
    let visitCount: Int?
    let isActiveRule: Bool
    let replacesLocation: Bool

    var category: PlaceCategory { PlaceCategory(rawValue: categoryRaw) }

    static func == (lhs: PlaceCandidate, rhs: PlaceCandidate) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}

struct StayChangePlaceSheet: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    let stay: Stay
    let onCommit: (PlaceCandidate) -> Void
    /// 「补录」模式：没有"当前停留"这个锚点，所以不显示「所选地点 + 气泡指针」，
    /// 改成一整块标出附近位置的地图，点一下直接选中。搜索范围也不再局限于锚点周边 4km。
    let isPickingNewPlace: Bool
    /// 「取消」的出口。**补录模式必须传**，否则本页面会用自己的 `dismiss()` 关掉整个补录弹窗，
    /// 与外层 `.sheet(item:)` 的 `onDismiss` 抢同一个呈现层（见 `cancel()` 注释）。
    let onCancel: (() -> Void)?

    @State private var searchText = ""
    @State private var selected: PlaceCandidate
    /// 补录模式下用户是否已经真正选过点（初始的锚点候选不算）。
    @State private var hasExplicitSelection = false
    @State private var showAllPlaces = false
    @State private var expandedNearby = false
    @State private var visibleAllLimit = 40
    @State private var isInlineMapLookingUp = false
    @State private var searchResults: [PlaceCandidate] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var cachedAllPlaces: [PlaceCandidate] = []
    @State private var isLoadingPlaces = true
    /// 退场已发起。`.task` / `searchTask` 返回后先看这个标志，
    /// 避免往一个正在销毁的视图写 `@State`（会打断 sheet 的退场动画，表现为整页假死）。
    @State private var isDismissing = false

    init(
        stay: Stay,
        isPickingNewPlace: Bool = false,
        onCancel: (() -> Void)? = nil,
        onCommit: @escaping (PlaceCandidate) -> Void
    ) {
        self.stay = stay
        self.isPickingNewPlace = isPickingNewPlace
        self.onCancel = onCancel
        self.onCommit = onCommit
        _selected = State(initialValue: PlaceCandidate(
            id: "current_\(stay.id.uuidString)",
            name: stay.displayName,
            subtitle: stay.street ?? stay.city ?? "",
            street: stay.street,
            coordinate: stay.coordinate,
            categoryRaw: stay.categoryRaw,
            distanceMeters: 0,
            visitCount: nil,
            isActiveRule: false,
            replacesLocation: false
        ))
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool { !trimmedSearch.isEmpty }

    private var selectedRuleInfo: (isActive: Bool, visits: Int) {
        // 补录模式下没有锚点停留，规则要按「当前选中的候选点」来找，而不是锚点。
        let rule: PlaceRule? = isPickingNewPlace
            ? store.activePlaceRule(containing: CLLocation(latitude: selected.coordinate.latitude, longitude: selected.coordinate.longitude))
            : store.placeRule(for: stay)
        let r = rule?.radius ?? 150
        let count = store.visitCount(near: selected.coordinate, radius: r)
        return (rule?.isActive ?? false, max(1, count))
    }

    private var nearbyPlaces: [PlaceCandidate] {
        cachedAllPlaces.filter { item in
            guard item.name != selected.name else { return false }
            if showAllPlaces { return true }
            return (item.distanceMeters ?? .greatestFiniteMagnitude) <= 1_500
        }
    }

    private nonisolated static func fastMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let rad = Double.pi / 180.0
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat * 0.5)
        let b = sin(dLon * 0.5)
        let h = a * a + cos(lat1 * rad) * cos(lat2 * rad) * b * b
        return 12_742_000.0 * asin(min(1.0, sqrt(h)))
    }

    private nonisolated static func computeAllPlaces(originLat: Double, originLon: Double, stays: [Stay], rules: [PlaceRule]) -> [PlaceCandidate] {
        struct Cluster {
            var name: String
            var lat: Double
            var lon: Double
            var categoryRaw: String?
            var street: String?
            var visits: Int
            var isActiveRule: Bool
            var distance: Double
        }
        var clusters: [Cluster] = []

        for rule in rules {
            let dist = fastMeters(lat1: originLat, lon1: originLon, lat2: rule.latitude, lon2: rule.longitude)
            let latDeg = rule.radius / 111_000.0
            let lonDeg = latDeg / max(0.2, cos(rule.latitude * .pi / 180.0))
            var count = 0
            for s in stays {
                if abs(s.latitude - rule.latitude) > latDeg || abs(s.longitude - rule.longitude) > lonDeg { continue }
                if fastMeters(lat1: rule.latitude, lon1: rule.longitude, lat2: s.latitude, lon2: s.longitude) <= rule.radius {
                    count += 1
                }
            }
            clusters.append(Cluster(
                name: rule.name,
                lat: rule.latitude,
                lon: rule.longitude,
                categoryRaw: rule.categoryRaw,
                street: nil,
                visits: max(1, count),
                isActiveRule: rule.isActive,
                distance: dist
            ))
        }

        for s in stays {
            let name = s.displayName
            guard name != "未知地点" else { continue }
            if let idx = clusters.firstIndex(where: { c in
                guard c.name == name, abs(c.lat - s.latitude) < 0.0025, abs(c.lon - s.longitude) < 0.0025 else { return false }
                let d = fastMeters(lat1: c.lat, lon1: c.lon, lat2: s.latitude, lon2: s.longitude)
                return d <= 250
            }) {
                if !clusters[idx].isActiveRule {
                    clusters[idx].visits += 1
                }
                if clusters[idx].categoryRaw == nil, let cat = s.categoryRaw {
                    clusters[idx].categoryRaw = cat
                }
            } else {
                clusters.append(Cluster(
                    name: name,
                    lat: s.latitude,
                    lon: s.longitude,
                    categoryRaw: s.categoryRaw,
                    street: s.street,
                    visits: 1,
                    isActiveRule: false,
                    distance: fastMeters(lat1: originLat, lon1: originLon, lat2: s.latitude, lon2: s.longitude)
                ))
            }
        }

        return clusters
            .sorted { $0.distance < $1.distance }
            .map { c in
                PlaceCandidate(
                    id: "place_\(c.name)_\(Int(c.lat * 10000))_\(Int(c.lon * 10000))",
                    name: c.name,
                    subtitle: "\(Self.formatDistance(c.distance)) · \(c.visits) 次到访",
                    street: c.street,
                    coordinate: CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon),
                    categoryRaw: c.categoryRaw,
                    distanceMeters: c.distance,
                    visitCount: c.visits,
                    isActiveRule: c.isActiveRule,
                    replacesLocation: true
                )
            }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("搜索地图上的新地点", text: $searchText)
                            .submitLabel(.search)
                            .onSubmit { triggerSearch(for: trimmedSearch) }
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                                searchResults = []
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if isSearchActive {
                        Button("取消") {
                            searchText = ""
                            searchResults = []
                        }
                        .font(.body)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if isSearchActive {
                            searchContentView
                        } else {
                            defaultContentView
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 28)
                }
                .background(Color(.systemGroupedBackground))
            }
            .navigationTitle(isSearchActive ? "" : (isPickingNewPlace ? "添加去过的地方" : "更改地点"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isSearchActive {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { cancel() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            // 「更改地点」模式下本页面是自己被 present 出来的，回传候选后要自己 dismiss()。
                            // 「补录」模式下本页面是**直接嵌在 AddVisitSheet 里**的，这里的 dismiss()
                            // 关掉的是整个补录弹窗 —— 选完地点就整个消失，永远到不了「确认时间与类型」那一步。
                            // 所以补录模式只回传候选，由父级切换到确认步骤。
                            beginTeardown()
                            onCommit(selected)
                            if !isPickingNewPlace { dismiss() }
                        }
                        .fontWeight(.semibold)
                        // 补录必须先真的选一个点，否则会把锚点（当前定位）当成新地点写进去
                        .disabled(isPickingNewPlace && !hasExplicitSelection)
                    }
                }
            }
            .onChange(of: searchText) { newValue in
                let q = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                searchTask?.cancel()
                guard !q.isEmpty else {
                    searchResults = []
                    isSearching = false
                    return
                }
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    guard !Task.isCancelled, !isDismissing else { return }
                    await performPOISearch(query: q)
                }
            }
            .task {
                // 补录是"我要记一个去过的地方"，默认就该看到全部历史地点，而不是只给锚点周边 1.5km 的。
                if isPickingNewPlace { showAllPlaces = true }
                let originLat = stay.latitude
                let originLon = stay.longitude
                let staysSnap = store.stays
                let rulesSnap = store.placeRules
                let built = await Task.detached(priority: .userInitiated) {
                    Self.computeAllPlaces(originLat: originLat, originLon: originLon, stays: staysSnap, rules: rulesSnap)
                }.value
                // sheet 可能已经开始退场：这时写 @State 会让正在销毁的视图收到状态更新，
                // 打断退场动画并让整页失去响应（17:2x「补录→取消后假死」的方向 3）。
                guard !Task.isCancelled, !isDismissing else { return }
                cachedAllPlaces = built
                isLoadingPlaces = false
            }
            .onDisappear {
                beginTeardown()
            }
        }
    }

    // MARK: - Default Mode (Selected Place + Pick on Map + Nearby Places)

    private var defaultContentView: some View {
        let info = selectedRuleInfo
        let list = nearbyPlaces
        let currentLimit: Int = showAllPlaces ? visibleAllLimit : (expandedNearby ? list.count : 5)
        let visibleList = Array(list.prefix(currentLimit))
        let remainingCount = max(0, list.count - visibleList.count)
        let originSub = [stay.cityDistrictText ?? stay.city, stay.district == nil ? stay.region : nil]
            .compactMap { $0?.nilIfEmpty }
            .removingDuplicates()
            .joined(separator: " ")

        return Group {
            if isPickingNewPlace {
                newPlaceMapSection
            } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("所选地点")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.leading, 12)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        placeBadgeIcon(categoryRaw: selected.categoryRaw)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(selected.name)
                                .font(.headline)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            if isInlineMapLookingUp {
                                Text("正在获取所选位置地址…")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Text(info.isActive ? "活跃地点 · \(info.visits) 次到访" : "\(info.visits) 次到访")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if isInlineMapLookingUp {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    Divider()

                    // 内嵌可缩放、可直接点选商户或长按落点的交互小地图 + 右上角一键全屏按钮
                    let matchedRule = store.placeRule(for: stay)
                    // ⚠️ 圆心必须是**这条停留自己的坐标**，不能取规则坐标。
                    // 这个页面叫「更改地点」，用户就是来改这条停留的位置的；圈画在规则位置上时，
                    // 用户看到的是「之前标记过的另一个地方」，改完也还是错的圈。
                    let ruleCircleCenter = stay.coordinate
                    let ruleCircleRadius = matchedRule?.radius ?? 150
                    ZStack(alignment: .topTrailing) {
                        RondPOIPickerMKMapView(
                            originCoordinate: stay.coordinate,
                            originTitle: stay.displayName,
                            originSubtitle: originSub,
                            originRadius: ruleCircleRadius,
                            circleCenter: ruleCircleCenter,
                            onLookupStart: {
                                isInlineMapLookingUp = true
                            },
                            onSelect: { picked in
                                isInlineMapLookingUp = false
                                selected = picked
                            }
                        )
                        .frame(height: 230)

                        NavigationLink {
                            MapPOIPickerSheet(
                                stay: stay,
                                currentRadius: ruleCircleRadius,
                                circleCenter: ruleCircleCenter,
                                isPushed: true
                            ) { picked in
                                selected = picked
                                Haptics.selection()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.caption2.weight(.bold))
                                Text("全屏")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(10)
                    }
                    .overlay(alignment: .bottomLeading) {
                        Text("轻点地图商户 · 长按任意位置落点")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.primary.opacity(0.85))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(10)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Text("若附近存在历史到访记录，保存时可选择仅修改这一次或同步更新。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.leading, 12)
            }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(showAllPlaces ? "所有地点（\(list.count)）" : "附近的地点")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(showAllPlaces ? "仅显示附近" : "显示所有地点") {
                        Haptics.selection()
                        showAllPlaces.toggle()
                        if showAllPlaces {
                            visibleAllLimit = 40
                        }
                    }
                    .font(.footnote.weight(.medium))
                }
                .padding(.horizontal, 12)

                if visibleList.isEmpty {
                    Text("附近暂无其他历史地点，可直接在上方地图点选或搜索。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visibleList.enumerated()), id: \.element.id) { idx, item in
                            Button {
                                Haptics.selection()
                                selected = item
                                hasExplicitSelection = true
                            } label: {
                                HStack(spacing: 12) {
                                    placeBadgeIcon(categoryRaw: item.categoryRaw)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                            .font(.body.weight(.medium))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(item.subtitle)
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if idx < visibleList.count - 1 || remainingCount > 0 {
                                Divider().padding(.leading, 64)
                            }
                        }

                        if remainingCount > 0 {
                            Button {
                                Haptics.selection()
                                if showAllPlaces {
                                    visibleAllLimit += 40
                                } else {
                                    expandedNearby = true
                                }
                            } label: {
                                HStack {
                                    Text(showAllPlaces ? "加载更多（剩余 \(remainingCount) 个）" : "查看更多（共 \(list.count) 个）")
                                        .font(.body)
                                        .foregroundColor(.accentColor)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
    }

    // MARK: - 补录模式：地图选点（轻点商户 / 长按任意位置落点 + 全屏）

    /// 补录时没有"当前停留"这个锚点，所以顶部**不显示**「所选地点 + 气泡指针」那套卡片头部：
    /// 用户真正选过点之前标题是「附近的位置」，选过之后才浮出所选地点卡片。
    /// 地图本身直接复用「更改地点」模式的 `RondPOIPickerMKMapView` + 右上角全屏
    /// `MapPOIPickerSheet`：轻点商户、长按任意位置落点都能建点。
    private var newPlaceMapSection: some View {
        let info = selectedRuleInfo
        let originSub = [stay.cityDistrictText ?? stay.city, stay.district == nil ? stay.region : nil]
            .compactMap { $0?.nilIfEmpty }
            .removingDuplicates()
            .joined(separator: " ")
        let matchedRule = store.placeRule(for: stay)
        // ⚠️ 同上：补录/更改地点页的圆心必须是这条停留自己的坐标，不能取规则坐标。
        let ruleCircleCenter = stay.coordinate
        let ruleCircleRadius = matchedRule?.radius ?? 150
        return VStack(alignment: .leading, spacing: 8) {
            Text(hasExplicitSelection ? "所选地点" : "附近的位置")
                .font(.footnote.weight(.medium))
                .foregroundColor(.secondary)
                .padding(.leading, 12)

            VStack(spacing: 0) {
                if hasExplicitSelection {
                    HStack(spacing: 12) {
                        placeBadgeIcon(categoryRaw: selected.categoryRaw)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(selected.name)
                                .font(.headline)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            if isInlineMapLookingUp {
                                Text("正在获取所选位置地址…")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Text(info.isActive ? "活跃地点 · \(info.visits) 次到访" : "\(info.visits) 次到访")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if isInlineMapLookingUp {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    Divider()
                }

                // 内嵌可缩放、可直接点选商户或长按落点的交互小地图 + 右上角一键全屏按钮
                ZStack(alignment: .topTrailing) {
                    RondPOIPickerMKMapView(
                        originCoordinate: stay.coordinate,
                        originTitle: stay.displayName,
                        originSubtitle: originSub,
                        originRadius: ruleCircleRadius,
                        circleCenter: ruleCircleCenter,
                        onLookupStart: {
                            isInlineMapLookingUp = true
                        },
                        onSelect: { picked in
                            isInlineMapLookingUp = false
                            selected = picked
                            hasExplicitSelection = true
                        }
                    )
                    .frame(height: 260)

                    NavigationLink {
                        MapPOIPickerSheet(
                            stay: stay,
                            currentRadius: ruleCircleRadius,
                            circleCenter: ruleCircleCenter,
                            isPushed: true
                        ) { picked in
                            isInlineMapLookingUp = false
                            selected = picked
                            hasExplicitSelection = true
                            Haptics.selection()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.bold))
                            Text("全屏")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                }
                .overlay(alignment: .bottomLeading) {
                    Text("轻点地图商户 · 长按任意位置落点")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.primary.opacity(0.85))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    // MARK: - Search Mode (Rename Option + Create New Place from MapKit POI)

    private var searchContentView: some View {
        Group {
            // 「重命名为」只在修改已有停留时才有意义；补录是新建地点，不显示这一项。
            if !isPickingNewPlace {
            VStack(alignment: .leading, spacing: 8) {
                Text("选项")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.leading, 12)

                Button {
                    let renamed = PlaceCandidate(
                        id: "rename_\(trimmedSearch)",
                        name: trimmedSearch,
                        subtitle: stay.street ?? "",
                        street: stay.street,
                        coordinate: stay.coordinate,
                        categoryRaw: stay.categoryRaw,
                        distanceMeters: 0,
                        visitCount: nil,
                        isActiveRule: false,
                        replacesLocation: false
                    )
                    onCommit(renamed)
                    beginTeardown()
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "pencil")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.pink)
                            .frame(width: 36, height: 36)
                        Text("重命名为“\(trimmedSearch)”")
                            .font(.body)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(isPickingNewPlace ? "地图上的地点" : "创建新地点")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                    if isSearching {
                        ProgressView().scaleEffect(0.75)
                    }
                }
                .padding(.leading, 12)

                if searchResults.isEmpty && !isSearching {
                    Text(isPickingNewPlace
                         ? "地图上没搜到这个地点。可以回上一页，在「附近的位置」里直接点选自己足迹里的地点。"
                         : "未找到匹配的地图地点，可以直接点击上方“重命名为”保存。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else if !searchResults.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(searchResults.enumerated()), id: \.element.id) { idx, item in
                            Button {
                                onCommit(item)
                                // 同「完成」按钮：补录模式下本页面嵌在 AddVisitSheet 里，
                                // dismiss() 关的是整个补录弹窗，选完就什么都没了。
                                beginTeardown()
                                if !isPickingNewPlace { dismiss() }
                            } label: {
                                HStack(spacing: 12) {
                                    placeBadgeIcon(categoryRaw: item.categoryRaw)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                            .font(.body.weight(.medium))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(item.subtitle)
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if idx < searchResults.count - 1 {
                                Divider().padding(.leading, 64)
                            }
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
    }

    private func placeBadgeIcon(categoryRaw: String?) -> some View {
        let hasCategory = (categoryRaw?.isEmpty == false)
        let tint: Color = hasCategory ? PlaceCategory.displayTint(forRawValue: categoryRaw) : .gray
        let symbol = hasCategory ? PlaceCategory.displaySymbol(forRawValue: categoryRaw) : "mappin"
        return ZStack {
            Circle()
                .fill(tint.opacity(0.16))
                .frame(width: 38, height: 38)
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(tint)
        }
    }

    private func triggerSearch(for query: String) {
        guard !query.isEmpty else { return }
        searchTask?.cancel()
        searchTask = Task { await performPOISearch(query: query) }
    }

    /// 标记退场开始：停掉在飞的任务，之后任何异步返回都不再写 `@State`。
    private func beginTeardown() {
        guard !isDismissing else { return }
        isDismissing = true
        searchTask?.cancel()
        searchTask = nil
    }

    /// 「取消」的唯一出口。
    ///
    /// 补录模式下本页面**直接嵌在 `AddVisitSheet` 的 body 里**，不是自己被 present 的，
    /// 所以这里的 `dismiss()` 关掉的是**整个补录弹窗**，同时外层 `.sheet(item:)` 的
    /// `onDismiss` 又会把 `activeSheet` 置 nil —— dismiss 环境与 item 绑定同时动作，
    /// 退场动画会卡在半途、残留一层吞掉全部触摸的呈现层。
    /// 现象就是 17:2x 报告的「主线程活着（时间线动画还在播）但任何触摸都无效」。
    ///
    /// 因此补录模式必须把关闭动作**交回父级**，由 `AddVisitSheet` 统一 dismiss 一次。
    private func cancel() {
        beginTeardown()
        if let onCancel {
            onCancel()
        } else {
            dismiss()
        }
    }

    @MainActor
    private func performPOISearch(query: String) async {
        guard !isDismissing else { return }
        isSearching = true
        defer { isSearching = false }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        // 补录是"我要记一个去过的地方"，不该被锚点周边 4km 框住；改地点时保持原逻辑。
        if !isPickingNewPlace {
            req.region = MKCoordinateRegion(center: stay.coordinate.onMap, latitudinalMeters: 4_000, longitudinalMeters: 4_000)
        }
        guard let response = try? await MKLocalSearch(request: req).start() else {
            guard !isDismissing else { return }
            searchResults = []
            return
        }
        // 网络请求返回时 sheet 可能已经在退场
        guard !Task.isCancelled, !isDismissing else { return }
        let originMapLoc = CLLocation(latitude: stay.coordinate.onMap.latitude, longitude: stay.coordinate.onMap.longitude)
        let mapped: [PlaceCandidate] = response.mapItems.compactMap { item in
            guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return nil }
            let mapCoord = item.placemark.coordinate
            let dist = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude).distance(from: originMapLoc)
            let street = [item.placemark.thoroughfare, item.placemark.subThoroughfare]
                .compactMap { $0 }
                .joined()
                .nilIfEmpty ?? item.placemark.title
            let sub = [street, Self.formatDistance(dist)].compactMap { $0?.nilIfEmpty }.joined(separator: " · ")
            // iOS 16 对理发店等生活服务常返回 nil 类型，用商户名关键词兜底
            let rawCategory = item.pointOfInterestCategory?.rawValue
                ?? PlaceCategory.keywordRawValue(forMerchantName: name)
            return PlaceCandidate(
                id: "poi_\(name)_\(Int(mapCoord.latitude * 100000))_\(Int(mapCoord.longitude * 100000))",
                name: name,
                subtitle: sub,
                street: street,
                coordinate: mapCoord.asGPS,
                categoryRaw: rawCategory,
                distanceMeters: dist,
                visitCount: nil,
                isActiveRule: false,
                replacesLocation: true
            )
        }
        searchResults = mapped.sorted { ($0.distanceMeters ?? .greatestFiniteMagnitude) < ($1.distanceMeters ?? .greatestFiniteMagnitude) }
    }

    private nonisolated static func formatDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f 公里", meters / 1000.0)
        }
        let rounded = max(10, Int((meters / 10.0).rounded()) * 10)
        return "\(rounded) 米"
    }
}

// MARK: - 补录用「附近的位置」地图（不画气泡指针，点一下直接选中）

/// 把附近的历史停留点与地点规则都标出来。**不画当前选中点的气泡指针**，也不弹 callout ——
/// 点一下直接选中。补录时没有"当前停留"这个锚点，所以不能沿用带原点指针 + 半径圈的
/// `RondPOIPickerMKMapView`。
struct NearbyPlacesMapView: UIViewRepresentable {
    let origin: CLLocationCoordinate2D
    let candidates: [PlaceCandidate]
    let selectedID: String?
    let onSelect: (PlaceCandidate) -> Void

    /// 只画锚点周边这个范围内的点；全量候选可能遍布全国，画出来没有意义。
    private static let nearbyLimitMeters: Double = 5_000

    final class CandidateAnnotation: NSObject, MKAnnotation {
        let candidate: PlaceCandidate
        let coordinate: CLLocationCoordinate2D
        var title: String? { candidate.name }
        init(candidate: PlaceCandidate) {
            self.candidate = candidate
            self.coordinate = candidate.coordinate.onMap
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        // 先立旗：退场动画期间 updateUIView / 代理回调仍会进来，必须立刻停手，
        // 否则会继续往一张正在拆除的地图上增删标注。
        coordinator.isTornDown = true
        coordinator.byID.removeAll()
        // iOS 16 上不释放 delegate / 标注会残留图层，表现为内存上涨与偶发假死；
        // 但**同步**在 sheet 退场动画中途摘 delegate + 删标注，会和仍在加载瓦片的 MKMapView
        // 抢同一把内部锁，退场动画可能卡在半途 → 残留 dimming view 吞掉全部触摸。
        // 因此把拆除推迟到下一轮 RunLoop。
        DispatchQueue.main.async { [weak map] in
            guard let map else { return }
            map.delegate = nil
            map.removeAnnotations(map.annotations)
        }
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        guard !coordinator.isTornDown else { return }
        coordinator.parent = self
        let nearby = candidates.filter { ($0.distanceMeters ?? .greatestFiniteMagnitude) <= Self.nearbyLimitMeters }
        let sig = nearby.map(\.id).joined(separator: "|")
        guard coordinator.lastSignature != sig else {
            applySelection(on: map, coordinator: coordinator)
            return
        }
        coordinator.lastSignature = sig

        map.removeAnnotations(map.annotations)
        let items = Array(nearby.prefix(120)).map(CandidateAnnotation.init)
        map.addAnnotations(items)
        coordinator.byID = Dictionary(items.map { ($0.candidate.id, $0) }, uniquingKeysWith: { a, _ in a })

        if items.isEmpty {
            map.setRegion(
                MKCoordinateRegion(center: origin.onMap, latitudinalMeters: 3_000, longitudinalMeters: 3_000),
                animated: false
            )
        } else {
            let lats = items.map(\.coordinate.latitude)
            let lons = items.map(\.coordinate.longitude)
            let minLat = lats.min() ?? origin.onMap.latitude
            let maxLat = lats.max() ?? origin.onMap.latitude
            let minLon = lons.min() ?? origin.onMap.longitude
            let maxLon = lons.max() ?? origin.onMap.longitude
            let region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
                span: MKCoordinateSpan(
                    // 至少留 0.02°（约 2km）视野，避免只有一个点时把地图放到街道级
                    latitudeDelta: max((maxLat - minLat) * 1.7, 0.02),
                    longitudeDelta: max((maxLon - minLon) * 1.7, 0.02)
                )
            )
            map.setRegion(region, animated: false)
        }
        applySelection(on: map, coordinator: coordinator)
    }

    private func applySelection(on map: MKMapView, coordinator: Coordinator) {
        guard !coordinator.isTornDown else { return }
        if let selectedID, let ann = coordinator.byID[selectedID] {
            if map.selectedAnnotations.first !== ann {
                map.selectAnnotation(ann, animated: false)
            }
        } else if let current = map.selectedAnnotations.first {
            map.deselectAnnotation(current, animated: false)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: NearbyPlacesMapView
        var lastSignature = ""
        var byID: [String: CandidateAnnotation] = [:]
        /// `dismantleUIView` 之后置 true：退场动画期间 updateUIView / 代理回调仍会进来，
        /// 继续增删标注会与 MKMapView 的瓦片加载抢锁，表现为整页假死。
        var isTornDown = false

        init(_ parent: NearbyPlacesMapView) { self.parent = parent }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard !isTornDown else { return nil }
            guard let ann = annotation as? CandidateAnnotation else { return nil }
            let reuseID = "wt16.nearby.candidate"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseID) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: ann, reuseIdentifier: reuseID)
            view.annotation = ann
            view.canShowCallout = false
            view.displayPriority = .defaultHigh
            view.markerTintColor = UIColor(PlaceCategory.displayTint(forRawValue: ann.candidate.categoryRaw))
            view.glyphImage = UIImage(systemName: PlaceCategory.displaySymbol(forRawValue: ann.candidate.categoryRaw))
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard !isTornDown else { return }
            guard let ann = view.annotation as? CandidateAnnotation else { return }
            let candidate = ann.candidate
            // `updateUIView` 里的 `selectAnnotation` 会**同步**回调到这里，
            // 直接写 @State 属于「视图更新期间修改状态」，SwiftUI 未定义行为，
            // 会把呈现层卡在半途。推迟到下一轮 RunLoop，避开 updateUIView 的调用栈。
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.parent.onSelect(candidate)
            }
        }
    }
}

// MARK: - Rond-style "Pick on Map" Sheet (iOS 16 Selectable POIs + Tap Anywhere)

private struct MapPOIPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    let stay: Stay
    let currentRadius: Double
    var circleCenter: CLLocationCoordinate2D? = nil
    /// true 表示由 NavigationLink push 展示（不再自带 NavigationStack）
    var isPushed: Bool = false
    let onPick: (PlaceCandidate) -> Void

    @State private var picked: PlaceCandidate?
    @State private var isLookingUp = false

    var body: some View {
        Group {
            if isPushed {
                // 被 NavigationLink push 进来时不再套 NavigationStack，直接用父级导航栏
                pickerContent
            } else {
                NavigationStack { pickerContent }
            }
        }
    }

    private var pickerContent: some View {
        ZStack(alignment: .bottom) {
            RondPOIPickerMKMapView(
                    originCoordinate: stay.coordinate,
                    originTitle: stay.displayName,
                    originSubtitle: [stay.cityDistrictText ?? stay.city, stay.district == nil ? stay.region : nil].compactMap { $0?.nilIfEmpty }.removingDuplicates().joined(separator: " "),
                    originRadius: currentRadius,
                    circleCenter: circleCenter,
                    onLookupStart: {
                        isLookingUp = true
                    },
                    onSelect: { candidate in
                        isLookingUp = false
                        picked = candidate
                    }
                )
                .ignoresSafeArea(edges: .bottom)

                if isLookingUp || picked != nil {
                    HStack(spacing: 12) {
                        if isLookingUp && picked == nil {
                            ProgressView()
                            Text("正在获取地址…")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Spacer()
                        } else if let picked {
                            let hasCategory = (picked.categoryRaw?.isEmpty == false)
                            let pickedTint: Color = hasCategory ? PlaceCategory.displayTint(forRawValue: picked.categoryRaw) : .gray
                            let pickedSymbol = hasCategory ? PlaceCategory.displaySymbol(forRawValue: picked.categoryRaw) : "mappin"
                            ZStack {
                                Circle()
                                    .fill(pickedTint.opacity(0.18))
                                    .frame(width: 40, height: 40)
                                Image(systemName: pickedSymbol)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(pickedTint)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(picked.name)
                                    .font(.headline)
                                    .lineLimit(1)
                                if !picked.subtitle.isEmpty {
                                    Text(picked.subtitle)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if isLookingUp {
                                ProgressView().scaleEffect(0.8)
                            }
                        }
                    }
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !isPushed {
                        Button("取消") { dismiss() }
                    }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("在地图上选择")
                            .font(.headline)
                        Text("轻点地图上的商户，或长按任意位置落点")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("更新") {
                        if let picked {
                            onPick(picked)
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(picked == nil)
                }
            }
    }
}

private final class CustomMapPickAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    var title: String?
    init(coordinate: CLLocationCoordinate2D, title: String?) {
        self.coordinate = coordinate
        self.title = title
    }
}

private struct RondPOIPickerMKMapView: UIViewRepresentable {
    let originCoordinate: CLLocationCoordinate2D
    let originTitle: String
    let originSubtitle: String
    let originRadius: Double
    var circleCenter: CLLocationCoordinate2D? = nil
    let onLookupStart: () -> Void
    let onSelect: (PlaceCandidate) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(originCoordinate: originCoordinate, onLookupStart: onLookupStart, onSelect: onSelect)
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .flat)
        config.pointOfInterestFilter = .includingAll
        map.preferredConfiguration = config
        map.selectableMapFeatures = [.pointsOfInterest]
        map.showsCompass = true
        map.delegate = context.coordinator

        let centerOnMap = originCoordinate.onMap
        let circleCenterOnMap = (circleCenter ?? originCoordinate).onMap
        let circle = StyledRadiusCircle(center: circleCenterOnMap, radius: originRadius)
        circle.isActiveRule = true
        map.addOverlay(circle)

        let originPin = RondPlacePinAnnotation(
            coordinate: centerOnMap,
            title: originTitle,
            subtitle: originSubtitle.nilIfEmpty
        )
        map.addAnnotation(originPin)

        let span = max(350, originRadius * 3.2)
        map.setRegion(MKCoordinateRegion(center: centerOnMap, latitudinalMeters: span, longitudinalMeters: span), animated: false)

        // 单点手势 100% 让给系统原生 selectableMapFeatures 商户选择；长按空白处才自定义落点，彻底消除手势竞争
        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        map.addGestureRecognizer(longPress)
        context.coordinator.mapView = map
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {}

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        coordinator.teardown()
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        map.delegate = nil
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        let originCoordinate: CLLocationCoordinate2D
        let onLookupStart: () -> Void
        let onSelect: (PlaceCandidate) -> Void
        weak var mapView: MKMapView?
        private var customPin: CustomMapPickAnnotation?
        private let geocoder = CLGeocoder()
        private var isDismantled = false

        func teardown() {
            isDismantled = true
            geocoder.cancelGeocode()
            mapView = nil
        }

        init(
            originCoordinate: CLLocationCoordinate2D,
            onLookupStart: @escaping () -> Void,
            onSelect: @escaping (PlaceCandidate) -> Void
        ) {
            self.originCoordinate = originCoordinate
            self.onLookupStart = onLookupStart
            self.onSelect = onSelect
        }

        private lazy var originBluePinImage: UIImage = {
            let w: CGFloat = 34
            let h: CGFloat = 42
            return UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { ctx in
                let cg = ctx.cgContext
                cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 4, color: UIColor.black.withAlphaComponent(0.26).cgColor)
                UIColor.systemBlue.setFill()
                UIBezierPath(ovalIn: CGRect(x: 3, y: 2, width: 28, height: 28)).fill()
                let tip = UIBezierPath()
                tip.move(to: CGPoint(x: 11, y: 26))
                tip.addLine(to: CGPoint(x: 23, y: 26))
                tip.addLine(to: CGPoint(x: 17, y: 39))
                tip.close()
                tip.fill()
                cg.setShadow(offset: .zero, blur: 0, color: nil)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: 14, y: 10, width: 6, height: 6)).fill()
                UIBezierPath(roundedRect: CGRect(x: 16, y: 15, width: 2, height: 9), cornerRadius: 1).fill()
            }
        }()

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let map = mapView else { return }
            Haptics.selection()
            let pt = gesture.location(in: map)
            let coordOnMap = map.convert(pt, toCoordinateFrom: map)
            let gpsCoord = coordOnMap.asGPS

            // 取消已选中的原生商户，放置自定义落点针
            for ann in map.selectedAnnotations { map.deselectAnnotation(ann, animated: false) }
            if let old = customPin { map.removeAnnotation(old) }
            let tempPin = CustomMapPickAnnotation(coordinate: coordOnMap, title: "所选位置")
            customPin = tempPin
            map.addAnnotation(tempPin)
            onLookupStart()

            let originLoc = CLLocation(latitude: originCoordinate.latitude, longitude: originCoordinate.longitude)
            let dist = CLLocation(latitude: gpsCoord.latitude, longitude: gpsCoord.longitude).distance(from: originLoc)

            // 中国区高德底图下 CLGeocoder 直接使用 GCJ-02（coordOnMap），避免再转 WGS-84 造成 ~550 米西北偏移
            geocoder.cancelGeocode()
            geocoder.reverseGeocodeLocation(
                CLLocation(latitude: coordOnMap.latitude, longitude: coordOnMap.longitude),
                preferredLocale: Locale(identifier: "zh_CN")
            ) { [weak self] placemarks, _ in
                guard let self, !self.isDismantled, let map = self.mapView else { return }
                let p = placemarks?.first
                let street = [p?.thoroughfare, p?.subThoroughfare].compactMap { $0 }.joined().nilIfEmpty
                let name = p?.name?.nilIfEmpty ?? street ?? "所选位置"
                let sub = [street, "\(Int(dist.rounded())) 米"].compactMap { $0 }.removingDuplicates().joined(separator: " · ")
                let candidate = PlaceCandidate(
                    id: "map_\(Int(gpsCoord.latitude * 100000))_\(Int(gpsCoord.longitude * 100000))",
                    name: name,
                    subtitle: sub,
                    street: street,
                    coordinate: gpsCoord,
                    categoryRaw: nil,
                    distanceMeters: dist,
                    visitCount: nil,
                    isActiveRule: false,
                    replacesLocation: true
                )
                DispatchQueue.main.async {
                    guard !self.isDismantled, self.mapView === map else { return }
                    if let old = self.customPin { map.removeAnnotation(old) }
                    let pin = CustomMapPickAnnotation(coordinate: coordOnMap, title: name)
                    self.customPin = pin
                    map.addAnnotation(pin)
                    self.onSelect(candidate)
                }
            }
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: MKAnnotation) {
            guard let feature = annotation as? MKMapFeatureAnnotation else { return }
            Haptics.selection()
            geocoder.cancelGeocode()
            if let old = customPin {
                mapView.removeAnnotation(old)
                customPin = nil
            }
            let gpsCoord = feature.coordinate.asGPS
            let dist = CLLocation(latitude: gpsCoord.latitude, longitude: gpsCoord.longitude)
                .distance(from: CLLocation(latitude: originCoordinate.latitude, longitude: originCoordinate.longitude))
            let name = feature.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "所选地点"
            let sub = [feature.subtitle?.nilIfEmpty, "\(Int(dist.rounded())) 米"].compactMap { $0 }.joined(separator: " · ")
            // 原生类型为空时按商户名推断（理发 / 汽修 / 快递 / 足浴 / 超市 / 棋牌等）
            let rawCategory = feature.pointOfInterestCategory?.rawValue
                ?? PlaceCategory.keywordRawValue(forMerchantName: name)
            let candidate = PlaceCandidate(
                id: "feature_\(name)_\(Int(gpsCoord.latitude * 100000))_\(Int(gpsCoord.longitude * 100000))",
                name: name,
                subtitle: sub,
                street: feature.subtitle?.nilIfEmpty,
                coordinate: gpsCoord,
                categoryRaw: rawCategory,
                distanceMeters: dist,
                visitCount: nil,
                isActiveRule: false,
                replacesLocation: true
            )
            onSelect(candidate)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let circle = overlay as? StyledRadiusCircle {
                let r = MKCircleRenderer(circle: circle)
                r.fillColor = UIColor.systemBlue.withAlphaComponent(0.16)
                r.strokeColor = UIColor.systemBlue.withAlphaComponent(0.85)
                r.lineWidth = 2.0
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let pin = annotation as? RondPlacePinAnnotation {
                let id = "originBluePin"
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: id)
                    ?? MKAnnotationView(annotation: pin, reuseIdentifier: id)
                v.annotation = pin
                v.image = originBluePinImage
                v.centerOffset = CGPoint(x: 0, y: -18)
                v.canShowCallout = false
                v.isEnabled = false
                v.displayPriority = .required
                return v
            }
            if let custom = annotation as? CustomMapPickAnnotation {
                let id = "customPickPin"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: custom, reuseIdentifier: id)
                v.annotation = custom
                v.markerTintColor = .systemOrange
                v.glyphImage = UIImage(systemName: "mappin")
                v.canShowCallout = false
                v.isEnabled = false
                v.displayPriority = .required
                return v
            }
            return nil
        }
    }
}

// MARK: - Rond-style Adjust Date & Time Sheet

private struct StayTimeAdjustSheet: View {
    @Environment(\.dismiss) private var dismiss
    let stay: Stay
    let onSave: (Date, Date?) -> Void

    @State private var arrival: Date
    @State private var departure: Date
    @State private var isStillHere: Bool

    init(stay: Stay, onSave: @escaping (Date, Date?) -> Void) {
        self.stay = stay
        self.onSave = onSave
        _arrival = State(initialValue: stay.arrival)
        _departure = State(initialValue: stay.departure ?? Date())
        _isStillHere = State(initialValue: stay.departure == nil)
    }

    private var previewDuration: TimeInterval {
        let end = isStillHere ? Date() : departure
        return max(0, end.timeIntervalSince(arrival))
    }

    private var previewRangeText: String {
        let s = Formatters.string(arrival, format: "M月d日 HH:mm")
        if isStillHere { return "\(s) – 现在" }
        return "\(s) – \(Formatters.string(departure, format: "M月d日 HH:mm"))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color(.tertiarySystemFill))
                                .frame(width: 40, height: 40)
                            Image(systemName: stay.categoryDisplaySymbol)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(stay.displayName)
                                    .font(.headline)
                                    .lineLimit(1)
                                Spacer()
                                Text(Formatters.duration(previewDuration))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                            Text(previewRangeText)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } footer: {
                    Text("更新到达/离开时间后，时间线顺序与停留统计会自动同步。")
                }

                Section {
                    DatePicker("开始", selection: $arrival, displayedComponents: [.date, .hourAndMinute])
                        .onChange(of: arrival) { newVal in
                            if !isStillHere && departure < newVal {
                                departure = newVal.addingTimeInterval(300)
                            }
                        }

                    if !isStillHere {
                        DatePicker("结束", selection: $departure, in: arrival..., displayedComponents: [.date, .hourAndMinute])
                    }

                    Toggle("仍在这里（尚未离开）", isOn: $isStillHere)
                        .onChange(of: isStillHere) { still in
                            if !still && departure < arrival {
                                departure = max(Date(), arrival.addingTimeInterval(300))
                            }
                        }
                }

                Section {
                    LabeledContent("时区", value: TimeZone.current.localizedName(for: .standard, locale: Locale(identifier: "zh_CN")) ?? TimeZone.current.identifier)
                }
            }
            .navigationTitle("调整日期与时间")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("调整") {
                        let finalDep: Date? = isStillHere ? nil : max(departure, arrival)
                        let newArrival = arrival
                        dismiss()
                        // 先关弹窗，下一帧再写库，避免 dismiss 与 upsertStay 同帧竞争
                        DispatchQueue.main.async { onSave(newArrival, finalDep) }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Rond-style Split Stay Sheet（划分为多活动）

/// 把一条停留按分割点拆成前后两条：外沿时间不变，只决定从哪里切开。
/// 参考 Rond 的「划分为多活动」：待分割信息 → 分割点滑杆 → 两段各自可改地点与类型。
private struct StaySplitSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// 每一段至少要有的时长，避免切出几秒的碎片
    static let minPartDuration: TimeInterval = 60

    /// 一段的可选改法：地点与类型都不动就沿用原记录
    struct PartOverride {
        var place: PlaceCandidate?
        var categoryRaw: String?
        var isLandmark: Bool = false
        /// 用户是否手动选过类型（选过就不再被新地点自带的类型覆盖）
        var categoryChosen = false
    }

    private struct PartIndex: Identifiable {
        let id: Int
    }

    let stay: Stay
    let onSplit: (Date, PartOverride, PartOverride) -> Void

    /// 分割点相对到达时间的秒数
    @State private var splitOffset: TimeInterval
    @State private var part1 = PartOverride()
    @State private var part2 = PartOverride()
    @State private var pickingPart: PartIndex?
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared

    init(stay: Stay, onSplit: @escaping (Date, PartOverride, PartOverride) -> Void) {
        self.stay = stay
        self.onSplit = onSplit
        let total = max(0, (stay.departure ?? stay.arrival).timeIntervalSince(stay.arrival))
        // 默认切在正中间（按分钟取整），并保证两端各留够最小时长
        let mid = (total / 2 / 60).rounded() * 60
        let lower = Self.minPartDuration
        let upper = max(lower, total - Self.minPartDuration)
        _splitOffset = State(initialValue: min(max(mid, lower), upper))
    }

    private var departure: Date { stay.departure ?? stay.arrival }
    private var totalDuration: TimeInterval { max(0, departure.timeIntervalSince(stay.arrival)) }
    private var splitDate: Date { stay.arrival.addingTimeInterval(splitOffset) }
    private var sliderRange: ClosedRange<TimeInterval> {
        let lower = Self.minPartDuration
        return lower...max(lower, totalDuration - Self.minPartDuration)
    }
    private var canSplit: Bool {
        totalDuration >= Self.minPartDuration * 2
            && splitOffset >= Self.minPartDuration
            && totalDuration - splitOffset >= Self.minPartDuration
    }

    private func override(for index: Int) -> PartOverride { index == 1 ? part1 : part2 }
    private func setOverride(_ value: PartOverride, for index: Int) {
        if index == 1 { part1 = value } else { part2 = value }
    }

    /// 跨天的停留补上日期，避免「23:30 – 00:15」看不出是第二天
    private func timeLabel(_ date: Date) -> String {
        if Calendar.current.isDate(date, inSameDayAs: stay.arrival) {
            return Formatters.string(date, format: "HH:mm")
        }
        return Formatters.string(date, format: "M/d HH:mm")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("待分割") {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color(.tertiarySystemFill))
                                .frame(width: 40, height: 40)
                            Image(systemName: stay.categoryDisplaySymbol)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(stay.displayName)
                                    .font(.headline)
                                    .lineLimit(1)
                                Spacer()
                                Text(Formatters.duration(totalDuration))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                            Text("\(Formatters.string(stay.arrival, format: "M月d日 HH:mm")) – \(Formatters.string(departure, format: "HH:mm"))")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("分割点") {
                    HStack {
                        Text("分割点")
                        Spacer()
                        Text(Formatters.string(splitDate, format: "HH:mm"))
                            .font(.body.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    Slider(value: $splitOffset, in: sliderRange, step: 60)
                        .onChange(of: splitOffset) { newValue in
                            // 每拖过 5 分钟震一下，长停留快速拖动时不会震成一片
                            let minute = SafeNumber.int(newValue / 60, rounding: .toNearestOrAwayFromZero)
                            if minute % 5 == 0 { Haptics.selection() }
                        }
                    HStack {
                        Text(timeLabel(stay.arrival))
                        Spacer()
                        Text(timeLabel(departure))
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                }

                partSection(index: 1, start: stay.arrival, end: splitDate)
                partSection(index: 2, start: splitDate, end: departure)
            }
            .navigationTitle("分割停留")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        Haptics.selection()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("分割") {
                        Haptics.medium()
                        let target = splitDate
                        let first = part1
                        let second = part2
                        dismiss()
                        // 先关弹窗，下一帧再写库，避免 dismiss 与写库同帧竞争
                        DispatchQueue.main.async { onSplit(target, first, second) }
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSplit)
                }
            }
            .sheet(item: $pickingPart, onDismiss: { pickingPart = nil }) { item in
                StayChangePlaceSheet(stay: anchorStay(for: item.id)) { candidate in
                    apply(candidate: candidate, to: item.id)
                }
            }
        }
    }

    /// 一段的预览卡片：停留时长 + 地点 + 类型，两项都能就地改
    private func partSection(index: Int, start: Date, end: Date) -> some View {
        let part = override(for: index)
        let raw = part.categoryChosen ? part.categoryRaw : stay.categoryRaw
        let isLandmark = part.categoryChosen ? part.isLandmark : stay.isLandmark
        return Section {
            LabeledContent("停留时长", value: Formatters.duration(max(0, end.timeIntervalSince(start))))

            Button {
                Haptics.selection()
                pickingPart = PartIndex(id: index)
            } label: {
                HStack {
                    Text("地点")
                    Spacer()
                    Text(part.place?.name ?? stay.displayName)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
            }
            .foregroundColor(.primary)

            Menu {
                ForEach(categoryPrefs.pinnedEntries) { entry in
                    let entryRaw = entry.kindRawValue ?? entry.id
                    Button {
                        Haptics.selection()
                        setCategory(entryRaw, isLandmark: entryRaw == "sight", for: index)
                    } label: {
                        HStack {
                            Label(entry.title, systemImage: entry.symbol)
                            if raw == entryRaw { Image(systemName: "checkmark") }
                        }
                    }
                }
                PlaceCategoryMoreMenu(currentRaw: raw) { selection in
                    Haptics.selection()
                    switch selection {
                    case .kind(let rawValue):
                        setCategory(rawValue == "none" ? nil : rawValue, isLandmark: rawValue == "sight", for: index)
                    case .raw(let rawValue):
                        setCategory(rawValue, isLandmark: rawValue == "MKPOICategoryLandmark", for: index)
                    }
                }
                Divider()
                Button {
                    Haptics.selection()
                    setCategory(nil, isLandmark: false, for: index)
                } label: {
                    Label("无类型", systemImage: "minus.circle")
                }
            } label: {
                HStack {
                    Text("类型")
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: isLandmark ? "star.fill" : PlaceCategory.displaySymbol(forRawValue: raw))
                            .font(.caption.weight(.semibold))
                        Text(isLandmark ? PlaceCategory.displayTitle(forRawValue: "sight") : PlaceCategory.displayTitle(forRawValue: raw))
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .opacity(0.65)
                    }
                    .foregroundColor(isLandmark ? PlaceCategory.displayTint(forRawValue: "sight") : PlaceCategory.displayTint(forRawValue: raw))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background((isLandmark ? PlaceCategory.displayTint(forRawValue: "sight") : PlaceCategory.displayTint(forRawValue: raw)).opacity(0.14), in: Capsule())
                }
                .foregroundColor(.primary)
            }
        } header: {
            Text("\(timeLabel(start)) – \(timeLabel(end))")
        } footer: {
            if index == 2 {
                Text("两段的外沿时间保持不变，不用再改时间。地点和类型可以在这里直接改，也可以分割后到各自详情页再改。")
            }
        }
    }

    private func setCategory(_ raw: String?, isLandmark: Bool, for index: Int) {
        var part = override(for: index)
        part.categoryRaw = raw
        part.isLandmark = isLandmark
        part.categoryChosen = true
        setOverride(part, for: index)
    }

    /// 选点页的锚点：用这一段的时间（已选过新地点就用新地点的坐标）
    private func anchorStay(for index: Int) -> Stay {
        var copy = stay
        if index == 1 { copy.departure = splitDate } else { copy.arrival = splitDate }
        if let place = override(for: index).place, place.replacesLocation {
            copy.latitude = place.coordinate.latitude
            copy.longitude = place.coordinate.longitude
        }
        return copy
    }

    private func apply(candidate: PlaceCandidate, to index: Int) {
        Haptics.selection()
        var part = override(for: index)
        part.place = candidate
        // 换了地点且用户还没手动选过类型：跟随新地点自带的类型
        if !part.categoryChosen, candidate.replacesLocation, let raw = candidate.categoryRaw {
            part.categoryRaw = raw
            part.isLandmark = (raw == "sight" || raw == "MKPOICategoryLandmark")
        }
        setOverride(part, for: index)
    }
}

// MARK: - Rond-style Place Rule Adjustment Sheet (Active / Radius / Min Dwell / Drift Scatter)

/// 「更多类型」二级菜单：完整覆盖苹果原生地图类型，按类别分组；
/// 已经置顶到第一层的类型会自动从这里的子菜单中移除
struct PlaceCategoryMoreMenu: View {
    let currentRaw: String?
    let onSelect: (PlaceTypeSelection) -> Void

    @ObservedObject private var prefs = PlaceCategoryPreferences.shared

    var body: some View {
        Menu {
            ForEach(prefs.customGroups) { customGroup in
                let groupEntries = prefs.entries(in: customGroup)
                if !groupEntries.isEmpty {
                    Menu {
                        ForEach(groupEntries) { entry in
                            Button {
                                if let kindRaw = entry.kindRawValue {
                                    onSelect(.kind(kindRaw))
                                } else {
                                    onSelect(.raw(entry.id))
                                }
                            } label: {
                                HStack {
                                    Label(entry.title, systemImage: entry.symbol)
                                    if currentRaw == entry.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(customGroup.title, systemImage: customGroup.symbol)
                    }
                }
            }

            if !prefs.remainingCustomEntries.isEmpty {
                Menu {
                    ForEach(prefs.remainingCustomEntries) { entry in
                        Button {
                            onSelect(.raw(entry.id))
                        } label: {
                            HStack {
                                Label(entry.title, systemImage: entry.symbol)
                                if currentRaw == entry.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("自定义类型", systemImage: "sparkles")
                }
            }

            if !prefs.remainingKindEntries.isEmpty {
                Menu {
                    ForEach(prefs.remainingKindEntries) { entry in
                        Button {
                            if let kindRaw = entry.kindRawValue {
                                onSelect(.kind(kindRaw))
                            } else {
                                onSelect(.raw(entry.id))
                            }
                        } label: {
                            HStack {
                                Label(entry.title, systemImage: entry.symbol)
                                if currentRaw == entry.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("个人与常用", systemImage: "person.crop.circle")
                }
            }

            ForEach(PlaceCategoryGroup.allCases) { group in
                let entries = prefs.remainingEntries(in: group)
                if !entries.isEmpty {
                    Menu {
                        ForEach(entries) { entry in
                            Button {
                                onSelect(.raw(entry.id))
                            } label: {
                                HStack {
                                    Label(entry.title, systemImage: entry.symbol)
                                    if currentRaw == entry.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(group.title, systemImage: group.symbol)
                    }
                }
            }
        } label: {
            Label("更多类型", systemImage: "square.grid.2x2")
        }
    }
}

struct PlaceRuleEditorSheet: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @Environment(\.dismiss) private var dismiss

    let stay: Stay
    var preMatchedStayIDs: Set<UUID>? = nil
    /// 调用方已经明确知道要编辑哪条规则时（地点页 / 地图页的每一行都持有 `rule`），必须传进来。
    /// ⚠️ 原实现只收 `stay`，打开时用 `store.placeRule(for: stay)` 从停留坐标反查规则：
    /// 两条规则半径重叠时（一条 35m 的规则旁边有另一条 150m 的规则）会认到**另一条**规则上，
    /// 于是列表行显示的是 A（35m · 活跃），点进去编辑的却是 B（150m · 已关闭）。
    /// 用户在错规则里点保存，还会把停留点自身坐标改写成那条规则的坐标 —— 真实停留位置永久丢失。
    var explicitRuleID: UUID? = nil

    @State private var ruleID: UUID?
    @State private var placeName: String = ""
    @State private var selectedKind: StayDetailSheet.PlaceKind = .none
    @State private var selectedRawOverride: String? = nil
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @State private var initialCategoryRaw: String? = nil
    @State private var categoryModified: Bool = false
    @State private var centerCoord: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    @State private var isActive: Bool = false
    @State private var radius: Double = 150
    @State private var minDwellMinutes: Int = 10
    @State private var showDriftPoints: Bool = false
    @State private var driftPoints: [CLLocationCoordinate2D] = []
    @State private var hasLoaded = false
    /// 用户是否在「调整位置」里亲手拖动过圆心。
    /// 只有为 true 时保存才允许改写停留点坐标 —— 否则 `effectiveCoord` 仅仅是规则自带的位置。
    @State private var didUserMoveCenter = false

    private enum RuleDialog: Identifiable {
        case ignorePlace
        case confirmSaveScope(nearbyCount: Int)

        var id: String {
            switch self {
            case .ignorePlace: return "ignorePlace"
            case .confirmSaveScope(let count): return "saveScope.\(count)"
            }
        }

        var title: String {
            switch self {
            case .ignorePlace: return "忽略这个地点？"
            case .confirmSaveScope: return "是否同步更新附近历史记录？"
            }
        }
    }

    private enum RuleRoute: Hashable {
        case mapAdjust
        case mergePlace
    }

    @State private var isEditingRadius = false
    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var navPath = NavigationPath()
    @State private var activeDialog: RuleDialog?

    private let quickDwellOptions = [5, 10, 15, 20, 30]

    private var activeTitle: String {
        placeName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? stay.displayName
    }

    private var effectiveCoord: CLLocationCoordinate2D {
        hasLoaded ? centerCoord : stay.coordinate
    }

    private var matchingVisits: [Stay] {
        let centerLoc = CLLocation(latitude: effectiveCoord.latitude, longitude: effectiveCoord.longitude)
        let targetName = activeTitle
        let activeRule = ruleID.flatMap { id in store.placeRules.first(where: { $0.id == id && $0.isActive }) }
        return store.stays.filter { item in
            if item.id == stay.id { return true }
            if let activeRule {
                return item.location.distance(from: activeRule.location) <= activeRule.radius
            }
            let d = item.location.distance(from: centerLoc)
            if let seed = preMatchedStayIDs, seed.contains(item.id), d <= max(radius, 140) { return true }
            return item.displayName == targetName && d <= max(radius, 140)
        }
        .sorted { $0.arrival > $1.arrival }
    }

    var body: some View {
        let coord = effectiveCoord
        let allVisits = matchingVisits
        let visits = allVisits.count
        let regionText = [stay.cityDistrictText ?? stay.city, stay.district == nil ? stay.region : nil].compactMap { $0?.nilIfEmpty }.removingDuplicates().joined(separator: " ")

        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 1. Rond-style Gaussian-Blurred Frosted Map Card
                    ZStack(alignment: .top) {
                        RondStayRadiusMapView(
                            coordinate: coord,
                            title: activeTitle,
                            subtitle: "",
                            radius: radius,
                            isActive: isActive,
                            driftPoints: showDriftPoints ? driftPoints : [],
                            isInteractive: true
                        )
                        .frame(height: 360)

                        // Soft Gaussian-blur frosted glass fade over the top of the map (Rond signature aura)
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .frame(height: 126)
                            .mask(
                                LinearGradient(
                                    stops: [
                                        .init(color: .black, location: 0.0),
                                        .init(color: .black.opacity(0.92), location: 0.58),
                                        .init(color: .clear, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .allowsHitTesting(false)

                        // Header info floating over the blurred top aura
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 3) {
                                if !regionText.isEmpty {
                                    Text(regionText)
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.secondary)
                                }
                                HStack(spacing: 6) {
                                    Text(activeTitle)
                                        .font(.title2.bold())
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    if isActive {
                                        Text("活跃")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundColor(.green)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.16), in: Capsule())
                                    }
                                }
                                Text(isActive ? "# \(visits) 次到访（当前半径内）" : "# \(visits) 次到访")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .allowsHitTesting(false)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        Button {
                            Haptics.selection()
                            showDriftPoints.toggle()
                            if showDriftPoints && driftPoints.isEmpty {
                                driftPoints = store.historicalDriftPoints(around: coord, searchRadius: 600)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: showDriftPoints ? "circle.hexagongrid.fill" : "circle.hexagongrid")
                                    .font(.caption.weight(.semibold))
                                Text(showDriftPoints ? "隐藏原始点 (\(driftPoints.count))" : "原始坐标点")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(showDriftPoints ? .white : .primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                showDriftPoints
                                    ? AnyShapeStyle(Color.accentColor)
                                    : AnyShapeStyle(.ultraThinMaterial),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(12)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(Color.white.opacity(0.45), lineWidth: 1)
                            .allowsHitTesting(false)
                    )
                    .shadow(color: .black.opacity(0.08), radius: 12, y: 4)

                    // 2. Rond-style 4-Button Quick Action Row
                    HStack(spacing: 10) {
                        rondActionTile(title: "重命名", symbol: "character.cursor.ibeam") {
                            renameDraft = activeTitle
                            showRenameAlert = true
                        }
                        rondActionTile(title: "调整位置", symbol: "mappin.and.ellipse") {
                            navPath.append(RuleRoute.mapAdjust)
                        }
                        rondActionTile(title: "在地图打开", symbol: "arrow.up.forward.app") {
                            let item = MKMapItem(placemark: MKPlacemark(coordinate: coord.onMap))
                            item.name = activeTitle
                            item.openInMaps()
                        }
                        Menu {
                            Button {
                                renameDraft = activeTitle
                                showRenameAlert = true
                            } label: {
                                Label("重命名", systemImage: "character.cursor.ibeam")
                            }
                            Button {
                                navPath.append(RuleRoute.mapAdjust)
                            } label: {
                                Label("调整位置", systemImage: "mappin.and.ellipse")
                            }
                            Button {
                                navPath.append(RuleRoute.mergePlace)
                            } label: {
                                Label("合并到其他地点", systemImage: "arrow.triangle.merge")
                            }
                            Divider()
                            Button(role: .destructive) {
                                activeDialog = .ignorePlace
                            } label: {
                                Label("忽略地点", systemImage: "eye.slash")
                            }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundColor(.accentColor)
                                    .frame(height: 22)
                                Text("更多")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.accentColor)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }

                    // 2.5 Place Category Picker Card
                    placeCategoryCard

                    // 3. Active & Radius Card
                    VStack(alignment: .leading, spacing: 14) {
                        Toggle(isOn: $isActive) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("活跃")
                                    .font(.headline)
                                Text(isActive ? "参与后台自动吸附与省电地理围栏识别" : "未开启：仅保存名称、位置与分类，不占用系统 15 个围栏名额")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .onChange(of: isActive) { _ in Haptics.selection() }

                        Divider()

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("活跃范围半径")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text("\(Int(radius.rounded())) 米")
                                    .font(.headline.monospacedDigit())
                                    .foregroundColor(.accentColor)
                            }
                            Slider(value: $radius, in: 10...500, step: 5) { editing in
                                isEditingRadius = editing
                            }
                            .onChange(of: Int(radius.rounded())) { _ in
                                if isEditingRadius { Haptics.selection() }
                            }
                            // ⚠️ 刻度值和提示语不能挤在同一行：原先是
                            // `HStack { 10米 / Spacer / 提示语 / Spacer / 500米 }`，
                            // 11 个字的提示语被两侧刻度夹住、两边被 Spacer 顶到屏幕边缘，
                            // 窄屏上三者互相挤压。拆成两行：刻度左右对齐，提示语独占一行居中。
                            HStack {
                                Text("10 米")
                                Spacer()
                                Text("500 米")
                            }
                            .font(.caption2)
                            .foregroundColor(.secondary)

                            Text("建议刚好包住历史漂移散点")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    // 4. Minimum Dwell Duration Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("最短停留时长")
                                    .font(.headline)
                                Text("低于此时长的路过或等红灯会自动过滤")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text("\(minDwellMinutes) 分钟")
                                .font(.headline.monospacedDigit())
                                .foregroundColor(.accentColor)
                        }

                        Stepper("自定义时长（3 – 60 分钟）", value: $minDwellMinutes, in: 3...60, step: 1)
                            .font(.subheadline)

                        HStack(spacing: 8) {
                            ForEach(quickDwellOptions, id: \.self) { mins in
                                let selected = minDwellMinutes == mins
                                Button {
                                    Haptics.selection()
                                    minDwellMinutes = mins
                                } label: {
                                    Text("\(mins)分")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundColor(selected ? .white : .primary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7)
                                        .background(
                                            selected ? Color.accentColor : Color(.tertiarySystemFill),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    // 5. 所有到访记录入口（对齐 Rond：点击查看按年月分组的清单，再点击单条进入 StayDetailSheet 修改/删除）
                    NavigationLink {
                        PlaceVisitsListView(
                            placeTitle: activeTitle,
                            centerCoordinate: coord,
                            radius: radius,
                            seedStayIDs: preMatchedStayIDs ?? Set(allVisits.map(\.id))
                        )
                    } label: {
                        HStack(spacing: 10) {
                            Text("所有到访记录")
                                .font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                            Text("\(allVisits.count)")
                                .font(.body.monospacedDigit())
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 15)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("调整地点选项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveRule()
                    }
                    .fontWeight(.semibold)
                }
            }
            .alert("重命名地点", isPresented: $showRenameAlert) {
                TextField("输入新的地点名称", text: $renameDraft)
                Button("取消", role: .cancel) {}
                Button("确定") {
                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    placeName = trimmed
                    Haptics.selection()
                }
            } message: {
                Text("点击右上角「保存」后生效，届时可选择是否同步更新附近历史记录。")
            }
            .confirmationDialog(
                activeDialog?.title ?? "",
                isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
                titleVisibility: .visible,
                presenting: activeDialog
            ) { dialog in
                switch dialog {
                case .ignorePlace:
                    Button("忽略并恢复初始数据", role: .destructive) {
                        let targetStay = stay
                        let targetRuleID = ruleID
                        activeDialog = nil
                        Haptics.success()
                        // 先等 confirmationDialog 退场完成再关闭 Sheet，退场完成后再写库刷新围栏
                        PresentationScheduler.afterDismiss {
                            dismiss()
                            PresentationScheduler.afterDismiss {
                                store.resetPlaceToOriginal(targetStay, ruleID: targetRuleID)
                                engine.refreshPlaceRuleFences()
                            }
                        }
                    }
                case .confirmSaveScope(let nearbyCount):
                    Button("仅修改这一次与地点规则") {
                        activeDialog = nil
                        PresentationScheduler.afterDismiss {
                            commitRuleSave(updateNearbyHistory: false)
                        }
                    }
                    Button("同时更新附近 \(nearbyCount) 条历史记录") {
                        activeDialog = nil
                        PresentationScheduler.afterDismiss {
                            commitRuleSave(updateNearbyHistory: true)
                        }
                    }
                }
                Button("取消", role: .cancel) { activeDialog = nil }
            } message: { dialog in
                switch dialog {
                case .ignorePlace:
                    Text("忽略后，将移除此前修改的名称、地点类型和自定义规则，恢复为当初自动识别的初始数据。")
                case .confirmSaveScope(let nearbyCount):
                    Text("当前范围内已有 \(nearbyCount) 条历史到访记录。若只是本次相邻地点识别有误，可选择「仅修改这一次与地点规则」。")
                }
            }
            // 改为导航栈 push（消除 3~4 层嵌套 Sheet 叠加导致的 iOS 16 退场假死）
            .navigationDestination(for: RuleRoute.self) { route in
                switch route {
                case .mapAdjust:
                    MapPOIPickerSheet(stay: stay, currentRadius: radius, isPushed: true) { picked in
                        centerCoord = picked.coordinate
                        didUserMoveCenter = true
                        if !picked.name.isEmpty && picked.name != "所选位置" {
                            placeName = picked.name
                        }
                        driftPoints = showDriftPoints
                            ? store.historicalDriftPoints(around: picked.coordinate, searchRadius: 600)
                            : []
                        Haptics.selection()
                    }
                case .mergePlace:
                    MergePlacePickerSheet(
                        sourceStay: stay,
                        sourceRuleID: ruleID,
                        sourceName: activeTitle,
                        sourceCoord: effectiveCoord,
                        isPushed: true
                    ) { target in
                        let targetStay = stay
                        let targetRuleID = ruleID
                        Haptics.success()
                        // Alert 已完成退场后，先关闭整个 PlaceRuleEditorSheet，待退场稳定后再写库与刷新围栏
                        dismiss()
                        PresentationScheduler.afterDismiss {
                            store.mergePlace(from: targetStay, sourceRuleID: targetRuleID, into: target)
                            engine.refreshPlaceRuleFences()
                        }
                    }
                }
            }
            .onAppear {
                guard !hasLoaded else { return }
                hasLoaded = true
                // ⚠️ 调用方传了明确的规则 ID 时必须按 ID 加载，绝不能退回「用 stay 反查」。
                // 两条规则半径重叠时反查会认到邻居规则上，编辑的就不再是用户点的那一条。
                let existing = explicitRuleID
                    .flatMap { id in store.placeRules.first(where: { $0.id == id }) }
                    ?? store.placeRule(for: stay)
                let catRaw = existing?.categoryRaw ?? stay.categoryRaw
                initialCategoryRaw = catRaw
                if let raw = catRaw, let matched = StayDetailSheet.PlaceKind(rawValue: raw) {
                    selectedKind = matched
                } else if stay.isLandmark {
                    selectedKind = .sight
                } else {
                    selectedKind = .none
                }
                if let existing {
                    ruleID = existing.id
                    placeName = existing.name
                    centerCoord = existing.coordinate
                    isActive = existing.isActive
                    radius = existing.radius
                    minDwellMinutes = existing.minDwellMinutes
                } else {
                    placeName = stay.displayName
                    centerCoord = stay.coordinate
                    radius = 100
                    minDwellMinutes = 10
                    isActive = false
                }
            }
        }
    }

    private var currentCategoryRaw: String? {
        if categoryModified {
            if let selectedRawOverride { return selectedRawOverride }
            return selectedKind == .none ? nil : selectedKind.rawValue
        }
        return initialCategoryRaw
    }

    private var placeCategoryCard: some View {
        let hasExplicitCategory = currentCategoryRaw != nil || (!categoryModified && stay.isLandmark)
        let effectiveRaw = currentCategoryRaw ?? ((!categoryModified && stay.isLandmark) ? "sight" : nil)
        let displayTitle: String = hasExplicitCategory ? PlaceCategory.displayTitle(forRawValue: effectiveRaw) : "无类型"
        let tint: Color = hasExplicitCategory ? PlaceCategory.displayTint(forRawValue: effectiveRaw) : .secondary
        let iconSymbol: String = hasExplicitCategory ? PlaceCategory.displaySymbol(forRawValue: effectiveRaw) : "tag"

        return Menu {
            // 第一层：用户自定义的常用类型
            ForEach(categoryPrefs.pinnedEntries) { entry in
                Button {
                    if let kindRaw = entry.kindRawValue, let kind = StayDetailSheet.PlaceKind(rawValue: kindRaw) {
                        selectedKind = kind
                    } else {
                        selectedKind = .none
                        selectedRawOverride = entry.id
                    }
                    categoryModified = true
                    Haptics.selection()
                } label: {
                    HStack {
                        Label(entry.title, systemImage: entry.symbol)
                        if currentCategoryRaw == entry.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            PlaceCategoryMoreMenu(currentRaw: currentCategoryRaw) { selection in
                switch selection {
                case .kind(let rawValue):
                    selectedKind = StayDetailSheet.PlaceKind(rawValue: rawValue) ?? .none
                    selectedRawOverride = nil
                case .raw(let rawValue):
                    selectedKind = .none
                    selectedRawOverride = rawValue
                }
                categoryModified = true
                Haptics.selection()
            }
            Divider()
            Button(role: hasExplicitCategory ? .destructive : nil) {
                selectedKind = .none
                selectedRawOverride = nil
                categoryModified = true
                Haptics.selection()
            } label: {
                HStack {
                    Label(hasExplicitCategory ? "清除类型" : "无类型", systemImage: "minus.circle")
                    if !hasExplicitCategory {
                        Image(systemName: "checkmark")
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.16))
                        .frame(width: 36, height: 36)
                    Image(systemName: iconSymbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("地点类型")
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text("用于图标展示与「已标记」地点筛选")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                HStack(spacing: 5) {
                    Text(displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(hasExplicitCategory ? tint : .secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rondActionTile(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(height: 22)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.accentColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func saveRule() {
        let finalName = activeTitle
        let finalCatRaw = currentCategoryRaw
        let newLoc = CLLocation(latitude: effectiveCoord.latitude, longitude: effectiveCoord.longitude)
        // 同 `commitRuleSave`：只有用户亲手拖过圆心才算「移动了位置」，
        // 否则规则自带的位置会被误当成用户要求的搬迁，从而改写停留点坐标。
        let coordMoved = didUserMoveCenter && newLoc.distance(from: stay.location) > 1
        let stayMissingRuleCategory = (finalCatRaw != nil && stay.categoryRaw != finalCatRaw)
        let hasMetadataChange = (finalName != stay.displayName || categoryModified || stayMissingRuleCategory || coordMoved)
        if hasMetadataChange {
            let nearbyCount = store.nearbyOtherStaysCount(for: stay, radius: radius)
            if nearbyCount > 0 {
                activeDialog = .confirmSaveScope(nearbyCount: nearbyCount)
                return
            }
        }
        commitRuleSave(updateNearbyHistory: false)
    }

    private func commitRuleSave(updateNearbyHistory: Bool) {
        let finalName = activeTitle
        let finalCatRaw = currentCategoryRaw
        let savedCoord = effectiveCoord
        let savedRadius = radius
        let savedStay = stay
        let newLoc = CLLocation(latitude: savedCoord.latitude, longitude: savedCoord.longitude)
        // ⚠️ 「规则圆心」与「停留点位置」是两回事：用户没在地图上拖过圆心时，`effectiveCoord` 只是
        // 规则自带的位置，绝不能当成「用户要求把停留点搬到这里」。原实现按它算 `coordMoved`，
        // 于是在一条认错的规则里点保存，就会把停留点坐标改写成那条规则的位置 —— 真实停留位置永久丢失。
        // 只有用户在「调整位置」里亲手拖过（`didUserMoveCenter`）才算移动。
        let coordMoved = didUserMoveCenter && newLoc.distance(from: savedStay.location) > 1
        let stayMissingRuleCategory = (finalCatRaw != nil && savedStay.categoryRaw != finalCatRaw)
        let shouldUpdateCategory = categoryModified || stayMissingRuleCategory
        let rule = PlaceRule(
            id: ruleID ?? UUID(),
            name: finalName,
            categoryRaw: finalCatRaw,
            latitude: savedCoord.latitude,
            longitude: savedCoord.longitude,
            isActive: isActive,
            radius: savedRadius,
            minDwellMinutes: minDwellMinutes
        )
        Haptics.success()
        // 先执行 dismiss()，待 Sheet 退场彻底完成后再写 DataStore 与刷新围栏，避免广播 @Published 与退场动画同帧死锁
        dismiss()
        PresentationScheduler.afterDismiss {
            store.upsertPlaceRule(rule)
            var targetStay = savedStay
            if coordMoved, var live = store.stays.first(where: { $0.id == savedStay.id }) {
                live.latitude = savedCoord.latitude
                live.longitude = savedCoord.longitude
                store.upsertStay(live)
                targetStay = live
            }
            if finalName != savedStay.displayName || shouldUpdateCategory || coordMoved {
                if updateNearbyHistory {
                    store.renameNearby(
                        targetStay,
                        to: finalName,
                        categoryRaw: finalCatRaw,
                        updateCategory: shouldUpdateCategory,
                        note: targetStay.note,
                        radius: savedRadius
                    )
                } else {
                    store.updateSingleStay(
                        targetStay,
                        to: finalName,
                        categoryRaw: finalCatRaw,
                        updateCategory: shouldUpdateCategory,
                        note: targetStay.note
                    )
                }
            }
            engine.refreshPlaceRuleFences()
        }
    }
}

// MARK: - Merge Place Target Picker Sheet

private struct MergePlacePickerSheet: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    let sourceStay: Stay
    let sourceRuleID: UUID?
    let sourceName: String
    let sourceCoord: CLLocationCoordinate2D
    var isPushed: Bool = false
    let onConfirmMerge: (DataStore.MergePlaceTarget) -> Void

    @State private var searchText = ""
    @State private var targets: [DataStore.MergePlaceTarget] = []
    @State private var isLoading = true
    @State private var pendingTarget: DataStore.MergePlaceTarget?

    private var filteredTargets: [DataStore.MergePlaceTarget] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return targets }
        return targets.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        Group {
            if isPushed {
                pickerBody
            } else {
                NavigationStack { pickerBody }
            }
        }
    }

    private var pickerBody: some View {
        Group {
            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在整理可合并地点…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredTargets.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "mappin.slash")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("没有找到可合并的目标地点")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredTargets) { item in
                    Button {
                        Haptics.selection()
                        pendingTarget = item
                    } label: {
                        HStack(spacing: 12) {
                            let hasCategory = (item.categoryRaw?.isEmpty == false)
                            let tint: Color = hasCategory ? PlaceCategory.displayTint(forRawValue: item.categoryRaw) : .gray
                            let symbol = hasCategory ? PlaceCategory.displaySymbol(forRawValue: item.categoryRaw) : "mappin"
                            ZStack {
                                Circle()
                                    .fill(tint.opacity(0.16))
                                    .frame(width: 36, height: 36)
                                Image(systemName: symbol)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(tint)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(item.name)
                                        .font(.body.weight(.medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    if item.ruleID != nil {
                                        Text("\(Int(item.radius))m")
                                            .font(.caption2.weight(.medium).monospacedDigit())
                                            .foregroundColor(.green)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.14), in: Capsule())
                                    }
                                }
                                Text("\(Self.formatDist(item.distanceMeters)) · \(item.visitCount) 次到访")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("合并到其他地点")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索目标地点名称")
        .toolbar {
            if !isPushed {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .alert("确认合并地点？", isPresented: Binding(get: { pendingTarget != nil }, set: { if !$0 { pendingTarget = nil } })) {
            Button("取消", role: .cancel) { pendingTarget = nil }
            Button("确认合并", role: .destructive) {
                if let target = pendingTarget {
                    pendingTarget = nil
                    // 先等 Alert 彻底退场，再交由外层关闭 Sheet 并写库，禁止 Alert + Sheet + 写库同帧并发
                    PresentationScheduler.afterDismiss {
                        if !isPushed { dismiss() }
                        onConfirmMerge(target)
                    }
                }
            }
        } message: {
            if let target = pendingTarget {
                Text("将「\(sourceName)」的到访记录合并到「\(target.name)」，并移除重复的地点条目。")
            }
        }
        .task {
            let originLat = sourceCoord.latitude
            let originLon = sourceCoord.longitude
            let skipRuleID = sourceRuleID
            let skipStayID = sourceStay.id
            let staysSnap = store.stays
            let rulesSnap = store.placeRules
            let built = await Task.detached(priority: .userInitiated) {
                Self.computeTargets(originLat: originLat, originLon: originLon, skipRuleID: skipRuleID, skipStayID: skipStayID, stays: staysSnap, rules: rulesSnap)
            }.value
            targets = built
            isLoading = false
        }
    }

    private nonisolated static func fastMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let rad = Double.pi / 180.0
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat * 0.5)
        let b = sin(dLon * 0.5)
        let h = a * a + cos(lat1 * rad) * cos(lat2 * rad) * b * b
        return 12_742_000.0 * asin(min(1.0, sqrt(h)))
    }

    private nonisolated static func formatDist(_ meters: Double) -> String {
        if meters >= 1000 { return String(format: "%.1f 公里", meters / 1000.0) }
        return "\(Int(meters.rounded())) 米"
    }

    private nonisolated static func computeTargets(
        originLat: Double,
        originLon: Double,
        skipRuleID: UUID?,
        skipStayID: UUID,
        stays: [Stay],
        rules: [PlaceRule]
    ) -> [DataStore.MergePlaceTarget] {
        var result: [DataStore.MergePlaceTarget] = []

        for rule in rules where rule.id != skipRuleID {
            let dist = fastMeters(lat1: originLat, lon1: originLon, lat2: rule.latitude, lon2: rule.longitude)
            let count = stays.reduce(0) { acc, s in
                acc + (fastMeters(lat1: rule.latitude, lon1: rule.longitude, lat2: s.latitude, lon2: s.longitude) <= rule.radius ? 1 : 0)
            }
            result.append(DataStore.MergePlaceTarget(
                id: "rule_\(rule.id.uuidString)",
                name: rule.name,
                categoryRaw: rule.categoryRaw,
                latitude: rule.latitude,
                longitude: rule.longitude,
                ruleID: rule.id,
                radius: rule.radius,
                visitCount: max(1, count),
                distanceMeters: dist
            ))
        }

        for s in stays where s.id != skipStayID {
            let name = s.displayName
            guard name != "未知地点" else { continue }
            let distFromOrigin = fastMeters(lat1: originLat, lon1: originLon, lat2: s.latitude, lon2: s.longitude)
            if distFromOrigin <= 35 { continue }
            if result.contains(where: { existing in
                let d = fastMeters(lat1: existing.latitude, lon1: existing.longitude, lat2: s.latitude, lon2: s.longitude)
                return d <= max(existing.radius, 75) || (existing.name == name && d <= 200)
            }) {
                continue
            }
            result.append(DataStore.MergePlaceTarget(
                id: "stay_\(s.id.uuidString)",
                name: name,
                categoryRaw: s.categoryRaw,
                latitude: s.latitude,
                longitude: s.longitude,
                ruleID: nil,
                radius: 80,
                visitCount: 1,
                distanceMeters: distFromOrigin
            ))
        }

        return result.sorted { $0.distanceMeters < $1.distanceMeters }
    }
}

// MARK: - Rond-style Radius Circle + Drift Scatter Map

private final class RondPlacePinAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?

    init(coordinate: CLLocationCoordinate2D, title: String?, subtitle: String?) {
        self.coordinate = coordinate
        self.title = title
        self.subtitle = subtitle
    }
}

private final class DriftPointsOverlay: NSObject, MKOverlay {
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect
    let mapPoints: [MKMapPoint]
    let insideMask: [Bool]

    init(centerGPS: CLLocationCoordinate2D, radius: CLLocationDistance, gpsPoints: [CLLocationCoordinate2D]) {
        let centerMap = centerGPS.onMap
        self.coordinate = centerMap
        let centerLoc = CLLocation(latitude: centerGPS.latitude, longitude: centerGPS.longitude)

        var pts: [MKMapPoint] = []
        var mask: [Bool] = []
        pts.reserveCapacity(gpsPoints.count)
        mask.reserveCapacity(gpsPoints.count)

        var rect = MKMapRect(origin: MKMapPoint(centerMap), size: MKMapSize(width: 0, height: 0))
        for p in gpsPoints {
            let mp = MKMapPoint(p.onMap)
            pts.append(mp)
            let d = CLLocation(latitude: p.latitude, longitude: p.longitude).distance(from: centerLoc)
            mask.append(d <= radius)
            rect = rect.union(MKMapRect(x: mp.x - 100, y: mp.y - 100, width: 200, height: 200))
        }
        self.mapPoints = pts
        self.insideMask = mask
        self.boundingMapRect = rect.insetBy(dx: -500, dy: -500)
        super.init()
    }
}

private final class DriftPointsOverlayRenderer: MKOverlayRenderer {
    private let driftOverlay: DriftPointsOverlay

    init(overlay: DriftPointsOverlay) {
        self.driftOverlay = overlay
        super.init(overlay: overlay)
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let dotR = max(1.5, 3.6 / zoomScale)
        let pad = dotR * 2.0
        let paddedRect = mapRect.insetBy(dx: -pad, dy: -pad)

        let insideColor = UIColor.systemBlue.withAlphaComponent(0.86).cgColor
        let outsideColor = UIColor.systemBlue.withAlphaComponent(0.30).cgColor
        let borderColor = UIColor.white.withAlphaComponent(0.75).cgColor
        let lineW = max(0.5, 0.9 / zoomScale)

        context.saveGState()
        context.setLineWidth(lineW)
        context.setStrokeColor(borderColor)

        let count = driftOverlay.mapPoints.count
        for i in 0..<count {
            let mp = driftOverlay.mapPoints[i]
            guard paddedRect.contains(mp) else { continue }
            let pt = point(for: mp)
            let circleRect = CGRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)
            context.setFillColor(driftOverlay.insideMask[i] ? insideColor : outsideColor)
            context.fillEllipse(in: circleRect)
            if driftOverlay.insideMask[i] {
                context.strokeEllipse(in: circleRect)
            }
        }
        context.restoreGState()
    }
}

private final class StyledRadiusCircle: MKCircle {
    var isActiveRule: Bool = true
}

private struct RondStayRadiusMapView: UIViewRepresentable {
    let coordinate: CLLocationCoordinate2D
    let title: String
    let subtitle: String
    let radius: Double
    var showsRadius: Bool = true
    let isActive: Bool
    let driftPoints: [CLLocationCoordinate2D]
    let isInteractive: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .flat)
        map.preferredConfiguration = config
        map.showsCompass = false
        map.showsScale = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.isScrollEnabled = isInteractive
        map.isZoomEnabled = isInteractive
        map.delegate = context.coordinator
        return map
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        map.delegate = nil
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let centerOnMap = coordinate.onMap
        let centerKey = "\(centerOnMap.latitude)|\(centerOnMap.longitude)"
        let sig = "\(centerKey)|\(title)|\(subtitle)|\(Int(radius))|\(showsRadius)|\(isActive)|\(driftPoints.count)"
        guard context.coordinator.lastSig != sig else { return }
        let wasSet = context.coordinator.hasSetRegion
        let radiusChanged = context.coordinator.lastRadius != Int(radius) || context.coordinator.lastShowsRadius != showsRadius
        let coordChanged = context.coordinator.lastCenterKey != centerKey
        context.coordinator.lastSig = sig
        context.coordinator.lastRadius = Int(radius)
        context.coordinator.lastShowsRadius = showsRadius
        context.coordinator.lastCenterKey = centerKey

        map.removeOverlays(map.overlays)
        if showsRadius {
            let circle = StyledRadiusCircle(center: centerOnMap, radius: radius)
            circle.isActiveRule = isActive
            map.addOverlay(circle)
        }

        if !driftPoints.isEmpty {
            let overlay = DriftPointsOverlay(centerGPS: coordinate, radius: radius, gpsPoints: driftPoints)
            map.addOverlay(overlay, level: .aboveLabels)
        }

        let existingPins = map.annotations.filter { $0 is RondPlacePinAnnotation }
        map.removeAnnotations(existingPins)
        let pin = RondPlacePinAnnotation(
            coordinate: centerOnMap,
            title: title,
            subtitle: subtitle.nilIfEmpty
        )
        map.addAnnotation(pin)

        if !wasSet || radiusChanged || coordChanged {
            context.coordinator.hasSetRegion = true
            let spanMeters = showsRadius ? max(180, radius * 3.4) : 260
            let region = MKCoordinateRegion(
                center: centerOnMap,
                latitudinalMeters: spanMeters,
                longitudinalMeters: spanMeters
            )
            map.setRegion(region, animated: wasSet && (radiusChanged || coordChanged))
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastSig = ""
        var lastRadius = 0
        var lastShowsRadius = true
        var lastCenterKey = ""
        var hasSetRegion = false

        private lazy var rondPinImage: UIImage = {
            let w: CGFloat = 34
            let h: CGFloat = 42
            return UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { ctx in
                let cg = ctx.cgContext
                cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 4, color: UIColor.black.withAlphaComponent(0.28).cgColor)
                let headRect = CGRect(x: 3, y: 2, width: 28, height: 28)
                UIColor(white: 0.48, alpha: 1.0).setFill()
                UIBezierPath(ovalIn: headRect).fill()

                let tip = UIBezierPath()
                tip.move(to: CGPoint(x: 11, y: 26))
                tip.addLine(to: CGPoint(x: 23, y: 26))
                tip.addLine(to: CGPoint(x: 17, y: 39))
                tip.close()
                tip.fill()

                cg.setShadow(offset: .zero, blur: 0, color: nil)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: 14, y: 10, width: 6, height: 6)).fill()
                let stem = UIBezierPath(roundedRect: CGRect(x: 16, y: 15, width: 2, height: 9), cornerRadius: 1)
                stem.fill()
            }
        }()

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let drift = overlay as? DriftPointsOverlay {
                return DriftPointsOverlayRenderer(overlay: drift)
            }
            if let circle = overlay as? StyledRadiusCircle {
                let r = MKCircleRenderer(circle: circle)
                let color: UIColor = circle.isActiveRule ? .systemBlue : .systemGray
                r.fillColor = color.withAlphaComponent(0.18)
                r.strokeColor = color.withAlphaComponent(0.82)
                r.lineWidth = 2.0
                if !circle.isActiveRule {
                    r.lineDashPattern = [6, 5]
                }
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let pin = annotation as? RondPlacePinAnnotation {
                let id = "rondPlacePin"
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: id)
                    ?? MKAnnotationView(annotation: pin, reuseIdentifier: id)
                v.annotation = pin
                v.image = rondPinImage
                v.centerOffset = CGPoint(x: 0, y: -18)
                v.canShowCallout = true
                v.displayPriority = .required
                return v
            }
            return nil
        }
    }
}

// MARK: - Photos Grid Inside Detail Form

private struct StayDetailPhotoStrip: View {
    let photos: [PhotoPreviewItem]
    @State private var expanded = false

    private static let cols = 4
    private static let collapsedLimit = 8

    private var shown: [PhotoPreviewItem] {
        expanded ? photos : Array(photos.prefix(Self.collapsedLimit))
    }

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 6) {
                ForEach(Array(stride(from: 0, to: shown.count, by: Self.cols)), id: \.self) { start in
                    HStack(spacing: 6) {
                        ForEach(start..<(start + Self.cols), id: \.self) { index in
                            if index < shown.count {
                                photoTile(shown[index], index: index)
                            } else {
                                Color.clear.aspectRatio(1, contentMode: .fit)
                            }
                        }
                    }
                }
            }

            if photos.count > Self.collapsedLimit {
                Button {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(expanded ? "收起照片" : "展开全部 \(photos.count) 张")
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func photoTile(_ item: PhotoPreviewItem, index: Int) -> some View {
        Button {
            PhotoLightboxPresenter.present(items: photos, startIndex: index)
        } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    Image(uiImage: item.thumbnail)
                        .resizable()
                        .scaledToFill()
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressableStyle())
    }
}

// MARK: - Moment / Note Composer Sheet (Rond-style Place Header + Note + Animated Mood Bar)

private struct StayNoteComposerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let stay: Stay
    let onSave: (String, StayMood?) -> Void
    @State private var text: String
    @State private var selectedMood: StayMood?

    init(stay: Stay, onSave: @escaping (String, StayMood?) -> Void) {
        self.stay = stay
        self.onSave = onSave
        _text = State(initialValue: stay.note ?? "")
        _selectedMood = State(initialValue: stay.moodRaw.flatMap(StayMood.init))
    }

    private var timeRangeText: String {
        let start = Formatters.string(stay.arrival, format: "M月d日 HH:mm")
        guard let dep = stay.departure else { return "\(start) – 现在" }
        if Calendar.current.isDate(stay.arrival, inSameDayAs: dep) {
            return "\(start) – \(Formatters.timeHM(dep))"
        }
        return "\(start) – \(Formatters.string(dep, format: "M月d日 HH:mm"))"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. Top Place Summary Card
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(stay.categoryDisplayTint.opacity(0.18))
                                .frame(width: 42, height: 42)
                            Image(systemName: stay.categoryDisplaySymbol)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(stay.categoryRaw == nil && !stay.isLandmark ? .secondary : stay.categoryDisplayTint)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(stay.displayName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(Formatters.duration(stay.duration))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                    .fixedSize()
                            }
                            Text(timeRangeText)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    // 2. Middle Note Editor Card
                    ZStack(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("添加备注")
                                .font(.body)
                                .foregroundColor(Color(.placeholderText))
                                .padding(.top, 14)
                                .padding(.leading, 16)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $text)
                            .font(.body)
                            .frame(minHeight: 150)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .scrollContentBackground(.hidden)
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    // 3. Bottom 7-Mood Animated Emoji Bar
                    MoodPickerBar(selectedMood: $selectedMood)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("记录心情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let savedText = text
                        let savedMood = selectedMood
                        dismiss()
                        // 先关弹窗，下一帧再写库，避免 dismiss 与 upsertStay 同帧竞争
                        DispatchQueue.main.async { onSave(savedText, savedMood) }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Offline Astronomical Sunrise / Sunset & Moon Phase Calculator

private enum SkyAstronomy {
    struct SunInfo {
        let rangeText: String
        let sunsetText: String
        let sunsetDate: Date?
    }

    struct MoonInfo {
        let name: String
        let symbol: String
        let illuminationPercent: Int
    }

    static func sunInfo(date: Date, lat: Double, lon: Double) -> SunInfo {
        let cal = Calendar(identifier: .gregorian)
        let dayOfYear = Double(cal.ordinality(of: .day, in: .year, for: date) ?? 1)
        let tzOffsetHours = Double(TimeZone.current.secondsFromGMT(for: date)) / 3600.0

        let gamma = 2.0 * .pi / 365.0 * (dayOfYear - 1.0)
        let eqTime = 229.18 * (
            0.000075
            + 0.001868 * cos(gamma)
            - 0.032077 * sin(gamma)
            - 0.014615 * cos(2 * gamma)
            - 0.040849 * sin(2 * gamma)
        )
        let decl = 0.006918
            - 0.399912 * cos(gamma)
            + 0.070257 * sin(gamma)
            - 0.006758 * cos(2 * gamma)
            + 0.000907 * sin(2 * gamma)
            - 0.002697 * cos(3 * gamma)
            + 0.00148 * sin(3 * gamma)

        let latRad = lat * .pi / 180.0
        let zenithRad = 90.833 * .pi / 180.0
        let cosHA = (cos(zenithRad) / (cos(latRad) * cos(decl))) - tan(latRad) * tan(decl)
        guard cosHA >= -1.0 && cosHA <= 1.0 else {
            let polar = cosHA < -1.0 ? "极昼" : "极夜"
            return SunInfo(rangeText: polar, sunsetText: "", sunsetDate: nil)
        }
        let haDeg = acos(cosHA) * 180.0 / .pi
        let sunriseMin = 720.0 - 4.0 * (lon + haDeg) - eqTime + tzOffsetHours * 60.0
        let sunsetMin = 720.0 - 4.0 * (lon - haDeg) - eqTime + tzOffsetHours * 60.0

        func fmt(_ totalMinutes: Double) -> String {
            let wrapped = (Int(totalMinutes.rounded()) % 1440 + 1440) % 1440
            return String(format: "%02d:%02d", wrapped / 60, wrapped % 60)
        }
        let sunsetStr = fmt(sunsetMin)
        let dayStart = Calendar.current.startOfDay(for: date)
        let wrappedSunset = (Int(sunsetMin.rounded()) % 1440 + 1440) % 1440
        let sunsetDate = dayStart.addingTimeInterval(Double(wrappedSunset) * 60.0)
        return SunInfo(rangeText: "\(fmt(sunriseMin)) – \(sunsetStr)", sunsetText: sunsetStr, sunsetDate: sunsetDate)
    }

    static func moonPhase(for date: Date) -> MoonInfo {
        let synodicMonth = 29.53058867
        let daysSinceRef = (date.timeIntervalSince1970 - 947_182_440.0) / 86_400.0
        var age = daysSinceRef.truncatingRemainder(dividingBy: synodicMonth)
        if age < 0 { age += synodicMonth }
        let phase = age / synodicMonth
        let illum = Int(((1.0 - cos(phase * 2.0 * .pi)) / 2.0 * 100.0).rounded())

        switch phase {
        case 0.0..<0.03, 0.97...1.0:
            return MoonInfo(name: "新月", symbol: "moonphase.new.moon", illuminationPercent: illum)
        case 0.03..<0.22:
            return MoonInfo(name: "蛾眉月", symbol: "moonphase.waxing.crescent", illuminationPercent: illum)
        case 0.22..<0.28:
            return MoonInfo(name: "上弦月", symbol: "moonphase.first.quarter", illuminationPercent: illum)
        case 0.28..<0.47:
            return MoonInfo(name: "盈凸月", symbol: "moonphase.waxing.gibbous", illuminationPercent: illum)
        case 0.47..<0.53:
            return MoonInfo(name: "满月", symbol: "moonphase.full.moon", illuminationPercent: illum)
        case 0.53..<0.72:
            return MoonInfo(name: "亏凸月", symbol: "moonphase.waning.gibbous", illuminationPercent: illum)
        case 0.72..<0.78:
            return MoonInfo(name: "下弦月", symbol: "moonphase.last.quarter", illuminationPercent: illum)
        default:
            return MoonInfo(name: "残月", symbol: "moonphase.waning.crescent", illuminationPercent: illum)
        }
    }
}

#if DEBUG
private struct DebugAppleRawDataSheet: View {
    @EnvironmentObject private var tagger: PlaceTagger
    @Environment(\.dismiss) private var dismiss

    let stay: Stay
    @State private var inspection: PlaceTagger.DebugAppleRawInspection?
    @State private var isLoading = true
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在实时查询苹果 POI 与反地理编码接口…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let data = inspection {
                    List {
                        Section("最终判定结论") {
                            LabeledContent("当前保存名称", value: stay.displayName)
                            LabeledContent("本次算法选中") {
                                Text(data.finalPickedName)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.blue)
                            }
                            Text(data.finalDecisionReason)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(format: "WGS-84: %.6f, %.6f", data.wgs84.latitude, data.wgs84.longitude))
                                Text(String(format: "GCJ-02 (查询用): %.6f, %.6f", data.gcj02.latitude, data.gcj02.longitude))
                            }
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                        }

                        Section {
                            if let err = data.amapError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundColor(data.amapConfigured ? .red : .secondary)
                            }
                            if data.amapPOIs.isEmpty && data.amapConfigured && data.amapError == nil {
                                Text("高德 120m 范围未返回周边商户")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(data.amapPOIs.prefix(20)) { item in
                                    poiRow(item, scoreLabel: "加权 \(Int(item.effectiveScore.rounded()))m")
                                }
                            }
                        } header: {
                            Text("接口 0：高德 Web 服务 120m 商户（共 \(data.amapPOIs.count) 条）")
                        }

                        Section {
                            if let err = data.poi45Error {
                                Text("查询异常: \(err)").font(.caption).foregroundColor(.red)
                            }
                            if data.poi45.isEmpty {
                                Text("苹果 45m 范围未返回任何 POI")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(data.poi45) { item in
                                    poiRow(item, scoreLabel: "加权 \(Int(item.effectiveScore.rounded()))m")
                                }
                            }
                        } header: {
                            Text("接口 1A：周边 45m POI（共 \(data.poi45.count) 条）")
                        } footer: {
                            Text("按真实距离从近到远列出；小区/建筑类名称会加 +25m 惩罚，优先选中具体底商。")
                        }

                        Section {
                            if let err = data.poi120Error {
                                Text("查询异常: \(err)").font(.caption).foregroundColor(.red)
                            }
                            if data.poi120.isEmpty {
                                Text("苹果 120m 范围未返回任何 POI")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(data.poi120) { item in
                                    poiRow(item, scoreLabel: "评分 \(Int(item.effectiveScore.rounded()))")
                                }
                            }
                        } header: {
                            Text("接口 1B：周边 120m POI（共 \(data.poi120.count) 条）")
                        }

                        Section {
                            if let err = data.poi120FilterAllError {
                                Text("查询异常: \(err)").font(.caption).foregroundColor(.red)
                            }
                            if data.poi120FilterAll.isEmpty {
                                Text("无返回")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(data.poi120FilterAll.prefix(15)) { item in
                                    poiRow(item, scoreLabel: "实距 \(Int(item.distanceMeters.rounded()))m")
                                }
                            }
                        } header: {
                            Text("对照 1C：120m + filter=.includingAll（共 \(data.poi120FilterAll.count) 条）")
                        }

                        Section {
                            if let err = data.searchByStreetError {
                                Text("查询异常: \(err)").font(.caption).foregroundColor(.red)
                            }
                            if data.searchByStreet.isEmpty {
                                Text("无返回")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(data.searchByStreet.prefix(15)) { item in
                                    poiRow(item, scoreLabel: "实距 \(Int(item.distanceMeters.rounded()))m")
                                }
                            }
                        } header: {
                            Text("对照 1D：MKLocalSearch「\(data.searchByStreetQuery)」160m（共 \(data.searchByStreet.count) 条）")
                        }

                        Section {
                            if let err = data.searchByStoreError {
                                Text("查询异常: \(err)").font(.caption).foregroundColor(.red)
                            }
                            if data.searchByStore.isEmpty {
                                Text("无返回")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(data.searchByStore.prefix(15)) { item in
                                    poiRow(item, scoreLabel: "实距 \(Int(item.distanceMeters.rounded()))m")
                                }
                            }
                        } header: {
                            Text("对照 1E：MKLocalSearch「店」160m（共 \(data.searchByStore.count) 条）")
                        }

                        Section {
                            if let err = data.geocodeError {
                                Text("查询异常: \(err)").font(.caption).foregroundColor(.red)
                            }
                            ForEach(Array(data.geocodeFields.enumerated()), id: \.offset) { _, row in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(row.key)
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.secondary)
                                    Spacer(minLength: 8)
                                    Text(row.value)
                                        .font(.caption)
                                        .foregroundColor(.primary)
                                        .multilineTextAlignment(.trailing)
                                }
                            }
                        } header: {
                            Text("接口 2：CLGeocoder 反地理编码原始字段")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("苹果接口原始数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if let data = inspection {
                        Button(copied ? "已复制 ✓" : "复制") {
                            UIPasteboard.general.string = data.formattedText()
                            Haptics.success()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copied = false
                            }
                        }
                    }
                }
            }
            .task {
                isLoading = true
                inspection = await tagger.debugInspectRawAppleData(for: stay)
                isLoading = false
            }
        }
    }

    private func poiRow(_ item: PlaceTagger.DebugRawPOIItem, scoreLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.name)
                    .font(.subheadline.weight(item.isSelected ? .bold : .medium))
                    .foregroundColor(item.isExcludedUtility ? .secondary : .primary)
                Spacer(minLength: 4)
                Text("\(Int(item.distanceMeters.rounded()))m")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundColor(.blue)
            }
            HStack(spacing: 6) {
                Text("\(item.categoryTitle) (\(item.categoryRaw ?? "nil"))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(scoreLabel)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            if item.isSelected || item.isResidentialPenalized || item.isExcludedUtility {
                HStack(spacing: 6) {
                    if item.isSelected {
                        badgePill("✓ 最终选中", color: .green)
                    }
                    if item.isResidentialPenalized {
                        badgePill("小区/建筑 +25m降权", color: .orange)
                    }
                    if item.isExcludedUtility {
                        badgePill("已过滤(公共设施)", color: .gray)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func badgePill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}
#endif

// MARK: - iOS 16 Toolbar Close Button (Immune to SwiftUI Menu Dismissal Lock)

private struct UIKitToolbarCloseButton: UIViewRepresentable {
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        button.setImage(UIImage(systemName: "xmark", withConfiguration: config), for: .normal)
        button.accessibilityLabel = "关闭"
        button.contentEdgeInsets = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        button.addTarget(context.coordinator, action: #selector(Coordinator.didTap(_:)), for: .touchUpInside)
        context.coordinator.button = button
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {
        context.coordinator.action = action
    }

    static func dismantleUIView(_ uiView: UIButton, coordinator: Coordinator) {
        uiView.removeTarget(coordinator, action: nil, for: .allEvents)
        coordinator.button = nil
    }

    final class Coordinator: NSObject {
        var action: () -> Void
        weak var button: UIButton?

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func didTap(_ sender: UIButton) {
            action()
            // 兜底：若 iOS 16 在 Menu 弹出/关闭后导致 SwiftUI dismiss() 失效，下一帧直接通过 UIKit 关闭当前 Sheet
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak sender] in
                guard let sender, sender.window != nil else { return }
                var responder: UIResponder? = sender
                while let next = responder?.next {
                    if let vc = next as? UIViewController, vc.presentingViewController != nil {
                        if !vc.isBeingDismissed {
                            vc.dismiss(animated: true)
                        }
                        break
                    }
                    responder = next
                }
            }
        }
    }
}

