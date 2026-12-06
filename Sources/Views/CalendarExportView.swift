import SwiftUI
import EventKit
import UIKit

// MARK: - 待导出数据包

struct CalendarExportPreviewPayload: Identifiable {
    let id = UUID()
    let stays: [Stay]
}

// MARK: - 导出至日历（设置页入口）

struct CalendarExportView: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var service = CalendarExportService.shared
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared

    private enum SheetRoute: Identifiable {
        case preview([Stay])
        case dateRange
        case exclude

        var id: String {
            switch self {
            case .preview(let stays):
                return "preview-\(stays.first?.id.uuidString ?? "empty")-\(stays.count)"
            case .dateRange: return "dateRange"
            case .exclude: return "exclude"
            }
        }
    }

    @State private var calendars: [EKCalendar] = []
    @State private var activeSheet: SheetRoute?
    @State private var showClearConfirm = false
    @State private var alertMessage: String?
    @State private var isPreparing = false

    private struct CategoryChoice {
        let raw: String
        var title: String { PlaceCategory.displayTitle(forRawValue: raw) }
        var color: Color { PlaceCategory.displayTint(forRawValue: raw) }
        var symbol: String { PlaceCategory.displaySymbol(forRawValue: raw) }
    }

    private static let categoryChoices: [CategoryChoice] = [
        CategoryChoice(raw: "home"),
        CategoryChoice(raw: "work"),
        CategoryChoice(raw: "school"),
        CategoryChoice(raw: "restaurant"),
        CategoryChoice(raw: "cafe"),
        CategoryChoice(raw: "mall"),
        CategoryChoice(raw: "hotel"),
        CategoryChoice(raw: "sight"),
        CategoryChoice(raw: "supermarket"),
        CategoryChoice(raw: "hair_salon"),
    ]

    private var unsyncedCount: Int {
        service.candidateStays(from: store.stays, mode: .unsyncedOnly).count
    }

    var body: some View {
        Form {
            headerSection
            exportSection
            exportOptionsSection
            calendarSection
            preferenceSection
            actionSection
            resetSection
        }
        .navigationTitle("导出至日历")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { calendars = service.writableCalendars() }
        .sheet(item: $activeSheet) { route in
            switch route {
            case .preview(let stays):
                CalendarExportPreviewSheet(stays: stays)
                    .onDisappear { calendars = service.writableCalendars() }
            case .dateRange:
                CalendarExportDateRangeSheet(allStays: store.stays)
            case .exclude:
                CalendarExportExcludeSheet()
            }
        }
        .confirmationDialog("清空已导出标记？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空（\(service.exportedCount) 条）", role: .destructive) {
                service.clearExportedMarkers()
                Haptics.success()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清除「已同步」状态，不会删除系统日历里已有的日程。清空后再次同步可能产生重复日程。")
        }
        .alert("导出至日历", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("好的", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: 顶部说明

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.red.opacity(0.12))
                            .frame(width: 46, height: 46)
                        Image(systemName: "calendar")
                            .font(.system(size: 23, weight: .semibold))
                            .foregroundColor(.red)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("导出至日历").font(.headline)
                        Text("把到访记录写成系统日程，日程自带地图卡片")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Text("已导出 \(service.exportedCount) 条记录")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: 立即导出

    private var exportSection: some View {
        Section {
            Button {
                Haptics.selection()
                prepare(.unsyncedOnly)
            } label: {
                HStack {
                    Label("同步未导出的记录", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if isPreparing {
                        ProgressView()
                    } else {
                        Text("\(unsyncedCount)").foregroundColor(.secondary)
                    }
                }
                .foregroundColor(.blue)
            }
            .disabled(isPreparing)
        } header: {
            Text("立即导出")
        } footer: {
            Text("只导出还没有同步过的到访记录，已同步的不会重复写入。")
        }
    }

    // MARK: 其他导出选项

    private var exportOptionsSection: some View {
        Section {
            Button {
                Haptics.selection()
                activeSheet = .dateRange
            } label: {
                Label("按时间范围导出", systemImage: "calendar.badge.clock")
            }
            Button {
                Haptics.selection()
                prepare(.all)
            } label: {
                Label("全部导出", systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(isPreparing)
        } header: {
            Text("其他导出选项")
        }
    }

    // MARK: 默认日历

    private var calendarSection: some View {
        Section {
            Picker("日历模式", selection: Binding(
                get: { service.calendarMode },
                set: { service.calendarMode = $0 }
            )) {
                ForEach(CalendarExportService.CalendarMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if service.calendarMode == .single {
                Picker(selection: Binding(
                    get: { service.defaultCalendarID },
                    set: { service.defaultCalendarID = $0 }
                )) {
                    Text("系统默认日历").tag("")
                    ForEach(calendars, id: \.calendarIdentifier) { calendar in
                        Text(calendar.title).tag(calendar.calendarIdentifier)
                    }
                } label: {
                    Label("目标日历", systemImage: "calendar")
                }
            } else {
                ForEach(Self.categoryChoices, id: \.raw) { choice in
                    Picker(selection: Binding(
                        get: { service.calendarByCategory[choice.raw] ?? "" },
                        set: { service.setCalendar($0, for: choice.raw) }
                    )) {
                        Text("跟随默认日历").tag("")
                        ForEach(calendars, id: \.calendarIdentifier) { calendar in
                            Text(calendar.title).tag(calendar.calendarIdentifier)
                        }
                    } label: {
                        Label {
                            Text(choice.title)
                        } icon: {
                            Image(systemName: choice.symbol).foregroundColor(choice.color)
                        }
                    }
                }
            }
        } header: {
            Text("默认日历")
        } footer: {
            if calendars.isEmpty {
                Text("尚未读取到可写入的日历，请先允许漫迹16访问日历。")
            } else {
                Text(service.calendarMode == .single
                     ? "所有到访记录都会写入所选日历。"
                     : "每种类型可以写入不同的日历，未选择时跟随默认日历。")
            }
        }
    }

    // MARK: 偏好选项

    private var preferenceSection: some View {
        Section {
            Picker(selection: Binding(
                get: { service.titleFormat },
                set: { service.titleFormat = $0 }
            )) {
                ForEach(CalendarExportService.TitleFormat.allCases) { format in
                    Text(format.title).tag(format)
                }
            } label: {
                Label("标题格式", systemImage: "textformat")
            }

            Toggle(isOn: Binding(
                get: { service.includeDetailsInNotes },
                set: { service.includeDetailsInNotes = $0 }
            )) {
                Label("添加停留详情到备注", systemImage: "note.text")
            }

            Toggle(isOn: Binding(
                get: { service.includeUnlabeledStays },
                set: { service.includeUnlabeledStays = $0 }
            )) {
                Label("包括未标记的到访记录", systemImage: "questionmark.circle")
            }

            Toggle(isOn: Binding(
                get: { service.includePhotoShortStays },
                set: { service.includePhotoShortStays = $0 }
            )) {
                Label("导出相册补录的短拍照点（<3分钟）", systemImage: "photo.on.rectangle")
            }

            Button {
                Haptics.selection()
                activeSheet = .exclude
            } label: {
                HStack {
                    Label("排除", systemImage: "eye.slash")
                    Spacer()
                    Text(service.excludedCategories.isEmpty
                         ? "未排除"
                         : "已选 \(service.excludedCategories.count) 个类型")
                        .foregroundColor(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
            }
        } header: {
            Text("偏好选项")
        } footer: {
            Text("示例：\(CalendarExportService.shared.titleFormat.example)")
        }
    }

    // MARK: 显示操作于

    private var actionSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { service.showActionInStayDetail },
                set: { service.showActionInStayDetail = $0 }
            )) {
                Label("到访详情", systemImage: "mappin.and.ellipse")
            }
        } header: {
            Text("显示操作于")
        } footer: {
            Text("开启后，可以在每条到访记录的「…」菜单里直接导出到日历。")
        }
    }

    // MARK: 重置

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                Haptics.selection()
                showClearConfirm = true
            } label: {
                Label("清空已导出标记", systemImage: "arrow.counterclockwise")
            }
            .disabled(service.exportedCount == 0)
        }
    }

    // MARK: 动作

    private func prepare(_ mode: CalendarExportService.ExportMode) {
        guard !isPreparing else { return }
        isPreparing = true
        Task { @MainActor in
            let granted = await service.requestAccessIfNeeded()
            isPreparing = false
            calendars = service.writableCalendars()
            guard granted else {
                alertMessage = "未获得日历权限，请在「设置 > 隐私与安全性 > 日历」中允许漫迹16访问。"
                return
            }
            let candidates = service.candidateStays(from: store.stays, mode: mode)
            guard !candidates.isEmpty else {
                alertMessage = "没有找到可导出的到访记录。"
                return
            }
            activeSheet = .preview(candidates)
        }
    }
}

// MARK: - 待导出勾选确认页

struct CalendarExportPreviewSheet: View {
    let stays: [Stay]

    @ObservedObject private var service = CalendarExportService.shared
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<UUID>
    @State private var isExporting = false
    @State private var resultMessage: String?
    @State private var showResult = false
    @State private var exportedAny = false

    init(stays: [Stay]) {
        self.stays = stays
        _selected = State(initialValue: Set(stays.map(\.id)))
    }

    private var allSelected: Bool { selected.count == stays.count && !stays.isEmpty }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("待导出 (\(stays.count))")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button(allSelected ? "取消全选" : "全选") {
                            if allSelected {
                                selected.removeAll()
                            } else {
                                selected = Set(stays.map(\.id))
                            }
                        }
                        .font(.subheadline)
                    }
                }

                Section {
                    ForEach(stays) { stay in
                        Button {
                            toggle(stay)
                        } label: {
                            row(for: stay)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("待导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        runExport()
                    } label: {
                        if isExporting {
                            ProgressView()
                        } else {
                            Text("导出 (\(selected.count))").fontWeight(.semibold)
                        }
                    }
                    .disabled(selected.isEmpty || isExporting)
                }
            }
            .alert("导出完成", isPresented: $showResult) {
                Button("好的") {
                    if exportedAny { dismiss() }
                }
            } message: {
                Text(resultMessage ?? "")
            }
        }
    }

    private func row(for stay: Stay) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(badgeColor(stay).opacity(0.16))
                    .frame(width: 34, height: 34)
                if (stay.categoryRaw?.isEmpty ?? true) && !stay.isLandmark {
                    Text("?")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.secondary)
                } else {
                    Image(systemName: stay.categoryDisplaySymbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(badgeColor(stay))
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(stay.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if let departure = stay.departure {
                    Text(CalendarExportService.rangeText(arrival: stay.arrival, departure: departure))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if let departure = stay.departure {
                Text(CalendarExportService.durationText(departure.timeIntervalSince(stay.arrival)))
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }

            Image(systemName: selected.contains(stay.id) ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundColor(selected.contains(stay.id) ? .blue : Color(.tertiaryLabel))
        }
        .contentShape(Rectangle())
    }

    private func badgeColor(_ stay: Stay) -> Color {
        let hasCategory = (stay.categoryRaw?.isEmpty == false) || stay.isLandmark
        return hasCategory ? stay.categoryDisplayTint : .gray
    }

    private func toggle(_ stay: Stay) {
        Haptics.selection()
        if selected.contains(stay.id) {
            selected.remove(stay.id)
        } else {
            selected.insert(stay.id)
        }
    }

    private func runExport() {
        guard !isExporting else { return }
        let chosen = stays.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return }
        isExporting = true
        Task { @MainActor in
            let result = await service.exportStays(chosen)
            isExporting = false
            exportedAny = result.exported > 0
            var parts: [String] = []
            if result.exported > 0 { parts.append("已成功导出 \(result.exported) 条到系统日历") }
            if result.failed > 0 { parts.append("失败 \(result.failed) 条") }
            if let error = result.errorMessage, result.exported == 0 {
                parts.append(error)
            }
            resultMessage = parts.isEmpty ? "没有写入任何记录。" : parts.joined(separator: "，")
            showResult = true
        }
    }
}

// MARK: - 按时间范围选择

struct CalendarExportDateRangeSheet: View {
    let allStays: [Stay]

    @ObservedObject private var service = CalendarExportService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var from: Date
    @State private var to: Date = Date()
    @State private var previewPayload: CalendarExportPreviewPayload?
    @State private var alertMessage: String?
    @State private var isPreparing = false

    init(allStays: [Stay]) {
        self.allStays = allStays
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        let start = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? Date().addingTimeInterval(-6 * 86_400)
        _from = State(initialValue: start)
    }

    private var lowerBound: Date { min(from, to) }
    private var upperBound: Date { max(from, to) }

    private var matchCount: Int {
        service.candidateStays(from: allStays, mode: .dateRange, range: lowerBound...upperBound).count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("从", selection: $from, displayedComponents: [.date, .hourAndMinute])
                    DatePicker("至", selection: $to, displayedComponents: [.date, .hourAndMinute])
                } header: {
                    Text("时间范围")
                }

                Section {
                    HStack {
                        Label("符合条件", systemImage: "mappin.and.ellipse")
                        Spacer()
                        Text("\(matchCount) 条")
                            .foregroundColor(.secondary)
                    }
                    .font(.subheadline)
                } footer: {
                    Text("默认近 7 天。未结束的停留和不足 1 分钟的异常记录不会出现在待导出列表中。")
                }
            }
            .navigationTitle("按时间范围导出")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: from) { newStart in
                // 开始时间晚于结束时间时，把结束时间顺延到当天 23:59（今天则不超过此刻）
                guard newStart > to else { return }
                to = Self.fallbackEnd(for: newStart)
            }
            .onChange(of: to) { newEnd in
                // 结束时间早于开始时间时，把开始时间回退到当天 00:00
                guard newEnd < from else { return }
                from = Calendar.current.startOfDay(for: newEnd)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        goNext()
                    } label: {
                        if isPreparing {
                            ProgressView()
                        } else {
                            Text("下一步").fontWeight(.semibold)
                        }
                    }
                    .disabled(isPreparing || matchCount == 0)
                }
            }
            .sheet(item: $previewPayload) { payload in
                CalendarExportPreviewSheet(stays: payload.stays)
            }
            .alert("按时间范围导出", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("好的", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    /// 开始时间超界时给结束时间用的兜底值：当天 23:59；若开始时间就是今天且已过，则用此刻
    private static func fallbackEnd(for start: Date) -> Date {
        let calendar = Calendar.current
        let now = Date()
        if calendar.isDateInToday(start), now > start { return now }
        let dayEnd = calendar.date(bySettingHour: 23, minute: 59, second: 0, of: start) ?? start.addingTimeInterval(60)
        return max(dayEnd, start)
    }

    private func goNext() {
        guard !isPreparing else { return }
        isPreparing = true
        let range = lowerBound...upperBound
        Task { @MainActor in
            let granted = await service.requestAccessIfNeeded()
            isPreparing = false
            guard granted else {
                alertMessage = "未获得日历权限，请在「设置 > 隐私与安全性 > 日历」中允许漫迹16访问。"
                return
            }
            let candidates = service.candidateStays(from: allStays, mode: .dateRange, range: range)
            guard !candidates.isEmpty else {
                alertMessage = "所选时间范围内没有可导出的到访记录。"
                return
            }
            previewPayload = CalendarExportPreviewPayload(stays: candidates)
        }
    }
}

// MARK: - 排除类型多选

struct CalendarExportExcludeSheet: View {
    @ObservedObject private var service = CalendarExportService.shared
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selection: Set<String> = []

    private var personalExcludeEntries: [PlaceTypeEntry] {
        categoryPrefs.orderedKindEntries.filter {
            ["home", "work", "school", "mall", "sight"].contains($0.id)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("个人与常用") {
                    ForEach(personalExcludeEntries) { entry in
                        Button {
                            Haptics.selection()
                            if selection.contains(entry.id) {
                                selection.remove(entry.id)
                            } else {
                                selection.insert(entry.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: entry.symbol)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(entry.tint)
                                    .frame(width: 26)
                                Text(entry.title)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(selection.contains(entry.id) ? .blue : Color(.tertiaryLabel))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                ForEach(PlaceCategoryGroup.allCases) { group in
                    Section(group.title) {
                        ForEach(categoryPrefs.orderedEntries(in: group)) { option in
                            Button {
                                Haptics.selection()
                                if selection.contains(option.id) {
                                    selection.remove(option.id)
                                } else {
                                    selection.insert(option.id)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: option.symbol)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(option.tint)
                                        .frame(width: 26)
                                    Text(option.title)
                                        .foregroundColor(.primary)
                                    Spacer()
                                    Image(systemName: selection.contains(option.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(selection.contains(option.id) ? .blue : Color(.tertiaryLabel))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("排除类型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        service.excludedCategories = selection
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear { selection = service.excludedCategories }
        }
    }
}
