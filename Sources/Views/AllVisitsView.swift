import SwiftUI

/// Rond 风格的「到访记录」全量浏览页：
/// 一级按「年 → 月」分组统计，二级进入单月按「今天 / 昨天 / 前天 / 日期」分组展示，
/// 全程后台线程聚合 + LazyVStack 懒加载 + 搜索分页，保证数千上万条记录零卡顿。
struct AllVisitsView: View {
    @EnvironmentObject private var store: DataStore

    private struct MonthBucket: Identifiable, Hashable, Sendable {
        let year: Int
        let month: Int
        let count: Int
        var id: Int { year * 100 + month }
        var title: String { "\(year)年\(month)月" }
    }

    private struct YearBucket: Identifiable, Sendable {
        let year: Int
        let totalCount: Int
        let months: [MonthBucket]
        var id: Int { year }
    }

    @State private var yearBuckets: [YearBucket] = []
    @State private var isLoading = true
    @State private var searchText = ""
    @State private var searchResults: [Stay] = []
    @State private var searchTotalCount = 0
    @State private var searchLimit = 80
    @State private var isSearching = false
    @State private var selectedStay: Stay?

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var staysSignature: Int {
        var hasher = Hasher()
        hasher.combine(store.stays.count)
        if let first = store.stays.first {
            hasher.combine(first.id)
            hasher.combine(first.displayName)
            hasher.combine(first.arrival)
            hasher.combine(first.departure)
        }
        if let last = store.stays.last {
            hasher.combine(last.id)
            hasher.combine(last.displayName)
            hasher.combine(last.arrival)
            hasher.combine(last.departure)
        }
        return hasher.finalize()
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            mainContent
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("到访记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Text("共 \(Self.formatNumber(store.stays.count)) 条")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .task(id: staysSignature) {
            await rebuildYearBuckets()
        }
        .task(id: "\(trimmedQuery)|\(searchLimit)|\(staysSignature)") {
            await runSearch()
        }
        .onChange(of: searchText) { _ in
            searchLimit = 80
        }
        .sheet(item: $selectedStay) { stay in
            StayDetailSheet(stay: stay)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundColor(.secondary)
            TextField("按地点、城市或备注搜索", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var mainContent: some View {
        if !trimmedQuery.isEmpty {
            searchResultsContent
        } else if isLoading && yearBuckets.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在整理 \(store.stays.count) 条到访记录…")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if yearBuckets.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "mappin.slash")
                    .font(.system(size: 40))
                    .foregroundColor(.secondary.opacity(0.6))
                Text("还没有到访记录")
                    .font(.headline)
                Text("开启记录或导入足迹后，每一次停留都会按年月整理在这里。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            yearBucketsList
        }
    }

    private var yearBucketsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                ForEach(yearBuckets) { yearBucket in
                    yearSectionCard(yearBucket)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
    }

    private func yearSectionCard(_ yearBucket: YearBucket) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(String(yearBucket.year))年")
                    .font(.title3.bold())
                    .foregroundColor(.primary)
                Spacer()
                Text("\(Self.formatNumber(yearBucket.totalCount))×")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(yearBucket.months.enumerated()), id: \.element.id) { idx, m in
                    NavigationLink {
                        MonthVisitsView(year: m.year, month: m.month)
                    } label: {
                        HStack {
                            Text(m.title)
                                .font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                            Text("\(Self.formatNumber(m.count))")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < yearBucket.months.count - 1 {
                        Divider().padding(.leading, 16)
                    }
                }
            }
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }

    private func rebuildYearBuckets() async {
        let snapshot = store.stays
        let buckets = await Task.detached(priority: .userInitiated) { () -> [YearBucket] in
            let cal = Calendar.current
            var counts: [Int: [Int: Int]] = [:]
            for stay in snapshot {
                let comps = cal.dateComponents([.year, .month], from: stay.arrival)
                guard let y = comps.year, let m = comps.month else { continue }
                counts[y, default: [:]][m, default: 0] += 1
            }
            return counts.keys.sorted(by: >).map { y in
                let monthDict = counts[y] ?? [:]
                let months = monthDict.keys.sorted(by: >).map { m in
                    MonthBucket(year: y, month: m, count: monthDict[m] ?? 0)
                }
                let total = months.reduce(0) { $0 + $1.count }
                return YearBucket(year: y, totalCount: total, months: months)
            }
        }.value
        guard !Task.isCancelled else { return }
        yearBuckets = buckets
        isLoading = false
    }

    private func runSearch() async {
        let q = trimmedQuery
        guard !q.isEmpty else {
            searchResults = []
            searchTotalCount = 0
            isSearching = false
            return
        }
        isSearching = true
        try? await Task.sleep(nanoseconds: 180_000_000)
        guard !Task.isCancelled else { return }
        let snapshot = store.stays
        let limit = searchLimit
        let outcome = await Task.detached(priority: .userInitiated) { () -> ([Stay], Int) in
            let needle = q.lowercased()
            let matched = snapshot.filter { s in
                s.displayName.lowercased().contains(needle)
                    || (s.city?.lowercased().contains(needle) ?? false)
                    || (s.district?.lowercased().contains(needle) ?? false)
                    || (s.region?.lowercased().contains(needle) ?? false)
                    || (s.country?.lowercased().contains(needle) ?? false)
                    || (s.street?.lowercased().contains(needle) ?? false)
                    || (s.note?.lowercased().contains(needle) ?? false)
            }
            .sorted { $0.arrival > $1.arrival }
            return (Array(matched.prefix(limit)), matched.count)
        }.value
        guard !Task.isCancelled else { return }
        searchResults = outcome.0
        searchTotalCount = outcome.1
        isSearching = false
    }

    @ViewBuilder
    private var searchResultsContent: some View {
        if isSearching && searchResults.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在搜索…")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if searchResults.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.title2)
                    .foregroundColor(.secondary)
                Text("没有找到匹配的到访记录")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let dayGroups = VisitDayGrouping.group(stays: searchResults)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Text("找到 \(Self.formatNumber(searchTotalCount)) 条匹配记录")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)

                    ForEach(dayGroups) { group in
                        VisitDayCardSection(group: group) { stay in
                            Haptics.selection()
                            selectedStay = stay
                        }
                    }

                    if searchResults.count < searchTotalCount {
                        Button {
                            Haptics.selection()
                            searchLimit += 100
                        } label: {
                            Text("加载更多（已显示 \(searchResults.count)/\(searchTotalCount)）")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
        }
    }

    fileprivate static func formatNumber(_ n: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }
}

// MARK: - Level 2: Month Visits View (Grouped by Day, Rond-style)

private struct MonthVisitsView: View {
    @EnvironmentObject private var store: DataStore
    let year: Int
    let month: Int

    @State private var dayGroups: [VisitDayGroup] = []
    @State private var totalCount: Int = 0
    @State private var isLoading = true
    @State private var selectedStay: Stay?

    private var monthTitle: String { "\(year)年\(month)月" }

    private var storeSignature: Int {
        var hasher = Hasher()
        hasher.combine(store.stays.count)
        hasher.combine(year)
        hasher.combine(month)
        return hasher.finalize()
    }

    var body: some View {
        Group {
            if isLoading && dayGroups.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("加载中…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if dayGroups.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "calendar")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("本月没有到访记录")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(dayGroups) { group in
                            VisitDayCardSection(group: group) { stay in
                                Haptics.selection()
                                selectedStay = stay
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(monthTitle)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if totalCount > 0 {
                    Text("\(totalCount) 条")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
        }
        .task(id: storeSignature) {
            let snapshot = store.stays
            let y = year
            let m = month
            let result = await Task.detached(priority: .userInitiated) { () -> ([VisitDayGroup], Int) in
                let cal = Calendar.current
                let filtered = snapshot.filter { stay in
                    let comps = cal.dateComponents([.year, .month], from: stay.arrival)
                    return comps.year == y && comps.month == m
                }
                return (VisitDayGrouping.group(stays: filtered), filtered.count)
            }.value
            guard !Task.isCancelled else { return }
            dayGroups = result.0
            totalCount = result.1
            isLoading = false
        }
        .sheet(item: $selectedStay) { stay in
            StayDetailSheet(stay: stay)
        }
    }
}

// MARK: - Shared Day Grouping & Rond-style Row

private struct VisitDayGroup: Identifiable, Sendable {
    let dayStart: Date
    let title: String
    let stays: [Stay]
    var id: TimeInterval { dayStart.timeIntervalSince1970 }
}

private enum VisitDayGrouping {
    static func group(stays: [Stay]) -> [VisitDayGroup] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let grouped = Dictionary(grouping: stays) { cal.startOfDay(for: $0.arrival) }
        return grouped.keys.sorted(by: >).map { dayStart in
            let list = (grouped[dayStart] ?? []).sorted { $0.arrival > $1.arrival }
            let dayDiff = cal.dateComponents([.day], from: dayStart, to: todayStart).day ?? 999
            let title: String
            switch dayDiff {
            case 0: title = "今天"
            case 1: title = "昨天"
            case 2: title = "前天"
            default:
                let sameYear = cal.component(.year, from: dayStart) == cal.component(.year, from: todayStart)
                title = Formatters.string(dayStart, format: sameYear ? "M月d日 EEEE" : "yyyy年M月d日 EEEE")
            }
            return VisitDayGroup(dayStart: dayStart, title: title, stays: list)
        }
    }
}

private struct VisitDayCardSection: View {
    let group: VisitDayGroup
    let onTapStay: (Stay) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(group.title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(group.stays.enumerated()), id: \.element.id) { idx, stay in
                    Button {
                        onTapStay(stay)
                    } label: {
                        VisitRecordRow(stay: stay, dayStays: group.stays)
                    }
                    .buttonStyle(.plain)

                    if idx < group.stays.count - 1 {
                        Divider().padding(.leading, 58)
                    }
                }
            }
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }
}

private struct VisitRecordRow: View {
    let stay: Stay
    /// 当天全部停留：照片归属是「一天内所有停留 + 交通段」共同判定的，
    /// 只传自己会让这一页的徽章与时间线判出不同结果。
    let dayStays: [Stay]

    /// 相册里是否还找得到属于这条停留的照片。
    /// `stay.isFromPhotos` 是持久化字段，照片被删后它永远为真；这里以实际查到的结果为准，
    /// 否则徽章会一直挂在一条已经没有照片的停留上。
    @State private var hasPhotos = false
    @State private var photosLoaded = false

    /// 加载完成前先按有照片显示，避免徽章先消失再出现。
    private var showsPhotoBadge: Bool {
        guard stay.isFromPhotos else { return false }
        return photosLoaded ? hasPhotos : true
    }

    private var timeRangeText: String {
        let cal = Calendar.current
        let startStr = Formatters.string(stay.arrival, format: "M月d日 HH:mm")
        guard let dep = stay.departure else {
            return "\(startStr) – 现在"
        }
        if cal.isDate(stay.arrival, inSameDayAs: dep) {
            return "\(startStr) – \(Formatters.timeHM(dep))"
        }
        return "\(startStr) – \(Formatters.string(dep, format: "M月d日 HH:mm"))"
    }

    private var durationLabel: String {
        if stay.departure == nil {
            return "进行中"
        }
        let secs = max(60, stay.duration)
        let totalMins = Int(secs / 60)
        let hrs = totalMins / 60
        let mins = totalMins % 60
        if hrs > 0 {
            return mins > 0 ? "\(hrs)小时\(mins)分钟" : "\(hrs)小时"
        }
        return "\(totalMins)分钟"
    }

    var body: some View {
        HStack(spacing: 12) {
            PlaceIcon(
                category: stay.category,
                categoryRaw: stay.categoryRaw,
                isLandmark: stay.isLandmark,
                size: 32
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(stay.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if showsPhotoBadge {
                        Image(systemName: "photo.fill")
                            .font(.system(size: 9))
                            .foregroundColor(.pink)
                    }
                }
                Text(timeRangeText)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(durationLabel)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundColor(stay.departure == nil ? .accentColor : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    (stay.departure == nil ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill)),
                    in: Capsule()
                )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .task(id: "\(stay.id.uuidString)|\(StintPhotoFetcher.staysKey(dayStays))") {
            // 只有「曾经由照片导入」的停留才需要查：其余的 `isFromPhotos` 本来就是 false。
            guard stay.isFromPhotos else {
                photosLoaded = true
                return
            }
            // 只判「有没有」，不取缩略图：这一页是长列表，每行都取图会把 PhotoKit 队列打满。
            // 传当天全部停留（不传交通段）：这条路径只判「有没有」，不显示缩略图，
            // 交通段抢走照片的边界情况在这一页最多是徽章少显示一个，不值得为它把
            // 每天的轨迹几何签名都算一遍。
            let found = await StintPhotoFetcher.shared.stayHasPhotos(for: stay, among: dayStays)
            guard !Task.isCancelled else { return }
            hasPhotos = found
            photosLoaded = true
        }
    }
}
