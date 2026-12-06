import SwiftUI

/// 「整理已有轨迹（清漂移 / 补地点）」预检与手动勾选确认弹窗：
/// 先扫描列出具体受影响的轨迹漂移段、过短导入停留、重叠/沿途照片停留及待补全停留，
/// 允许用户展开核对每一条明细并自由勾选，确认后才执行实际修改。
struct TrackTidyPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss

    let plan: TrackTidy.Plan
    let onConfirm: (TrackTidy.Selection) -> Void

    @State private var selectedDriftIDs: Set<UUID>
    @State private var selectedShortStayIDs: Set<UUID>
    @State private var selectedOverlapStayIDs: Set<UUID>
    @State private var selectedDwellIDs: Set<UUID>

    @State private var expandDrift = true
    @State private var expandShort = true
    @State private var expandOverlap = true
    @State private var expandDwells = true

    init(plan: TrackTidy.Plan, onConfirm: @escaping (TrackTidy.Selection) -> Void) {
        self.plan = plan
        self.onConfirm = onConfirm
        _selectedDriftIDs = State(initialValue: Set(plan.driftItems.map(\.id)))
        _selectedShortStayIDs = State(initialValue: Set(plan.shortImportedStays.map(\.id)))
        _selectedOverlapStayIDs = State(initialValue: Set(plan.overlappingPhotoStays.map(\.id)))
        _selectedDwellIDs = State(initialValue: Set(plan.newDwells.map(\.id)))
    }

    private var totalItemCount: Int {
        plan.driftItems.count + plan.shortImportedStays.count + plan.overlappingPhotoStays.count + plan.newDwells.count
    }

    private var selectedItemCount: Int {
        selectedDriftIDs.count + selectedShortStayIDs.count + selectedOverlapStayIDs.count + selectedDwellIDs.count
    }

    private var allSelected: Bool {
        selectedItemCount == totalItemCount && totalItemCount > 0
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("共发现 \(totalItemCount) 项可整理内容", systemImage: "wand.and.stars")
                                .font(.headline)
                                .foregroundColor(.purple)
                            Spacer()
                            Button(allSelected ? "取消全选" : "全选") {
                                Haptics.selection()
                                toggleAll()
                            }
                            .font(.subheadline.weight(.medium))
                        }
                        Text("已勾选 \(selectedItemCount) 项。以下为预检详情，未确认前不会修改任何数据；你可以逐项核对后再确认清理。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                // 1. 轨迹漂移与直线断开
                if !plan.driftItems.isEmpty {
                    Section {
                        sectionToggleHeader(
                            title: "轨迹漂移与断线整理",
                            count: plan.driftItems.count,
                            selectedCount: selectedDriftIDs.count,
                            tint: .blue,
                            expanded: $expandDrift,
                            onToggleAll: {
                                if selectedDriftIDs.count == plan.driftItems.count {
                                    selectedDriftIDs.removeAll()
                                } else {
                                    selectedDriftIDs = Set(plan.driftItems.map(\.id))
                                }
                            }
                        )
                        if expandDrift {
                            ForEach(plan.driftItems) { item in
                                let isOn = selectedDriftIDs.contains(item.id)
                                Button {
                                    Haptics.selection()
                                    if isOn { selectedDriftIDs.remove(item.id) } else { selectedDriftIDs.insert(item.id) }
                                } label: {
                                    HStack(alignment: .top, spacing: 10) {
                                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                            .font(.body)
                                            .foregroundColor(isOn ? .accentColor : Color(.tertiaryLabel))
                                            .padding(.top, 2)
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(Formatters.string(item.startDate, format: "yyyy年M月d日 HH:mm"))
                                                    .font(.subheadline.weight(.medium).monospacedDigit())
                                                    .foregroundColor(.primary)
                                                Text(item.mode.title)
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundColor(item.mode.color)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background(item.mode.color.opacity(0.14), in: Capsule())
                                            }
                                            Text(driftDetailText(item))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // 2. 过短导入停留
                if !plan.shortImportedStays.isEmpty {
                    Section {
                        sectionToggleHeader(
                            title: "低于阈值的导入短停留",
                            count: plan.shortImportedStays.count,
                            selectedCount: selectedShortStayIDs.count,
                            tint: .orange,
                            expanded: $expandShort,
                            onToggleAll: {
                                if selectedShortStayIDs.count == plan.shortImportedStays.count {
                                    selectedShortStayIDs.removeAll()
                                } else {
                                    selectedShortStayIDs = Set(plan.shortImportedStays.map(\.id))
                                }
                            }
                        )
                        if expandShort {
                            ForEach(plan.shortImportedStays) { item in
                                removableStayRow(item: item, selectedSet: $selectedShortStayIDs)
                            }
                        }
                    }
                }

                // 3. 重叠或沿途冗余照片停留
                if !plan.overlappingPhotoStays.isEmpty {
                    Section {
                        sectionToggleHeader(
                            title: "重叠 / 沿途冗余照片停留",
                            count: plan.overlappingPhotoStays.count,
                            selectedCount: selectedOverlapStayIDs.count,
                            tint: .pink,
                            expanded: $expandOverlap,
                            onToggleAll: {
                                if selectedOverlapStayIDs.count == plan.overlappingPhotoStays.count {
                                    selectedOverlapStayIDs.removeAll()
                                } else {
                                    selectedOverlapStayIDs = Set(plan.overlappingPhotoStays.map(\.id))
                                }
                            }
                        )
                        if expandOverlap {
                            ForEach(plan.overlappingPhotoStays) { item in
                                removableStayRow(item: item, selectedSet: $selectedOverlapStayIDs)
                            }
                        }
                    }
                }

                // 4. 从导入轨迹补充识别的停留地点
                if !plan.newDwells.isEmpty {
                    Section {
                        sectionToggleHeader(
                            title: "待补充识别的停留地点",
                            count: plan.newDwells.count,
                            selectedCount: selectedDwellIDs.count,
                            tint: .green,
                            expanded: $expandDwells,
                            onToggleAll: {
                                if selectedDwellIDs.count == plan.newDwells.count {
                                    selectedDwellIDs.removeAll()
                                } else {
                                    selectedDwellIDs = Set(plan.newDwells.map(\.id))
                                }
                            }
                        )
                        if expandDwells {
                            ForEach(plan.newDwells) { item in
                                let isOn = selectedDwellIDs.contains(item.id)
                                Button {
                                    Haptics.selection()
                                    if isOn { selectedDwellIDs.remove(item.id) } else { selectedDwellIDs.insert(item.id) }
                                } label: {
                                    HStack(alignment: .top, spacing: 10) {
                                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                            .font(.body)
                                            .foregroundColor(isOn ? .accentColor : Color(.tertiaryLabel))
                                            .padding(.top, 2)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(item.knownName ?? String(format: "坐标 %.4f, %.4f", item.dwell.latitude, item.dwell.longitude))
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(.primary)
                                                .lineLimit(1)
                                            Text("\(Formatters.string(item.dwell.start, format: "yyyy年M月d日 HH:mm")) – \(Formatters.timeHM(item.dwell.end)) · 停留 \(Formatters.duration(item.dwell.end.timeIntervalSince(item.dwell.start)))")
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
                    }
                }
            }
            .navigationTitle("整理轨迹预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认清理 (\(selectedItemCount))") {
                        let selection = TrackTidy.Selection(
                            driftIDs: selectedDriftIDs,
                            shortStayIDs: selectedShortStayIDs,
                            overlapStayIDs: selectedOverlapStayIDs,
                            dwellIDs: selectedDwellIDs
                        )
                        dismiss()
                        onConfirm(selection)
                    }
                    .fontWeight(.semibold)
                    .disabled(selectedItemCount == 0)
                }
            }
        }
    }

    private func sectionToggleHeader(
        title: String,
        count: Int,
        selectedCount: Int,
        tint: Color,
        expanded: Binding<Bool>,
        onToggleAll: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Button {
                Haptics.selection()
                onToggleAll()
            } label: {
                Image(systemName: selectedCount == count ? "checkmark.circle.fill" : (selectedCount > 0 ? "minus.circle.fill" : "circle"))
                    .font(.body)
                    .foregroundColor(selectedCount > 0 ? tint : Color(.tertiaryLabel))
            }
            .buttonStyle(.plain)

            Button {
                Haptics.selection()
                withAnimation(.easeInOut(duration: 0.18)) {
                    expanded.wrappedValue.toggle()
                }
            } label: {
                HStack {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    Text("\(selectedCount)/\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                    Spacer()
                    Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func removableStayRow(
        item: TrackTidy.RemovableStayItem,
        selectedSet: Binding<Set<UUID>>
    ) -> some View {
        let isOn = selectedSet.wrappedValue.contains(item.id)
        return Button {
            Haptics.selection()
            if isOn {
                selectedSet.wrappedValue.remove(item.id)
            } else {
                selectedSet.wrappedValue.insert(item.id)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundColor(isOn ? .accentColor : Color(.tertiaryLabel))
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.stay.displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    let endStr = item.stay.departure.map(Formatters.timeHM) ?? "现在"
                    Text("\(Formatters.string(item.stay.arrival, format: "yyyy年M月d日 HH:mm")) – \(endStr) · \(Formatters.duration(item.stay.duration))")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                    Text(item.reason)
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func driftDetailText(_ item: TrackTidy.DriftChunkItem) -> String {
        var parts: [String] = []
        if item.removedPoints > 0 { parts.append("移除 \(item.removedPoints) 个漂移点") }
        if item.cuts > 0 { parts.append("断开 \(item.cuts) 处异常直线") }
        if parts.isEmpty { parts.append("重整 \(item.deleteIDs.count) 段轨迹") }
        return parts.joined(separator: " · ")
    }

    private func toggleAll() {
        if allSelected {
            selectedDriftIDs.removeAll()
            selectedShortStayIDs.removeAll()
            selectedOverlapStayIDs.removeAll()
            selectedDwellIDs.removeAll()
        } else {
            selectedDriftIDs = Set(plan.driftItems.map(\.id))
            selectedShortStayIDs = Set(plan.shortImportedStays.map(\.id))
            selectedOverlapStayIDs = Set(plan.overlappingPhotoStays.map(\.id))
            selectedDwellIDs = Set(plan.newDwells.map(\.id))
        }
    }
}
