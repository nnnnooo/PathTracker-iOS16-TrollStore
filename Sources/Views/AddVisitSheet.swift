import SwiftUI
import MapKit
import CoreLocation

/// A visit added manually: somewhere you've been that wasn't recorded by GPS.
enum ManualVisit {
    static let source = "manual"

    /// 写入一条补录停留。
    ///
    /// 返回 `nil` 表示**数据库写入失败**（磁盘满 / db 句柄异常）。旧实现不检查返回值，
    /// 写失败时 UI 照样 dismiss，用户看到的是「点了添加，什么都没发生」。
    @MainActor
    @discardableResult
    static func add(
        name: String?,
        at mapCoordinate: CLLocationCoordinate2D,
        timeZone: TimeZone?,
        arrival: Date,
        duration: TimeInterval,
        categoryRaw: String?,
        street: String?,
        in store: DataStore
    ) -> Stay? {
        let gps = ChinaCoordinates.gpsCoordinate(for: mapCoordinate)
        var stay = Stay(
            arrival: arrival,
            departure: arrival.addingTimeInterval(max(60, duration)),
            coordinate: gps,
            sampleCount: 1,
            sourceRaw: source
        )
        stay.customName = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        stay.street = street?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        stay.categoryRaw = categoryRaw
        stay.isLandmark = (categoryRaw == "sight" || categoryRaw == "MKPOICategoryLandmark")
        // 用户手写的记录：禁止被自动识别覆盖名称与类型
        stay.isUserLabeled = true
        stay.timeZoneID = timeZone?.identifier
        guard store.upsertStay(stay) else { return nil }
        return stay
    }

    /// 把「某一天 + 时分」按**目的地所在时区**换算成绝对时间，跨时区补录不会把钟点算歪。
    static func wallClock(day: Date, hour: Int, minute: Int, in zone: TimeZone?) -> Date {
        var parts = Calendar.current.dateComponents([.year, .month, .day], from: day)
        parts.hour = hour
        parts.minute = minute
        var there = Calendar(identifier: .gregorian)
        there.timeZone = zone ?? .current
        return there.date(from: parts) ?? day
    }
}

/// 手动补录一个去过的地方。
///
/// 旧实现只有一个 `MKLocalSearchCompleter` 搜索框 —— 只能搜地图 POI，**搜不到用户自己足迹里的地点**
/// （例如「某某路某号」这种只存在于本机停留记录/地点规则里的名字），补录因此经常失败。
/// 现在直接复用「更改地点」页面（`StayChangePlaceSheet`）：它会把历史停留与地点规则全部列出来、
/// 标在地图上，并且仍然保留地图 POI 搜索（补录模式下不再限制在锚点周边 4km）。
///
/// 流程是两步：**选地点 → 确认时间与类型**。第二步不能省 —— 补录就是要写清楚
/// 「哪天、几点、待了多久、是什么类型」，否则写进时间线的是一条谁也看不懂的记录。
struct AddVisitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared

    @State private var picked: PlaceCandidate?
    // 默认时段取「刚刚结束的一小时」：固定 12:00–13:00 在上午打开时会被判成未来时间而拦下。
    @State private var startDay: Date
    @State private var startTime = AddVisitSheet.defaultClock(offsetHours: -1)
    @State private var endDay: Date
    @State private var endTime = AddVisitSheet.defaultClock(offsetHours: 0)
    @State private var nameText = ""
    @State private var categoryRaw: String?
    @State private var saveError: String?

    /// `initialDate`：打开补录页时默认落在哪一天。今天页传入当前查看的日期，
    /// 否则在历史日期上点「补录」时起止日期都写成今天，还得手动往回改。
    init(initialDate: Date = Date()) {
        _startDay = State(initialValue: initialDate)
        _endDay = State(initialValue: initialDate)
    }

    /// 默认钟点（只承载时:分）。`offsetHours` 相对当前时刻，负数即「一小时前」。
    private static func defaultClock(offsetHours: Int) -> Date {
        let base = Date().addingTimeInterval(TimeInterval(offsetHours) * 3600)
        var parts = Calendar.current.dateComponents([.hour, .minute], from: base)
        parts.second = 0
        return Calendar.current.date(from: parts) ?? base
    }

    /// 停留时长只读展示：起止时间选完就自动算出来，不再让用户手选「30 分钟 / 1 小时」。
    private static func durationTitle(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 && m > 0 { return "\(h) 小时 \(m) 分钟" }
        if h > 0 { return "\(h) 小时" }
        if m > 0 { return "\(m) 分钟" }
        return "不足 1 分钟"
    }

    /// 补录没有"当前停留"这个锚点，用最近一条停留的位置当原点；一条记录都没有时退回北京。
    ///
    /// **id 与 arrival 都必须固定。** 旧实现 id 固定但 `arrival: Date()` 每次 body 求值都换一个值，
    /// `DataStore` 每次 @Published 都会让本页重新求值 → 选点页的 `stay` 跟着变 →
    /// 退场动画期间同样会驱动 `NearbyPlacesMapView` 重跑 `updateUIView`，与 `dismantleUIView` 抢同一张地图。
    private var anchorStay: Stay {
        let coord = store.stays.first?.coordinate
            ?? CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
        var anchor = Stay(arrival: AddVisitSheet.anchorArrival, coordinate: coord, sampleCount: 1)
        anchor.id = AddVisitSheet.anchorID
        return anchor
    }

    private static let anchorID = UUID(uuidString: "00000000-0000-0000-0000-00000000A11C") ?? UUID()
    private static let anchorArrival = Date(timeIntervalSince1970: 0)

    var body: some View {
        Group {
            if let picked {
                NavigationStack {
                    confirmStep(for: picked)
                }
            } else {
                StayChangePlaceSheet(
                    stay: anchorStay,
                    isPickingNewPlace: true,
                    // 「取消」必须由**补录弹窗自己的根视图**来 dismiss：
                    // 让嵌入的选点页直接 dismiss() 会与外层 `.sheet(item:)` 的 onDismiss
                    // 同时动作，退场动画卡在半途 → 残留 dimming view 吞掉全部触摸。
                    onCancel: {
                        Haptics.selection()
                        CrashBlackbox.shared.crumb("addVisit.cancel")
                        dismiss()
                    }
                ) { candidate in
                    Haptics.selection()
                    picked = candidate
                    nameText = candidate.name
                    categoryRaw = candidate.categoryRaw
                }
            }
        }
        .onAppear { CrashBlackbox.shared.crumb("addVisit.open") }
        .onDisappear { CrashBlackbox.shared.crumb("addVisit.closed") }
        .alert("补录没有保存", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("好", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func confirmStep(for candidate: PlaceCandidate) -> some View {
        Form {
            Section("地点") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(candidate.name)
                        .font(.headline)
                    if !candidate.subtitle.isEmpty {
                        Text(candidate.subtitle)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 2)

                TextField("名称（可改）", text: $nameText)

                categoryMenu
            }

            Section {
                // 开始 / 结束各占一行，日期与钟点在同一行内，省掉「选时长」这种反直觉的一步。
                HStack(spacing: 8) {
                    Text("开始")
                    Spacer(minLength: 4)
                    DatePicker("", selection: $startDay, in: ...Date(), displayedComponents: .date)
                        .labelsHidden()
                    DatePicker("", selection: $startTime, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
                HStack(spacing: 8) {
                    Text("结束")
                    Spacer(minLength: 4)
                    DatePicker("", selection: $endDay, in: ...Date(), displayedComponents: .date)
                        .labelsHidden()
                    DatePicker("", selection: $endTime, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
                HStack {
                    Text("停留时长")
                    Spacer()
                    Text(Self.durationTitle(resolved(for: candidate).duration))
                        .foregroundColor(.secondary)
                }
                if let issue = resolved(for: candidate).issue {
                    Text(issue)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            } header: {
                Text("信息")
            } footer: {
                Text("时间按目的地所在时区计算。手动补录的地点会点亮对应的省市县、国家和护照印章，不会触发旅程建议或到达提醒。")
            }

            Section {
                Button {
                    add(candidate)
                } label: {
                    HStack {
                        Spacer()
                        Label("添加到我的足迹", systemImage: "plus.circle.fill")
                            .font(.headline)
                        Spacer()
                    }
                }
                .disabled(resolved(for: candidate).issue != nil)
            }
        }
        .navigationTitle("添加到我的足迹")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("重选地点") {
                    Haptics.selection()
                    picked = nil
                }
            }
        }
    }

    private var categoryMenu: some View {
        Menu {
            ForEach(categoryPrefs.pinnedEntries) { entry in
                Button {
                    Haptics.selection()
                    categoryRaw = entry.kindRawValue ?? entry.id
                } label: {
                    HStack {
                        Label(entry.title, systemImage: entry.symbol)
                        if categoryRaw == (entry.kindRawValue ?? entry.id) {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            PlaceCategoryMoreMenu(currentRaw: categoryRaw) { selection in
                Haptics.selection()
                switch selection {
                case .kind(let rawValue):
                    categoryRaw = (rawValue == "none") ? nil : rawValue
                case .raw(let rawValue):
                    categoryRaw = rawValue
                }
            }
            Divider()
            Button {
                Haptics.selection()
                categoryRaw = nil
            } label: {
                HStack {
                    Label("无类型", systemImage: "minus.circle")
                    if categoryRaw == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }
        } label: {
            HStack {
                Label(
                    categoryRaw == nil ? "无类型" : PlaceCategory.displayTitle(forRawValue: categoryRaw),
                    systemImage: categoryRaw == nil ? "tag" : PlaceCategory.displaySymbol(forRawValue: categoryRaw)
                )
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(Color(.tertiaryLabel))
            }
        }
    }

    /// 优先沿用候选点附近已有停留记录的时间区，跨时区补录时不会把时间算歪。
    private func timeZone(near coordinate: CLLocationCoordinate2D) -> TimeZone? {
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let nearby = store.stays.first { stay in
            guard let id = stay.timeZoneID, !id.isEmpty else { return false }
            return CLLocation(latitude: stay.latitude, longitude: stay.longitude).distance(from: target) < 50_000
        }
        return nearby?.timeZoneID.flatMap { TimeZone(identifier: $0) } ?? .current
    }

    /// 把「日期 + 钟点」两个 DatePicker 的值合成绝对时间，并给出校验结论。
    /// 时长由起止时间自然得出，不再让用户手选。
    private func resolved(for candidate: PlaceCandidate) -> (start: Date, end: Date, duration: TimeInterval, issue: String?) {
        let zone = timeZone(near: candidate.coordinate)
        let cal = Calendar.current
        let sHM = cal.dateComponents([.hour, .minute], from: startTime)
        let eHM = cal.dateComponents([.hour, .minute], from: endTime)
        let start = ManualVisit.wallClock(day: startDay, hour: sHM.hour ?? 12, minute: sHM.minute ?? 0, in: zone)
        var end = ManualVisit.wallClock(day: endDay, hour: eHM.hour ?? 13, minute: eHM.minute ?? 0, in: zone)
        // 只选了钟点、日期没动时，结束钟点早于开始钟点就视为「跨到次日」
        if end <= start, cal.isDate(startDay, inSameDayAs: endDay) {
            end = end.addingTimeInterval(86_400)
        }
        let duration = max(0, end.timeIntervalSince(start))

        if duration < 60 {
            return (start, end, duration, "结束时间需要晚于开始时间。")
        }
        if end > Date() {
            return (start, end, duration, "不能补录未来的时间。")
        }
        if let clash = conflictingStay(start: start, end: end) {
            let name = clash.customName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? clash.street?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "已有到访记录"
            return (start, end, duration, "所选时段与「\(name)」冲突，请选择另一个时间段。")
        }
        return (start, end, duration, nil)
    }

    /// 与已有停留区间有实际重叠的记录（严格相交，边界相接不算冲突）。
    private func conflictingStay(start: Date, end: Date) -> Stay? {
        store.stays.first { stay in
            let s = stay.arrival
            let e = stay.departure ?? s.addingTimeInterval(60)
            return s < end && e > start
        }
    }

    private func add(_ candidate: PlaceCandidate) {
        let r = resolved(for: candidate)
        guard r.issue == nil else {
            Haptics.warning()
            return
        }
        let zone = timeZone(near: candidate.coordinate)

        guard let stay = ManualVisit.add(
            name: nameText,
            at: candidate.coordinate.onMap,
            timeZone: zone,
            arrival: r.start,
            duration: r.duration,
            categoryRaw: categoryRaw,
            street: candidate.street,
            in: store
        ) else {
            Haptics.warning()
            saveError = "写入数据库失败，这条补录没有保存。请检查设备存储空间后重试。"
            return
        }

        tagger.enqueue()
        Task {
            _ = await ChinaRegionsStore.shared.autoMatch(stays: [stay], includeDistricts: true)
        }
        Haptics.success()
        dismiss()
    }
}
