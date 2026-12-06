import SwiftUI

// MARK: - 合并旅程弹窗（支持选 2 段及以上旅程合并为 1 段）

struct MergeTripsSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    /// 若从某段旅程详情页进入，则预选该旅程并优先保留其 ID
    let initialTripID: UUID?
    let onMerged: ((Trip) -> Void)?

    @State private var selectedIDs: Set<UUID>
    @State private var mergedTitle: String = ""
    @State private var mergedEmoji: String = "🧳"
    @State private var hasEditedTitle = false

    private static let emojiChoices = ["🧳", "✈️", "🚗", "🚄", "🏔️", "🏖️", "🏕️", "🌆", "🍜", "📸", "🧭", "🏝️"]

    init(initialTripID: UUID? = nil, onMerged: ((Trip) -> Void)? = nil) {
        self.initialTripID = initialTripID
        self.onMerged = onMerged
        _selectedIDs = State(initialValue: initialTripID.map { [$0] } ?? [])
    }

    private var candidateTrips: [Trip] {
        store.trips
            .filter { !$0.isRecording }
            .sorted { $0.startDate > $1.startDate }
    }

    private var selectedTrips: [Trip] {
        candidateTrips
            .filter { selectedIDs.contains($0.id) }
            .sorted { $0.startDate < $1.startDate }
    }

    private var mergedStartDate: Date {
        selectedTrips.map(\.startDate).min() ?? Date()
    }

    private var mergedEndDate: Date? {
        if selectedTrips.contains(where: { $0.endDate == nil }) { return nil }
        return selectedTrips.compactMap(\.endDate).max()
    }

    private var mergedDateRangeText: String {
        let preview = Trip(title: "", startDate: mergedStartDate, endDate: mergedEndDate)
        return preview.dateRangeText
    }

    private var mergedNotes: String {
        var seen = Set<String>()
        var lines: [String] = []
        for trip in selectedTrips {
            let trimmed = trip.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                lines.append(trimmed)
            }
        }
        return lines.joined(separator: "\n")
    }

    private var canMerge: Bool {
        selectedTrips.count >= 2 && !mergedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if selectedTrips.count >= 2 {
                    Section {
                        HStack(spacing: 12) {
                            Menu {
                                ForEach(Self.emojiChoices, id: \.self) { emoji in
                                    Button(emoji) {
                                        Haptics.selection()
                                        mergedEmoji = emoji
                                    }
                                }
                            } label: {
                                Text(mergedEmoji)
                                    .font(.title2)
                                    .frame(width: 42, height: 42)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                TextField("输入合并后的旅程名称", text: $mergedTitle)
                                    .font(.headline)
                                    .onChange(of: mergedTitle) { _ in
                                        hasEditedTitle = true
                                    }
                                Text(mergedDateRangeText)
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 4)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(selectedTrips) { t in
                                    Button {
                                        Haptics.selection()
                                        mergedTitle = t.title
                                        mergedEmoji = t.coverEmoji
                                        hasEditedTitle = true
                                    } label: {
                                        Text("\(t.coverEmoji) \(t.title)")
                                            .font(.caption.weight(.medium))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color(.tertiarySystemFill), in: Capsule())
                                            .foregroundColor(.primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } header: {
                        Text("合并预览（将合并 \(selectedTrips.count) 段旅程）")
                    } footer: {
                        Text("合并后会取最早开始时间到最晚结束时间，保留非空备注，期间所有轨迹、停留和照片会自动归入。")
                    }
                }

                Section {
                    if candidateTrips.count < 2 {
                        Text("至少需要 2 段旅程才能合并。")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(candidateTrips) { trip in
                            let isPicked = selectedIDs.contains(trip.id)
                            Button {
                                Haptics.selection()
                                if isPicked {
                                    selectedIDs.remove(trip.id)
                                } else {
                                    selectedIDs.insert(trip.id)
                                }
                                syncDefaultTitleIfNeeded()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundColor(isPicked ? .accentColor : Color(.tertiaryLabel))
                                    Text(trip.coverEmoji)
                                        .font(.title3)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(trip.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(trip.dateRangeText)
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("选择要合并的旅程（已选 \(selectedTrips.count) 段）")
                }
            }
            .navigationTitle("合并旅程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("合并") {
                        commitMerge()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canMerge)
                }
            }
            .onAppear {
                syncDefaultTitleIfNeeded()
            }
        }
    }

    private func syncDefaultTitleIfNeeded() {
        guard !hasEditedTitle else { return }
        if let initialID = initialTripID,
           let initial = selectedTrips.first(where: { $0.id == initialID }) {
            mergedTitle = initial.title
            mergedEmoji = initial.coverEmoji
        } else if let primary = selectedTrips.max(by: { $0.duration < $1.duration }) ?? selectedTrips.first {
            mergedTitle = primary.title
            mergedEmoji = primary.coverEmoji
        }
    }

    private func commitMerge() {
        guard selectedTrips.count >= 2 else { return }
        let keptID = initialTripID.flatMap { id in selectedTrips.contains(where: { $0.id == id }) ? id : nil }
            ?? selectedTrips[0].id
        let merged = Trip(
            id: keptID,
            title: mergedTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            startDate: mergedStartDate,
            endDate: mergedEndDate,
            notes: mergedNotes,
            coverEmoji: mergedEmoji,
            activityRaw: nil
        )
        let toDelete = selectedTrips.filter { $0.id != keptID }.map(\.id)
        let storeRef = store
        let callback = onMerged
        Haptics.success()
        dismiss()
        PresentationScheduler.afterDismiss {
            storeRef.upsertTrip(merged)
            for id in toDelete {
                storeRef.deleteTrip(id: id)
            }
            callback?(merged)
        }
    }
}

// MARK: - 切割旅程弹窗（按指定日期/时间将 1 段旅程一分为二）

struct SplitTripSheet: View {
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    let trip: Trip
    let onSplit: ((Trip, Trip) -> Void)?

    @State private var splitDate: Date
    @State private var firstTitle: String
    @State private var secondTitle: String

    private let minSplitDate: Date
    private let maxSplitDate: Date

    init(trip: Trip, onSplit: ((Trip, Trip) -> Void)? = nil) {
        self.trip = trip
        self.onSplit = onSplit
        let end = trip.endDate ?? Date()
        let duration = max(3600, end.timeIntervalSince(trip.startDate))
        let margin = min(1800, duration * 0.15)
        let minD = trip.startDate.addingTimeInterval(margin)
        let maxD = end.addingTimeInterval(-margin)
        self.minSplitDate = minD
        self.maxSplitDate = max(minD, maxD)

        // 若跨多天，默认选中间某天的 00:00 作为切割点，更贴合旅行按天分段直觉
        let cal = Calendar.current
        let startDay = cal.startOfDay(for: trip.startDate)
        let endDay = cal.startOfDay(for: max(trip.startDate, end.addingTimeInterval(-1)))
        let totalDays = max(1, (cal.dateComponents([.day], from: startDay, to: endDay).day ?? 0) + 1)
        let defaultSplit: Date
        if totalDays >= 2,
           let midDay = cal.date(byAdding: .day, value: totalDays / 2, to: startDay),
           midDay >= minD && midDay <= maxD {
            defaultSplit = midDay
        } else {
            defaultSplit = trip.startDate.addingTimeInterval(duration / 2)
        }
        _splitDate = State(initialValue: defaultSplit)
        _firstTitle = State(initialValue: "\(trip.title)（上）")
        _secondTitle = State(initialValue: "\(trip.title)（下）")
    }

    private var tripEndDate: Date {
        trip.endDate ?? Date()
    }

    /// 跨多天时提供按天 00:00 快捷切割点
    private var dayBoundaries: [Date] {
        let cal = Calendar.current
        let startDay = cal.startOfDay(for: trip.startDate)
        let endDay = cal.startOfDay(for: max(trip.startDate, tripEndDate.addingTimeInterval(-1)))
        var result: [Date] = []
        var cur = cal.date(byAdding: .day, value: 1, to: startDay)
        while let d = cur, d <= endDay {
            if d >= minSplitDate && d <= maxSplitDate {
                result.append(d)
            }
            cur = cal.date(byAdding: .day, value: 1, to: d)
        }
        return result
    }

    private var part1StayCount: Int {
        store.stays.filter { $0.arrival >= trip.startDate && $0.arrival < splitDate }.count
    }

    private var part2StayCount: Int {
        store.stays.filter { $0.arrival >= splitDate && $0.arrival <= tripEndDate }.count
    }

    private var canSplit: Bool {
        splitDate > trip.startDate && splitDate < tripEndDate
            && !firstTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !secondTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker(
                        "切割时间点",
                        selection: $splitDate,
                        in: minSplitDate...maxSplitDate,
                        displayedComponents: [.date, .hourAndMinute]
                    )

                    if !dayBoundaries.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("快捷按天切割（当日 00:00）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(Array(dayBoundaries.enumerated()), id: \.offset) { idx, day in
                                        let selected = abs(splitDate.timeIntervalSince(day)) < 60
                                        Button {
                                            Haptics.selection()
                                            splitDate = day
                                        } label: {
                                            Text("第 \(idx + 2) 天 (\(Formatters.string(day, format: "M/d")))")
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(
                                                    selected ? Color.accentColor : Color(.tertiarySystemFill),
                                                    in: Capsule()
                                                )
                                                .foregroundColor(selected ? .white : .primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("选择切割点")
                } footer: {
                    Text("原旅程时间范围：\(Formatters.string(trip.startDate, format: "yyyy年M月d日 HH:mm")) – \(Formatters.string(tripEndDate, format: "yyyy年M月d日 HH:mm"))")
                }

                Section("第一段旅程") {
                    TextField("第一段名称", text: $firstTitle)
                    LabeledContent("时间") {
                        Text("\(Formatters.string(trip.startDate, format: "M月d日 HH:mm")) – \(Formatters.string(splitDate, format: "M月d日 HH:mm"))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    LabeledContent("包含停留点") {
                        Text("\(part1StayCount) 个")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                }

                Section("第二段旅程") {
                    TextField("第二段名称", text: $secondTitle)
                    LabeledContent("时间") {
                        Text("\(Formatters.string(splitDate, format: "M月d日 HH:mm")) – \(Formatters.string(tripEndDate, format: "M月d日 HH:mm"))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    LabeledContent("包含停留点") {
                        Text("\(part2StayCount) 个")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("切割旅程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认切割") {
                        commitSplit()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSplit)
                }
            }
        }
    }

    private func commitSplit() {
        guard canSplit else { return }
        let part1 = Trip(
            id: trip.id,
            title: firstTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            startDate: trip.startDate,
            endDate: splitDate,
            notes: trip.notes,
            coverEmoji: trip.coverEmoji,
            activityRaw: trip.activityRaw
        )
        let part2 = Trip(
            id: UUID(),
            title: secondTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            startDate: splitDate,
            endDate: trip.endDate,
            notes: "",
            coverEmoji: trip.coverEmoji,
            activityRaw: trip.activityRaw
        )
        let storeRef = store
        let callback = onSplit
        Haptics.success()
        dismiss()
        PresentationScheduler.afterDismiss {
            storeRef.upsertTrip(part1)
            storeRef.upsertTrip(part2)
            callback?(part1, part2)
        }
    }
}
