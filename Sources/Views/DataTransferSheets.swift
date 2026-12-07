import SwiftUI

// MARK: - 通用时间范围预设（备份 / GPX 导出 / Rond & GPX & CSV 导入共用）

enum TransferDatePreset: String, CaseIterable, Identifiable {
    case all
    case last7Days
    case last30Days
    case thisYear
    case lastYear
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部时间"
        case .last7Days: return "最近 7 天"
        case .last30Days: return "最近 30 天"
        case .thisYear: return "今年"
        case .lastYear: return "去年"
        case .custom: return "自定义时间段"
        }
    }

    func resolvedRange(customStart: Date, customEnd: Date) -> ClosedRange<Date>? {
        let cal = Calendar.current
        let now = Date()
        let todayStart = cal.startOfDay(for: now)
        let todayEnd = (cal.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86_400))
            .addingTimeInterval(-0.001)

        switch self {
        case .all:
            return nil
        case .last7Days:
            let start = cal.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
            return start...todayEnd
        case .last30Days:
            let start = cal.date(byAdding: .day, value: -29, to: todayStart) ?? todayStart
            return start...todayEnd
        case .thisYear:
            let year = cal.component(.year, from: now)
            let start = cal.date(from: DateComponents(year: year, month: 1, day: 1)) ?? todayStart
            return start...todayEnd
        case .lastYear:
            let year = cal.component(.year, from: now) - 1
            let start = cal.date(from: DateComponents(year: year, month: 1, day: 1)) ?? todayStart
            let nextYear = cal.date(from: DateComponents(year: year + 1, month: 1, day: 1)) ?? todayStart
            return start...nextYear.addingTimeInterval(-0.001)
        case .custom:
            let low = min(customStart, customEnd)
            let high = max(customStart, customEnd)
            let start = cal.startOfDay(for: low)
            let endDay = cal.startOfDay(for: high)
            let end = (cal.date(byAdding: .day, value: 1, to: endDay) ?? endDay.addingTimeInterval(86_400))
                .addingTimeInterval(-0.001)
            return start...end
        }
    }

    /// 切换预设时同步更新界面显示的开始/结束日期
    func displayBounds(defaultStart: Date, defaultEnd: Date) -> (start: Date, end: Date) {
        if let range = resolvedRange(customStart: defaultStart, customEnd: defaultEnd) {
            return (range.lowerBound, range.upperBound)
        }
        return (min(defaultStart, defaultEnd), max(defaultStart, defaultEnd))
    }

    static func formatSpan(_ start: Date?, _ end: Date?) -> String {
        guard let start, let end else { return "无日期信息" }
        let s = Formatters.string(start, format: "yyyy/MM/dd")
        let e = Formatters.string(end, format: "yyyy/MM/dd")
        return s == e ? s : "\(s) – \(e)"
    }
}

/// 统一的时间范围选择三行（预设 + 常驻显示的开始日期/结束日期；直接修改日期自动切为自定义时间段）
struct TransferDateRangeRows: View {
    @Binding var preset: TransferDatePreset
    @Binding var customStart: Date
    @Binding var customEnd: Date
    let defaultStart: Date
    let defaultEnd: Date
    var capToToday: Bool = false

    private var startBinding: Binding<Date> {
        Binding(
            get: { customStart },
            set: { newVal in
                customStart = newVal
                if customEnd < newVal { customEnd = newVal }
                if preset != .custom { preset = .custom }
            }
        )
    }

    private var endBinding: Binding<Date> {
        Binding(
            get: { customEnd },
            set: { newVal in
                customEnd = newVal
                if customStart > newVal { customStart = newVal }
                if preset != .custom { preset = .custom }
            }
        )
    }

    var body: some View {
        Picker("时间范围", selection: $preset) {
            ForEach(TransferDatePreset.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .onChange(of: preset) { newPreset in
            guard newPreset != .custom else { return }
            let bounds = newPreset.displayBounds(defaultStart: defaultStart, defaultEnd: defaultEnd)
            customStart = bounds.start
            customEnd = bounds.end
        }

        if capToToday {
            DatePicker("开始日期", selection: startBinding, in: ...Date(), displayedComponents: .date)
            DatePicker("结束日期", selection: endBinding, in: ...Date(), displayedComponents: .date)
        } else {
            DatePicker("开始日期", selection: startBinding, displayedComponents: .date)
            DatePicker("结束日期", selection: endBinding, displayedComponents: .date)
        }
    }
}

// MARK: - 本地数据库备份范围与时间选择页

struct BackupExportSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let onExport: (URL) -> Void

    @State private var includeTracks = true
    @State private var includeStays = true
    @State private var includeTrips = true
    @State private var includeChinaRegions = true
    @State private var includePlacesAndPrivacy = true
    @State private var includePassportAndExtras = true

    @State private var preset: TransferDatePreset = .all
    @State private var customStart: Date = Date()
    @State private var customEnd: Date = Date()
    @State private var initializedBounds = false
    @State private var exportError: String?

    private var dataEarliestDate: Date {
        let dates = [
            store.chunks.map(\.startDate).min(),
            store.stays.map(\.arrival).min(),
            store.trips.map(\.startDate).min()
        ].compactMap { $0 }
        return dates.min() ?? Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    }

    private var dataLatestDate: Date {
        let dates = [
            store.chunks.map(\.endDate).max(),
            store.stays.map { $0.departure ?? $0.arrival }.max(),
            store.trips.map { $0.endDate ?? $0.startDate }.max()
        ].compactMap { $0 }
        return min(Date(), dates.max() ?? Date())
    }

    private var selectedScope: DataStore.BackupScope {
        var scope: DataStore.BackupScope = []
        if includeTracks { scope.insert(.tracks) }
        if includeStays { scope.insert(.stays) }
        if includeTrips { scope.insert(.trips) }
        if includeChinaRegions { scope.insert(.chinaRegions) }
        if includePlacesAndPrivacy { scope.insert(.placesAndPrivacy) }
        if includePassportAndExtras { scope.insert(.passportAndExtras) }
        return scope
    }

    private var activeDateRange: ClosedRange<Date>? {
        preset.resolvedRange(customStart: customStart, customEnd: customEnd)
    }

    private var matchedTracksCount: Int {
        guard includeTracks else { return 0 }
        guard let range = activeDateRange else { return store.chunks.count }
        return store.chunks.filter { $0.endDate >= range.lowerBound && $0.startDate <= range.upperBound }.count
    }

    private var matchedStaysCount: Int {
        guard includeStays else { return 0 }
        guard let range = activeDateRange else { return store.stays.count }
        return store.stays.filter { ($0.departure ?? $0.arrival) >= range.lowerBound && $0.arrival <= range.upperBound }.count
    }

    private var matchedTripsCount: Int {
        guard includeTrips else { return 0 }
        guard let range = activeDateRange else { return store.trips.count }
        return store.trips.filter { ($0.endDate ?? $0.startDate) >= range.lowerBound && $0.startDate <= range.upperBound }.count
    }

    private var chinaRegionSummary: String {
        let s = ChinaRegionsStore.shared
        return "\(s.litProvinceCount)省 / \(s.litCityCount)市 / \(s.litDistrictCount)县"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $includeTracks) {
                        HStack {
                            Label("轨迹片段", systemImage: "point.topleft.down.curvedto.point.filled.bottomright.up")
                            Spacer()
                            Text("\(matchedTracksCount) 段")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeStays) {
                        HStack {
                            Label("停留点位", systemImage: "mappin.and.ellipse")
                            Spacer()
                            Text("\(matchedStaysCount) 个")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeTrips) {
                        HStack {
                            Label("旅程与记录", systemImage: "suitcase.rolling.fill")
                            Spacer()
                            Text("\(matchedTripsCount) 段")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeChinaRegions) {
                        HStack {
                            Label("中国省市县点亮", systemImage: "map.fill")
                            Spacer()
                            Text(chinaRegionSummary)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includePlacesAndPrivacy) {
                        HStack {
                            Label("地点规则与隐私区域", systemImage: "circle.dashed")
                            Spacer()
                            Text("\(store.placeRules.count + store.privacyZones.count) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includePassportAndExtras) {
                        Label("护照、签证、此生必去与偏好", systemImage: "book.closed.fill")
                    }

                    HStack(spacing: 12) {
                        Button("全选") {
                            Haptics.selection()
                            includeTracks = true
                            includeStays = true
                            includeTrips = true
                            includeChinaRegions = true
                            includePlacesAndPrivacy = true
                            includePassportAndExtras = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("仅核心足迹") {
                            Haptics.selection()
                            includeTracks = true
                            includeStays = true
                            includeTrips = true
                            includeChinaRegions = false
                            includePlacesAndPrivacy = false
                            includePassportAndExtras = false
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("仅省市县") {
                            Haptics.selection()
                            includeTracks = false
                            includeStays = false
                            includeTrips = false
                            includeChinaRegions = true
                            includePlacesAndPrivacy = false
                            includePassportAndExtras = false
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("数据备份范围")
                } footer: {
                    Text("只勾选需要备份的模块即可生成轻量独立 .sqlite 文件，恢复时可选择「合并恢复」无损合并到另一台设备。")
                }

                if selectedScope.hasTimeFilteredData {
                    Section {
                        TransferDateRangeRows(
                            preset: $preset,
                            customStart: $customStart,
                            customEnd: $customEnd,
                            defaultStart: dataEarliestDate,
                            defaultEnd: dataLatestDate,
                            capToToday: true
                        )
                    } header: {
                        Text("时间范围（作用于轨迹、停留、旅程）")
                    }
                }

                if let exportError {
                    Section {
                        Text(exportError)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }
            }
            .onAppear {
                if !initializedBounds {
                    initializedBounds = true
                    customStart = dataEarliestDate
                    customEnd = dataLatestDate
                }
            }
            .navigationTitle("本地数据库备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导出 .sqlite") {
                        Haptics.medium()
                        if let url = store.exportBackupFile(scope: selectedScope, dateRange: activeDateRange) {
                            let exportHandler = onExport
                            dismiss()
                            PresentationScheduler.afterDismiss {
                                exportHandler(url)
                            }
                        } else {
                            exportError = "导出备份失败，请确认至少勾选了一项备份内容。"
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(selectedScope.isEmpty)
                }
            }
        }
    }
}

// MARK: - 导出 GPX 时间与内容范围选择页

struct GPXExportSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let onExport: (URL) -> Void

    @State private var preset: TransferDatePreset = .all
    @State private var customStart: Date = Date()
    @State private var customEnd: Date = Date()
    @State private var initializedBounds = false
    @State private var includeTracks = true
    @State private var includeStays = true
    @State private var excludeGapAndSubway = true
    @State private var exportError: String?

    private var dataEarliestDate: Date {
        let dates = [
            store.chunks.map(\.startDate).min(),
            store.stays.map(\.arrival).min()
        ].compactMap { $0 }
        return dates.min() ?? Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    }

    private var dataLatestDate: Date {
        let dates = [
            store.chunks.map(\.endDate).max(),
            store.stays.map { $0.departure ?? $0.arrival }.max()
        ].compactMap { $0 }
        return min(Date(), dates.max() ?? Date())
    }

    private var activeDateRange: ClosedRange<Date>? {
        preset.resolvedRange(customStart: customStart, customEnd: customEnd)
    }

    private var filteredChunks: [TrackChunk] {
        guard includeTracks else { return [] }
        let base: [TrackChunk]
        if let range = activeDateRange {
            base = store.chunks.filter { $0.endDate >= range.lowerBound && $0.startDate <= range.upperBound }
        } else {
            base = store.chunks
        }
        return GPXExporter.exportableChunks(base, excludeGapAndSubway: excludeGapAndSubway)
    }

    private var filteredStays: [Stay] {
        guard includeStays else { return [] }
        guard let range = activeDateRange else { return store.stays }
        return store.stays.filter { ($0.departure ?? $0.arrival) >= range.lowerBound && $0.arrival <= range.upperBound }
    }

    private var hasExportableData: Bool {
        !filteredChunks.isEmpty || !filteredStays.isEmpty
    }

    private var exportFilename: String {
        if let range = activeDateRange {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd"
            return "Waytrace-\(f.string(from: range.lowerBound))-\(f.string(from: range.upperBound)).gpx"
        }
        return "Waytrace-Export.gpx"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TransferDateRangeRows(
                        preset: $preset,
                        customStart: $customStart,
                        customEnd: $customEnd,
                        defaultStart: dataEarliestDate,
                        defaultEnd: dataLatestDate,
                        capToToday: true
                    )
                } header: {
                    Text("时间范围")
                }

                Section {
                    Toggle(isOn: $includeTracks) {
                        HStack {
                            Label("导出轨迹线", systemImage: "point.topleft.down.curvedto.point.filled.bottomright.up")
                            Spacer()
                            Text("\(filteredChunks.count) 段")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeStays) {
                        HStack {
                            Label("导出停留点位", systemImage: "mappin.and.ellipse")
                            Spacer()
                            Text("\(filteredStays.count) 个")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    if includeTracks {
                        Toggle(isOn: $excludeGapAndSubway) {
                            Label("自动排除地铁与断档直线", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                } header: {
                    Text("导出内容")
                } footer: {
                    Text("隐私区域内的轨迹点与停留点位会在导出时自动跳过；坐标采用原始 WGS-84 标准格式。")
                }

                if let exportError {
                    Section {
                        Text(exportError)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }
            }
            .onAppear {
                if !initializedBounds {
                    initializedBounds = true
                    customStart = dataEarliestDate
                    customEnd = dataLatestDate
                }
            }
            .navigationTitle("导出 GPX 轨迹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导出 GPX") {
                        Haptics.medium()
                        if let url = GPXExporter.export(
                            chunks: filteredChunks,
                            stays: filteredStays,
                            privacyZones: store.privacyZones,
                            filename: exportFilename,
                            excludeGapAndSubway: excludeGapAndSubway
                        ) {
                            let exportHandler = onExport
                            dismiss()
                            PresentationScheduler.afterDismiss {
                                exportHandler(url)
                            }
                        } else {
                            exportError = "导出 GPX 失败，请稍后重试。"
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(!hasExportableData)
                }
            }
        }
    }
}

// MARK: - 导入 GPX / CSV 预检与时间/内容筛选页

struct GPXImportPreviewSheet: View {
    let preview: GPXImporter.Preview
    let onConfirm: (GPXImporter.ImportOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var preset: TransferDatePreset = .all
    @State private var customStart: Date
    @State private var customEnd: Date
    @State private var importTracks: Bool
    @State private var detectStaysFromTracks: Bool
    @State private var importWaypoints: Bool

    private let defaultStart: Date
    private let defaultEnd: Date

    init(
        preview: GPXImporter.Preview,
        onConfirm: @escaping (GPXImporter.ImportOptions) -> Void
    ) {
        self.preview = preview
        self.onConfirm = onConfirm
        let start = preview.earliestDate ?? Date()
        let end = preview.latestDate ?? start
        self.defaultStart = start
        self.defaultEnd = end
        _customStart = State(initialValue: start)
        _customEnd = State(initialValue: end)
        _importTracks = State(initialValue: preview.hasTracks)
        _detectStaysFromTracks = State(initialValue: preview.hasTracks)
        _importWaypoints = State(initialValue: preview.hasWaypoints)
    }

    private var activeDateRange: ClosedRange<Date>? {
        preset.resolvedRange(customStart: customStart, customEnd: customEnd)
    }

    private var filteredCounts: (points: Int, waypoints: Int) {
        preview.counts(in: activeDateRange)
    }

    private var canImport: Bool {
        let counts = filteredCounts
        let wantsTrackData = (importTracks || detectStaysFromTracks) && counts.points >= 2
        let wantsWaypointData = importWaypoints && counts.waypoints > 0
        return wantsTrackData || wantsWaypointData
    }

    private var fileLabel: String {
        if preview.fileNames.count <= 1 {
            return preview.fileNames.first ?? "轨迹文件"
        }
        return "\(preview.fileNames[0]) 等 \(preview.fileNames.count) 个文件"
    }

    private func formattedCount(_ filtered: Int, total: Int, unit: String) -> String {
        let fNum = NumberFormatter.localizedString(from: NSNumber(value: filtered), number: .decimal)
        if filtered == total {
            return "\(fNum) \(unit)"
        }
        let tNum = NumberFormatter.localizedString(from: NSNumber(value: total), number: .decimal)
        return "\(fNum) / \(tNum) \(unit)"
    }

    var body: some View {
        let counts = filteredCounts
        NavigationStack {
            Form {
                Section {
                    LabeledContent("来源文件") {
                        Text(fileLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundColor(.secondary)
                    }
                    LabeledContent("识别时间跨度") {
                        Text(TransferDatePreset.formatSpan(preview.earliestDate, preview.latestDate))
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    if preview.hasTracks {
                        LabeledContent("筛选后轨迹点") {
                            Text(formattedCount(counts.points, total: preview.totalTrackPoints, unit: "点"))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundColor(counts.points >= 2 ? .accentColor : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    if preview.hasWaypoints {
                        LabeledContent("筛选后路点") {
                            Text(formattedCount(counts.waypoints, total: preview.totalWaypoints, unit: "个"))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundColor(counts.waypoints > 0 ? .pink : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                } header: {
                    Text("预检结果")
                }

                if preview.earliestDate != nil {
                    Section {
                        TransferDateRangeRows(
                            preset: $preset,
                            customStart: $customStart,
                            customEnd: $customEnd,
                            defaultStart: defaultStart,
                            defaultEnd: defaultEnd
                        )
                    } header: {
                        Text("导入时间范围")
                    }
                }

                Section {
                    if preview.hasTracks {
                        Toggle(isOn: $importTracks) {
                            Label("导入轨迹片段", systemImage: "point.topleft.down.curvedto.point.filled.bottomright.up")
                        }
                        Toggle(isOn: $detectStaysFromTracks) {
                            Label("从轨迹自动识别停留点", systemImage: "mappin.and.ellipse")
                        }
                    }
                    if preview.hasWaypoints {
                        Toggle(isOn: $importWaypoints) {
                            Label("导入文件内路点", systemImage: "flag.fill")
                        }
                    }
                } header: {
                    Text("导入内容范围")
                } footer: {
                    Text("系统会自动清洗漂移点并跳过本地已存在的重复时段轨迹与停留记录。")
                }
            }
            .navigationTitle("确认导入 GPX / CSV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认导入") {
                        Haptics.medium()
                        let options = GPXImporter.ImportOptions(
                            dateRange: activeDateRange,
                            importTracks: importTracks,
                            detectStaysFromTracks: detectStaysFromTracks,
                            importWaypoints: importWaypoints
                        )
                        onConfirm(options)
                    }
                    .fontWeight(.semibold)
                    .disabled(!canImport)
                }
            }
        }
    }
}

// MARK: - 按类别与时间范围选择性删除数据

struct SelectiveDeleteSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let onConfirmDelete: (DataStore.BackupScope, ClosedRange<Date>?) -> Void

    @State private var includeTracks = false
    @State private var includeStays = false
    @State private var includeTrips = false
    @State private var includeChinaRegions = false
    @State private var includePlacesAndPrivacy = false
    @State private var includePassportAndExtras = false

    @State private var preset: TransferDatePreset = .all
    @State private var customStart: Date = Date()
    @State private var customEnd: Date = Date()
    @State private var initializedBounds = false
    @State private var showConfirm = false

    private var dataEarliestDate: Date {
        let dates = [
            store.chunks.map(\.startDate).min(),
            store.stays.map(\.arrival).min(),
            store.trips.map(\.startDate).min()
        ].compactMap { $0 }
        return dates.min() ?? Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    }

    private var dataLatestDate: Date {
        let dates = [
            store.chunks.map(\.endDate).max(),
            store.stays.map { $0.departure ?? $0.arrival }.max(),
            store.trips.map { $0.endDate ?? $0.startDate }.max()
        ].compactMap { $0 }
        return min(Date(), dates.max() ?? Date())
    }

    private var selectedScope: DataStore.BackupScope {
        var scope: DataStore.BackupScope = []
        if includeTracks { scope.insert(.tracks) }
        if includeStays { scope.insert(.stays) }
        if includeTrips { scope.insert(.trips) }
        if includeChinaRegions { scope.insert(.chinaRegions) }
        if includePlacesAndPrivacy { scope.insert(.placesAndPrivacy) }
        if includePassportAndExtras { scope.insert(.passportAndExtras) }
        return scope
    }

    private var activeDateRange: ClosedRange<Date>? {
        preset.resolvedRange(customStart: customStart, customEnd: customEnd)
    }

    private var matchedTracksCount: Int {
        guard includeTracks else { return 0 }
        guard let range = activeDateRange else { return store.chunks.count }
        return store.chunks.filter { $0.endDate >= range.lowerBound && $0.startDate <= range.upperBound }.count
    }

    private var matchedStaysCount: Int {
        guard includeStays else { return 0 }
        guard let range = activeDateRange else { return store.stays.count }
        return store.stays.filter { ($0.departure ?? $0.arrival) >= range.lowerBound && $0.arrival <= range.upperBound }.count
    }

    private var matchedTripsCount: Int {
        guard includeTrips else { return 0 }
        guard let range = activeDateRange else { return store.trips.count }
        return store.trips.filter { ($0.endDate ?? $0.startDate) >= range.lowerBound && $0.startDate <= range.upperBound }.count
    }

    private var isDeletingEverything: Bool {
        selectedScope == .all && activeDateRange == nil
    }

    private var chinaRegionSummary: String {
        let s = ChinaRegionsStore.shared
        return "\(s.litProvinceCount)省 / \(s.litCityCount)市 / \(s.litDistrictCount)县"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $includeTracks) {
                        HStack {
                            Label("轨迹片段", systemImage: "point.topleft.down.curvedto.point.filled.bottomright.up")
                            Spacer()
                            Text("\(matchedTracksCount) 段")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeStays) {
                        HStack {
                            Label("停留点位", systemImage: "mappin.and.ellipse")
                            Spacer()
                            Text("\(matchedStaysCount) 个")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeTrips) {
                        HStack {
                            Label("旅程与记录", systemImage: "suitcase.rolling.fill")
                            Spacer()
                            Text("\(matchedTripsCount) 段")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includeChinaRegions) {
                        HStack {
                            Label("中国省市县点亮", systemImage: "map.fill")
                            Spacer()
                            Text(chinaRegionSummary)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includePlacesAndPrivacy) {
                        HStack {
                            Label("地点规则与隐私区域", systemImage: "circle.dashed")
                            Spacer()
                            Text("\(store.placeRules.count + store.privacyZones.count) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $includePassportAndExtras) {
                        Label("护照、签证、此生必去与偏好", systemImage: "book.closed.fill")
                    }

                    HStack(spacing: 12) {
                        Button("全选（清空全部）") {
                            Haptics.selection()
                            includeTracks = true
                            includeStays = true
                            includeTrips = true
                            includeChinaRegions = true
                            includePlacesAndPrivacy = true
                            includePassportAndExtras = true
                            preset = .all
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.small)

                        Button("仅清空足迹") {
                            Haptics.selection()
                            includeTracks = true
                            includeStays = true
                            includeTrips = true
                            includeChinaRegions = false
                            includePlacesAndPrivacy = false
                            includePassportAndExtras = false
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("选择要删除的数据类别")
                } footer: {
                    Text("删除前系统会自动创建一份本地安全快照，可在「备份与恢复 → 本地自动快照」中找回。")
                }

                if selectedScope.hasTimeFilteredData {
                    Section {
                        TransferDateRangeRows(
                            preset: $preset,
                            customStart: $customStart,
                            customEnd: $customEnd,
                            defaultStart: dataEarliestDate,
                            defaultEnd: dataLatestDate,
                            capToToday: true
                        )
                    } header: {
                        Text("时间范围（作用于轨迹、停留、旅程）")
                    }
                }
            }
            .onAppear {
                if !initializedBounds {
                    initializedBounds = true
                    customStart = dataEarliestDate
                    customEnd = dataLatestDate
                }
            }
            .navigationTitle("删除数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isDeletingEverything ? "清空全部" : "删除所选", role: .destructive) {
                        Haptics.warning()
                        showConfirm = true
                    }
                    .foregroundColor(.red)
                    .fontWeight(.semibold)
                    .disabled(selectedScope.isEmpty)
                }
            }
            .confirmationDialog(
                isDeletingEverything ? "确定清空全部本机数据？" : "确定删除所选数据？",
                isPresented: $showConfirm,
                titleVisibility: .visible
            ) {
                Button(isDeletingEverything ? "清空全部数据" : "确认删除", role: .destructive) {
                    let scope = selectedScope
                    let range = activeDateRange
                    dismiss()
                    PresentationScheduler.afterDismiss {
                        onConfirmDelete(scope, range)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                if isDeletingEverything {
                    Text("将清空本机全部轨迹、地点、旅程、省市县与护照偏好。")
                } else {
                    Text("仅删除勾选的类别\(activeDateRange != nil ? "在所选时间段内" : "")的数据，其他数据保持不变。")
                }
            }
        }
    }
}
