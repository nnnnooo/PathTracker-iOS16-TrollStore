import SwiftUI
import MapKit
import CoreLocation
import Photos
import CryptoKit

// MARK: - 性能打点（仅 DEBUG 写入诊断日志，正式版编译为空）

/// 限制全局同时进行的缩略图请求数。
/// 时间线一屏十几个卡片各发一批 `PHImageManager` 请求时，PhotoKit 会被打爆，
/// 实测「取图 8257ms(2张)」—— 2 张图等 8 秒就是在排队。排队反而更快出图。
actor PhotoThumbGate {
    static let shared = PhotoThumbGate()
    private let limit = 6
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        // 有等待者就直接把名额让给它（running 不变），否则归还名额
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else if running > 0 {
            running -= 1
        }
    }
}

/// 业务代码（照片/地图加载等）打点耗时用。
/// DEBUG 下写入「性能与卡顿诊断日志」，可在设置里一键复制出来排查变慢；
/// 正式版整段被 `#if DEBUG` 剔除，零开销。
func wtPerfLog(_ kind: String, _ detail: String) {
    #if DEBUG
    Task { @MainActor in
        DebugPerfMonitor.shared.logTiming(kind, detail)
    }
    #endif
}

/// 耗时打点（DEBUG）：仅当耗时 ≥ thresholdMs，且距上次同类打点 ≥ minInterval 秒时才写入日志，
/// 避免后台定位 / 相册扫描这类高频回调把日志刷屏。正式版整段被 `#if DEBUG` 剔除，零开销。
func wtPerfTiming(_ kind: String, _ ms: Double, _ detail: String, thresholdMs: Double = 200, minInterval: TimeInterval = 3) {
    #if DEBUG
    guard ms >= thresholdMs else { return }
    Task { @MainActor in
        DebugPerfMonitor.shared.logTimingThrottled(kind, String(format: "%.0fms · %@", ms, detail), minInterval: minInterval)
    }
    #endif
}

// MARK: - City Stint Model (Consecutive Visits to One City)

struct CityStint: Identifiable, Hashable, Sendable {
    let id: String
    let city: String
    let start: Date
    let end: Date
    let days: Int
    let stayCount: Int
    let latitude: Double
    let longitude: Double

    static func == (lhs: CityStint, rhs: CityStint) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var isSingleDay: Bool { days <= 1 }

    var dateRangeText: String {
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        if cal.isDate(start, inSameDayAs: end) {
            f.dateFormat = "yyyy年M月d日 EEE"
            return f.string(from: start)
        }
        f.dateFormat = "yyyy年M月d日"
        let s1 = f.string(from: start)
        if cal.isDate(start, equalTo: end, toGranularity: .month) {
            let d2 = cal.component(.day, from: end)
            return "\(s1)–\(d2)日"
        } else if cal.isDate(start, equalTo: end, toGranularity: .year) {
            f.dateFormat = "M月d日"
            return "\(s1)–\(f.string(from: end))"
        } else {
            return "\(s1)–\(f.string(from: end))"
        }
    }

    private static func isProvinceOnlyName(_ name: String) -> Bool {
        name.hasSuffix("省") || name.hasSuffix("自治区") || name == "未知地点"
    }

    static func group(_ stays: [Stay]) -> [CityStint] {
        let cal = Calendar.current
        let sorted = stays.sorted { $0.arrival < $1.arrival }
        guard !sorted.isEmpty else { return [] }

        // Pass 1: O(N) bounded time-window lookup for province-only / missing city names (within 36h & 80km)
        var resolvedNames: [String] = sorted.map { $0.city?.nilIfEmpty ?? $0.displayName }
        let maxWindow: TimeInterval = 36 * 3600
        for i in sorted.indices where isProvinceOnlyName(resolvedNames[i]) {
            let cur = sorted[i]
            var bestName: String?
            var bestTimeDiff = TimeInterval.greatestFiniteMagnitude
            var j = i - 1
            while j >= 0 {
                let dt = cur.arrival.timeIntervalSince(sorted[j].arrival)
                if dt > maxWindow { break }
                if !isProvinceOnlyName(resolvedNames[j]), dt < bestTimeDiff,
                   cur.location.distance(from: sorted[j].location) < 80_000 {
                    bestTimeDiff = dt
                    bestName = resolvedNames[j]
                }
                j -= 1
            }
            j = i + 1
            while j < sorted.count {
                let dt = sorted[j].arrival.timeIntervalSince(cur.arrival)
                if dt > maxWindow { break }
                if !isProvinceOnlyName(resolvedNames[j]), dt < bestTimeDiff,
                   cur.location.distance(from: sorted[j].location) < 80_000 {
                    bestTimeDiff = dt
                    bestName = resolvedNames[j]
                }
                j += 1
            }
            if let bestName {
                resolvedNames[i] = bestName
            }
        }

        // Pass 2: Strictly O(N) in-place aggregation (zero array CoW duplication for multi-thousand home-city stays)
        struct Bucket {
            let city: String
            let start: Date
            var end: Date
            var lastDay: Date
            var days: Set<Date>
            var count: Int
            var latSum: Double
            var lonSum: Double
        }

        var buckets: [Bucket] = []
        buckets.reserveCapacity(64)
        for (idx, stay) in sorted.enumerated() {
            let city = resolvedNames[idx]
            let stayStartDay = cal.startOfDay(for: stay.arrival)
            let stayEnd = max(stay.departure ?? stay.arrival, stay.arrival)
            let stayEndDay = cal.startOfDay(for: stayEnd)
            if !buckets.isEmpty {
                let lastIdx = buckets.count - 1
                if buckets[lastIdx].city == city {
                    let gapDays = cal.dateComponents([.day], from: buckets[lastIdx].lastDay, to: stayStartDay).day ?? 0
                    if gapDays <= 1 {
                        if stayEnd > buckets[lastIdx].end { buckets[lastIdx].end = stayEnd }
                        if stayEndDay > buckets[lastIdx].lastDay { buckets[lastIdx].lastDay = stayEndDay }
                        buckets[lastIdx].days.insert(stayStartDay)
                        buckets[lastIdx].count += 1
                        buckets[lastIdx].latSum += stay.latitude
                        buckets[lastIdx].lonSum += stay.longitude
                        continue
                    }
                }
            }
            buckets.append(Bucket(
                city: city,
                start: stay.arrival,
                end: stayEnd,
                lastDay: stayEndDay,
                days: [stayStartDay],
                count: 1,
                latSum: stay.latitude,
                lonSum: stay.longitude
            ))
        }

        return buckets.enumerated().map { idx, b in
            CityStint(
                id: "\(idx)-\(b.city)-\(Int(b.start.timeIntervalSince1970))-\(b.count)",
                city: b.city,
                start: b.start,
                end: b.end,
                days: max(1, b.days.count),
                stayCount: b.count,
                latitude: b.latSum / Double(b.count),
                longitude: b.lonSum / Double(b.count)
            )
        }
        .sorted { $0.start > $1.start }
    }
}

struct CityGlowSpot: Identifiable, Sendable {
    let id: String
    let name: String
    let days: Int
    let coordinate: CLLocationCoordinate2D
}

// MARK: - Async Precomputed Detail Payloads (Zero Main-Thread Blocking on Push)

private struct CountryDetailPayload: Sendable {
    let totalDays: Int
    let citySpots: [CityGlowSpot]
    let daysByCity: [String: Int]
    let firstDate: Date?
    let lastDate: Date?
    let borderStamps: [PassportStamp]
    let cityStamps: [PassportStamp]
    let countryLandmarks: [Stay]
    let stints: [CityStint]
}

private struct ProvinceDetailPayload: Sendable {
    let totalDays: Int
    let totalPlaces: Int
    let citySpots: [CityGlowSpot]
    let firstDate: Date?
    let stints: [CityStint]
}

// MARK: - 1:1 Upstream Country Detail View

struct CountryDetailView: View {
    let countryCode: String
    let fallbackName: String?

    @EnvironmentObject private var store: DataStore
    @State private var payload: CountryDetailPayload?
    @State private var visibleCityStampCount = 9

    init(countryCode: String, fallbackName: String? = nil) {
        self.countryCode = countryCode
        self.fallbackName = fallbackName
    }

    private var countryName: String {
        CountryText.localizedName(code: countryCode, fallback: fallbackName)
    }

    var body: some View {
        Group {
            if let data = payload {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        CityGlowMKMapView(
                            spots: data.citySpots,
                            countryCode: countryCode
                        )
                        .frame(height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                        )

                        MetricGrid2x2 {
                            MetricTile(title: "停留天数", value: "\(data.totalDays)", symbol: "calendar", tint: .teal)
                        } topRight: {
                            MetricTile(title: "城市", value: "\(data.citySpots.count)", symbol: "building.2.fill", tint: .indigo)
                        } bottomLeft: {
                            MetricTile(
                                title: "首次到访",
                                value: data.firstDate.map(Self.zhDate) ?? "—",
                                symbol: "airplane.arrival",
                                tint: .blue
                            )
                        } bottomRight: {
                            MetricTile(
                                title: "最近一次",
                                value: data.lastDate.map(Self.zhDate) ?? "—",
                                symbol: "clock.fill",
                                tint: .orange
                            )
                        }

                        if !data.borderStamps.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                SectionHeader(title: "出入境章", trailing: "\(data.borderStamps.count) 枚")
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 14) {
                                        ForEach(data.borderStamps) { stamp in
                                            StampArtView(stamp: stamp)
                                                .frame(width: 120, height: 100)
                                                .rotationEffect(.degrees(stamp.tilt * 0.5))
                                        }
                                    }
                                    .padding(16)
                                }
                                .background(StampPaperView(style: .book))
                                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            }
                        }

                        if !data.cityStamps.isEmpty {
                            cityStampsSection(data: data)
                        }

                        if !data.countryLandmarks.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                SectionHeader(title: "去过的景点", trailing: "\(data.countryLandmarks.count)")
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12) {
                                        ForEach(data.countryLandmarks.prefix(15)) { stay in
                                            NavigationLink {
                                                DayDetailPage(date: stay.arrival)
                                            } label: {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    PlaceIcon(category: stay.category, categoryRaw: stay.categoryRaw, isLandmark: true, size: 30)
                                                    Text(stay.displayName)
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundColor(.primary)
                                                        .lineLimit(1)
                                                    Text(stay.city ?? Self.zhDate(stay.arrival))
                                                        .font(.caption)
                                                        .foregroundColor(.secondary)
                                                        .lineLimit(1)
                                                }
                                                .padding(14)
                                                .frame(width: 142, alignment: .leading)
                                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }

                        if !data.stints.isEmpty {
                            StintsByYearSection(stints: data.stints)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载\(countryName)足迹…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("\(CountryText.flag(for: countryCode)) \(countryName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        #if DEBUG
        .debugPerfTrackPage("国家:\(countryName)")
        #endif
        .task(id: "\(countryCode)-\(store.placesRevision)") {
            let staysSnap = store.stays
            let code = countryCode
            let computed = await Task.detached(priority: .userInitiated) { () -> CountryDetailPayload in
                let cal = Calendar.current
                let mine = staysSnap.filter { $0.countryCode == code }
                let totalDays = Set(mine.map { cal.startOfDay(for: $0.arrival) }).count
                let byCity = Dictionary(grouping: mine.filter { ($0.city?.isEmpty == false) }) { $0.city! }
                let spots: [CityGlowSpot] = byCity.map { city, list in
                    let d = max(1, Set(list.map { cal.startOfDay(for: $0.arrival) }).count)
                    let lat = list.map(\.latitude).reduce(0, +) / Double(list.count)
                    let lon = list.map(\.longitude).reduce(0, +) / Double(list.count)
                    return CityGlowSpot(id: city, name: city, days: d, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon).onMap)
                }.sorted { $0.days > $1.days }

                let daysByCity = Dictionary(uniqueKeysWithValues: spots.map { ($0.name, $0.days) })
                // Lightweight PassportEngine build without chunks (instant)
                let p = PassportEngine.build(stays: staysSnap, chunks: [])
                let borderStamps = p.passportStamps.filter { $0.countryCode == code }
                let cityStamps = p.cityStamps
                    .filter { $0.countryCode == code }
                    .sorted { (daysByCity[$0.city ?? ""] ?? 0) > (daysByCity[$1.city ?? ""] ?? 0) }

                var seenLandmarks = Set<String>()
                let landmarks = mine.filter(\.isLandmark).filter { seenLandmarks.insert($0.displayName).inserted }
                let stints = CityStint.group(mine)

                return CountryDetailPayload(
                    totalDays: totalDays,
                    citySpots: spots,
                    daysByCity: daysByCity,
                    firstDate: mine.map(\.arrival).min(),
                    lastDate: mine.map { $0.departure ?? $0.arrival }.max(),
                    borderStamps: borderStamps,
                    cityStamps: cityStamps,
                    countryLandmarks: landmarks,
                    stints: stints
                )
            }.value
            guard !Task.isCancelled else { return }
            payload = computed
        }
    }

    @ViewBuilder
    private func cityStampsSection(data: CountryDetailPayload) -> some View {
        let daysByCity = data.daysByCity
        let displayed = Array(data.cityStamps.prefix(visibleCityStampCount))
        let rows = stride(from: 0, to: displayed.count, by: 3).map { idx in
            Array(displayed[idx..<min(idx + 3, displayed.count)])
        }
        let remaining = max(0, data.cityStamps.count - visibleCityStampCount)

        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "城市", trailing: "\(data.cityStamps.count) 枚城市章")
            VStack(spacing: 14) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(row) { stamp in
                            let cityName = stamp.city ?? ""
                            let d = daysByCity[cityName] ?? 1
                            NavigationLink {
                                CityAllVisitsView(city: cityName, countryCode: countryCode)
                            } label: {
                                VStack(spacing: 6) {
                                    StampArtView(stamp: stamp)
                                        .frame(height: 92)
                                        .rotationEffect(.degrees(stamp.tilt * 0.5))
                                    Text(CityStampStyle.displayName(stamp))
                                        .font(.footnote.weight(.semibold))
                                        .foregroundColor(StampPaperView.adaptiveInk)
                                        .lineLimit(1)
                                    Text("\(d) 天")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(StampPaperView.adaptiveSecondaryInk)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                        }
                        if row.count < 3 {
                            ForEach(0..<(3 - row.count), id: \.self) { _ in
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }

                if data.cityStamps.count > 9 {
                    HStack(spacing: 10) {
                        if remaining > 0 {
                            Button {
                                Haptics.selection()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    visibleCityStampCount += 18
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("展开更多城市章（剩余 \(remaining) 枚）")
                                        .font(.footnote.weight(.semibold))
                                    Image(systemName: "chevron.down")
                                        .font(.caption2.weight(.bold))
                                }
                                .foregroundColor(StampPaperView.adaptiveInk)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        if visibleCityStampCount > 9 {
                            Button {
                                Haptics.selection()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    visibleCityStampCount = 9
                                }
                            } label: {
                                Text("收起")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(StampPaperView.adaptiveInk)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.vertical, 16)
            .padding(.horizontal, 10)
            .background(StampPaperView(style: .book))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    private static func zhDate(_ date: Date) -> String {
        Formatters.string(date, format: "yyyy年M月d日")
    }
}

// MARK: - 1:1 Upstream Province Detail View

struct ProvinceDetailView: View {
    let province: ChinaProvince

    @EnvironmentObject private var store: DataStore
    @State private var payload: ProvinceDetailPayload?

    var body: some View {
        Group {
            if let data = payload {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        CityGlowMKMapView(spots: data.citySpots, countryCode: nil)
                            .frame(height: 300)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 28, style: .continuous)
                                    .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                            )

                        MetricGrid2x2 {
                            MetricTile(title: "停留天数", value: "\(data.totalDays)", symbol: "calendar", tint: .teal)
                        } topRight: {
                            MetricTile(title: "城市", value: "\(data.citySpots.count)", symbol: "building.2.fill", tint: .indigo)
                        } bottomLeft: {
                            MetricTile(
                                title: "首次到访",
                                value: data.firstDate.map(Self.zhDate) ?? "—",
                                symbol: "airplane.arrival",
                                tint: .blue
                            )
                        } bottomRight: {
                            MetricTile(title: "到访地点", value: "\(data.totalPlaces)", symbol: "mappin.and.ellipse", tint: .pink)
                        }

                        if !data.stints.isEmpty {
                            StintsByYearSection(stints: data.stints)
                        } else {
                            WaytraceCard {
                                Text("暂无该省份的详细停留记录")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载\(province.name)足迹…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(province.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        #if DEBUG
        .debugPerfTrackPage("省份:\(province.name)")
        #endif
        .task(id: "\(province.id)-\(store.placesRevision)") {
            let staysSnap = store.stays
            let targetID = province.id
            let computed = await Task.detached(priority: .userInitiated) { () -> ProvinceDetailPayload in
                let cal = Calendar.current
                let mine = staysSnap.filter {
                    ChinaProvince.containing(countryCode: $0.countryCode, region: $0.region, city: $0.city)?.id == targetID
                }
                let totalDays = Set(mine.map { cal.startOfDay(for: $0.arrival) }).count
                let byCity = Dictionary(grouping: mine.filter {
                    if let c = $0.city, !c.isEmpty, !c.hasSuffix("省"), !c.hasSuffix("自治区") { return true }
                    return false
                }) { $0.city! }

                let spots: [CityGlowSpot] = byCity.map { city, list in
                    let d = max(1, Set(list.map { cal.startOfDay(for: $0.arrival) }).count)
                    let lat = list.map(\.latitude).reduce(0, +) / Double(list.count)
                    let lon = list.map(\.longitude).reduce(0, +) / Double(list.count)
                    return CityGlowSpot(id: city, name: city, days: d, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon).onMap)
                }.sorted { $0.days > $1.days }

                let stints = CityStint.group(mine)
                return ProvinceDetailPayload(
                    totalDays: totalDays,
                    totalPlaces: mine.count,
                    citySpots: spots,
                    firstDate: mine.map(\.arrival).min(),
                    stints: stints
                )
            }.value
            guard !Task.isCancelled else { return }
            payload = computed
        }
    }

    private static func zhDate(_ date: Date) -> String {
        Formatters.string(date, format: "yyyy年M月d日")
    }
}

// MARK: - City All Visits View (Tapped from City Stamp)

struct CityAllVisitsView: View {
    let city: String
    let countryCode: String?
    let initialStays: [Stay]?

    @EnvironmentObject private var store: DataStore
    @State private var resolvedStays: [Stay] = []
    @State private var stints: [CityStint] = []
    @State private var totalDays: Int = 0
    @State private var firstDate: Date?
    @State private var loaded = false

    init(city: String, countryCode: String?, stays: [Stay]? = nil) {
        self.city = city
        self.countryCode = countryCode
        self.initialStays = stays
    }

    var body: some View {
        Group {
            if loaded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        DayRouteMapView(chunks: [], pendingPoints: [], stays: Array(resolvedStays.prefix(150)), currentLocation: nil)
                            .frame(height: 260)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))

                        MetricGrid2x2 {
                            MetricTile(title: "停留天数", value: "\(totalDays)", symbol: "calendar", tint: .teal)
                        } topRight: {
                            MetricTile(title: "到访次数", value: "\(stints.count)", symbol: "arrow.triangle.swap", tint: .indigo)
                        } bottomLeft: {
                            MetricTile(
                                title: "首次到访",
                                value: firstDate.map(Self.zhDate) ?? "—",
                                symbol: "airplane.arrival",
                                tint: .blue
                            )
                        } bottomRight: {
                            MetricTile(title: "到访地点", value: "\(resolvedStays.count)", symbol: "mappin.and.ellipse", tint: .pink)
                        }

                        if !stints.isEmpty {
                            StintsByYearSection(stints: stints)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            } else {
                ProgressView("正在加载\(city)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(city)
        .navigationBarTitleDisplayMode(.large)
        .toolbar(.visible, for: .navigationBar)
        #if DEBUG
        .debugPerfTrackPage("城市:\(city)")
        #endif
        .task(id: "\(city)-\(store.placesRevision)") {
            let passed = initialStays
            let allStays = store.stays
            let targetCity = city
            let targetCode = countryCode
            let computed = await Task.detached(priority: .userInitiated) { () -> ([Stay], [CityStint], Int, Date?) in
                let snap = passed ?? allStays.filter { s in
                    s.city == targetCity && (targetCode == nil || s.countryCode == targetCode)
                }
                let cal = Calendar.current
                let days = Set(snap.map { cal.startOfDay(for: $0.arrival) }).count
                return (snap, CityStint.group(snap), days, snap.map(\.arrival).min())
            }.value
            resolvedStays = computed.0
            stints = computed.1
            totalDays = computed.2
            firstDate = computed.3
            loaded = true
        }
    }

    private static func zhDate(_ date: Date) -> String {
        Formatters.string(date, format: "yyyy年M月d日")
    }
}

// MARK: - 1:1 Upstream StintsByYear Section (Year Chips + 12-Month Bar Strip + Monthly Rows)

struct StintsByYearSection: View {
    let stints: [CityStint]
    private let stintsByYear: [Int: [CityStint]]
    private let years: [(year: Int, count: Int)]

    @State private var selectedYear: Int
    @State private var selectedMonth: Int? = nil
    @State private var visibleLimit: Int = 10

    init(stints: [CityStint]) {
        self.stints = stints
        let cal = Calendar.current
        let grouped = Dictionary(grouping: stints) { cal.component(.year, from: $0.start) }
            .mapValues { $0.sorted { $0.start > $1.start } }
        let sortedYears: [(year: Int, count: Int)] = grouped
            .map { (year: $0.key, count: $0.value.count) }
            .sorted { $0.year > $1.year }
        self.stintsByYear = grouped
        self.years = sortedYears
        let firstYear = sortedYears.first?.year ?? cal.component(.year, from: Date())
        _selectedYear = State(initialValue: firstYear)
    }

    private static let zhMonths = ["", "一月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "十一月", "十二月"]

    var body: some View {
        let cal = Calendar.current
        let activeYear = stintsByYear[selectedYear] != nil
            ? selectedYear
            : (years.first?.year ?? cal.component(.year, from: Date()))
        let currentYearStints = stintsByYear[activeYear] ?? []
        var monthDays: [Int: Int] = [:]
        for stint in currentYearStints {
            let m = cal.component(.month, from: stint.start)
            monthDays[m, default: 0] += stint.days
        }
        let filteredStints: [CityStint] = selectedMonth == nil
            ? currentYearStints
            : currentYearStints.filter { cal.component(.month, from: $0.start) == selectedMonth }
        let visibleStints = Array(filteredStints.prefix(visibleLimit))
        let groupedByMonth = Dictionary(grouping: visibleStints) { cal.component(.month, from: $0.start) }
        let monthlyGroups: [(month: Int, stints: [CityStint], totalDays: Int)] = groupedByMonth.map { m, list in
            let days = list.reduce(0) { $0 + $1.days }
            return (m, list, days)
        }
        .sorted { $0.month > $1.month }
        let remaining = max(0, filteredStints.count - visibleLimit)

        return VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "每一次到访", trailing: "\(stints.count) 次")

            if !years.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(years, id: \.year) { item in
                            let on = activeYear == item.year
                            Button {
                                Haptics.selection()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedYear = item.year
                                    selectedMonth = nil
                                    visibleLimit = 15
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(String(item.year))
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(item.count)")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .opacity(0.75)
                                }
                                .foregroundColor(on ? .white : .primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(
                                    on ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            monthBarStrip(daysPerMonth: monthDays)

            ForEach(monthlyGroups, id: \.month) { group in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(group.month >= 1 && group.month <= 12 ? Self.zhMonths[group.month] : "\(group.month)月")
                            .font(.headline)
                        Spacer()
                        Text("\(group.stints.count) 次 · \(group.totalDays) 天")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 4)

                    VStack(spacing: 0) {
                        ForEach(Array(group.stints.enumerated()), id: \.element.id) { idx, stint in
                            NavigationLink {
                                if stint.isSingleDay {
                                    DayDetailPage(date: stint.start)
                                } else {
                                    CityStintView(stint: stint)
                                }
                            } label: {
                                CityStintRow(stint: stint, peerStints: group.stints)
                            }
                            .buttonStyle(.plain)

                            if idx < group.stints.count - 1 {
                                Divider().padding(.leading, 82)
                            }
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
            }

            if remaining > 0 {
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        visibleLimit += 25
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("加载更多（剩余 \(remaining) 次）")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundColor(.accentColor)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .onChange(of: stints.count) { _ in
            if stintsByYear[selectedYear] == nil, let first = years.first?.year {
                selectedYear = first
            }
        }
    }

    private func monthBarStrip(daysPerMonth: [Int: Int]) -> some View {
        let maxDays = max(1, daysPerMonth.values.max() ?? 1)
        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(1...12, id: \.self) { m in
                let d = daysPerMonth[m] ?? 0
                let isSelected = selectedMonth == m
                let fraction = d > 0 ? max(0.16, CGFloat(d) / CGFloat(maxDays)) : 0
                Button {
                    guard d > 0 else { return }
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedMonth = isSelected ? nil : m
                        visibleLimit = 20
                    }
                } label: {
                    VStack(spacing: 5) {
                        ZStack(alignment: .bottom) {
                            Color.clear.frame(height: 54)
                            if d > 0 {
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: isSelected
                                                ? [Color.orange, Color.orange.opacity(0.8)]
                                                : [Color(red: 0.14, green: 0.62, blue: 1.0), Color(red: 0.04, green: 0.45, blue: 0.96)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .frame(height: 54 * fraction)
                            } else {
                                Capsule()
                                    .fill(Color.secondary.opacity(0.16))
                                    .frame(height: 4)
                            }
                        }
                        Text("\(m)")
                            .font(.caption2.monospacedDigit().weight(d > 0 ? .semibold : .regular))
                            .foregroundColor(d > 0 ? (isSelected ? .orange : .primary) : .secondary.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct CityStintRow: View {
    let stint: CityStint
    var peerStints: [CityStint] = []
    @State private var photoItem: PhotoPreviewItem?
    @State private var photoCount: Int = 0

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let item = photoItem {
                    Image(uiImage: item.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .onTapGesture {
                            PhotoLightboxPresenter.present(items: [item])
                        }
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.22), Color.indigo.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Text(String(stint.city.prefix(1)))
                            .font(.title3.weight(.bold))
                            .foregroundColor(.accentColor)
                    }
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(stint.city)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(stint.dateRangeText)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                let photoPart = photoCount > 0 ? " · \(photoCount) 张照片" : ""
                Text("\(stint.days) 天 · \(stint.stayCount) 处\(photoPart)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .task(id: stint.id) {
            let result = await StintPhotoFetcher.shared.stintPhotoItem(for: stint, among: peerStints)
            guard !Task.isCancelled else { return }
            photoItem = result.item
            photoCount = result.count
        }
    }
}

// MARK: - City Stint Detail View (Multi-Day Visit to a City)

struct CityStintView: View {
    let stint: CityStint
    @EnvironmentObject private var store: DataStore
    @State private var matchedStays: [Stay] = []
    @State private var days: [StintDayGroup] = []
    @State private var loaded = false

    private struct StintDayGroup: Identifiable, Sendable {
        let date: Date
        let stays: [Stay]
        var id: Date { date }
    }

    var body: some View {
        Group {
            if loaded {
                stintScrollContent
            } else {
                ProgressView("正在加载\(stint.city)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(stint.city)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        #if DEBUG
        .debugPerfTrackPage("到访:\(stint.city)")
        #endif
        .task(id: stint.id) {
            let all = store.stays
            let s = stint
            let result = await Task.detached(priority: .userInitiated) { () -> ([Stay], [StintDayGroup]) in
                let startBound = s.start.addingTimeInterval(-60)
                let endBound = max(s.end, s.start).addingTimeInterval(60)
                let filtered = all.filter { stay in
                    stay.arrival >= startBound && stay.arrival <= endBound
                }
                let cal = Calendar.current
                let grouped = Dictionary(grouping: filtered) { cal.startOfDay(for: $0.arrival) }
                let dayList = grouped.map { StintDayGroup(date: $0.key, stays: $0.value.sorted { $0.arrival < $1.arrival }) }
                    .sorted { $0.date > $1.date }
                return (filtered, dayList)
            }.value
            matchedStays = result.0
            days = result.1
            loaded = true
        }
    }

    private var stintScrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DayRouteMapView(chunks: [], pendingPoints: [], stays: Array(matchedStays.prefix(120)), currentLocation: nil)
                    .frame(height: 250)
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))

                HStack(spacing: 0) {
                    stintMetric(value: "\(stint.days)", label: "天", symbol: "calendar", tint: .teal)
                    Divider().frame(height: 32)
                    stintMetric(value: "\(stint.stayCount)", label: "个地点", symbol: "mappin.and.ellipse", tint: .pink)
                }
                .padding(.vertical, 12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                SectionHeader(title: "每日行程", trailing: "\(days.count) 天")
                daysListCard
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
    }

    private var daysListCard: some View {
        let visibleDays = Array(days.prefix(60))
        return VStack(spacing: 0) {
            ForEach(Array(visibleDays.enumerated()), id: \.element.id) { idx, item in
                NavigationLink {
                    DayDetailPage(date: item.date)
                } label: {
                    dayRowLabel(item)
                }
                .buttonStyle(.plain)

                if idx < visibleDays.count - 1 {
                    Divider().padding(.leading, 16)
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func dayRowLabel(_ item: StintDayGroup) -> some View {
        let preview = item.stays.map(\.displayName).removingDuplicates().prefix(3).joined(separator: " · ")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(Formatters.dayTitle(item.date))
                    .font(.headline)
                    .foregroundColor(.primary)
                Text(preview)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text("\(item.stays.count) 处")
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private func stintMetric(value: String, label: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.system(.title3, design: .rounded).weight(.bold)).monospacedDigit()
            HStack(spacing: 4) {
                Image(systemName: symbol).foregroundColor(tint)
                Text(label).foregroundColor(.secondary)
            }
            .font(.caption.weight(.medium))
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 1:1 Upstream Day Detail Page

struct DayDetailPage: View {
    let date: Date

    @EnvironmentObject private var store: DataStore
    @AppStorage("wt16.timeline.newestFirst") private var newestFirst = true
    @State private var showFullMap = false
    @State private var startsFullScreenReplay = false
    @State private var selectedStay: Stay?
    @State private var gpxShareItem: GPXShareItem?
    @State private var showNoTrackAlert = false

    private var dayStays: [Stay] { store.stays(on: date) }
    private var dayChunks: [TrackChunk] { store.chunks(on: date) }
    private var dayDistance: Double { dayChunks.reduce(0) { $0 + $1.distance } }

    private enum Entry: Identifiable {
        case stay(Stay)
        case move([TrackChunk])
        var id: String {
            switch self {
            case .stay(let s): return "s-\(s.id.uuidString)"
            case .move(let cs):
                let firstID = cs.first?.id.uuidString ?? "empty"
                return "c-\(firstID)-\(cs.count)"
            }
        }
        var sortDate: Date {
            switch self {
            case .stay(let s): return s.arrival
            case .move(let cs): return cs.first?.startDate ?? Date.distantPast
            }
        }

        var endDate: Date {
            switch self {
            case .stay(let s): return s.departure ?? Date.distantFuture
            case .move(let cs): return cs.last?.endDate ?? Date.distantPast
            }
        }

        var isMove: Bool {
            if case .move = self { return true }
            return false
        }
    }

    private static func isEarlier(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let lEnd = lhs.endDate
        let rEnd = rhs.endDate
        if abs(lEnd.timeIntervalSince(rEnd)) > 90 {
            return lEnd < rEnd
        }
        switch (lhs, rhs) {
        case (.stay(let s), .move(let cs)):
            let end = cs.last?.endDate ?? s.arrival
            let dep = s.departure ?? Date.distantFuture
            return abs(end.timeIntervalSince(dep)) <= abs(end.timeIntervalSince(s.arrival))
        case (.move(let cs), .stay(let s)):
            let end = cs.last?.endDate ?? s.arrival
            let dep = s.departure ?? Date.distantFuture
            return abs(end.timeIntervalSince(s.arrival)) < abs(end.timeIntervalSince(dep))
        default:
            return lhs.sortDate < rhs.sortDate
        }
    }

    private var entries: [Entry] {
        let visibleChunks = dayChunks.filter { $0.mode == .flying || $0.distance >= 15 || (!$0.hasTrack && $0.duration >= 60) }
        let sorted = (dayStays.map(Entry.stay) + visibleChunks.map { Entry.move([$0]) }).sorted(by: Self.isEarlier)
        var merged: [Entry] = []
        for entry in sorted {
            if case .move(let chunks) = entry,
               let last = merged.last,
               case .move(let previous) = last,
               let previousMode = previous.first?.mode,
               let currentMode = chunks.first?.mode,
               previousMode == currentMode {
                merged[merged.count - 1] = .move(previous + chunks)
            } else {
                merged.append(entry)
            }
        }
        return newestFirst ? Array(merged.reversed()) : merged
    }

    var body: some View {
        // 当天所有交通段的时间 + 几何：停留行的照片归属要靠它，编辑轨迹点后必须重算。
        // 每次 body 求值只算一次：几何签名要给当天每个轨迹点做 SHA256，不能在每行里重复做。
        let dayMoves = TimelineBuilder.moveSpans(chunks: dayChunks, stays: dayStays)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ZStack(alignment: .bottomLeading) {
                    DayRouteMapView(chunks: dayChunks, pendingPoints: [], stays: dayStays, currentLocation: nil)
                        .allowsHitTesting(false)
                    HStack(spacing: 8) {
                        Button {
                            startsFullScreenReplay = false
                            showFullMap = true
                        } label: {
                            Label("地图", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if dayChunks.contains(where: \.hasTrack) {
                            Button {
                                Haptics.selection()
                                startsFullScreenReplay = true
                                showFullMap = true
                            } label: {
                                Label("回放", systemImage: "play.fill")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                }
                .frame(height: 250)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))

                HStack(spacing: 0) {
                    dayMetric(value: Formatters.distance(dayDistance), label: "移动", symbol: "point.topleft.down.curvedto.point.bottomright.up", tint: .blue)
                    Divider().frame(height: 34)
                    dayMetric(value: "\(dayChunks.count)", label: "段行程", symbol: "figure.walk", tint: .green)
                    Divider().frame(height: 34)
                    dayMetric(value: "\(dayStays.count)", label: "个地点", symbol: "mappin.and.ellipse", tint: .pink)
                }
                .padding(.vertical, 12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                HStack {
                    Text("时间线").font(.title3.bold())
                    Spacer()
                    Button {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) { newestFirst.toggle() }
                    } label: {
                        Label(newestFirst ? "最新在前" : "最早在前", systemImage: "arrow.up.arrow.down")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        switch entry {
                        case .stay(let stay):
                            let nextIsMove = idx + 1 < entries.count && entries[idx + 1].isMove
                            DayDetailStayRow(stay: stay, day: date, dayStays: dayStays, dayMoves: dayMoves, isFirst: idx == 0, isLast: idx == entries.count - 1, nextIsMove: nextIsMove)
                                .contentShape(Rectangle())
                                .onTapGesture { RootModalRouter.shared.presentStay(stay) }
                        case .move(let chunks):
                            let prevIsMove = idx > 0 && entries[idx - 1].isMove
                            let nextIsMove = idx + 1 < entries.count && entries[idx + 1].isMove
                            DayDetailMoveRow(
                                chunks: chunks,
                                prevIsMove: prevIsMove,
                                nextIsMove: nextIsMove
                            )
                        }
                    }
                }

                Button {
                    Haptics.selection()
                    exportDayGPX()
                } label: {
                    Label("导出当天 GPX", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!dayChunks.contains(where: \.hasTrack))
                .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(Formatters.dayTitle(date)).font(.headline)
                    Text(Formatters.weekdaySubtitle(date)).font(.caption2).foregroundColor(.secondary)
                }
            }
        }

        .fullScreenCover(isPresented: $showFullMap) {
            FullScreenDayMapView(
                date: date,
                chunks: dayChunks,
                stays: dayStays,
                pendingPoints: [],
                currentLocation: nil,
                startsReplay: startsFullScreenReplay,
                onClose: {
                    startsFullScreenReplay = false
                    showFullMap = false
                }
            )
            .environmentObject(store)
        }
        .sheet(item: $gpxShareItem) { item in
            GPXActivityShareSheet(items: [item.url])
        }
        .alert("当天暂无可导出的地面实测轨迹", isPresented: $showNoTrackAlert) {
            Button("好的", role: .cancel) {}
        } message: {
            Text("地铁段与断档补出来的直线段已自动排除，只导出真实贴地的轨迹与飞行轨迹。")
        }
    }

    /// 导出当天 GPX：自动跳过地铁段与断档补线，只保留真实地面轨迹（飞行轨迹照常导出）
    private func exportDayGPX() {
        let groundChunks = GPXExporter.exportableChunks(dayChunks)
        guard !groundChunks.isEmpty,
              let url = GPXExporter.exportGPX(
                chunks: groundChunks,
                fileName: GPXExporter.dayFileName(date, prefix: "Waytrace")
              ) else {
            showNoTrackAlert = true
            return
        }
        gpxShareItem = GPXShareItem(url: url)
    }

    private func dayMetric(value: String, label: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.system(.title3, design: .rounded).weight(.bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            HStack(spacing: 3) {
                Image(systemName: symbol).foregroundColor(tint)
                Text(label).foregroundColor(.secondary)
            }
            .font(.caption.weight(.medium))
        }
        .frame(maxWidth: .infinity)
    }
}

private struct DayDetailStayRow: View {
    let stay: Stay
    let day: Date
    let dayStays: [Stay]
    let dayMoves: [StintPhotoFetcher.MoveSpan]
    let isFirst: Bool
    let isLast: Bool
    var nextIsMove: Bool = false

    @State private var photos: [PhotoPreviewItem] = []
    /// 照片是否已经查完。徽章必须以缩略图为准（见 `showsPhotoBadge`），
    /// 但加载完成前不能把徽章判成「没有」，否则会先消失再出现。
    @State private var photosLoaded = false

    private func dayOffset(of target: Date) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: day), to: cal.startOfDay(for: target)).day ?? 0
    }

    /// 照片徽章与缩略图必须同源：徽章原先读持久化的 `stay.isFromPhotos`（永远为真），
    /// 缩略图读每次重算的 `photos`，于是照片被删 / 权限被关 / 归属判给交通段时，
    /// 表现为「有徽章、下面一张照片都没有」。这里以缩略图为准，查完才判定。
    private var showsPhotoBadge: Bool {
        guard stay.isFromPhotos else { return false }
        return photosLoaded ? !photos.isEmpty : true
    }

    @ViewBuilder
    private func timeWithDayBadge(_ date: Date, font: Font, color: Color) -> some View {
        let offset = dayOffset(of: date)
        HStack(alignment: .center, spacing: 3) {
            if offset != 0 {
                Text(offset > 0 ? "+\(offset)" : "\(offset)")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 1)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .fixedSize()
            }
            Text(Formatters.timeHM(date))
                .font(font)
                .foregroundColor(color)
                .fixedSize()
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .trailing, spacing: 2) {
                if let dep = stay.departure {
                    timeWithDayBadge(dep, font: .subheadline.weight(.semibold), color: .primary)
                } else {
                    Text("现在")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .fixedSize()
                }
                timeWithDayBadge(stay.arrival, font: .caption, color: .secondary)
            }
            .monospacedDigit()
            .lineLimit(1)
            .frame(width: 62, alignment: .trailing)
            .padding(.top, 12)

            ZStack(alignment: .top) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(width: 2)
                    .padding(.top, isFirst ? 22 : 0)
                    .padding(.bottom, isLast ? 22 : 0)

                PlaceIcon(category: stay.category, categoryRaw: stay.categoryRaw, isLandmark: stay.isLandmark, size: 26)
                    .padding(3)
                    .background(Circle().fill(Color(.systemGroupedBackground)))
                    .overlay(alignment: .bottomTrailing) {
                        if showsPhotoBadge {
                            Image(systemName: "photo.fill")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 14, height: 14)
                                .background(Circle().fill(Color.pink))
                                .overlay(Circle().stroke(Color(.systemGroupedBackground), lineWidth: 1.5))
                                .offset(x: 2, y: 2)
                        }
                    }
                    .padding(.top, 10)
            }
            .frame(width: 36)

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stay.displayName)
                        .font(.headline)
                        .lineLimit(2)
                    Text([stay.cityDistrictText ?? stay.city, Formatters.duration(stay.duration)].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                if !photos.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(photos.enumerated()), id: \.element.id) { idx, item in
                                Image(uiImage: item.thumbnail)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 72, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .onTapGesture {
                                        PhotoLightboxPresenter.present(items: photos, startIndex: idx)
                                    }
                            }
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.bottom, nextIsMove ? 0 : 10)
        }
        .task(id: "\(stay.id.uuidString)|\(StintPhotoFetcher.staysKey(dayStays))|\(StintPhotoFetcher.movesKey(dayMoves))") {
            photosLoaded = false
            let items = await StintPhotoFetcher.shared.stayPhotoItems(for: stay, among: dayStays, moves: dayMoves)
            // 任务被取消后仍可能拿到旧结果，不能再写回状态覆盖新一轮任务。
            guard !Task.isCancelled else { return }
            photos = items
            photosLoaded = true
        }
    }
}

private struct DayDetailMoveRow: View {
    let chunks: [TrackChunk]
    var prevIsMove: Bool = false
    var nextIsMove: Bool = false

    private var mode: MovementMode { chunks.first?.mode ?? .unknown }
    private var totalDistance: Double { chunks.reduce(0) { $0 + $1.distance } }
    private var totalDuration: TimeInterval { chunks.reduce(0) { $0 + $1.duration } }
    private var hasTrack: Bool { chunks.contains(where: \.hasTrack) }
    private var isDashed: Bool { mode == .subway || !hasTrack }

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 62)
            GeometryReader { proxy in
                Path {
                    $0.move(to: CGPoint(x: proxy.size.width / 2, y: 0))
                    $0.addLine(to: CGPoint(x: proxy.size.width / 2, y: proxy.size.height))
                }
                .stroke(
                    mode.color.opacity(0.75),
                    style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: isDashed ? [2, 5] : [])
                )
            }
            .frame(width: 36)
            HStack(spacing: 8) {
                Image(systemName: mode.symbol)
                    .font(.caption.weight(.bold))
                    .foregroundColor(mode.color)
                    .frame(width: 24, height: 24)
                    .background(mode.color.opacity(0.14), in: Circle())
                if hasTrack {
                    Text(mode.title).font(.footnote.weight(.semibold))
                    Text("\(Formatters.distance(totalDistance)) · \(Formatters.duration(totalDuration))")
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                } else {
                    Text(Formatters.duration(totalDuration))
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.top, prevIsMove ? 3 : 8)
            .padding(.bottom, nextIsMove ? 3 : 8)
        }
    }
}

// MARK: - Orange City Glow Map (Native Frosted Glass Pills + 4-Direction Anti-Overlap Placement)

private enum CityPillPlacement {
    case above, below, right, left
}

private final class CityGlowAnnotation: NSObject, MKAnnotation {
    let spot: CityGlowSpot
    var showLabel: Bool
    var placement: CityPillPlacement = .above
    dynamic var coordinate: CLLocationCoordinate2D

    init(spot: CityGlowSpot, showLabel: Bool) {
        self.spot = spot
        self.showLabel = showLabel
        self.coordinate = spot.coordinate
    }
}

private final class CityGlowAnnotationView: MKAnnotationView {
    private let glassContainer = UIView()
    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private var isLabelVisible = false
    private var currentPlacement: CityPillPlacement = .above
    private var currentPillSize: CGSize = .zero

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
        displayPriority = .required
        clipsToBounds = false

        glassContainer.isUserInteractionEnabled = false
        glassContainer.alpha = 0
        glassContainer.isHidden = true
        glassContainer.layer.shadowColor = UIColor.black.cgColor
        glassContainer.layer.shadowOpacity = 0.14
        glassContainer.layer.shadowRadius = 6
        glassContainer.layer.shadowOffset = CGSize(width: 0, height: 2)

        blurView.clipsToBounds = true
        blurView.layer.cornerRadius = 12
        blurView.layer.cornerCurve = .continuous
        blurView.layer.borderWidth = 0.6
        blurView.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        glassContainer.addSubview(blurView)

        titleLabel.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.textAlignment = .center

        blurView.contentView.addSubview(titleLabel)
        blurView.contentView.addSubview(subtitleLabel)
        addSubview(glassContainer)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func pillSize(for spot: CityGlowSpot) -> CGSize {
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12, weight: .semibold)]
        let subAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)]
        let tw = min(140, ceil((spot.name as NSString).size(withAttributes: titleAttrs).width))
        let th = ceil((spot.name as NSString).size(withAttributes: titleAttrs).height)
        let sw = ceil(("\(spot.days) 天" as NSString).size(withAttributes: subAttrs).width)
        let sh = ceil(("\(spot.days) 天" as NSString).size(withAttributes: subAttrs).height)
        return CGSize(width: max(tw, sw) + 18, height: th + sh + 10)
    }

    func setDotImage(_ dot: UIImage) {
        if self.image !== dot {
            self.image = dot
            self.centerOffset = .zero
            positionPill()
        }
    }

    func configureLabel(spot: CityGlowSpot, visible: Bool, placement: CityPillPlacement, animated: Bool, rank: Int = 0) {
        let size = Self.pillSize(for: spot)
        currentPillSize = size
        currentPlacement = placement

        titleLabel.text = spot.name
        subtitleLabel.text = "\(spot.days) 天"
        glassContainer.bounds = CGRect(origin: .zero, size: size)
        blurView.frame = glassContainer.bounds
        let titleH: CGFloat = 15
        let subH: CGFloat = 13
        titleLabel.frame = CGRect(x: 9, y: 4, width: size.width - 18, height: titleH)
        subtitleLabel.frame = CGRect(x: 9, y: 4 + titleH + 1, width: size.width - 18, height: subH)
        positionPill()

        if visible {
            zPriority = MKAnnotationViewZPriority(rawValue: max(500, 1000 - Float(rank) * 15))
        } else {
            zPriority = .defaultUnselected
        }

        guard isLabelVisible != visible else { return }
        isLabelVisible = visible

        if visible {
            glassContainer.isHidden = false
            if animated {
                glassContainer.alpha = 0
                glassContainer.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.glassContainer.alpha = 1
                    self.glassContainer.transform = .identity
                }
            } else {
                glassContainer.alpha = 1
                glassContainer.transform = .identity
            }
        } else {
            if animated {
                UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseIn, .beginFromCurrentState], animations: {
                    self.glassContainer.alpha = 0
                    self.glassContainer.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                }) { finished in
                    if finished && !self.isLabelVisible {
                        self.glassContainer.isHidden = true
                        self.glassContainer.transform = .identity
                    }
                }
            } else {
                glassContainer.alpha = 0
                glassContainer.isHidden = true
                glassContainer.transform = .identity
            }
        }
    }

    private func positionPill() {
        let s = currentPillSize
        guard s.width > 0 else { return }
        let gap: CGFloat = 12
        let cx = bounds.midX
        let cy = bounds.midY
        switch currentPlacement {
        case .above:
            glassContainer.center = CGPoint(x: cx, y: cy - gap - s.height / 2)
        case .below:
            glassContainer.center = CGPoint(x: cx, y: cy + gap + s.height / 2)
        case .right:
            glassContainer.center = CGPoint(x: cx + gap + s.width / 2, y: cy)
        case .left:
            glassContainer.center = CGPoint(x: cx - gap - s.width / 2, y: cy)
        }
    }
}

private struct CityGlowMKMapView: UIViewRepresentable {
    let spots: [CityGlowSpot]
    let countryCode: String?
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .flat)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.showsCompass = false
        map.showsScale = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.delegate = context.coordinator
        context.coordinator.isDark = (colorScheme == .dark)
        return map
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        map.delegate = nil
        coordinator.allAnnotations = []
        coordinator.clearCache()
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let isDark = (colorScheme == .dark)
        if context.coordinator.isDark != isDark {
            context.coordinator.isDark = isDark
        }

        let sig = "\(countryCode ?? "")|\(spots.count)|\(spots.first?.id ?? "")"
        guard context.coordinator.lastSignature != sig else { return }
        context.coordinator.lastSignature = sig

        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)

        let validSpots = spots.filter { $0.coordinate.latitude.isFinite && $0.coordinate.longitude.isFinite && abs($0.coordinate.latitude) <= 90 && abs($0.coordinate.longitude) <= 180 }
        var allCoords: [CLLocationCoordinate2D] = validSpots.map(\.coordinate)

        if let code = countryCode {
            let rings = CountryBorders.pieces(of: code, visited: validSpots.map(\.coordinate))
            var polys: [MKPolygon] = []
            for ring in rings where ring.count >= 3 {
                var coords = ring.filter { $0.latitude.isFinite && $0.longitude.isFinite && abs($0.latitude) <= 90 && abs($0.longitude) <= 180 }
                guard coords.count >= 3 else { continue }
                polys.append(MKPolygon(coordinates: &coords, count: coords.count))
                let step = max(1, coords.count / 30)
                for i in stride(from: 0, to: coords.count, by: step) {
                    allCoords.append(coords[i])
                }
            }
            if !polys.isEmpty {
                map.addOverlay(MKMultiPolygon(polys), level: .aboveRoads)
            }
        }

        let annotations = validSpots.map { CityGlowAnnotation(spot: $0, showLabel: false) }
        context.coordinator.allAnnotations = annotations
        map.addAnnotations(annotations)

        if !allCoords.isEmpty {
            let lats = allCoords.map(\.latitude)
            let lons = allCoords.map(\.longitude)
            var minLat = lats.min()!
            var maxLat = lats.max()!
            let minLon = lons.min()!
            let maxLon = lons.max()!

            if countryCode != nil, !validSpots.isEmpty {
                let spotLats = validSpots.map(\.coordinate.latitude)
                let spotMinLat = spotLats.min()!
                let spotMaxLat = spotLats.max()!
                maxLat = min(maxLat, max(spotMaxLat + 14.0, spotMinLat + 22.0))
                minLat = min(minLat, spotMinLat - 5.0)
            }

            let rawLatSpan = max(0, maxLat - minLat)
            let rawLonSpan = max(0, maxLon - minLon)
            let minSpan: Double = countryCode == nil ? 1.6 : 6.0
            let latDelta = min(120.0, max(minSpan, rawLatSpan * (countryCode == nil ? 1.85 : 1.45)))
            let lonDelta = min(260.0, max(minSpan * 1.15, rawLonSpan * (countryCode == nil ? 1.95 : 1.35)))
            let centerLat: Double
            if countryCode == nil {
                centerLat = (minLat + maxLat) / 2.0 + latDelta * 0.06
            } else if !validSpots.isEmpty {
                let mid = (minLat + maxLat) / 2.0
                let spotMinLat = validSpots.map(\.coordinate.latitude).min()!
                let maxAllowedCenter = spotMinLat + latDelta * 0.30
                centerLat = min(mid, maxAllowedCenter)
            } else {
                centerLat = (minLat + maxLat) / 2.0
            }
            let centerLon = min(180, max(-180, (minLon + maxLon) / 2.0))
            let safeCenterLat = min(80, max(-80, centerLat))
            guard safeCenterLat.isFinite, centerLon.isFinite, latDelta.isFinite, lonDelta.isFinite else { return }

            let region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: safeCenterLat, longitude: centerLon),
                span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
            )
            map.setRegion(region, animated: false)
            DispatchQueue.main.async {
                context.coordinator.refreshDynamicLabels(in: map, animated: false)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastSignature = ""
        var isDark = false
        var allAnnotations: [CityGlowAnnotation] = []
        private var dotCache: [Int: UIImage] = [:]

        func clearCache() {
            dotCache.removeAll()
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            refreshDynamicLabels(in: mapView, animated: true)
        }

        private static func candidateRect(for pt: CGPoint, size: CGSize, placement: CityPillPlacement) -> CGRect {
            let gap: CGFloat = 12
            let center: CGPoint
            switch placement {
            case .above: center = CGPoint(x: pt.x, y: pt.y - gap - size.height / 2)
            case .below: center = CGPoint(x: pt.x, y: pt.y + gap + size.height / 2)
            case .right: center = CGPoint(x: pt.x + gap + size.width / 2, y: pt.y)
            case .left:  center = CGPoint(x: pt.x - gap - size.width / 2, y: pt.y)
            }
            return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        }

        /// Dynamically places frosted-glass city pills in 4 directions (above -> below -> right -> left)
        /// avoiding both other pills and every visible glowing dot.
        func refreshDynamicLabels(in mapView: MKMapView, animated: Bool) {
            guard !allAnnotations.isEmpty, mapView.bounds.width > 10 else { return }
            let visibleRect = mapView.visibleMapRect
            let safeBounds = mapView.bounds.insetBy(dx: 8, dy: 8)

            var dotRects: [(ObjectIdentifier, CGRect)] = []
            var visiblePoints: [ObjectIdentifier: CGPoint] = [:]
            for ann in allAnnotations {
                let mp = MKMapPoint(ann.coordinate)
                guard visibleRect.contains(mp) else { continue }
                let pt = mapView.convert(ann.coordinate, toPointTo: mapView)
                if mapView.bounds.contains(pt) {
                    let oid = ObjectIdentifier(ann)
                    visiblePoints[oid] = pt
                    dotRects.append((oid, CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20)))
                }
            }

            var occupiedPills: [CGRect] = []
            var visibleLabelCount = 0
            let maxLabels = 16
            let order: [CityPillPlacement] = [.above, .below, .right, .left]

            for ann in allAnnotations {
                let oid = ObjectIdentifier(ann)
                var chosenPlacement: CityPillPlacement? = nil
                var rank = visibleLabelCount

                if visibleLabelCount < maxLabels, let pt = visiblePoints[oid] {
                    let pillSize = CityGlowAnnotationView.pillSize(for: ann.spot)
                    for dir in order {
                        let rect = Self.candidateRect(for: pt, size: pillSize, placement: dir)
                        guard safeBounds.contains(rect) else { continue }
                        let padded = rect.insetBy(dx: -3, dy: -3)
                        let hitsPill = occupiedPills.contains { $0.intersects(padded) }
                        if hitsPill { continue }
                        let hitsOtherDot = dotRects.contains { $0.0 != oid && $0.1.intersects(padded) }
                        if hitsOtherDot { continue }
                        chosenPlacement = dir
                        occupiedPills.append(rect)
                        rank = visibleLabelCount
                        visibleLabelCount += 1
                        break
                    }
                }

                let shouldShow = (chosenPlacement != nil)
                let finalPlacement = chosenPlacement ?? ann.placement
                let changed = (ann.showLabel != shouldShow) || (shouldShow && ann.placement != finalPlacement)
                ann.showLabel = shouldShow
                ann.placement = finalPlacement

                if changed, let view = mapView.view(for: ann) as? CityGlowAnnotationView {
                    view.configureLabel(
                        spot: ann.spot,
                        visible: shouldShow,
                        placement: finalPlacement,
                        animated: animated,
                        rank: rank
                    )
                } else if shouldShow, let view = mapView.view(for: ann) as? CityGlowAnnotationView {
                    view.zPriority = MKAnnotationViewZPriority(rawValue: max(500, 1000 - Float(rank) * 15))
                }
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let multi = overlay as? MKMultiPolygon {
                let r = MKMultiPolygonRenderer(multiPolygon: multi)
                r.fillColor = UIColor.systemBlue.withAlphaComponent(0.06)
                r.strokeColor = UIColor.systemBlue.withAlphaComponent(0.78)
                r.lineWidth = 1.2
                r.lineJoin = .round
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let glowAnn = annotation as? CityGlowAnnotation else { return nil }
            let id = "cityGlowPin"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? CityGlowAnnotationView)
                ?? CityGlowAnnotationView(annotation: glowAnn, reuseIdentifier: id)
            view.annotation = glowAnn
            view.setDotImage(renderDotImage(days: glowAnn.spot.days))
            view.configureLabel(
                spot: glowAnn.spot,
                visible: glowAnn.showLabel,
                placement: glowAnn.placement,
                animated: false
            )
            return view
        }

        private func renderDotImage(days: Int) -> UIImage {
            let glowRadius: CGFloat = min(30, max(18, 17 + CGFloat(log2(Double(max(1, days)) + 1)) * 3.5))
            let radiusKey = Int(glowRadius.rounded())
            if let cached = dotCache[radiusKey] { return cached }
            let glowDiameter = CGFloat(radiusKey) * 2
            let size = CGSize(width: glowDiameter, height: glowDiameter)
            let img = UIGraphicsImageRenderer(size: size).image { ctx in
                drawOrangeGlow(in: ctx.cgContext, center: CGPoint(x: CGFloat(radiusKey), y: CGFloat(radiusKey)), radius: CGFloat(radiusKey))
            }
            dotCache[radiusKey] = img
            return img
        }

        private func drawOrangeGlow(in ctx: CGContext, center: CGPoint, radius: CGFloat) {
            let orange = UIColor(red: 0.96, green: 0.48, blue: 0.14, alpha: 1.0)
            let colors = [
                orange.withAlphaComponent(0.55).cgColor,
                orange.withAlphaComponent(0.22).cgColor,
                orange.withAlphaComponent(0.0).cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0]) {
                ctx.drawRadialGradient(grad, startCenter: center, startRadius: 2, endCenter: center, endRadius: radius, options: [])
            }
            let dotR: CGFloat = 6.5
            let dotRect = CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2)
            orange.setFill()
            UIBezierPath(ovalIn: dotRect).fill()
            UIColor.white.setStroke()
            let strokePath = UIBezierPath(ovalIn: dotRect)
            strokePath.lineWidth = 2.0
            strokePath.stroke()
        }
    }
}

// MARK: - Lightweight Local Photo Thumbnail Fetcher (Time-Window Scoped to Each Stint)

actor StintPhotoFetcher {
    static let shared = StintPhotoFetcher()

    /// 相册内容变化的去抖失效任务。
    /// `photoLibraryDidChange` 在批量导入 / iCloud 同步期间会连续触发很多次，
    /// 每次都清缓存会让正在显示的页面反复重查相册（PhotoKit 每次查询约 1 秒）。
    private var libraryChangeTask: Task<Void, Never>?

    /// Whether pictures without GPS location are excluded from timeline, stays, and trips.
    static let locatedOnlyKey = "wt16.photos.locatedOnly"
    static var locatedOnly: Bool { UserDefaults.standard.bool(forKey: locatedOnlyKey) }

    /// A photo with GPS belongs to a stay only when within 500 m of the stay (prevents 1+ km photos from bleeding in).
    static let placeRadius: CLLocationDistance = 500

    /// 一张带定位的照片只有离某段交通的轨迹点不超过这个距离，才算「沿途拍的」。
    /// 用来把照片挂到正确的那条轨迹上：同一时间两段行程重叠时，离哪条轨迹近就归哪条。
    static let trackRadius: CLLocationDistance = 300

    /// 单日相册查询的条数上限。
    /// 原先的 800 是「怕一次查太多」的兜底，但升序 + fetchLimit 的组合会静默截断：
    /// 只拿到当天最早的 800 张，之后的照片完全不在结果里。旅拍 / 连拍 / 活动跟拍很容易超过，
    /// 一旦超过，下午的停留点就一张照片都认领不到（表现为「有徽章没照片」）。
    /// 按天查询天然有界，放宽到 5000（连拍一整天也够），同时仍防住异常相册把内存撑爆。
    static let dayAssetFetchLimit = 5000

    static func hasValidLocation(_ location: CLLocation?) -> Bool {
        guard let location else { return false }
        let c = location.coordinate
        return CLLocationCoordinate2DIsValid(c) && (c.latitude != 0 || c.longitude != 0)
    }

    static func belongs(photoAt location: CLLocation?, to place: CLLocation, locatedOnly: Bool) -> Bool {
        guard hasValidLocation(location), let location else { return !locatedOnly }
        return location.distance(from: place) <= placeRadius
    }

    private var stintCache: [String: (item: PhotoPreviewItem?, count: Int)] = [:]
    private var stayCache: [String: [PhotoPreviewItem]] = [:]
    private var moveCache: [String: [PhotoPreviewItem]] = [:]
    /// 「这条停留还有没有照片」的布尔缓存，键与 `stayCache` 完全一致。
    /// 徽章只需要一个 bool：长列表里为它取整批缩略图会把 PhotoKit 队列打满。
    private var stayHasPhotoCache: [String: Bool] = [:]
    private var dayThumbCache: [String: PhotoPreviewItem] = [:]
    private var firstThumbCache: [String: UIImage?] = [:]
    private var placeThumbCache: [String: PhotoPreviewItem?] = [:]
    private var heroImageCache: [String: UIImage] = [:]
    /// 「常去的地方」各卡片已占用的照片（placeID -> assetID），保证不同地点不会拿到同一张
    private var frequentClaimedAssets: [String: String] = [:]
    /// 上次为每个「常去的地方」选中的照片（持久化到 UserDefaults）。
    /// 下次打开直接按 ID 取图，跳过整轮 PHAsset 扫描 —— 这是「打开就已经有照片」的关键。
    private static let frequentAssetStoreKey = "wt16.frequentPlace.assetIDs"
    private var frequentAssetIDs: [String: String] = {
        UserDefaults.standard.dictionary(forKey: frequentAssetStoreKey) as? [String: String] ?? [:]
    }()
    private var frequentPlaceCache: [String: PhotoPreviewItem?] = [:]

    // MARK: - 按天索引的相册资源（PhotoKit 查询次数从 N 降到 1）

    /// 某一天（本地时区 00:00–24:00）的全部图片资源，按创建时间升序。
    private var dayAssetCache: [Int: [PHAsset]] = [:]
    private var dayAssetOrder: [Int] = []
    /// 同一天的并发查询合并成一次（in-flight coalescing）
    private var dayAssetInflight: [Int: Task<[PHAsset], Never>] = [:]
    private let dayAssetCacheLimit = 90

    /// 取某一天的全部图片资源。
    ///
    /// ⚠️ 必须与导入（`PhotoFootprints.shotsInLibrary`）口径一致：**图片 + 视频**。
    /// 导入扫的是 `mediaType == image OR mediaType == video`，纯视频（或视频 + 已删图片）
    /// 也会建出 `sourceRaw: "photos"` 的停留；这里若只查 `.image`，那条停留的窗口内
    /// 永远返回 0 张 —— 表现就是「卡片上有照片徽章、下面一张照片都没有」。
    /// 缩略图对视频取的是封面帧，与图片走同一条 `requestThumb` 管线。
    ///
    /// ⚠️ 这是「时间线照片慢」的关键修复。实测日志里一串
    /// `相册查询 1013ms(0张)` / `相册查询 1107ms(0张)` —— **查 0 张也要 1 秒**，
    /// 因为 PhotoKit 的大相册 `fetchAssets` 本身很慢，而且底层是串行排队的：
    /// 时间线上每个停留点、每段行程各发一次查询，十几个查询一起发就是互相排队，
    /// 每个都等满 1 秒，一屏卡片要等十几秒。
    /// 改成「按天查一次 + 缓存 + 同刻只发一次」，查询次数从 N 降到 1。
    func dayAssets(for day: Date) async -> [PHAsset] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let key = Int(dayStart.timeIntervalSince1970)
        if let cached = dayAssetCache[key] { return cached }
        if let inflight = dayAssetInflight[key] { return await inflight.value }

        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }

        let task = Task.detached(priority: .userInitiated) { () -> [PHAsset] in
            let dayEnd = dayStart.addingTimeInterval(86_400)
            let options = PHFetchOptions()
            // 显式限定「图片 OR 视频」：用无 mediaType 的 `fetchAssets(with:)` 会把**音频**也捞进来，
            // 白白占掉 fetchLimit（升序截断），反而把真正的照片挤掉。
            options.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate < %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                dayStart as NSDate,
                dayEnd.addingTimeInterval(PhotoFootprints.gpsTimestampAdoptWindow) as NSDate
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            // ⚠️ 上限必须远高于「正常一天」的量：升序 + fetchLimit 会**静默截断**，只拿到当天最早的 N 张，
            // 下午拍的整批照片根本不在结果里 —— 停留点在下午时 `assets()` 返回空，
            // 表现就是「有照片徽章、下面一张照片都没有」。按天查询本身天然有界，不需要靠 800 兜底。
            options.fetchLimit = Self.dayAssetFetchLimit
            let result = PHAsset.fetchAssets(with: options)
            var arr: [PHAsset] = []
            arr.reserveCapacity(result.count)
            for i in 0..<result.count { arr.append(result.object(at: i)) }
            return arr
        }
        dayAssetInflight[key] = task
        let assets = await task.value
        dayAssetInflight.removeValue(forKey: key)

        if dayAssetCache[key] == nil { dayAssetOrder.append(key) }
        dayAssetCache[key] = assets
        while dayAssetOrder.count > dayAssetCacheLimit {
            let oldest = dayAssetOrder.removeFirst()
            dayAssetCache.removeValue(forKey: oldest)
        }
        return assets
    }

    /// 取 [start, end] 区间内的图片资源（跨天自动拼多天），最多 `limit` 条，按创建时间升序。
    /// 全部走 `dayAssets` 的按天缓存，不再直接发 `PHAsset.fetchAssets`。
    /// 最多扫 60 天：长旅程的计数也是对的；超过 60 天的超长行程按 60 天截断（极少见）。
    ///
    /// ⚠️ 原来是一天一天**串行** await：一趟 7 天的旅程就是 7 次首尾相接的 PhotoKit 查询，
    /// 大相册里每次 100~1000ms，一张卡片的照片要等好几秒。多张卡片同时出现时更糟。
    /// 现在先把「还没缓存的天」合并成一次查询（`prefetchDays`），再按天从缓存里取。
    func assets(from start: Date, to end: Date, limit: Int) async -> [PHAsset] {
        guard end >= start else { return [] }
        let cal = Calendar.current
        var days: [Date] = []
        var cursor = cal.startOfDay(for: start)
        while cursor <= end, days.count < 60 {
            days.append(cursor)
            guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        guard !days.isEmpty else { return [] }

        await prefetchDays(days)
        // ⚠️ 被取消时必须返回空，绝不能把「只扫了一半天」的截断结果交给调用方：
        // 调用方会把它写进会话级 stayCache/moveCache，该停留点本次会话永久只显示部分照片。
        if Task.isCancelled { return [] }

        var out: [PHAsset] = []
        out.reserveCapacity(min(limit, 256))
        // 按天 fetch 的上界放宽了 3 小时，相邻两天的缓存会有重叠；按 localIdentifier 去重。
        var seen = Set<String>()
        for day in days {
            if Task.isCancelled { return [] }
            let assets = await dayAssets(for: day)
            for asset in assets {
                guard Self.candidateDates(of: asset).contains(where: { $0 >= start && $0 <= end }) else { continue }
                guard seen.insert(asset.localIdentifier).inserted else { continue }
                out.append(asset)
                if out.count >= limit { return out }
            }
        }
        return out
    }

    private static func dayKey(_ day: Date) -> Int {
        SafeNumber.int(Calendar.current.startOfDay(for: day).timeIntervalSince1970)
    }

    /// 把还没缓存、也没有在查的天合并成尽量少的相册查询。
    ///
    /// PhotoKit 每次 `fetchAssets` 都有约 1 秒的固定开销（实测查 0 张也要 1 秒），
    /// 按天各发一次查询会让 7 天旅程变成 7 次、60 天变成 60 次，互相排队后每张卡片都要等很久。
    /// 这里把连续缺的天合成一次查询，结果按天分桶写回 `dayAssetCache`，
    /// 查询期间这些天登记在 `dayAssetInflight` 上，并发请求照样合并成一次。
    private func prefetchDays(_ days: [Date]) async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        let cal = Calendar.current
        var runs: [[Date]] = []
        var current: [Date] = []
        for day in days {
            let key = Self.dayKey(day)
            guard dayAssetCache[key] == nil, dayAssetInflight[key] == nil else {
                if !current.isEmpty { runs.append(current); current = [] }
                continue
            }
            if let last = current.last,
               let next = cal.date(byAdding: .day, value: 1, to: last),
               cal.isDate(next, inSameDayAs: day) {
                current.append(day)
            } else {
                if !current.isEmpty { runs.append(current) }
                current = [day]
            }
        }
        if !current.isEmpty { runs.append(current) }

        for run in runs {
            if Task.isCancelled { return }
            await prefetchRun(run)
        }
    }

    private func prefetchRun(_ run: [Date]) async {
        let cal = Calendar.current
        let dayStarts = run.map { cal.startOfDay(for: $0) }
        let keys = dayStarts.map { SafeNumber.int($0.timeIntervalSince1970) }
        guard let firstStart = dayStarts.first, let lastStart = dayStarts.last else { return }
        let upper = lastStart.addingTimeInterval(86_400).addingTimeInterval(PhotoFootprints.gpsTimestampAdoptWindow)
        // 与按天查询一致的量级：每天最多 dayAssetFetchLimit 张，整段不超过 48 倍（单次查询的硬上限）
        let fetchLimit = min(Self.dayAssetFetchLimit * run.count, Self.dayAssetFetchLimit * 48)
        let runTask = Task.detached(priority: .userInitiated) { () -> [Int: [PHAsset]] in
            let options = PHFetchOptions()
            // 与 `dayAssets` 同一口径：图片 + 视频，且必须显式限定，否则音频会占掉 fetchLimit。
            options.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@ AND creationDate < %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                firstStart as NSDate,
                upper as NSDate
            )
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            options.fetchLimit = fetchLimit
            // 与 `dayAssets` / 导入口径一致：图片 + 视频（见 `dayAssets` 上的说明）。
            let result = PHAsset.fetchAssets(with: options)
            var buckets: [Int: [PHAsset]] = [:]
            let adoptWindow = PhotoFootprints.gpsTimestampAdoptWindow
            for i in 0..<result.count {
                let asset = result.object(at: i)
                guard let created = asset.creationDate else { continue }
                let ownStart = Calendar.current.startOfDay(for: created)
                buckets[SafeNumber.int(ownStart.timeIntervalSince1970), default: []].append(asset)
                // 落在当天 00:00~03:00 的照片同时属于前一天的桶（按天查询的上界放宽了 3 小时）
                if created.timeIntervalSince(ownStart) < adoptWindow,
                   let previousStart = Calendar.current.date(byAdding: .day, value: -1, to: ownStart) {
                    buckets[SafeNumber.int(previousStart.timeIntervalSince1970), default: []].append(asset)
                }
            }
            return buckets
        }
        // 先同步登记 in-flight 再 await：并发的其它请求会直接等这一次查询，而不是各发一次
        for key in keys {
            dayAssetInflight[key] = Task { [runTask] in
                let buckets = await runTask.value
                return buckets[key] ?? []
            }
        }
        let buckets = await runTask.value
        for key in keys { dayAssetInflight.removeValue(forKey: key) }
        if Task.isCancelled { return }

        for key in keys where buckets[key] == nil {
            if dayAssetCache[key] == nil { dayAssetOrder.append(key) }
            dayAssetCache[key] = []
        }
        for (key, assets) in buckets {
            if dayAssetCache[key] == nil { dayAssetOrder.append(key) }
            dayAssetCache[key] = assets
        }
        while dayAssetOrder.count > dayAssetCacheLimit {
            let oldest = dayAssetOrder.removeFirst()
            dayAssetCache.removeValue(forKey: oldest)
        }
    }

    func invalidateCaches() {
        stintCache.removeAll()
        stayCache.removeAll()
        stayHasPhotoCache.removeAll()
        moveCache.removeAll()
        dayThumbCache.removeAll()
        firstThumbCache.removeAll()
        placeThumbCache.removeAll()
        heroImageCache.removeAll()
        frequentClaimedAssets.removeAll()
        frequentPlaceCache.removeAll()
        dayAssetCache.removeAll()
        dayAssetOrder.removeAll()
    }

    /// 相册内容变了（新增 / 删除 / 从 iCloud 下载到本地）时必须整体失效。
    /// 缓存键只覆盖停留时间、坐标与交通段几何，相册本身的变化不会让键变；
    /// 没有这条主动失效路径时，用户在相册里删掉照片后「有徽章没照片」会一直存在，
    /// 刚拍的照片也要重启 App 才会出现在停留卡片上。
    func libraryDidChange() {
        libraryChangeTask?.cancel()
        libraryChangeTask = Task { [weak self] in
            // 去抖：批量导入 / iCloud 同步期间 photoLibraryDidChange 会连续触发很多次，
            // 每次都立刻清缓存会让正在显示的页面反复重查相册（PhotoKit 每次查询约 1 秒）。
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.invalidateCaches()
        }
    }

    /// Fetches a crisp high-resolution image (downloading from iCloud if needed) for full-bleed hero banners.
    func highResImage(forAssetID assetID: String, maxSize: CGSize = CGSize(width: 1400, height: 1400)) async -> UIImage? {
        if let cached = heroImageCache[assetID] { return cached }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        let img = await requestHighRes(asset: asset, size: maxSize)
        if let img {
            if heroImageCache.count > 12 { heroImageCache.removeAll() }
            heroImageCache[assetID] = img
        }
        return img
    }

    /// Fetches a representative photo actually taken near a MustSeePlace on `date`:
    /// 1) Prioritizes GPS-tagged photos within `max(place.radius * 1000, 2000)` meters of `place.location`.
    /// 2) Falls back to untagged (no-GPS) photos taken within ±20 minutes of `date`.
    /// 3) Never picks a photo whose GPS coordinate is elsewhere; returns `nil` to fall back to the place icon.
    func placePhotoItem(for place: MustSeePlace, around date: Date) async -> PhotoPreviewItem? {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: date)
        let key = "\(place.id)-\(Int(dayStart.timeIntervalSince1970))"
        if let cached = placeThumbCache[key] {
            return cached
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }

        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", dayStart as NSDate, dayEnd.addingTimeInterval(PhotoFootprints.gpsTimestampAdoptWindow) as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        options.fetchLimit = 200
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        guard assets.count > 0 else {
            if placeThumbCache.count > 200 { placeThumbCache.removeAll() }
            // ⚠️ 负缓存必须用 updateValue：`placeThumbCache` 的 Value 本身是 Optional，
            // 下标赋 nil 等于**删除键**，导致「该地点没有照片」永远不进缓存、每次重跑都重扫相册。
            placeThumbCache.updateValue(nil, forKey: key)
            return nil
        }

        let center = place.location
        let maxDistance = max(place.radius * 1000.0, 2_000.0)
        let requireLocation = Self.locatedOnly
        var gpsMatched: [PHAsset] = []
        var untaggedNearTime: [PHAsset] = []

        for i in 0..<assets.count {
            let asset = assets.object(at: i)
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            let dates = Self.candidateDates(of: asset)
            guard dates.contains(where: { $0 >= dayStart && $0 < dayEnd }) else { continue }
            if place.countryCode != nil {
                if !requireLocation || Self.hasValidLocation(asset.location) {
                    gpsMatched.append(asset)
                }
            } else if Self.hasValidLocation(asset.location), let loc = asset.location {
                if loc.distance(from: center) <= maxDistance {
                    gpsMatched.append(asset)
                }
            } else if !requireLocation, dates.contains(where: { abs($0.timeIntervalSince(date)) <= 1_200 }) {
                untaggedNearTime.append(asset)
            }
        }

        let candidates = !gpsMatched.isEmpty ? gpsMatched : untaggedNearTime
        guard !candidates.isEmpty else {
            if placeThumbCache.count > 200 { placeThumbCache.removeAll() }
            // 见上方说明：负缓存必须用 updateValue，否则下标赋 nil 会删除键。
            placeThumbCache.updateValue(nil, forKey: key)
            return nil
        }

        let chosen = candidates[candidates.count / 2]
        let img = await requestThumb(asset: chosen, size: CGSize(width: 200, height: 200))
        let item = img.map {
            PhotoPreviewItem(
                id: chosen.localIdentifier,
                assetID: chosen.localIdentifier,
                thumbnail: $0,
                caption: "\(place.name) · \(Formatters.dayTitle(date))"
            )
        }
        if placeThumbCache.count > 200 { placeThumbCache.removeAll() }
        placeThumbCache[key] = item
        return item
    }

    func dayPhotoItem(around date: Date, caption: String? = nil) async -> PhotoPreviewItem? {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: date)
        let key = "\(Int(dayStart.timeIntervalSince1970))"
        if let cached = dayThumbCache[key] {
            return PhotoPreviewItem(id: cached.id, assetID: cached.assetID, thumbnail: cached.thumbnail, caption: caption ?? cached.caption)
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }

        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", dayStart as NSDate, dayEnd.addingTimeInterval(PhotoFootprints.gpsTimestampAdoptWindow) as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        options.fetchLimit = 60
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        let requireLocation = Self.locatedOnly
        var candidates: [PHAsset] = []
        for i in 0..<assets.count {
            let asset = assets.object(at: i)
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            guard Self.candidateDates(of: asset).contains(where: { $0 >= dayStart && $0 < dayEnd }) else { continue }
            if !requireLocation || Self.hasValidLocation(asset.location) {
                candidates.append(asset)
            }
        }
        guard !candidates.isEmpty else { return nil }
        let chosen = candidates[candidates.count / 2]
        if let img = await requestThumb(asset: chosen, size: CGSize(width: 200, height: 200)) {
            let item = PhotoPreviewItem(id: chosen.localIdentifier, assetID: chosen.localIdentifier, thumbnail: img, caption: caption ?? Formatters.dayTitle(date))
            if dayThumbCache.count > 120 { dayThumbCache.removeAll() }
            dayThumbCache[key] = item
            return item
        }
        return nil
    }

    func dayThumbnail(around date: Date) async -> UIImage? {
        await dayPhotoItem(around: date)?.thumbnail
    }

    /// 「常去的地方」的一次到访：起止时间 + 这次的停留坐标。
    /// 同一个地点名下的多次到访坐标会有几十到几百米偏差，
    /// 只拿「最近一次」的坐标去比距离，会把其它几次到访时拍的照片全部判成「不在附近」。
    struct FrequentVisit: Sendable {
        let arrival: Date
        let departure: Date?
        let latitude: Double
        let longitude: Double
    }

    /// 为「常去的地方」卡片挑一张真正属于该地点的照片。
    /// 规则（按优先级）：
    /// 1) 在该地点的各个到访日里，找 GPS 坐标离**任意一次到访坐标** 150m 内的照片，取最近的一张；
    /// 2) 逐级放宽到 500m、2km；
    /// 3) 都没有才用「没有 GPS、且拍摄时间落在某次到访的停留时段内」的照片；
    /// 4) 带 GPS 但在 2km 之外的照片一律不采用 —— 旧实现兜底半径是 50km，
    ///    会把别的点位的照片张冠李戴（渡头埠87号那类问题）。
    /// 同时跳过已被其它地点占用的照片，避免多个地点显示同一张图。
    ///
    /// ⚠️ 三个曾经导致「某个地点永远不显示照片」的坑，改动时不要回退：
    /// - 持久化的 assetID 复用失败时**必须清掉记录**再回落到完整扫描，否则每次启动都走同一条失败路径；
    /// - 距离要跟所有到访坐标比最小值，不是只比最近一次；
    /// - 候选要按优先级排队逐张尝试取图，选中一张取不到图时换下一张，而不是整张卡片空白。
    func frequentPlacePhotoItem(
        placeID: String,
        visits: [FrequentVisit],
        caption: String? = nil
    ) async -> PhotoPreviewItem? {
        if let cached = frequentPlaceCache[placeID] {
            return cached.map { PhotoPreviewItem(id: $0.id, assetID: $0.assetID, thumbnail: $0.thumbnail, caption: caption ?? $0.caption) }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        guard !visits.isEmpty else { return nil }
        let t0 = CFAbsoluteTimeGetCurrent()

        let tiers: [CLLocationDistance] = [150, 500, 2_000]
        let widest = tiers[tiers.count - 1]
        let requireLocation = Self.locatedOnly
        let takenByOthers = Set(frequentClaimedAssets.filter { $0.key != placeID }.values)

        // 上次选中的照片优先复用：跳过整轮 PHAsset 扫描，冷启动直接秒出。
        // 复用前必须重新校验它仍然属于这个地点 —— 旧版本（50km 兜底时代）存下来的
        // assetID 可能是张冠李戴的别的点位的照片，那种照片能正常取图，不校验就会一直错下去。
        // 复用失败（照片被删 / 已被别的地点占用 / 不再属于这里 / 取不到图）时必须忘掉这条记录
        // 并回落到完整扫描，否则这个地点会永远停在「没有照片」的状态。
        if let savedID = frequentAssetIDs[placeID], !takenByOthers.contains(savedID) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [savedID], options: nil)
            if let asset = fetched.firstObject,
               Self.belongsToPlace(asset: asset, visits: visits, widest: widest, requireLocation: requireLocation),
               let img = await loadAnyThumb(asset) {
                return makeFrequentItem(placeID: placeID, asset: asset, image: img, caption: caption)
            }
            forgetFrequentAsset(placeID)
        }

        let cal = Calendar.current
        // 每次到访覆盖「到达日 → 离开日」（最多 4 天），跨夜停留时离开日拍的照片也要扫到。
        var dayStarts: [Date] = []
        var seenDays = Set<Int>()
        for v in visits {
            let first = cal.startOfDay(for: v.arrival)
            let last = cal.startOfDay(for: max(v.departure ?? v.arrival, v.arrival))
            var cursor = first
            var guardCount = 0
            while cursor <= last, guardCount < 4 {
                if seenDays.insert(Int(cursor.timeIntervalSince1970)).inserted { dayStarts.append(cursor) }
                guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = next
                guardCount += 1
            }
        }
        guard !dayStarts.isEmpty else { return nil }
        let scanDays = Array(dayStarts.sorted(by: >).prefix(24))

        var tierCandidates: [[(asset: PHAsset, dist: CLLocationDistance)]] = Array(repeating: [], count: tiers.count)
        var untaggedCandidates: [(asset: PHAsset, dt: TimeInterval)] = []

        // 按「最近到访日 → 更早」逐天查询：每天一次查询，保证那一天的候选一条不漏。
        // ⚠️ 不能图省事改成「整段日期范围 + fetchLimit N」—— 到访跨度长、相册照片多时，
        // 倒序取前 N 条根本覆盖不到较早的那天，结果就是「这个地点彻底不显示照片」（渡头埠87号）。
        // 提速靠的是提前终止：150m 内攒够候选就不再往下扫更早的日子，绝大多数情况只查 1 天。
        // 走 `dayAssets` 按天缓存：同一天的多个常去地点共用一次相册查询。
        dayScan: for dayStart in scanDays {
            let assets = await dayAssets(for: dayStart)
            guard !assets.isEmpty else { continue }

            for asset in assets {
                guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
                if takenByOthers.contains(asset.localIdentifier) { continue }
                // dayAssets 的 fetch 上界放宽了 3 小时（Δ 规则），这里按候选时间过滤回当天。
                let dates = Self.candidateDates(of: asset)
                guard dates.contains(where: { $0 >= dayStart && $0 < dayStart.addingTimeInterval(86_400) }) else { continue }

                if Self.hasValidLocation(asset.location), let loc = asset.location {
                    // 跟所有到访坐标比，取最近的一次 —— 同名地点多次到访的坐标并不完全相同
                    let minDist = Self.minDistance(from: loc, to: visits)
                    // 2km 之外一律不采用：宁可空着，也不要拿别的点位的照片充数
                    guard minDist <= widest else { continue }
                    for t in tiers.indices where minDist <= tiers[t] {
                        tierCandidates[t].append((asset, minDist))
                        break
                    }
                } else if !requireLocation {
                    // 无 GPS 照片：拍摄时间必须落在某次到访的停留时段内（前后各放宽 30 分钟）。
                    // 旧实现只比「到达时刻 ±30 分钟」，到了之后过几小时拍的照片全部被拒。
                    let dt = dates.compactMap { Self.stayWindowDelta(for: $0, in: visits) }.min()
                    if let dt {
                        untaggedCandidates.append((asset, dt))
                    }
                }
            }
            // 150m 内已经攒够候选，更早的日子不可能更好了
            if tierCandidates[0].count >= 3 { break dayScan }
        }

        // 按优先级排队：150m → 500m → 2km → 无 GPS，逐张尝试取图。
        // 选中一张取不到图（照片只在 iCloud 且下载失败等）时换下一张，而不是整张卡片空白。
        var ordered: [PHAsset] = []
        for t in tiers.indices {
            ordered.append(contentsOf: tierCandidates[t].sorted { $0.dist < $1.dist }.prefix(4).map { $0.asset })
        }
        ordered.append(contentsOf: untaggedCandidates.sorted { $0.dt < $1.dt }.prefix(3).map { $0.asset })

        let scanMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        for asset in ordered {
            guard let img = await loadAnyThumb(asset) else { continue }
            let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if totalMs > 500 {
                wtPerfLog(
                    "常去地点照片慢",
                    String(format: "%@ 共%.0fms · 扫描%.0fms(扫%d天) · 取图%.0fms · 候选%d",
                           caption ?? placeID, totalMs, scanMs, scanDays.count,
                           totalMs - scanMs, ordered.count)
                )
            }
            return makeFrequentItem(placeID: placeID, asset: asset, image: img, caption: caption)
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if totalMs > 500 {
            wtPerfLog(
                "常去地点照片慢",
                String(format: "%@ 共%.0fms · 扫描%.0fms(扫%d天) · 候选%d 全部取图失败",
                       caption ?? placeID, totalMs, scanMs, scanDays.count, ordered.count)
            )
        }
        if frequentPlaceCache.count > 160 { frequentPlaceCache.removeAll() }
        // 见上方说明：负缓存必须用 updateValue，否则下标赋 nil 会删除键。
        frequentPlaceCache.updateValue(nil, forKey: placeID)
        return nil
    }

    /// 先拿本地缩略图（秒出），本地没有再允许联网拿一张小的顶上。
    /// iCloud 照片本地只有极小缩略图，请求大尺寸且禁网会直接返回 nil。
    private func loadAnyThumb(_ asset: PHAsset) async -> UIImage? {
        let size = CGSize(width: 200, height: 200)
        if let img = await requestThumb(asset: asset, size: size) { return img }
        return await requestThumbAllowNetwork(asset: asset, size: size)
    }

    private func makeFrequentItem(placeID: String, asset: PHAsset, image: UIImage, caption: String?) -> PhotoPreviewItem {
        let item = PhotoPreviewItem(
            id: asset.localIdentifier,
            assetID: asset.localIdentifier,
            thumbnail: image,
            caption: caption ?? Formatters.dayTitle(asset.creationDate ?? Date())
        )
        frequentClaimedAssets[placeID] = asset.localIdentifier
        // 记住这次的选择，下次打开直接按 ID 取图，不再重扫相册
        if frequentAssetIDs[placeID] != asset.localIdentifier {
            frequentAssetIDs[placeID] = asset.localIdentifier
            UserDefaults.standard.set(frequentAssetIDs, forKey: Self.frequentAssetStoreKey)
        }
        if frequentPlaceCache.count > 160 { frequentPlaceCache.removeAll() }
        frequentPlaceCache[placeID] = item
        return item
    }

    /// 忘掉某个地点记住的照片 ID —— 复用失败后必须调用，否则会一直卡在同一条失败路径上。
    private func forgetFrequentAsset(_ placeID: String) {
        guard frequentAssetIDs.removeValue(forKey: placeID) != nil else { return }
        UserDefaults.standard.set(frequentAssetIDs, forKey: Self.frequentAssetStoreKey)
    }

    /// 照片坐标到「任意一次到访坐标」的最近距离。
    /// 同名地点多次到访的坐标会有几十到几百米偏差，只比最近一次会把其它几次拍的照片全判成不在附近。
    private static func minDistance(from location: CLLocation, to visits: [FrequentVisit]) -> CLLocationDistance {
        var minDist = CLLocationDistance.greatestFiniteMagnitude
        for v in visits {
            let d = location.distance(from: CLLocation(latitude: v.latitude, longitude: v.longitude))
            if d < minDist { minDist = d }
        }
        return minDist
    }

    /// 无 GPS 照片的拍摄时间是否落在某次到访的停留时段内（前后各放宽 30 分钟）。
    /// 返回到时段边界的距离，用于在多个候选之间挑最贴近的一张；不在任何时段内返回 nil。
    /// 停留没有离开时间时按 4 小时估算 —— 只比「到达时刻 ±30 分钟」会把到了之后拍的照片全拒掉。
    private static func stayWindowDelta(for created: Date, in visits: [FrequentVisit]) -> TimeInterval? {
        var bestDt: TimeInterval?
        for v in visits {
            let start = v.arrival.addingTimeInterval(-1_800)
            let end = (v.departure ?? v.arrival.addingTimeInterval(4 * 3_600)).addingTimeInterval(1_800)
            guard created >= start, created <= end else { continue }
            let d = min(abs(created.timeIntervalSince(start)), abs(created.timeIntervalSince(end)))
            if let cur = bestDt {
                if d < cur { bestDt = d }
            } else {
                bestDt = d
            }
        }
        return bestDt
    }

    /// 复用的老照片是否仍然属于这个地点（与扫描阶段同一套规则，避免旧版本存下的张冠李戴一直错下去）。
    private static func belongsToPlace(
        asset: PHAsset,
        visits: [FrequentVisit],
        widest: CLLocationDistance,
        requireLocation: Bool
    ) -> Bool {
        guard !asset.mediaSubtypes.contains(.photoScreenshot) else { return false }
        if hasValidLocation(asset.location), let loc = asset.location {
            return minDistance(from: loc, to: visits) <= widest
        }
        guard !requireLocation else { return false }
        return candidateDates(of: asset).contains { stayWindowDelta(for: $0, in: visits) != nil }
    }

    /// 把已选中的照片换成更清晰的版本。iCloud 照片本地只有极小缩略图，
    /// 必须允许联网才能拿到清晰图；失败时返回 nil，调用方保留原来的缩略图。
    /// 传入 `frequentPlaceID` 时会把清晰版写回缓存，卡片重建/滚动回来时不用重新下载。
    func clearerPhotoItem(_ item: PhotoPreviewItem, size: CGSize, frequentPlaceID: String? = nil) async -> PhotoPreviewItem? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        guard let assetID = item.assetID else { return nil }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        guard let img = await requestHighRes(asset: asset, size: size) else { return nil }
        let clear = PhotoPreviewItem(id: item.id, assetID: assetID, thumbnail: img, caption: item.caption)
        if let frequentPlaceID, frequentPlaceCache[frequentPlaceID] != nil {
            frequentPlaceCache[frequentPlaceID] = clear
        }
        return clear
    }

    /// 按日期 + 地理坐标为「第一次」条目匹配专属缩略图，避免同一天途经多个城市时重复显示同一张照片。
    func firstThumbnail(around date: Date, latitude: Double?, longitude: Double?, maxDistanceMeters: CLLocationDistance = 50_000) async -> UIImage? {
        guard let lat = latitude, let lon = longitude else {
            return await dayThumbnail(around: date)
        }
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: date)
        let cacheKey = "\(Int(dayStart.timeIntervalSince1970))_\(Int((lat * 100).rounded()))_\(Int((lon * 100).rounded()))_\(Int(maxDistanceMeters))_\(Int(date.timeIntervalSince1970 / 1800))"
        if let cached = firstThumbCache[cacheKey] {
            return cached
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }

        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", dayStart as NSDate, dayEnd.addingTimeInterval(PhotoFootprints.gpsTimestampAdoptWindow) as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        options.fetchLimit = 200
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        guard assets.count > 0 else {
            if firstThumbCache.count > 240 { firstThumbCache.removeAll() }
            // 见上方说明：负缓存必须用 updateValue，否则下标赋 nil 会删除键。
            firstThumbCache.updateValue(nil, forKey: cacheKey)
            return nil
        }

        let target = CLLocation(latitude: lat, longitude: lon)
        let requireLocation = Self.locatedOnly
        var bestGPS: (asset: PHAsset, dist: CLLocationDistance, dt: TimeInterval)?
        var bestUntagged: (asset: PHAsset, dt: TimeInterval)?

        for i in 0..<assets.count {
            let asset = assets.object(at: i)
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            let dates = Self.candidateDates(of: asset)
            guard dates.contains(where: { $0 >= dayStart && $0 < dayEnd }) else { continue }
            let dt = dates.map { abs($0.timeIntervalSince(date)) }.min() ?? TimeInterval.greatestFiniteMagnitude
            // [第一轮修复] 统一使用 hasValidLocation 排除 (0, 0) 空 EXIF 坐标壁纸
            if Self.hasValidLocation(asset.location), let loc = asset.location {
                let dist = loc.distance(from: target)
                if dist <= maxDistanceMeters {
                    if let cur = bestGPS {
                        if dist < cur.dist - 200 || (abs(dist - cur.dist) <= 200 && dt < cur.dt) {
                            bestGPS = (asset, dist, dt)
                        }
                    } else {
                        bestGPS = (asset, dist, dt)
                    }
                }
            } else if !requireLocation, dt <= 1_800 {
                if bestUntagged == nil || dt < bestUntagged!.dt {
                    bestUntagged = (asset, dt)
                }
            }
        }

        guard let chosen = bestGPS?.asset ?? bestUntagged?.asset else {
            if firstThumbCache.count > 240 { firstThumbCache.removeAll() }
            // 见上方说明：负缓存必须用 updateValue，否则下标赋 nil 会删除键。
            firstThumbCache.updateValue(nil, forKey: cacheKey)
            return nil
        }
        let img = await requestThumb(asset: chosen, size: CGSize(width: 200, height: 200))
        if firstThumbCache.count > 240 { firstThumbCache.removeAll() }
        firstThumbCache[cacheKey] = img
        return img
    }

    func stintPhotoItem(for stint: CityStint, among peerStints: [CityStint] = []) async -> (item: PhotoPreviewItem?, count: Int) {
        if peerStints.isEmpty, let cached = stintCache[stint.id], cached.item != nil || cached.count == 0 {
            return cached
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return (nil, 0)
        }
        let t0 = CFAbsoluteTimeGetCurrent()

        let windowStart = stint.start.addingTimeInterval(-900)
        let rawEnd = max(stint.end, stint.start).addingTimeInterval(900)
        let windowEnd = min(rawEnd, stint.start.addingTimeInterval(7 * 86_400))

        // 走按天索引：同城多次到访、多个城区卡片共用同一天的相册查询结果
        let assets = await self.assets(from: windowStart, to: windowEnd, limit: 200)
        let tFetch = CFAbsoluteTimeGetCurrent()
        let requireLocation = Self.locatedOnly
        let stintCenter = CLLocation(latitude: stint.latitude, longitude: stint.longitude)
        let peers = peerStints.count > 1 ? peerStints : []
        var candidates: [PHAsset] = []
        for asset in assets {
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            let fitsLocation: Bool
            // [第一轮修复] 严格校验有效非零坐标，防止带 (0, 0) 坐标的网络图片混入城市到访记录
            if Self.hasValidLocation(asset.location), let loc = asset.location {
                // 兼容新疆/内蒙古等地级市大跨度（如阿克苏地区常超 200km）
                fitsLocation = loc.distance(from: stintCenter) <= 250_000
            } else {
                fitsLocation = !requireLocation
            }
            guard fitsLocation else { continue }
            if !peers.isEmpty, let bestID = Self.bestMatchingStintID(for: asset, among: peers, locatedOnly: requireLocation), bestID != stint.id {
                continue
            }
            candidates.append(asset)
        }
        let count = candidates.count
        guard count > 0 else {
            let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if totalMs > 400 {
                wtPerfLog(
                    "城区照片慢",
                    String(format: "%@ 共%.0fms · 无候选 · 相册查询%.0fms(%d张)",
                           stint.city, totalMs, (tFetch - t0) * 1000, assets.count)
                )
            }
            if stintCache.count > 160 { stintCache.removeAll() }
            stintCache[stint.id] = (nil, 0)
            return (nil, 0)
        }

        // 从中间向外依次尝试本地缩略图缓存（最多试 8 张），避免刚好抽到一张仅在 iCloud 的照片就变空白
        let mid = count / 2
        var tryOrder: [Int] = [mid]
        for step in 1...min(4, count) {
            if mid - step >= 0 { tryOrder.append(mid - step) }
            if mid + step < count { tryOrder.append(mid + step) }
            if tryOrder.count >= 8 { break }
        }

        var chosenAsset = candidates[mid]
        var thumb: UIImage?
        for idx in tryOrder {
            if let img = await requestThumb(asset: candidates[idx], size: CGSize(width: 180, height: 180)) {
                chosenAsset = candidates[idx]
                thumb = img
                break
            }
        }
        if thumb == nil {
            thumb = await requestThumbAllowNetwork(asset: chosenAsset, size: CGSize(width: 180, height: 180))
        }

        let item = thumb.map {
            PhotoPreviewItem(id: chosenAsset.localIdentifier, assetID: chosenAsset.localIdentifier, thumbnail: $0, caption: "\(stint.city) · \(stint.dateRangeText)")
        }
        let res = (item, count)
        if item != nil {
            if stintCache.count > 160 { stintCache.removeAll() }
            stintCache[stint.id] = res
        }
        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if totalMs > 400 {
            let fetchMs = (tFetch - t0) * 1000
            wtPerfLog(
                "城区照片慢",
                String(format: "%@ 共%.0fms · 相册查询%.0fms(%d张) · 取图%.0fms · 候选%d",
                       stint.city, totalMs, fetchMs, assets.count, totalMs - fetchMs, count)
            )
        }
        return res
    }

    private static func stintTimeDistance(from date: Date, to stint: CityStint) -> TimeInterval {
        let end = max(stint.end, stint.start)
        if date < stint.start { return stint.start.timeIntervalSince(date) }
        if date > end { return date.timeIntervalSince(end) }
        return 0
    }

    /// Assigns each photo exclusively to the single closest CityStint (GPS distance first, then time) so adjacent cities never show duplicate photos.
    private static func bestMatchingStintID(for asset: PHAsset, among stints: [CityStint], locatedOnly: Bool) -> String? {
        let dates = Self.candidateDates(of: asset)
        guard !dates.isEmpty else { return nil }
        let hasLoc = hasValidLocation(asset.location)
        let candidates = stints.filter { s in
            guard minStintTimeDistance(from: dates, to: s) <= 900 else { return false }
            if hasLoc, let loc = asset.location {
                return loc.distance(from: CLLocation(latitude: s.latitude, longitude: s.longitude)) <= 50_000
            }
            return !locatedOnly
        }
        guard !candidates.isEmpty else { return nil }
        if hasLoc, let loc = asset.location {
            return candidates.min { a, b in
                let da = loc.distance(from: CLLocation(latitude: a.latitude, longitude: a.longitude))
                let db = loc.distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
                if abs(da - db) > 50 { return da < db }
                let ta = minStintTimeDistance(from: dates, to: a)
                let tb = minStintTimeDistance(from: dates, to: b)
                if abs(ta - tb) > 1 { return ta < tb }
                return a.start < b.start
            }?.id
        }
        return candidates.min { a, b in
            let ta = minStintTimeDistance(from: dates, to: a)
            let tb = minStintTimeDistance(from: dates, to: b)
            if abs(ta - tb) > 1 { return ta < tb }
            return a.start < b.start
        }?.id
    }

    func thumbnail(for stint: CityStint) async -> (image: UIImage?, count: Int) {
        let r = await stintPhotoItem(for: stint)
        return (r.item?.thumbnail, r.count)
    }

    func stayPhotoItems(
        for stay: Stay,
        among dayStays: [Stay] = [],
        moves: [MoveSpan] = [],
        onPartial: (@Sendable ([PhotoPreviewItem]) -> Void)? = nil
    ) async -> [PhotoPreviewItem] {
        let peers = Self.peerStays(of: stay, among: dayStays)
        // 缓存键必须带上当天所有停留与交通段的时间：改过某条停留的时间后照片归属会变，
        // 只按「停留数量」做键会直接命中旧结果（表现就是改完时间照片不刷新）。
        let cacheKey = "\(stay.id.uuidString)|\(Self.staysKey(peers))|\(Self.movesKey(moves))"
        if let cached = stayCache[cacheKey] { return cached }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        let t0 = CFAbsoluteTimeGetCurrent()

        let pad: TimeInterval = 120
        let start = stay.arrival.addingTimeInterval(-pad)
        let rawEnd = Self.effectiveEnd(of: stay)
        let end = rawEnd.addingTimeInterval(pad)
        // 走按天索引：同一天无论有多少个停留点/行程段，相册只查一次
        let assets = await self.assets(from: start, to: end, limit: 80)
        let tFetch = CFAbsoluteTimeGetCurrent()
        let requireLocation = Self.locatedOnly
        let cap = "\(stay.displayName) · \(Formatters.dayTitle(stay.arrival))"
        // 先把过滤做完挑出候选，再并发取缩略图。
        // 旧实现是在循环里一张一张 `await requestThumb`，36 张就是 36 次串行 IPC，时间线要等很久才出图。
        var candidates: [PHAsset] = []
        for asset in assets {
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            guard Self.owner(of: asset, stays: peers, moves: moves, locatedOnly: requireLocation) == .stay(stay.id) else { continue }
            candidates.append(asset)
            if candidates.count >= 36 { break }
        }
        let tFilter = CFAbsoluteTimeGetCurrent()
        let items = await loadThumbItems(candidates, size: CGSize(width: 200, height: 200), caption: cap, onPartial: onPartial)
        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if totalMs > 500 {
            wtPerfLog(
                "时间线照片慢",
                String(format: "%@ 共%.0fms · 相册查询%.0fms(%d张) · 过滤%.0fms(候选%d) · 取图%.0fms(%d张) · 同日停留%d个",
                       stay.displayName, totalMs,
                       (tFetch - t0) * 1000, assets.count,
                       (tFilter - tFetch) * 1000, candidates.count,
                       (CFAbsoluteTimeGetCurrent() - tFilter) * 1000, items.count,
                       dayStays.count)            )
        }
        if stayCache.count > 160 { stayCache.removeAll() }
        // 取消时不能写缓存：截断/空结果一旦落缓存，本会话内该停留点就再也拿不到完整照片。
        guard !Task.isCancelled else { return items }
        stayCache[cacheKey] = items
        return items
    }

    /// 照片可以拿来匹配的时间：Δ 规则修正后的「有效时间」+ 相册原始 `creationDate`。
    ///
    /// ⚠️ 两者都要留。库里的停留点可能是旧版本（按 `creationDate`）导入的，也可能是新版本
    /// （按有效时间）导入的，App 无法区分；只按其中一种匹配，另一批照片就会整屏消失
    /// —— 表现为「1.9.16 能看到照片，换新包后同一批照片不见了」。
    /// 顺序固定为 [有效时间, creationDate]，归属判定优先用有效时间。
    /// 配套：按天 fetch 的上界放宽 `gpsTimestampAdoptWindow`，再按候选时间过滤回当天。
    static func candidateDates(of asset: PHAsset) -> [Date] {
        guard let created = asset.creationDate else { return [] }
        let resolved = PhotoFootprints.resolvePhotoTime(for: asset, assetDate: created)
        return resolved == created ? [created] : [resolved, created]
    }

    /// 候选时间里离某个停留最近的时间差（候选为空时返回无穷大）。
    private static func minTimeDistance(from dates: [Date], to stay: Stay) -> TimeInterval {
        var best = TimeInterval.greatestFiniteMagnitude
        for date in dates {
            let dt = timeDistance(from: date, to: stay)
            if dt < best { best = dt }
        }
        return best
    }

    /// 候选时间里离某个城区到访最近的时间差（候选为空时返回无穷大）。
    private static func minStintTimeDistance(from dates: [Date], to stint: CityStint) -> TimeInterval {
        var best = TimeInterval.greatestFiniteMagnitude
        for date in dates {
            let dt = stintTimeDistance(from: date, to: stint)
            if dt < best { best = dt }
        }
        return best
    }

    private static func effectiveEnd(of stay: Stay) -> Date {
        // 单张照片导入的停留是 `departure == arrival`（零宽）。若照实返回，`owner()` 的严格区间
        // 就退化成「照片时间必须与到达时刻浮点精确相等」，几乎永不命中，照片会被相邻交通段抢走，
        // 表现为卡片上有照片徽章却一张缩略图都出不来。这里统一给 60 秒最小窗口，
        // 与 PhotoFootprints 里 `max(departure, arrival + 60)` 的既有口径保持一致。
        if let dep = stay.departure { return max(dep, stay.arrival.addingTimeInterval(60)) }
        return min(max(Date(), stay.arrival), stay.arrival.addingTimeInterval(86_400))
    }

    private static func timeDistance(from date: Date, to stay: Stay) -> TimeInterval {
        let end = effectiveEnd(of: stay)
        if date < stay.arrival { return stay.arrival.timeIntervalSince(date) }
        if date > end { return date.timeIntervalSince(end) }
        return 0
    }

    /// 把一张照片唯一归属给最合适的那条停留（先比 GPS 距离，再比时间），避免同一张照片在相邻停留重复出现。
    /// - Parameter insideOnly: 只认「候选时间确实落在停留的到达~离开区间内」的停留；
    ///   为 false 时放宽到「离停留不超过 120 秒」，用于落在所有条目空隙里的照片。
    private static func bestMatchingStayID(for asset: PHAsset, among stays: [Stay], locatedOnly: Bool, insideOnly: Bool = false) -> UUID? {
        let dates = Self.candidateDates(of: asset)
        guard !dates.isEmpty else { return nil }
        let candidates = stays.filter { s in
            let inTime = insideOnly
                ? dates.contains { $0 >= s.arrival && $0 <= effectiveEnd(of: s) }
                : minTimeDistance(from: dates, to: s) <= 120
            return inTime && belongs(photoAt: asset.location, to: s.location, locatedOnly: locatedOnly)
        }
        guard !candidates.isEmpty else { return nil }
        if let loc = asset.location {
            return candidates.min { a, b in
                let da = loc.distance(from: a.location)
                let db = loc.distance(from: b.location)
                if abs(da - db) > 15 { return da < db }
                let ta = minTimeDistance(from: dates, to: a)
                let tb = minTimeDistance(from: dates, to: b)
                if abs(ta - tb) > 1 { return ta < tb }
                return a.arrival < b.arrival
            }?.id
        }
        return candidates.min { a, b in
            let ta = minTimeDistance(from: dates, to: a)
            let tb = minTimeDistance(from: dates, to: b)
            if abs(ta - tb) > 1 { return ta < tb }
            return a.arrival < b.arrival
        }?.id
    }

    /// 当天参与归属判定的停留：调用方没传就只用这一条；传了但里面没有这一条就补上。
    private static func peerStays(of stay: Stay, among dayStays: [Stay]) -> [Stay] {
        guard !dayStays.isEmpty else { return [stay] }
        return dayStays.contains(where: { $0.id == stay.id }) ? dayStays : dayStays + [stay]
    }

    /// 停留时间 + 坐标签名（缓存键与视图 `.task(id:)` 共用）。
    /// 时间一变，照片归属要重算；坐标也要带上：归属按「照片离停留点 500 米内」判断，
    /// 手动纠偏坐标后只改经纬度，时间签名不变，继续命中旧缓存会显示纠偏前的照片。
    static func staysKey(_ stays: [Stay]) -> String {
        stays.map { stay in
            let arrival = SafeNumber.int(stay.arrival.timeIntervalSince1970)
            let departure = stay.departure.map { String(SafeNumber.int($0.timeIntervalSince1970)) } ?? "open"
            return "\(stay.id.uuidString):\(arrival)-\(departure):"
                + "\(stay.latitude.bitPattern):\(stay.longitude.bitPattern)"
        }.joined(separator: ",")
    }

    /// 交通段时间 + 几何签名（缓存键与视图 `.task(id:)` 共用）。
    /// 轨迹点坐标参与照片归属，只带 ID / 起止时间会让编辑坐标后继续命中旧归属。
    /// `distance` 也要带上：多段行程时间重叠时按里程长短决定照片归谁，里程变了归属可能跟着变。
    static func movesKey(_ moves: [MoveSpan]) -> String {
        moves.map { move in
            "\(move.id):\(SafeNumber.int(move.start.timeIntervalSince1970))-"
                + "\(SafeNumber.int(move.end.timeIntervalSince1970)):"
                + "\(move.distance.bitPattern):\(move.geometryKey)"
        }.joined(separator: ",")
    }

    /// 一张照片归谁。
    enum PhotoOwner: Equatable {
        case stay(UUID)
        case move(String)
        case none
    }

    /// 照片是否在这段交通的轨迹线附近（按「点到折线」的最近距离算，不是只比顶点）。
    /// 照片没有定位、或这段交通本身没有轨迹点（地铁 / 仅停留模式）时不做判断，沿用按时间归属。
    private static func isNearTrack(_ location: CLLocation?, points: [TrackPoint]) -> Bool {
        guard let location, hasValidLocation(location), !points.isEmpty else { return true }
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        let metersPerDegree = 111_320.0
        let lonScale = metersPerDegree * cos(lat * .pi / 180)
        let limit = trackRadius * trackRadius
        var previous: (x: Double, y: Double)?
        for point in points {
            let x = (point.longitude - lon) * lonScale
            let y = (point.latitude - lat) * metersPerDegree
            if x * x + y * y <= limit { return true }
            if let prev = previous {
                // 点到线段的最近距离：补线 / 飞行这类只有几个点、点之间隔得很远的轨迹，
                // 照片落在两个点中间时不能因为离顶点远就被判成「不在沿途」。
                let dx = x - prev.x
                let dy = y - prev.y
                let lengthSquared = dx * dx + dy * dy
                if lengthSquared > 0 {
                    let t = max(0, min(1, -(prev.x * dx + prev.y * dy) / lengthSquared))
                    let px = prev.x + t * dx
                    let py = prev.y + t * dy
                    if px * px + py * py <= limit { return true }
                }
            }
            previous = (x, y)
        }
        return false
    }

    /// 一张照片的归属：**时间区间优先**。
    /// 1) 候选时间（有效时间 / 相册创建时间）落在某条停留的到达~离开区间内，且照片在停留点 500 米内 → 停留；
    /// 2) 否则落在某段交通的时间段内，且离这段交通的轨迹点不超过 `trackRadius` → 交通；
    /// 3) 两边都不落在（条目之间的空隙）才按旧的「±120 秒 + 500 米」就近归停留。
    ///
    /// 停留与交通共用这一个函数，两边不会同时认领同一张照片。
    /// 旧实现里停留按「±120 秒」认领、交通再把「离停留 180 秒内」的照片让给停留，
    /// 于是步行途中（到停留前 2 分钟）和乘车途中（离开停留后 1 分钟）拍的照片都被停留抢走。
    private static func owner(of asset: PHAsset, stays: [Stay], moves: [MoveSpan], locatedOnly: Bool) -> PhotoOwner {
        let dates = Self.candidateDates(of: asset)
        guard !dates.isEmpty else { return .none }
        if let stayID = bestMatchingStayID(for: asset, among: stays, locatedOnly: locatedOnly, insideOnly: true) {
            return .stay(stayID)
        }
        for date in dates {
            if let moveID = bestMatchingMoveID(for: date, among: moves, location: asset.location) {
                return .move(moveID)
            }
        }
        if let stayID = bestMatchingStayID(for: asset, among: stays, locatedOnly: locatedOnly) {
            return .stay(stayID)
        }
        return .none
    }

    struct MoveSpan: Sendable, Hashable {
        let id: String
        let start: Date
        let end: Date
        let distance: Double
        /// 这段交通的轨迹点：照片带定位时必须离轨迹点足够近才算「沿途拍的」，否则同一时间的两段行程会挂错。
        let points: [TrackPoint]
        /// 轨迹几何签名，只在创建 `MoveSpan` 时计算一次。
        let geometryKey: String

        init(id: String, start: Date, end: Date, distance: Double, points: [TrackPoint] = []) {
            self.id = id
            self.start = start
            self.end = end
            self.distance = distance
            self.points = points
            self.geometryKey = StintPhotoFetcher.trackGeometryKey(points)
        }
    }

    /// 对点数量与每个点的经纬度位模式做 SHA256。
    /// 不用 `Swift.Hasher`：它按进程随机化，而且 64 位哈希不适合作为跨视图的稳定缓存键。
    static func trackGeometryKey(_ points: [TrackPoint]) -> String {
        var data = Data()
        data.reserveCapacity(8 + points.count * 16)
        var count = UInt64(points.count).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        for point in points {
            var latitude = point.latitude.bitPattern.littleEndian
            var longitude = point.longitude.bitPattern.littleEndian
            withUnsafeBytes(of: &latitude) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &longitude) { data.append(contentsOf: $0) }
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 当多段移动行程在起止边界重合或时间重叠时，把每张照片唯一归属给最匹配的一段（优先严格落入区间内、其次距离更长），避免同一张照片在相邻行程重复出现
    private static func bestMatchingMoveID(for created: Date, among moves: [MoveSpan], location: CLLocation? = nil) -> String? {
        let candidates = moves.filter { move in
            guard created >= move.start && created <= move.end else { return false }
            return isNearTrack(location, points: move.points)
        }
        guard !candidates.isEmpty else { return nil }
        return candidates.min { a, b in
            let aStrict = created > a.start && created < a.end
            let bStrict = created > b.start && created < b.end
            if aStrict != bStrict { return aStrict }
            if abs(a.distance - b.distance) > 10 { return a.distance > b.distance }
            let aDur = a.end.timeIntervalSince(a.start)
            let bDur = b.end.timeIntervalSince(b.start)
            if abs(aDur - bDur) > 1 { return aDur > bDur }
            if a.start != b.start { return a.start < b.start }
            return a.id < b.id
        }?.id
    }

    /// 获取某段移动行程（乘车/步行/骑行）途中拍摄的沿途照片，自动排除已归属到当天停留点或其他移动段的照片避免重复显示
    func movePhotoItems(
        from start: Date,
        to end: Date,
        title: String,
        excluding dayStays: [Stay],
        moveID: String? = nil,
        among peerMoves: [MoveSpan] = [],
        onPartial: (@Sendable ([PhotoPreviewItem]) -> Void)? = nil
    ) async -> [PhotoPreviewItem] {
        let selfID = moveID ?? "self"
        let selfSpan = MoveSpan(id: selfID, start: start, end: end, distance: 0)
        // 参与归属判定的交通段：调用方没传就只看自己；传了但里面没有自己就补上。
        let spans: [MoveSpan]
        if peerMoves.isEmpty {
            spans = [selfSpan]
        } else if peerMoves.contains(where: { $0.id == selfID }) {
            spans = peerMoves
        } else {
            spans = peerMoves + [selfSpan]
        }
        // 缓存键带上停留与交通段的时间签名：停留时间改过之后，这段交通该显示哪些照片会变。
        let key = "\(selfID)|\(Self.staysKey(dayStays))|\(Self.movesKey(spans))"
        if let cached = moveCache[key] { return cached }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        guard end > start else { return [] }
        let t0 = CFAbsoluteTimeGetCurrent()
        // 走按天索引：同一天的行程段和停留点共用一次相册查询
        let assets = await self.assets(from: start, to: end, limit: 40)
        let tFetch = CFAbsoluteTimeGetCurrent()
        let requireLocation = Self.locatedOnly
        let cap = "\(title) · 沿途照片"
        // 同样改成「先过滤出候选，再并发取图」，避免 24 张缩略图串行等待
        var candidates: [PHAsset] = []
        for asset in assets {
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            // [第一轮修复] 开启「只显示带定位照片」时同步过滤 (0, 0) 等无效坐标图片
            if requireLocation && !Self.hasValidLocation(asset.location) { continue }
            // 归属判定与停留点共用同一个函数：落在停留时间段内的归停留，落在别的交通段的归别的交通段
            guard Self.owner(of: asset, stays: dayStays, moves: spans, locatedOnly: requireLocation) == .move(selfID) else { continue }
            candidates.append(asset)
            if candidates.count >= 24 { break }
        }
        let tFilter = CFAbsoluteTimeGetCurrent()
        let items = await loadThumbItems(candidates, size: CGSize(width: 200, height: 200), caption: cap, onPartial: onPartial)
        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if totalMs > 500 {
            wtPerfLog(
                "时间线照片慢",
                String(format: "%@ 共%.0fms · 相册查询%.0fms(%d张) · 过滤%.0fms(候选%d) · 取图%.0fms(%d张) · 同日停留%d个/行程%d段",
                       title, totalMs,
                       (tFetch - t0) * 1000, assets.count,
                       (tFilter - tFetch) * 1000, candidates.count,
                       (CFAbsoluteTimeGetCurrent() - tFilter) * 1000, items.count,
                       dayStays.count, peerMoves.count)
            )
        }
        if moveCache.count > 160 { moveCache.removeAll() }
        // 取消时不能写缓存：截断/空结果一旦落缓存，本会话内该行程段就再也拿不到完整照片。
        guard !Task.isCancelled else { return items }
        moveCache[key] = items
        return items
    }

    /// 并发拉取一批缩略图并按原顺序返回。
    /// 分批（每批 6 张）是为了不让 PhotoKit 同时处理太多请求，反而排队变慢。
    /// `onPartial` 每批完成后回调一次，调用方可以边加载边显示，不用等全部完成。
    private func loadThumbItems(
        _ assets: [PHAsset],
        size: CGSize,
        caption: String,
        allowNetwork: Bool = true,
        onPartial: (@Sendable ([PhotoPreviewItem]) -> Void)? = nil
    ) async -> [PhotoPreviewItem] {
        guard !assets.isEmpty else { return [] }
        var results = [PhotoPreviewItem?](repeating: nil, count: assets.count)
        let batch = 6
        var start = 0
        while start < assets.count {
            let end = min(start + batch, assets.count)
            await withTaskGroup(of: (Int, PhotoPreviewItem?).self) { group in
                for idx in start..<end {
                    let asset = assets[idx]
                    group.addTask {
                        var img = await self.requestThumb(asset: asset, size: size)
                        if img == nil, allowNetwork {
                            // 原图只在 iCloud 时，禁网请求会直接失败；常去地点/城市停留那两条路径早就有兜底，
                            // 时间线这里原先没有，于是 iCloud 照片整批被丢掉（卡片上就看不到照片）。
                            img = await self.requestThumbAllowNetwork(asset: asset, size: size)
                        }
                        guard let img else { return (idx, nil) }
                        return (idx, PhotoPreviewItem(id: asset.localIdentifier, assetID: asset.localIdentifier, thumbnail: img, caption: caption))
                    }
                }
                for await (idx, item) in group {
                    results[idx] = item
                }
            }
            start = end
            if let onPartial {
                let snapshot = results.compactMap { $0 }
                if !snapshot.isEmpty { onPartial(snapshot) }
            }
        }
        return results.compactMap { $0 }
    }

    func stayPhotos(for stay: Stay) async -> [UIImage] {
        await stayPhotoItems(for: stay).map(\.thumbnail)
    }

    /// 这条停留现在还找得到照片吗——只判「有没有」，**不取缩略图**。
    ///
    /// 徽章必须与时间线缩略图同源（否则就是「有标记、下面没照片」），但长列表里每行都走
    /// `stayPhotoItems` 会把 PhotoKit 队列打满：「全部到访」一屏十几行、每行最多 36 张。
    /// 这里用**完全相同**的窗口与 `owner()` 归属判定，只跳过取图那一步。
    func stayHasPhotos(for stay: Stay, among dayStays: [Stay] = [], moves: [MoveSpan] = []) async -> Bool {
        let peers = Self.peerStays(of: stay, among: dayStays)
        let cacheKey = "\(stay.id.uuidString)|\(Self.staysKey(peers))|\(Self.movesKey(moves))"
        if let cached = stayHasPhotoCache[cacheKey] { return cached }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return false }
        let pad: TimeInterval = 120
        let start = stay.arrival.addingTimeInterval(-pad)
        let end = Self.effectiveEnd(of: stay).addingTimeInterval(pad)
        let assets = await self.assets(from: start, to: end, limit: 80)
        let requireLocation = Self.locatedOnly
        var found = false
        for asset in assets {
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            if Self.owner(of: asset, stays: peers, moves: moves, locatedOnly: requireLocation) == .stay(stay.id) {
                found = true
                break
            }
        }
        // 取消时不能写缓存：截断/空结果一旦落缓存，本会话内这条停留的徽章就定死在错误值上。
        guard !Task.isCancelled else { return found }
        if stayHasPhotoCache.count > 240 { stayHasPhotoCache.removeAll() }
        stayHasPhotoCache[cacheKey] = found
        return found
    }

    private final class OnceResumeFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// ⚠️ 超时值在 v1.9.30 被设成 2.5s / 4s，实测会把**本地已有缓存**的缩略图也一起放弃：
    /// 时间线一屏十几张卡片共用 `PhotoThumbGate` 的 6 个名额，PhotoKit 内部还要再排一轮队，
    /// 本地取图完全可能超过 2.5 秒 —— 超时后请求被 cancel、返回 nil，这张照片就从卡片上消失了。
    /// v1.9.16 之前没有超时，所有照片都能看到缩略图。
    /// 禁网请求只读本地缓存、不会挂在网络上，所以超时只作为「continuation 永不 resume」的兜底，
    /// 必须远大于正常取图耗时；联网兜底要真下载 iCloud 原图，4 秒几乎必然失败。
    private static let localThumbTimeout: TimeInterval = 10.0
    private static let networkThumbTimeout: TimeInterval = 20.0

    private func requestThumb(asset: PHAsset, size: CGSize) async -> UIImage? {
        await requestImageGated(asset: asset, size: size, allowNetwork: false, timeout: Self.localThumbTimeout)
    }

    private func requestThumbAllowNetwork(asset: PHAsset, size: CGSize) async -> UIImage? {
        await requestImageGated(asset: asset, size: size, allowNetwork: true, timeout: Self.networkThumbTimeout)
    }

    /// 缩略图请求统一入口：全局限流 + 超时兜底。
    ///
    /// ⚠️ 实测日志里出现过「取图 8257ms(2张)」—— **2 张图等了 8 秒**，就是在排队：
    /// 时间线一屏十几个卡片各发一批请求，PHImageManager 被打爆，谁都出不来。
    /// 这里加两道保险：
    /// 1) `PhotoThumbGate` 限制全局并发，超出的排队而不是一起挤进去；
    /// 2) 超时后放弃这一张（返回 nil），不让整行卡片被一张卡住的图拖死。
    private func requestImageGated(asset: PHAsset, size: CGSize, allowNetwork: Bool, timeout: TimeInterval) async -> UIImage? {
        await PhotoThumbGate.shared.acquire()
        let req = PHImageRequestOptions()
        req.deliveryMode = .fastFormat
        req.resizeMode = .fast
        req.isNetworkAccessAllowed = allowNetwork
        let img = await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
            let flag = OnceResumeFlag()
            let id = PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: req) { image, _ in
                if flag.claim() { cont.resume(returning: image) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                if flag.claim() {
                    PHImageManager.default().cancelImageRequest(id)
                    cont.resume(returning: nil)
                }
            }
        }
        await PhotoThumbGate.shared.release()
        return img
    }

    private func requestHighRes(asset: PHAsset, size: CGSize) async -> UIImage? {
        await withCheckedContinuation { cont in
            let req = PHImageRequestOptions()
            req.deliveryMode = .highQualityFormat
            req.resizeMode = .fast
            req.isNetworkAccessAllowed = true
            let flag = OnceResumeFlag()
            // [第二轮修复] 处理 PhotoKit 请求取消或 iCloud 下载报错时的回调，防止 Continuation 永不 resume 导致并发任务泄漏
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: req) { img, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                let hasError = info?[PHImageErrorKey] != nil
                if (!isDegraded || isCancelled || hasError), flag.claim() {
                    cont.resume(returning: img)
                }
            }
        }
    }

    #if DEBUG
    // MARK: - 停留点照片诊断探针（仅 DEBUG）
    //
    // 用来定位「卡片上有照片徽章、下面却没有缩略图」。
    // 徽章读的是持久化的 `stay.isFromPhotos`（永远为真），缩略图读的是每次重算的 `stayPhotoItems`，
    // 两者不同源 —— 中间任何一步把候选清空，UI 上就是「有标记没照片」。
    // 这里把每一步的张数与判定理由都打出来，并且**完全绕过 stayCache**，
    // 否则排查到的是上一轮缓存下来的旧结果。

    /// 单个停留的诊断结果。纯值类型，方便在 actor 外拼装报告。
    struct StayPhotoProbe: Sendable {
        struct AssetProbe: Sendable {
            /// 相册本地标识符的后 8 位（完整标识符含设备信息，只留尾部足以对上号）。
            let assetTail: String
            /// 候选时间（有效时间优先，其次相册创建时间），已格式化为 HH:mm:ss。
            let candidateTimes: [String]
            /// 照片到该停留的距离（米）；照片没有定位时为 nil。
            let distanceToStay: Double?
            /// 照片到当天最近一段交通轨迹的距离（米）；无法判断时为 nil。
            let distanceToTrack: Double?
            /// `owner()` 的判定结果：停留 / 交通 / 无主。
            let owner: String
            /// 被 `stayPhotoItems` 采纳为候选（true）还是被某条 guard 拦掉（false）。
            let accepted: Bool
            /// 被拦掉的原因；被采纳时为 nil。
            let rejectReason: String?
            /// 是否截图（截图一律不进时间线）。
            let isScreenshot: Bool
            /// 是视频还是图片。导入扫的是「图片 + 视频」，取图口径必须与之一致；
            /// 只查图片时，纯视频来源的停留窗口内永远是 0 张。
            let isVideo: Bool
        }

        let stayID: UUID
        let displayName: String
        let arrival: Date
        let departure: Date?
        let effectiveEnd: Date
        /// `stay.duration`（未离开的停留按「到现在」算）。
        let duration: TimeInterval
        /// `effectiveEnd` − `arrival`：这才是 `owner()` 真正使用的窗口长度。
        let effectiveWindow: TimeInterval
        let isFromPhotos: Bool
        /// 停留时间是否带有「被引擎合成」的签名：到达与离开的**秒数完全相同**，
        /// 且跨度恰为某个最短停留时长的整数倍。照片导入的时长来自相册原始照片时间，
        /// 不可能这么整齐 —— 出现这个签名说明这条照片停留被定位引擎接管并改写过。
        let looksSynthesizedByEngine: Bool
        /// 导入时记录的照片张数（`sampleCount`）。与 `ownedByThisStay` 对不上说明
        /// 照片已被删除 / 归属判给了别人 / 取图口径漏了视频。
        let sampleCount: Int
        let latitude: Double
        let longitude: Double
        /// 参与归属判定的当天停留（含自己）。
        let peerStayCount: Int
        /// 参与归属判定的当天交通段。
        let moveSpanCount: Int
        /// 时间窗口内 `assets()` 返回的原始张数（未过 owner / 截图过滤）。
        let rawAssetCount: Int
        /// 被截图过滤拦掉的张数。
        let screenshotCount: Int
        /// `owner() == .stay(自己)` 的张数。
        let ownedByThisStay: Int
        /// 实际进入 `loadThumbItems` 的候选数（上限 36）。
        let candidateCount: Int
        /// `loadThumbItems` 最终产出的条目数（取图失败的会被丢掉）。
        let itemCount: Int
        let assets: [AssetProbe]
        /// 正式路径 `stayPhotoItems` 当前是否已为该停留缓存了结果，以及缓存里有几条。
        /// 本探针**不读**这个缓存（全部重算），这里只是把「线上正在显示什么」如实记下来，
        /// 用来区分「缓存里是旧的空结果」与「重算也确实没有照片」。
        let cachedItemCount: Int?
        /// 正式路径的缓存键（截断后仅供对照）。
        let cacheKeyPrefix: String
        /// `assets()` 期间任务是否被取消（被取消时 `assets()` 会返回空数组，
        /// 这时「窗口内 0 张」是取消造成的，不能当成归属问题）。
        let fetchWasCancelled: Bool
    }

    /// 授权状态与开关等全局前提。
    struct PhotoProbeEnvironment: Sendable {
        let authorizationStatus: String
        let isAuthorized: Bool
        let locatedOnly: Bool
        let placeRadius: CLLocationDistance
        let trackRadius: CLLocationDistance
        let cachedStayKeys: Int
    }

    static func probeEnvironment() -> PhotoProbeEnvironment {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return PhotoProbeEnvironment(
            authorizationStatus: authorizationLabel(status),
            isAuthorized: status == .authorized || status == .limited,
            locatedOnly: locatedOnly,
            placeRadius: placeRadius,
            trackRadius: trackRadius,
            cachedStayKeys: 0
        )
    }

    private static func authorizationLabel(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined（未询问）"
        case .restricted: return "restricted（受限）"
        case .denied: return "denied（已拒绝）"
        case .authorized: return "authorized（完全授权）"
        case .limited: return "limited（有限授权）"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    func probeEnvironmentWithCacheCount() -> PhotoProbeEnvironment {
        let base = Self.probeEnvironment()
        return PhotoProbeEnvironment(
            authorizationStatus: base.authorizationStatus,
            isAuthorized: base.isAuthorized,
            locatedOnly: base.locatedOnly,
            placeRadius: base.placeRadius,
            trackRadius: base.trackRadius,
            cachedStayKeys: stayCache.count
        )
    }

    /// 诊断用：只清「指定日期」那一天的按天相册索引，强制重新向 PhotoKit 查询。
    /// ⚠️ 不能整体清空：`dayAssetCache` 是今天页时间线 / 停留详情 / 旅程详情共用的唯一按天索引，
    /// 整体清空会让正在显示的页面全部重新查一次相册（PhotoKit 每次查询约 1 秒），
    /// 诊断期间切到今天页会整片照片白屏数秒。
    func probeResetDayAssetCache(for day: Date) {
        let key = Self.dayKey(day)
        dayAssetCache.removeValue(forKey: key)
        dayAssetOrder.removeAll { $0 == key }
        dayAssetInflight.removeValue(forKey: key)
    }

    /// 诊断单个停留。**不走 stayCache**，与 `stayPhotoItems` 的过滤口径逐行一致，
    /// 区别只在把每一步的中间结果留下来。
    func probeStayPhotos(
        for stay: Stay,
        among dayStays: [Stay] = [],
        moves: [MoveSpan] = []
    ) async -> StayPhotoProbe {
        let peers = Self.peerStays(of: stay, among: dayStays)
        let cacheKey = "\(stay.id.uuidString)|\(Self.staysKey(peers))|\(Self.movesKey(moves))"
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let rawEnd = Self.effectiveEnd(of: stay)

        let pad: TimeInterval = 120
        let start = stay.arrival.addingTimeInterval(-pad)
        let end = rawEnd.addingTimeInterval(pad)
        // 授权被拒时 assets() 会直接返回空数组：这时「窗口内 0 张」是权限问题，不是归属问题，
        // 报告里必须能一眼区分，所以这里照常调用并把张数记为 0。
        let assets = await self.assets(from: start, to: end, limit: 80)
        let fetchWasCancelled = Task.isCancelled
        // 只读 peek：正式路径此刻会直接返回这个缓存里的结果。
        let cachedItemCount = stayCache[cacheKey]?.count
        let requireLocation = Self.locatedOnly
        let cap = "\(stay.displayName) · \(Formatters.dayTitle(stay.arrival))"

        var assetProbes: [StayPhotoProbe.AssetProbe] = []
        var screenshotCount = 0
        var ownedCount = 0
        var candidates: [PHAsset] = []

        for asset in assets {
            let isShot = asset.mediaSubtypes.contains(.photoScreenshot)
            let owner = Self.owner(of: asset, stays: peers, moves: moves, locatedOnly: requireLocation)
            let ownerLabel = Self.ownerLabel(owner, stayID: stay.id)
            let distToStay = asset.location.map { $0.distance(from: stay.location) }
            let distToTrack = Self.minDistanceToTracks(asset.location, moves: moves)
            let times = Self.candidateDates(of: asset).map { Formatters.string($0, format: "HH:mm:ss", localeID: "en_US_POSIX") }

            var rejectReason: String?
            var accepted = false
            if isShot {
                screenshotCount += 1
                rejectReason = "截图（mediaSubtypes 含 photoScreenshot）"
            } else if owner != .stay(stay.id) {
                rejectReason = "owner() 判给了 \(ownerLabel)"
            } else if candidates.count >= 36 {
                // 与 stayPhotoItems 一致：候选到 36 张就不再取图。
                // 这里不 break —— 窗口里剩下的照片照样逐张记录，方便看清「到底有多少张本该属于这个停留」。
                ownedCount += 1
                rejectReason = "归属正确，但候选已满 36 张上限（不再取图）"
            } else {
                accepted = true
                ownedCount += 1
                candidates.append(asset)
            }

            assetProbes.append(
                StayPhotoProbe.AssetProbe(
                    assetTail: String(asset.localIdentifier.suffix(8)),
                    candidateTimes: times,
                    distanceToStay: distToStay,
                    distanceToTrack: distToTrack,
                    owner: ownerLabel,
                    accepted: accepted,
                    rejectReason: rejectReason,
                    isScreenshot: isShot,
                    isVideo: asset.mediaType == .video
                )
            )
        }

        // 诊断只统计候选与归属，不需要真实缩略图：禁网取图，避免一天几十条停留各下 36 张
        // iCloud 原图把诊断卡住数分钟并消耗蜂窝流量（本地没有的会在报告里显示为取图失败）。
        let items = await loadThumbItems(candidates, size: CGSize(width: 200, height: 200), caption: cap, allowNetwork: false)

        return StayPhotoProbe(
            stayID: stay.id,
            displayName: stay.displayName,
            arrival: stay.arrival,
            departure: stay.departure,
            effectiveEnd: rawEnd,
            duration: stay.duration,
            effectiveWindow: rawEnd.timeIntervalSince(stay.arrival),
            isFromPhotos: stay.isFromPhotos,
            looksSynthesizedByEngine: Self.looksSynthesizedByEngine(stay),
            sampleCount: stay.sampleCount,
            latitude: stay.latitude,
            longitude: stay.longitude,
            peerStayCount: peers.count,
            moveSpanCount: moves.count,
            rawAssetCount: assets.count,
            screenshotCount: screenshotCount,
            ownedByThisStay: ownedCount,
            candidateCount: candidates.count,
            itemCount: items.count,
            assets: assetProbes,
            cachedItemCount: cachedItemCount,
            cacheKeyPrefix: String(cacheKey.prefix(48)),
            fetchWasCancelled: fetchWasCancelled
        )
    }

    /// 这条停留的时间是否带有「被定位引擎合成」的签名。
    ///
    /// 引擎 `close()` 会把离开时间写成 `arrival + 最短停留时长`（省电 3 分钟 / 均衡 4 分钟 /
    /// 规则自定义 3~60 分钟）。它的特征是**到达与离开的秒数完全相同**且跨度是整分钟。
    /// 照片导入的起止时间来自相册里第一张与最后一张照片的真实时间戳，不可能是这个形状。
    /// 一旦命中，说明这条照片停留被引擎接管过 —— 真实跨度已丢失，落在后段的照片会掉出
    /// 归属窗口，表现为「有照片徽章、下面一张照片都没有」。
    private static func looksSynthesizedByEngine(_ stay: Stay) -> Bool {
        guard let dep = stay.departure else { return false }
        let span = dep.timeIntervalSince(stay.arrival)
        guard span > 0 else { return false }
        let calendar = Calendar.current
        let a = calendar.component(.second, from: stay.arrival)
        let d = calendar.component(.second, from: dep)
        guard a == d else { return false }
        // 整分钟且不超过规则允许的最长最短停留时长（60 分钟）。
        return span.truncatingRemainder(dividingBy: 60) == 0 && span <= 60 * 60
    }

    private static func ownerLabel(_ owner: PhotoOwner, stayID: UUID) -> String {
        switch owner {
        case .stay(let id):
            return id == stayID ? "本停留" : "其它停留(\(id.uuidString.prefix(8)))"
        case .move(let id):
            return "交通段(\(id.prefix(12)))"
        case .none:
            return "无主（被丢弃）"
        }
    }

    /// 照片到当天所有交通段轨迹的最近距离（只用于报告，不参与归属判定）。
    private static func minDistanceToTracks(_ location: CLLocation?, moves: [MoveSpan]) -> Double? {
        guard let location, hasValidLocation(location) else { return nil }
        var best = Double.greatestFiniteMagnitude
        for move in moves where !move.points.isEmpty {
            // 轨迹点动辄数万，诊断又要对窗口内每张照片各算一遍 —— 全量遍历是 O(照片数 × 点数)，
            // 一天跑 8 小时车就是几百万次 CLLocation 构造，诊断会挂住几分钟并堵住整个 actor。
            // 这里按 8 点采样：报告只需要「离轨迹大概多远」，不需要精确最小值。
            let step = max(1, move.points.count / 512)
            for index in stride(from: 0, to: move.points.count, by: step) {
                let point = move.points[index]
                let d = location.distance(from: point.location)
                if d < best { best = d }
            }
        }
        return best == Double.greatestFiniteMagnitude ? nil : best
    }
    #endif
}

// MARK: - 相册变化监听

/// 让「徽章」与「缩略图」长期同源的必要基础设施。
/// 缓存键只覆盖停留时间、坐标与交通段几何，相册本身的变化（新增 / 删除 / 从 iCloud 下载到本地）
/// 不会让键变；没有这条主动失效路径时，用户在相册里删掉照片后「有徽章没照片」会一直存在，
/// 刚拍的照片也要重启 App 才会出现在停留卡片上。
/// 必须用 `NSObject` 子类：`PHPhotoLibraryChangeObserver` 是 Objective-C 协议，actor 无法直接遵循。
private final class PhotoLibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    static let shared = PhotoLibraryChangeObserver()
    private var isRegistered = false

    /// 注册必须在主线程做一次，且必须在用户已授权之后（未授权时注册不会回调，也不会崩）。
    @MainActor
    func registerIfNeeded() {
        guard !isRegistered else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        isRegistered = true
        PHPhotoLibrary.shared().register(self)
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { await StintPhotoFetcher.shared.libraryDidChange() }
    }
}

/// 供 App 启动 / 相册授权变化后调用，注册相册变化监听。
@MainActor
func registerPhotoLibraryChangeObserverIfNeeded() {
    PhotoLibraryChangeObserver.shared.registerIfNeeded()
}
