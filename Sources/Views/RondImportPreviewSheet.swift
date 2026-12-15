import SwiftUI

/// Rond 导入确认页：展示双层查重结果、支持按时间范围与内容范围筛选，并允许逐一核对或修改地点类型映射。
struct RondImportPreviewSheet: View {
    let preview: RondImporter.Preview
    let onConfirm: ([String: RondImporter.CategoryTarget], RondImporter.ImportOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared
    @State private var mappings: [String: RondImporter.CategoryTarget]
    @State private var preset: TransferDatePreset = .all
    @State private var customStart: Date
    @State private var customEnd: Date
    @State private var importStays: Bool
    @State private var importTrips: Bool
    @State private var allowRegeocodePlaces = false
    /// 用户手动打开「仍然导入」的疑似重复记录 id
    @State private var forcedDuplicateIDs: Set<UUID> = []

    private let defaultStart: Date
    private let defaultEnd: Date

    init(
        preview: RondImporter.Preview,
        onConfirm: @escaping ([String: RondImporter.CategoryTarget], RondImporter.ImportOptions) -> Void
    ) {
        self.preview = preview
        self.onConfirm = onConfirm
        var initial: [String: RondImporter.CategoryTarget] = [:]
        for item in preview.categorySummaries {
            initial[item.rondName] = item.defaultTarget
        }
        _mappings = State(initialValue: initial)
        let start = preview.earliestDate ?? Date()
        let end = preview.latestDate ?? start
        self.defaultStart = start
        self.defaultEnd = end
        _customStart = State(initialValue: start)
        _customEnd = State(initialValue: end)
        _importStays = State(initialValue: !preview.newStays.isEmpty)
        _importTrips = State(initialValue: !preview.newTrips.isEmpty)
    }

    private var activeDateRange: ClosedRange<Date>? {
        preset.resolvedRange(customStart: customStart, customEnd: customEnd)
    }

    /// 疑似重复中被用户手动放行的记录（与「导入到访记录」开关无关）
    private var forcedDuplicates: [RondImporter.ParsedStayItem] {
        preview.filteredSuspected(in: activeDateRange)
            .filter { forcedDuplicateIDs.contains($0.id) }
            .map(\.item)
    }

    private var selectedStays: [RondImporter.ParsedStayItem] {
        (importStays ? preview.filteredStays(in: activeDateRange) : []) + forcedDuplicates
    }

    private var selectedTrips: [Trip] {
        importTrips ? preview.filteredTrips(in: activeDateRange) : []
    }

    private var filteredCategorySummaries: [RondImporter.CategoryGroupSummary] {
        guard importStays else { return [] }
        var counts: [String: Int] = [:]
        for item in selectedStays {
            if let raw = item.rawRondCategory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                counts[raw, default: 0] += 1
            }
        }
        return preview.categorySummaries.compactMap { summary in
            guard let cnt = counts[summary.rondName], cnt > 0 else { return nil }
            return RondImporter.CategoryGroupSummary(
                rondName: summary.rondName,
                count: cnt,
                defaultTarget: summary.defaultTarget
            )
        }
    }

    private var canImportSelected: Bool {
        !selectedStays.isEmpty || !selectedTrips.isEmpty
    }

    private var autoCreateCount: Int {
        filteredCategorySummaries.filter { item in
            if case .createCustom = (mappings[item.rondName] ?? item.defaultTarget) {
                return true
            }
            return false
        }.count
    }

    var body: some View {
        NavigationStack {
            Form {
                summarySection

                if !preview.hasAnythingToImport {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.title2)
                                .foregroundColor(.green)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("历史数据均已导入")
                                    .font(.subheadline.weight(.semibold))
                                Text("本次解析的 \(preview.totalParsedStays) 条记录全部已存在于本地数据库中，无需重复导入。")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    filterSection
                }

                if !preview.suspectedDuplicates.isEmpty {
                    suspectedDuplicatesSection
                }

                if !filteredCategorySummaries.isEmpty {
                    categoryMappingSection
                }
            }
            .navigationTitle("确认导入 Rond 数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认导入") {
                        Haptics.medium()
                        let options = RondImporter.ImportOptions(
                            dateRange: activeDateRange,
                            importStays: importStays,
                            importTrips: importTrips,
                            allowRegeocodePlaces: allowRegeocodePlaces,
                            forceImportStayIDs: forcedDuplicateIDs
                        )
                        onConfirm(mappings, options)
                    }
                    .fontWeight(.semibold)
                    .disabled(!canImportSelected)
                }
            }
        }
    }

    private var summarySection: some View {
        Section {
            LabeledContent("来源文件") {
                Text(preview.fileName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundColor(.secondary)
            }
            if preview.earliestDate != nil {
                LabeledContent("识别时间跨度") {
                    Text(TransferDatePreset.formatSpan(preview.earliestDate, preview.latestDate))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            LabeledContent("预计新增到访") {
                Text("\(selectedStays.count) 条")
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .foregroundColor(selectedStays.isEmpty ? .secondary : .accentColor)
            }
            if !preview.newTrips.isEmpty {
                LabeledContent("预计新增旅程") {
                    Text("\(selectedTrips.count) 段")
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .foregroundColor(selectedTrips.isEmpty ? .secondary : .indigo)
                }
            }
            LabeledContent("自动跳过重复") {
                Text("\(max(0, preview.totalSkipped - forcedDuplicateIDs.count)) 条")
                    .monospacedDigit()
                    .foregroundColor(preview.totalSkipped > 0 ? .orange : .secondary)
            }
            if preview.totalSkipped > 0 {
                Text("查重明细：同主键已导入 \(preview.skippedByUUID) 条 · 时空重叠相似 \(preview.skippedByOverlap) 条")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("预检结果（双层查重）")
        } footer: {
            Text("已自动按「固定主键 UUID + 时间空间重叠」双层比对本地历史记录；中国大陆坐标也会在入库前自动反算纠偏，后续每隔一段时间再导入新备份也不会产生重复。")
        }
    }

    private var suspectedDuplicatesSection: some View {
        let items = preview.filteredSuspected(in: activeDateRange)
        return Section {
            ForEach(items) { dup in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(dup.item.stay.displayName.isEmpty ? "（无名称）" : dup.item.stay.displayName)
                            .font(.subheadline.weight(.medium))
                        Text("Rond：\(Self.rangeText(start: dup.item.stay.arrival, end: dup.item.stay.departure ?? dup.item.stay.arrival))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                        Text("本机：\(dup.existingName.isEmpty ? "（无名称）" : dup.existingName) · \(Self.rangeText(start: dup.existingStart, end: dup.existingEnd)) · 相距 \(SafeNumber.int(dup.distanceMeters, rounding: .toNearestOrAwayFromZero)) 米")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { forcedDuplicateIDs.contains(dup.id) },
                        set: { isOn in
                            Haptics.selection()
                            if isOn {
                                forcedDuplicateIDs.insert(dup.id)
                            } else {
                                forcedDuplicateIDs.remove(dup.id)
                            }
                        }
                    ))
                    .labelsHidden()
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("疑似重复（\(items.count) 条，默认跳过）")
        } footer: {
            Text("这些 Rond 记录与本机已有记录时间高度重叠、位置接近，默认不导入。确认它们不是重复（例如本机那条被误删过），打开右侧开关就会一并导入。")
        }
    }

    private static func rangeText(start: Date, end: Date) -> String {
        "\(Formatters.string(start, format: "M月d日 HH:mm")) – \(Formatters.string(end, format: "HH:mm"))"
    }

    private var filterSection: some View {
        Section {
            if preview.earliestDate != nil {
                TransferDateRangeRows(
                    preset: $preset,
                    customStart: $customStart,
                    customEnd: $customEnd,
                    defaultStart: defaultStart,
                    defaultEnd: defaultEnd
                )
            }

            if !preview.newStays.isEmpty {
                Toggle(isOn: $importStays) {
                    HStack {
                        Label("导入到访记录", systemImage: "mappin.and.ellipse")
                        Spacer()
                        Text("\(preview.filteredStays(in: activeDateRange).count) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }

            if !preview.newTrips.isEmpty {
                Toggle(isOn: $importTrips) {
                    HStack {
                        Label("导入旅程记录", systemImage: "suitcase.rolling.fill")
                        Spacer()
                        Text("\(preview.filteredTrips(in: activeDateRange).count) 段")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }
            if !preview.newStays.isEmpty && importStays {
                Toggle(isOn: $allowRegeocodePlaces) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("重新识别地点名称", systemImage: "arrow.triangle.2.circlepath")
                        Text("关闭时保留 Rond 原有店名，并避免后续批量刷新覆盖；开启后将重新识别未手动命名的地点")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("导入时间与内容范围")
        }
    }

    private var categoryMappingSection: some View {
        let summaries = filteredCategorySummaries
        return Section {
            ForEach(summaries) { item in
                let current = mappings[item.rondName] ?? item.defaultTarget
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.rondName)
                            .font(.body.weight(.medium))
                            .foregroundColor(.primary)
                        Text("\(item.count) 条记录")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer(minLength: 8)

                    Menu {
                        Button {
                            Haptics.selection()
                            mappings[item.rondName] = .createCustom(name: item.rondName)
                        } label: {
                            Label("自动新建「\(item.rondName)」", systemImage: "plus.circle")
                        }

                        Button {
                            Haptics.selection()
                            mappings[item.rondName] = RondImporter.CategoryTarget.none
                        } label: {
                            Label("不设类型（无类型）", systemImage: "nosign")
                        }

                        if !prefs.customEntries.isEmpty {
                            Section("我的自定义类型") {
                                ForEach(prefs.customEntries) { entry in
                                    Button {
                                        Haptics.selection()
                                        mappings[item.rondName] = .existing(rawValue: entry.id, isLandmark: false)
                                    } label: {
                                        Label(entry.title, systemImage: entry.symbol)
                                    }
                                }
                            }
                        }

                        Section("个人与常用") {
                            ForEach(prefs.orderedKindEntries) { entry in
                                Button {
                                    Haptics.selection()
                                    mappings[item.rondName] = .existing(rawValue: entry.id, isLandmark: entry.id == "sight")
                                } label: {
                                    Label(entry.title, systemImage: entry.symbol)
                                }
                            }
                        }

                        Section("更多类型") {
                            ForEach(PlaceCategoryGroup.allCases) { group in
                                Menu(group.title) {
                                    ForEach(prefs.orderedEntries(in: group)) { entry in
                                        Button {
                                            Haptics.selection()
                                            mappings[item.rondName] = .existing(
                                                rawValue: entry.id,
                                                isLandmark: entry.id == "MKPOICategoryLandmark"
                                            )
                                        } label: {
                                            Label(entry.title, systemImage: entry.symbol)
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        targetBadge(for: current)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("地点类型映射（共 \(summaries.count) 类\(autoCreateCount > 0 ? " · 将新建 \(autoCreateCount) 类" : "")）")
        } footer: {
            Text("已自动匹配漫迹16 现有类型；未匹配到的 Rond 类型默认勾选「自动新建」，点击右侧标签可随时改为任意内置/自定义类型或设为无类型。")
        }
    }

    @ViewBuilder
    private func targetBadge(for target: RondImporter.CategoryTarget) -> some View {
        switch target {
        case .existing(let rawValue, let isLandmark):
            let title = isLandmark ? PlaceCategory.displayTitle(forRawValue: "sight") : PlaceCategory.displayTitle(forRawValue: rawValue)
            let symbol = isLandmark ? "star.fill" : PlaceCategory.displaySymbol(forRawValue: rawValue)
            let tint = isLandmark ? PlaceCategory.displayTint(forRawValue: "sight") : PlaceCategory.displayTint(forRawValue: rawValue)
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.65)
            }
            .foregroundColor(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.14), in: Capsule())

        case .createCustom(let name):
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.semibold))
                Text("新建「\(name)」")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.65)
            }
            .foregroundColor(.orange)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.14), in: Capsule())

        case .none:
            HStack(spacing: 5) {
                Text("无类型")
                    .font(.subheadline)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.65)
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill), in: Capsule())
        }
    }
}
