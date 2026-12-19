import SwiftUI
import CoreLocation

/// Rond-inspired Places Management Page (accessible from 足迹 -> 地点):
/// - Clean focus on place management: Unlabeled summary + Filter pills + Search + Recent/All places list.
/// - Tapping any place opens `PlaceRuleEditorSheet` ("调整地点选项") directly.
struct PlacesManagementView: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared
    @State private var searchText = ""
    @State private var selectedFilter: Filter = .all
    @State private var items: [ManagedPlaceItem] = []
    @State private var isLoading = true
    @State private var editingItem: ManagedPlaceItem?
    @State private var showCategoryPrefs = false
    @State private var reloadTick = 0

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case labeled = "已标记"
        case unlabeled = "未标记"
        case active = "活跃"
        case inactive = "不活跃"
        var id: String { rawValue }
    }

    struct ManagedPlaceItem: Identifiable, Sendable {
        let id: String
        let name: String
        let categoryRaw: String?
        let isLandmark: Bool
        let isUserLabeled: Bool
        let visitCount: Int
        let latestDate: Date
        let latestStay: Stay
        let stayIDs: Set<UUID>
        let searchKeywords: String
        let noteKeywords: String
        let rule: PlaceRule?

        var category: PlaceCategory { PlaceCategory(rawValue: categoryRaw) }
        var hasExplicitCategory: Bool { categoryRaw != nil || isLandmark }
        var isActiveRule: Bool { rule?.isActive ?? false }
        var isInactiveRule: Bool {
            if let rule { return !rule.isActive }
            return false
        }
    }

    /// 已置顶的常用地点类型数量（与设置里的「常用地点类型」同一份配置）
    private var pinnedTypeCount: Int {
        categoryPrefs.pinnedEntries.count
    }

    private var activeRuleCount: Int {
        items.filter { $0.isActiveRule }.count
    }

    private var filteredItems: [ManagedPlaceItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            switch selectedFilter {
            case .all: break
            case .labeled: if !item.isUserLabeled { return false }
            case .unlabeled: if item.isUserLabeled { return false }
            case .active: if !item.isActiveRule { return false }
            case .inactive: if !item.isInactiveRule { return false }
            }
            if !q.isEmpty {
                let matchesName = item.name.localizedCaseInsensitiveContains(q)
                let matchesKeywords = PlaceMatch.searchableText(item.searchKeywords).localizedCaseInsensitiveContains(q)
                let matchesNotes = PlaceMatch.searchableText(item.noteKeywords).localizedCaseInsensitiveContains(q)
                let matchesCity = item.latestStay.city?.localizedCaseInsensitiveContains(q) ?? false
                let matchesStreet = item.latestStay.street?.localizedCaseInsensitiveContains(q) ?? false
                let matchesDistrict = item.latestStay.district?.localizedCaseInsensitiveContains(q) ?? false
                return matchesName || matchesKeywords || matchesNotes || matchesCity || matchesStreet || matchesDistrict
            }
            return true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryStrip
                filterBar
                placesListSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .allowsHitTesting(editingItem == nil)
        .background(Color(.systemGroupedBackground))
        .navigationTitle("地点")
        .navigationBarTitleDisplayMode(.large)
        .toolbar(.visible, for: .navigationBar)
        .searchable(text: $searchText, prompt: "搜索地点名称或街道")
        .navigationDestination(isPresented: $showCategoryPrefs) {
            PlaceCategoryPreferencesView()
        }
        .sheet(item: $editingItem, onDismiss: {
            editingItem = nil
            reloadTick += 1
        }) { item in
            // ⚠️ 必须把这一行自己的 `rule` 传进去：编辑器原先会用 `item.latestStay` 的坐标
            // 重新反查规则，两条规则半径重叠时就会打开**另一条**规则
            // （列表行显示「某某单位 35m · 活跃」，点进去却是「某某商务中心 150m · 已关闭」）。
            PlaceRuleEditorSheet(
                stay: item.latestStay,
                preMatchedStayIDs: item.stayIDs,
                explicitRuleID: item.rule?.id
            )
        }
        .task(id: "\(reloadTick)-\(store.placesRevision)") {
            let staysSnap = store.stays
            let rulesSnap = store.placeRules
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildPlaceItems(stays: staysSnap, rules: rulesSnap)
            }.value
            items = built
            isLoading = false
        }
    }

    // MARK: - Top Summary Strip (Unlabeled + Active Rules)

    private var summaryStrip: some View {
        HStack(spacing: 12) {
            // 左侧归口到「地点类型」管理：筛选胶囊里已有「未标记」，这里不再重复统计
            Button {
                guard editingItem == nil else { return }
                Haptics.selection()
                showCategoryPrefs = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(pinnedTypeCount)")
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.primary)
                        HStack(spacing: 3) {
                            Text("地点类型")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                    }
                    Spacer()
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.15))
                            .frame(width: 40, height: 40)
                        Image(systemName: "tag.fill")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.accentColor)
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

            Button {
                Haptics.selection()
                withAnimation(.easeInOut(duration: 0.18)) {
                    selectedFilter = (selectedFilter == .active) ? .all : .active
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(activeRuleCount)")
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.primary)
                        HStack(spacing: 3) {
                            Text("活跃地点")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                    }
                    Spacer()
                    ZStack {
                        Circle()
                            .fill(Color.green.opacity(0.15))
                            .frame(width: 40, height: 40)
                        Image(systemName: "scope")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.green)
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(selectedFilter == .active ? Color.accentColor : Color.clear, lineWidth: 1.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    // MARK: - Filter Pills

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Filter.allCases) { f in
                    let isSel = selectedFilter == f
                    Button {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            selectedFilter = f
                        }
                    } label: {
                        Text(f.rawValue)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(isSel ? .white : .primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(isSel ? Color.accentColor : Color(.secondarySystemGroupedBackground), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
        .zIndex(1)
    }

    // MARK: - Places List (Rond "最近项目" Style)

    private var placesListSection: some View {
        let shown = filteredItems
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(selectedFilter == .all ? "最近项目" : selectedFilter.rawValue)
                    .font(.title3.bold())
                Spacer()
                Text("\(shown.count) 个")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 4)

            if isLoading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在整理历史地点…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else if shown.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "mappin.slash")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("没有符合条件的地点")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !q.isEmpty && selectedFilter != .all {
                        Button("在「全部」中搜索") {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.18)) {
                                selectedFilter = .all
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { idx, item in
                        Button {
                            guard editingItem == nil, !showCategoryPrefs else { return }
                            Haptics.selection()
                            editingItem = item
                        } label: {
                            placeRow(item)
                        }
                        .buttonStyle(.plain)

                        if idx < shown.count - 1 {
                            Divider().padding(.leading, 16)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    private func placeRow(_ item: ManagedPlaceItem) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if !item.hasExplicitCategory {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                    }
                    Text(item.name)
                        .font(.headline)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if item.isInactiveRule {
                        Text("不活跃")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    } else if let rule = item.rule, rule.isActive {
                        Text("\(Int(rule.radius))m")
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundColor(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                    }
                }

                if let hint = matchedSearchHint(for: item, query: searchText) {
                    Text("\(hint.label)：\(hint.value)")
                        .font(.caption)
                        .foregroundColor(hint.isNote ? .orange : .accentColor)
                        .lineLimit(1)
                }

                Text("最近活跃：\(Self.relativeActiveText(item.latestDate)) · \(item.visitCount) 次到访")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            ZStack {
                if item.hasExplicitCategory {
                    let tint = item.isLandmark ? PlaceCategory.displayTint(forRawValue: "sight") : PlaceCategory.displayTint(forRawValue: item.categoryRaw)
                    Circle()
                        .fill(tint.opacity(0.16))
                        .frame(width: 36, height: 36)
                    Image(systemName: item.isLandmark ? "star.fill" : PlaceCategory.displaySymbol(forRawValue: item.categoryRaw))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(tint)
                } else {
                    Circle()
                        .fill(Color(.tertiarySystemFill))
                        .frame(width: 36, height: 36)
                    Image(systemName: "questionmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.secondary)
                }
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func matchedSearchHint(for item: ManagedPlaceItem, query: String) -> (label: String, value: String, isNote: Bool)? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !item.name.localizedCaseInsensitiveContains(q) else { return nil }
        for line in item.searchKeywords.split(separator: "\n") {
            let s = String(line)
            if s != item.name && s.localizedCaseInsensitiveContains(q) {
                return ("原名/关联", s, false)
            }
        }
        for extra in [item.latestStay.city, item.latestStay.district, item.latestStay.street] {
            if let extra, !extra.isEmpty, extra != item.name, extra.localizedCaseInsensitiveContains(q) {
                return ("原名/关联", extra, false)
            }
        }
        for line in item.noteKeywords.split(separator: "\u{2028}") {
            let s = String(line)
            if s.localizedCaseInsensitiveContains(q) {
                return ("备注", s, true)
            }
        }
        return nil
    }

    // MARK: - Fast Off-Main-Thread Clustering

    private nonisolated static func fastMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let rad = Double.pi / 180.0
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat * 0.5)
        let b = sin(dLon * 0.5)
        let h = a * a + cos(lat1 * rad) * cos(lat2 * rad) * b * b
        return 12_742_000.0 * asin(min(1.0, sqrt(h)))
    }

    private nonisolated static func buildPlaceItems(stays: [Stay], rules: [PlaceRule]) -> [ManagedPlaceItem] {
        struct Bucket {
            var id: String
            var name: String
            var lat: Double
            var lon: Double
            var categoryRaw: String?
            var isLandmark: Bool
            var isUserLabeled: Bool
            var visitCount: Int
            var latestStay: Stay
            var stayIDs: Set<UUID>
            var keywords: Set<String>
            var noteKeywords: Set<String>
            var rule: PlaceRule?
        }

        var buckets: [Bucket] = []

        // 1. Seed with all saved PlaceRules first
        for rule in rules {
            // ⚠️ 必须优先同名：原实现只看 `d <= rule.radius`，任何落进半径的**异名**停留都会被装进这条规则的桶，
            // 于是 `latestStay` 指向另一个地点，点这条规则打开的却是那个地点。
            // 先按同名 + 半径取。
            let sameNameMatching = stays.filter {
                let d = fastMeters(lat1: rule.latitude, lon1: rule.longitude, lat2: $0.latitude, lon2: $0.longitude)
                return d <= max(rule.radius, PlaceMatch.displaySameNameRadius) && PlaceMatch.sameName(stay: $0, ruleName: rule.name)
            }
            // 没有同名停留时才退回纯距离，且**只收还没有地点身份的停留**。
            //
            // ⚠️ 原实现这一支不校验名称，于是「某某场馆」（离 150m 的「某某商务中心」只有 80m）
            // 被整个装进某某商务中心的桶：地点页里邻居只显示一条，某某场馆却凭空消失，
            // 而在邻居里编辑任何东西都会连带改到某某场馆。半径重叠是常态 ——
            // 一个大圈本来就会盖住旁边一整片别的地点。
            //
            // 已经**有名字**的停留（用户手动命名过、或识别出了 POI）不属于这条规则，
            // 让它自己成一条记录。规则如果是手工建的、还没产生过任何停留，桶里就只剩规则自己，
            // 这与「地点页显示一条某某商务中心」一致。
            let unnamedMatching = stays.filter {
                let d = fastMeters(lat1: rule.latitude, lon1: rule.longitude, lat2: $0.latitude, lon2: $0.longitude)
                return d <= rule.radius && PlaceMatch.displayName(of: $0) == nil
            }
            let matching = sameNameMatching.isEmpty
                ? unnamedMatching
                : sameNameMatching
            let latest = matching.max(by: { $0.arrival < $1.arrival }) ?? Stay(
                arrival: Date.distantPast,
                departure: Date.distantPast,
                coordinate: rule.coordinate
            )
            var displayStay = latest
            if displayStay.customName == nil { displayStay.customName = rule.name }
            if displayStay.categoryRaw == nil { displayStay.categoryRaw = rule.categoryRaw }
            var kwSet: Set<String> = [rule.name]
            var noteSet: Set<String> = []
            for s in matching {
                for kw in [s.displayName, s.placeName, s.customName, s.street, s.district, s.city] {
                    if let kw, !kw.isEmpty { kwSet.insert(kw) }
                }
                if let note = s.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    noteSet.insert(note)
                }
            }
            buckets.append(Bucket(
                id: "rule_\(rule.id.uuidString)",
                name: rule.name,
                lat: rule.latitude,
                lon: rule.longitude,
                categoryRaw: rule.categoryRaw ?? latest.categoryRaw,
                isLandmark: rule.categoryRaw == "sight" || latest.isLandmark,
                isUserLabeled: true,
                visitCount: max(matching.count, 1),
                latestStay: displayStay,
                stayIDs: Set(matching.map(\.id)),
                keywords: kwSet,
                noteKeywords: noteSet,
                rule: rule
            ))
        }

        // 2. Group remaining stays (newest first) into place buckets
        let sortedStays = stays.sorted { $0.arrival > $1.arrival }
        for stay in sortedStays {
            let name = stay.displayName
            guard name != "未知地点" else { continue }
            // Skip stays already covered by a PlaceRule bucket
            if buckets.contains(where: { b in
                guard let rule = b.rule else { return false }
                let d = fastMeters(lat1: rule.latitude, lon1: rule.longitude, lat2: stay.latitude, lon2: stay.longitude)
                // 与上面建桶同一口径：只有**无名**停留才按纯距离算「已被规则覆盖」，
                // 已命名的异名停留必须自己成一条 —— 否则「某某场馆」会在这里被
                // 当成已被「某某商务中心」覆盖而跳过，地点页里就再也找不到它。
                if PlaceMatch.sameName(stay: stay, ruleName: rule.name) {
                    return d <= max(rule.radius, PlaceMatch.displaySameNameRadius)
                }
                return d <= rule.radius && PlaceMatch.displayName(of: stay) == nil
            }) {
                continue
            }

            if let idx = buckets.firstIndex(where: { b in
                b.rule == nil &&
                b.name == name &&
                abs(b.lat - stay.latitude) < 0.002 &&
                abs(b.lon - stay.longitude) < 0.002 &&
                fastMeters(lat1: b.lat, lon1: b.lon, lat2: stay.latitude, lon2: stay.longitude) <= 140
            }) {
                buckets[idx].visitCount += 1
                buckets[idx].stayIDs.insert(stay.id)
                for kw in [stay.displayName, stay.placeName, stay.customName, stay.street, stay.district, stay.city] {
                    if let kw, !kw.isEmpty { buckets[idx].keywords.insert(kw) }
                }
                if let note = stay.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    buckets[idx].noteKeywords.insert(note)
                }
                if buckets[idx].categoryRaw == nil, let cat = stay.categoryRaw {
                    buckets[idx].categoryRaw = cat
                }
                if stay.isLandmark { buckets[idx].isLandmark = true }
                if stay.isManuallyLabeled { buckets[idx].isUserLabeled = true }
            } else {
                var kwSet: Set<String> = []
                for kw in [name, stay.placeName, stay.customName, stay.street, stay.district, stay.city] {
                    if let kw, !kw.isEmpty { kwSet.insert(kw) }
                }
                var noteSet: Set<String> = []
                if let note = stay.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    noteSet.insert(note)
                }
                buckets.append(Bucket(
                    id: "stay_\(stay.id.uuidString)",
                    name: name,
                    lat: stay.latitude,
                    lon: stay.longitude,
                    categoryRaw: stay.categoryRaw,
                    isLandmark: stay.isLandmark,
                    isUserLabeled: stay.isManuallyLabeled,
                    visitCount: 1,
                    latestStay: stay,
                    stayIDs: [stay.id],
                    keywords: kwSet,
                    noteKeywords: noteSet,
                    rule: nil
                ))
            }
        }

        return buckets
            .sorted { $0.latestStay.arrival > $1.latestStay.arrival }
            .map { b in
                ManagedPlaceItem(
                    id: b.id,
                    name: b.name,
                    categoryRaw: b.categoryRaw,
                    isLandmark: b.isLandmark,
                    isUserLabeled: b.isUserLabeled,
                    visitCount: b.visitCount,
                    latestDate: b.latestStay.arrival,
                    latestStay: b.latestStay,
                    stayIDs: b.stayIDs,
                    searchKeywords: b.keywords.joined(separator: "\n"),
                    noteKeywords: b.noteKeywords.joined(separator: "\u{2028}"),
                    rule: b.rule
                )
            }
    }

    private static func relativeActiveText(_ date: Date) -> String {
        if date == .distantPast { return "暂无记录" }
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "今天 \(Formatters.timeHM(date))"
        } else if cal.isDateInYesterday(date) {
            return "昨天 \(Formatters.timeHM(date))"
        } else if let twoDaysAgo = cal.date(byAdding: .day, value: -2, to: Date()),
                  cal.isDate(date, inSameDayAs: twoDaysAgo) {
            return "前天"
        }
        let fmt = cal.component(.year, from: date) == cal.component(.year, from: Date()) ? "M月d日" : "yyyy年M月d日"
        return Formatters.string(date, format: fmt)
    }
}
