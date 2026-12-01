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

    private enum ActiveSheet: Identifiable {
        case noteComposer
        case renamePlace
        case adjustTime
        case placeRule

        var id: Int {
            switch self {
            case .noteComposer: return 0
            case .renamePlace: return 1
            case .adjustTime: return 2
            case .placeRule: return 3
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var confirmingDelete = false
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
        let ruleIsActive = rule?.isActive ?? true
        let isPrivate = store.isCoordinatePrivate(current.coordinate)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    rondMapHeader(current, radius: activeRadius, isActive: ruleIsActive)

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
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            Haptics.selection()
                            activeSheet = .placeRule
                        } label: {
                            Label("调整地点选项", systemImage: "scope")
                        }

                        Button {
                            let item = MKMapItem(placemark: MKPlacemark(coordinate: current.coordinate.onMap))
                            item.name = current.displayName
                            item.openInMaps()
                        } label: {
                            Label("在“地图”中打开", systemImage: "map")
                        }

                        if current.tagState != .tagged {
                            Button {
                                var copy = current
                                copy.tagState = .pending
                                store.upsertStay(copy)
                                tagger.enqueue()
                                Haptics.selection()
                            } label: {
                                Label("重新识别地点", systemImage: "arrow.clockwise")
                            }
                        }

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
                            confirmingDelete = true
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                    }
                }
            }
            .sheet(item: $activeSheet, onDismiss: { activeSheet = nil }) { sheet in
                switch sheet {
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
                        var updated = current
                        updated.customName = candidate.name
                        if candidate.replacesLocation {
                            updated.latitude = candidate.coordinate.latitude
                            updated.longitude = candidate.coordinate.longitude
                            if let street = candidate.street, !street.isEmpty {
                                updated.street = street
                            }
                            updated.placeName = candidate.name
                            // 换到新地点后必须整体替换类型：即使新地点没有类型也要清掉旧值，
                            // 否则上一个地点的「餐厅」会残留在新选的理发店上
                            updated.categoryRaw = candidate.categoryRaw
                            updated.isLandmark = (candidate.categoryRaw == "sight"
                                                  || candidate.categoryRaw == "MKPOICategoryLandmark")
                        }
                        store.upsertStay(updated)
                        Haptics.success()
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
                    PlaceRuleEditorSheet(stay: current)
                }
            }
            .confirmationDialog("删除这条停留记录？", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    store.deleteStay(id: current.id)
                    Haptics.success()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("轨迹会保留，只删除这个地点的停留记录。")
            }
            .alert("导出至日历", isPresented: Binding(
                get: { calendarExportMessage != nil },
                set: { if !$0 { calendarExportMessage = nil } }
            )) {
                Button("好的", role: .cancel) { calendarExportMessage = nil }
            } message: {
                Text(calendarExportMessage ?? "")
            }
            .task(id: current.id) {
                photos = await StintPhotoFetcher.shared.stayPhotoItems(for: current)
            }
        }
        .presentationDetents([.large])
    }

    // MARK: - Rond Top Map Header + Floating Category Badge

    private func rondMapHeader(_ current: Stay, radius: Double, isActive: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack(alignment: .topTrailing) {
                RondStayRadiusMapView(
                    coordinate: current.coordinate,
                    title: current.displayName,
                    subtitle: Self.regionSubtitle(current),
                    radius: radius,
                    isActive: isActive,
                    driftPoints: [],
                    isInteractive: false
                )
                .frame(height: 256)
                .contentShape(Rectangle())
                .onTapGesture {
                    Haptics.selection()
                    activeSheet = .placeRule
                }

                // Subtle hint pill indicating map opens PlaceRule adjustment
                HStack(spacing: 4) {
                    Image(systemName: "scope")
                        .font(.caption2.weight(.semibold))
                    Text("\(Int(radius.rounded()))米 · 调整")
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
                activeSheet = .renamePlace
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
                activeSheet = .adjustTime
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
            Haptics.selection()
            activeSheet = .placeRule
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
                Text("调整")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.accentColor)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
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
                activeSheet = .noteComposer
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

    private func applyCategoryChange(_ newKind: PlaceKind, for current: Stay) {
        let prevKind = Self.resolveKind(of: current)
        var cleanedName = (current.customName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if newKind != prevKind && !prevKind.defaultName.isEmpty && cleanedName == prevKind.defaultName {
            cleanedName = ""
        }
        let finalName = cleanedName.isEmpty ? (newKind.defaultName.nilIfEmpty ?? nil) : cleanedName
        let catRaw: String? = newKind == .none ? nil : newKind.rawValue
        store.renameNearby(current, to: finalName, categoryRaw: catRaw, updateCategory: true, note: current.note)
        Haptics.selection()
    }

    /// 应用「更多类型」里选择的苹果原生类型（只改类型，不改名称）
    private func applyCategoryRawChange(_ rawValue: String, for current: Stay) {
        store.renameNearby(current, to: current.customName, categoryRaw: rawValue, updateCategory: true, note: current.note)
        Haptics.selection()
    }

    /// 应用第一层菜单里的常用类型（内置类型走改名逻辑，原生类型只改类型）
    private func applyPinnedEntry(_ entry: PlaceTypeEntry, for current: Stay) {
        if let kindRaw = entry.kindRawValue, let kind = PlaceKind(rawValue: kindRaw) {
            applyCategoryChange(kind, for: current)
        } else {
            applyCategoryRawChange(entry.id, for: current)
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
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEE"
        return f.string(from: date)
    }

    private static func regionSubtitle(_ stay: Stay) -> String {
        let parts = [stay.city, stay.street ?? stay.region ?? stay.country]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            .removingDuplicates()
        if parts.isEmpty { return stay.subtitle ?? "" }
        return parts.joined(separator: " ")
    }

    private static func rondTimeRangeText(_ stay: Stay) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        let startStr = f.string(from: stay.arrival)
        guard let dep = stay.departure else {
            return "\(startStr) – 现在"
        }
        if Calendar.current.isDate(stay.arrival, inSameDayAs: dep) {
            return "\(startStr) – \(Formatters.timeHM(dep))"
        }
        return "\(startStr) – \(f.string(from: dep))"
    }
}

// MARK: - Rond-style Change Place Sheet (Nearby Places + Live POI Search + Pick on Map)

private struct PlaceCandidate: Identifiable, Equatable {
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

private struct StayChangePlaceSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let stay: Stay
    let onCommit: (PlaceCandidate) -> Void

    @State private var searchText = ""
    @State private var selected: PlaceCandidate
    @State private var showAllPlaces = false
    @State private var expandedNearby = false
    @State private var searchResults: [PlaceCandidate] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var cachedAllPlaces: [PlaceCandidate] = []
    @State private var isLoadingPlaces = true

    init(stay: Stay, onCommit: @escaping (PlaceCandidate) -> Void) {
        self.stay = stay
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
        let rule = store.placeRule(for: stay)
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
                guard abs(c.lat - s.latitude) < 0.0025 && abs(c.lon - s.longitude) < 0.0025 else { return false }
                let d = fastMeters(lat1: c.lat, lon1: c.lon, lat2: s.latitude, lon2: s.longitude)
                return d <= 70 || (c.name == name && d <= 250)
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
            .navigationTitle(isSearchActive ? "" : "更改地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isSearchActive {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            let candidate = selected
                            dismiss()
                            // 先关掉弹窗，下一帧再写库，避免 dismiss 与 upsertStay 同帧竞争导致状态锁死
                            DispatchQueue.main.async { onCommit(candidate) }
                        }
                        .fontWeight(.semibold)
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
                    guard !Task.isCancelled else { return }
                    await performPOISearch(query: q)
                }
            }
            .task {
                let originLat = stay.latitude
                let originLon = stay.longitude
                let staysSnap = store.stays
                let rulesSnap = store.placeRules
                let built = await Task.detached(priority: .userInitiated) {
                    Self.computeAllPlaces(originLat: originLat, originLon: originLon, stays: staysSnap, rules: rulesSnap)
                }.value
                cachedAllPlaces = built
                isLoadingPlaces = false
            }
        }
        .presentationDetents([.large])
    }

    // MARK: - Default Mode (Selected Place + Pick on Map + Nearby Places)

    private var defaultContentView: some View {
        let info = selectedRuleInfo
        let list = nearbyPlaces
        let visibleList = expandedNearby ? list : Array(list.prefix(5))

        return Group {
            VStack(alignment: .leading, spacing: 8) {
                Text("所选地点")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.leading, 12)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        placeBadgeIcon(category: selected.category, hasCategory: selected.categoryRaw != nil)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(selected.name)
                                .font(.headline)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(info.isActive ? "活跃地点 · \(info.visits) 次到访" : "\(info.visits) 次到访")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.accentColor)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)

                    Divider().padding(.leading, 64)

                    // 用 NavigationLink push，避免「sheet 里再套 sheet」三层嵌套导致的按钮卡死
                    NavigationLink {
                        MapPOIPickerSheet(
                            stay: stay,
                            currentRadius: store.placeRule(for: stay)?.radius ?? 150,
                            isPushed: true
                        ) { picked in
                            selected = picked
                            Haptics.selection()
                        }
                    } label: {
                        HStack {
                            Text("在地图上选择")
                                .font(.body)
                                .foregroundColor(.accentColor)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Text("更改将仅应用于此到访记录。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.leading, 12)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(showAllPlaces ? "所有地点" : "附近的地点")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(showAllPlaces ? "仅显示附近" : "显示所有地点") {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showAllPlaces.toggle()
                        }
                    }
                    .font(.footnote.weight(.medium))
                }
                .padding(.horizontal, 12)

                if visibleList.isEmpty {
                    Text("附近暂无其他历史地点，可直接在上方搜索或在地图上选择。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(visibleList.enumerated()), id: \.element.id) { idx, item in
                            Button {
                                Haptics.selection()
                                selected = item
                            } label: {
                                HStack(spacing: 12) {
                                    placeBadgeIcon(category: item.category, hasCategory: item.categoryRaw != nil)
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

                            if idx < visibleList.count - 1 || (!expandedNearby && list.count > 5) {
                                Divider().padding(.leading, 64)
                            }
                        }

                        if !expandedNearby && list.count > 5 {
                            Button {
                                Haptics.selection()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    expandedNearby = true
                                }
                            } label: {
                                HStack {
                                    Text("查看更多（共 \(list.count) 个）")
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

    // MARK: - Search Mode (Rename Option + Create New Place from MapKit POI)

    private var searchContentView: some View {
        Group {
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
                    dismiss()
                    DispatchQueue.main.async { onCommit(renamed) }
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

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("创建新地点")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                    if isSearching {
                        ProgressView().scaleEffect(0.75)
                    }
                }
                .padding(.leading, 12)

                if searchResults.isEmpty && !isSearching {
                    Text("未找到匹配的地图地点，可以直接点击上方“重命名为”保存。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else if !searchResults.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(searchResults.enumerated()), id: \.element.id) { idx, item in
                            Button {
                                dismiss()
                                DispatchQueue.main.async { onCommit(item) }
                            } label: {
                                HStack(spacing: 12) {
                                    placeBadgeIcon(category: item.category, hasCategory: item.categoryRaw != nil)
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

    private func placeBadgeIcon(category: PlaceCategory, hasCategory: Bool) -> some View {
        let tint: Color = hasCategory ? category.tint : .gray
        let symbol = hasCategory ? category.symbol : "mappin"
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

    @MainActor
    private func performPOISearch(query: String) async {
        isSearching = true
        defer { isSearching = false }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        req.region = MKCoordinateRegion(center: stay.coordinate.onMap, latitudinalMeters: 4_000, longitudinalMeters: 4_000)
        guard let response = try? await MKLocalSearch(request: req).start() else {
            searchResults = []
            return
        }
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

// MARK: - Rond-style "Pick on Map" Sheet (iOS 16 Selectable POIs + Tap Anywhere)

private struct MapPOIPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let stay: Stay
    let currentRadius: Double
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
                    .presentationDetents([.large])
            }
        }
    }

    private var pickerContent: some View {
        ZStack(alignment: .bottom) {
            RondPOIPickerMKMapView(
                    originCoordinate: stay.coordinate,
                    originTitle: stay.displayName,
                    originSubtitle: [stay.city, stay.region].compactMap { $0?.nilIfEmpty }.removingDuplicates().joined(separator: " "),
                    originRadius: currentRadius,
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
                            ZStack {
                                Circle()
                                    .fill(picked.category.tint.opacity(0.18))
                                    .frame(width: 40, height: 40)
                                Image(systemName: picked.category.symbol)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(picked.category.tint)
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
        let circle = StyledRadiusCircle(center: centerOnMap, radius: originRadius)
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

    final class Coordinator: NSObject, MKMapViewDelegate {
        let originCoordinate: CLLocationCoordinate2D
        let onLookupStart: () -> Void
        let onSelect: (PlaceCandidate) -> Void
        weak var mapView: MKMapView?
        private var customPin: CustomMapPickAnnotation?
        private let geocoder = CLGeocoder()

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
                guard let self, let map = self.mapView else { return }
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
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        let s = f.string(from: arrival)
        if isStillHere { return "\(s) – 现在" }
        return "\(s) – \(f.string(from: departure))"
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
        .presentationDetents([.large])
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

    @State private var isEditingRadius = false
    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var showMapAdjust = false
    @State private var showMergeSheet = false
    @State private var showIgnoreConfirm = false

    private let quickDwellOptions = [5, 10, 15, 20, 30]

    private var activeTitle: String {
        placeName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? stay.displayName
    }

    private var effectiveCoord: CLLocationCoordinate2D {
        hasLoaded ? centerCoord : stay.coordinate
    }

    var body: some View {
        let coord = effectiveCoord
        let visits = store.visitCount(near: coord, radius: radius)
        let regionText = [stay.city, stay.region].compactMap { $0?.nilIfEmpty }.removingDuplicates().joined(separator: " ")

        NavigationStack {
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
                                Text("# \(visits) 次到访（当前半径内）")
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
                            showMapAdjust = true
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
                                showMapAdjust = true
                            } label: {
                                Label("调整位置", systemImage: "mappin.and.ellipse")
                            }
                            Button {
                                showMergeSheet = true
                            } label: {
                                Label("合并到其他地点", systemImage: "arrow.triangle.merge")
                            }
                            Divider()
                            Button(role: .destructive) {
                                showIgnoreConfirm = true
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
                            HStack {
                                Text("10 米")
                                Spacer()
                                Text("建议刚好包住历史漂移散点")
                                Spacer()
                                Text("500 米")
                            }
                            .font(.caption2)
                            .foregroundColor(.secondary)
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
                    store.renameNearby(stay, to: trimmed, categoryRaw: stay.categoryRaw, updateCategory: false, note: stay.note)
                    Haptics.success()
                }
            } message: {
                Text("会同步更新该地点范围内的历史到访名称。")
            }
            .confirmationDialog("忽略这个地点？", isPresented: $showIgnoreConfirm, titleVisibility: .visible) {
                Button("忽略并恢复初始数据", role: .destructive) {
                    store.resetPlaceToOriginal(stay, ruleID: ruleID)
                    engine.refreshPlaceRuleFences()
                    Haptics.success()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("忽略后，将移除此前修改的名称、地点类型和自定义规则，恢复为当初自动识别的初始数据。")
            }
            .sheet(isPresented: $showMapAdjust) {
                MapPOIPickerSheet(stay: stay, currentRadius: radius) { picked in
                    centerCoord = picked.coordinate
                    if !picked.name.isEmpty && picked.name != "所选位置" {
                        placeName = picked.name
                    }
                    driftPoints = showDriftPoints
                        ? store.historicalDriftPoints(around: picked.coordinate, searchRadius: 600)
                        : []
                    Haptics.selection()
                }
            }
            .sheet(isPresented: $showMergeSheet) {
                MergePlacePickerSheet(
                    sourceStay: stay,
                    sourceRuleID: ruleID,
                    sourceName: activeTitle,
                    sourceCoord: effectiveCoord
                ) { target in
                    store.mergePlace(from: stay, sourceRuleID: ruleID, into: target)
                    engine.refreshPlaceRuleFences()
                    Haptics.success()
                    dismiss()
                }
            }
            .onAppear {
                guard !hasLoaded else { return }
                hasLoaded = true
                let existing = store.placeRule(for: stay)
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
                    radius = 150
                    minDwellMinutes = 10
                    isActive = false
                }
            }
        }
        .presentationDetents([.large])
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
        let coordMoved = newLoc.distance(from: stay.location) > 1
        let rule = PlaceRule(
            id: ruleID ?? UUID(),
            name: finalName,
            categoryRaw: finalCatRaw,
            latitude: effectiveCoord.latitude,
            longitude: effectiveCoord.longitude,
            isActive: isActive,
            radius: radius,
            minDwellMinutes: minDwellMinutes
        )
        store.upsertPlaceRule(rule)
        var targetStay = stay
        if coordMoved, var live = store.stays.first(where: { $0.id == stay.id }) {
            live.latitude = effectiveCoord.latitude
            live.longitude = effectiveCoord.longitude
            store.upsertStay(live)
            targetStay = live
        }
        if finalName != stay.displayName || categoryModified || coordMoved {
            store.renameNearby(targetStay, to: finalName, categoryRaw: finalCatRaw, updateCategory: categoryModified, note: targetStay.note)
        }
        engine.refreshPlaceRuleFences()
        Haptics.success()
        dismiss()
    }
}

// MARK: - Merge Place Target Picker Sheet

private struct MergePlacePickerSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let sourceStay: Stay
    let sourceRuleID: UUID?
    let sourceName: String
    let sourceCoord: CLLocationCoordinate2D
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
        NavigationStack {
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
                                let cat = PlaceCategory(rawValue: item.categoryRaw)
                                let tint: Color = item.categoryRaw != nil ? cat.tint : .gray
                                ZStack {
                                    Circle()
                                        .fill(tint.opacity(0.16))
                                        .frame(width: 36, height: 36)
                                    Image(systemName: item.categoryRaw != nil ? cat.symbol : "mappin")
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
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .alert("确认合并地点？", isPresented: Binding(get: { pendingTarget != nil }, set: { if !$0 { pendingTarget = nil } })) {
                Button("取消", role: .cancel) { pendingTarget = nil }
                Button("确认合并", role: .destructive) {
                    if let target = pendingTarget {
                        pendingTarget = nil
                        dismiss()
                        onConfirmMerge(target)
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
        .presentationDetents([.large])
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

    func updateUIView(_ map: MKMapView, context: Context) {
        let centerOnMap = coordinate.onMap
        let centerKey = "\(centerOnMap.latitude)|\(centerOnMap.longitude)"
        let sig = "\(centerKey)|\(title)|\(subtitle)|\(Int(radius))|\(isActive)|\(driftPoints.count)"
        guard context.coordinator.lastSig != sig else { return }
        let wasSet = context.coordinator.hasSetRegion
        let radiusChanged = context.coordinator.lastRadius != Int(radius)
        let coordChanged = context.coordinator.lastCenterKey != centerKey
        context.coordinator.lastSig = sig
        context.coordinator.lastRadius = Int(radius)
        context.coordinator.lastCenterKey = centerKey

        map.removeOverlays(map.overlays)
        let circle = StyledRadiusCircle(center: centerOnMap, radius: radius)
        circle.isActiveRule = isActive
        map.addOverlay(circle)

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
            let spanMeters = max(180, radius * 3.4)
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
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        let start = f.string(from: stay.arrival)
        guard let dep = stay.departure else { return "\(start) – 现在" }
        if Calendar.current.isDate(stay.arrival, inSameDayAs: dep) {
            return "\(start) – \(Formatters.timeHM(dep))"
        }
        return "\(start) – \(f.string(from: dep))"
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
