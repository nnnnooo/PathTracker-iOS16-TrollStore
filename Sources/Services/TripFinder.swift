import Foundation
import CoreLocation

/// Automatically discovers multi-day trips from recorded & photo-imported Stays
/// when the user stays >= 80 km away from their primary home city.
enum TripFinder {
    struct DiscoveredTrip: Identifiable, Hashable {
        var id: String { "\(Int(startDate.timeIntervalSince1970))-\(Int(endDate.timeIntervalSince1970))" }
        var title: String
        var startDate: Date
        var endDate: Date
        var cities: [String]
        var countries: [String]
        var stayCount: Int

        var days: Int {
            max(1, (Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: startDate), to: Calendar.current.startOfDay(for: endDate)).day ?? 0) + 1)
        }
    }

    static func discover(from stays: [Stay], existingTrips: [Trip]) -> [DiscoveredTrip] {
        guard stays.count >= 2 else { return [] }
        guard let home = estimateHomeCoordinate(from: stays) else { return [] }

        let homeLoc = CLLocation(latitude: home.latitude, longitude: home.longitude)
        let cal = Calendar.current
        let homeDays = Set(
            stays
                .filter { $0.location.distance(from: homeLoc) < 80_000 }
                .map { cal.startOfDay(for: $0.arrival) }
        )
        let awayStays = stays
            .filter { $0.location.distance(from: homeLoc) >= 80_000 }
            .sorted { $0.arrival < $1.arrival }

        guard !awayStays.isEmpty else { return [] }

        var groups: [[Stay]] = []
        var current: [Stay] = [awayStays[0]]

        for stay in awayStays.dropFirst() {
            let prev = current.last!
            let prevEnd = prev.departure ?? prev.arrival
            let gap = stay.arrival.timeIntervalSince(prevEnd)
            let dist = stay.location.distance(from: prev.location)
            let prevDay = cal.startOfDay(for: prevEnd)
            let stayDay = cal.startOfDay(for: stay.arrival)
            let dayGap = max(0, cal.dateComponents([.day], from: prevDay, to: stayDay).day ?? 0)
            let wentHome = dayGap > 1 && (1..<dayGap).contains { offset in
                cal.date(byAdding: .day, value: offset, to: prevDay).map(homeDays.contains) ?? false
            }
            // 同城或周边 100 km 内隔几天未拍照（最多 5 天）且中间未回家，视为同一段旅程
            let quietStay = dayGap <= 5 && dist < 100_000
            if !wentHome && dist < 5_000_000 && (gap <= 36 * 3600 || quietStay) {
                current.append(stay)
            } else {
                groups.append(current)
                current = [stay]
            }
        }
        groups.append(current)
        var results: [DiscoveredTrip] = []

        for group in groups {
            guard let first = group.first, let last = group.last else { continue }
            let start = cal.startOfDay(for: first.arrival)
            let endRaw = last.departure ?? last.arrival
            let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: endRaw)) ?? endRaw

            let daySpan = (cal.dateComponents([.day], from: start, to: end).day ?? 1)
            // Multi-day trip or at least 2 distinct stays away from home
            guard daySpan >= 2 || group.count >= 2 else { continue }

            // Skip if already covered by an existing saved Trip
            let alreadySaved = existingTrips.contains { trip in
                !trip.isRecording &&
                trip.startDate <= end && (trip.endDate ?? Date()) >= start
            }
            if alreadySaved { continue }

            let cities = group.compactMap(\.city).removingDuplicates()
            let countries = group.compactMap(\.country).removingDuplicates()
            // 标题按「停留最久」的城市生成；机场/火车站/航站楼/客运站等中转枢纽降权，
            // 避免只是过境换乘的城市（或枢纽本身）成为旅程标题。
            let rankedCities = cityRanking(for: group)
            let title: String
            if let top = rankedCities.first {
                if rankedCities.count >= 2 {
                    title = "\(top)·\(rankedCities[1])"
                } else {
                    title = "\(top)之旅"
                }
            } else if let country = countries.first {
                title = "\(country)之旅"
            } else {
                title = "\(Formatters.dayTitle(start))出行"
            }

            results.append(DiscoveredTrip(
                title: title,
                startDate: start,
                endDate: end,
                cities: cities,
                countries: countries,
                stayCount: group.count
            ))
        }

        return results.sorted { $0.startDate > $1.startDate }
    }

    /// 中转枢纽关键词（机场 / 火车站 / 航站楼 / 客运站）
    private static let transitHubKeywords = ["机场", "火车站", "航站楼", "客运站"]
    /// 枢纽停留的时长权重：降权后过境换乘的城市不会压过真正长住的城市
    private static let transitHubWeight: Double = 0.25

    /// 按「累计停留时长」给城市排名（枢纽降权）；时长相同按首次到达先后，保证标题稳定。
    private static func cityRanking(for group: [Stay]) -> [String] {
        var scores: [String: Double] = [:]
        var firstIndex: [String: Int] = [:]
        for (index, stay) in group.enumerated() {
            guard let city = stay.city?.trimmingCharacters(in: .whitespacesAndNewlines), !city.isEmpty else { continue }
            let duration = max(0, (stay.departure ?? Date()).timeIntervalSince(stay.arrival))
            scores[city, default: 0] += duration * (isTransitHub(stay) ? transitHubWeight : 1)
            if firstIndex[city] == nil { firstIndex[city] = index }
        }
        return scores.keys.sorted { lhs, rhs in
            let lhsScore = scores[lhs] ?? 0
            let rhsScore = scores[rhs] ?? 0
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return (firstIndex[lhs] ?? 0) < (firstIndex[rhs] ?? 0)
        }
    }

    private static func isTransitHub(_ stay: Stay) -> Bool {
        let fields = [stay.customName, stay.placeName].compactMap { $0 }
        return fields.contains { field in
            transitHubKeywords.contains { field.contains($0) }
        }
    }

    private static func estimateHomeCoordinate(from stays: [Stay]) -> CLLocationCoordinate2D? {
        // Group stays into ~20 km grid cells and pick the most frequent cell as home
        var buckets: [String: [Stay]] = [:]
        for stay in stays {
            let key = "\(Int((stay.latitude * 5).rounded()))_\(Int((stay.longitude * 5).rounded()))"
            buckets[key, default: []].append(stay)
        }
        guard let top = buckets.values.max(by: { $0.count < $1.count }), !top.isEmpty else { return nil }
        let lat = top.map(\.latitude).reduce(0, +) / Double(top.count)
        let lon = top.map(\.longitude).reduce(0, +) / Double(top.count)
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}
