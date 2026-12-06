import Foundation
import CoreLocation

/// Computes "On This Day" (那年今日) and "Reunion" (重逢) moments from local stays.
enum MemoriesEngine {
    struct OnThisDayMemory: Identifiable {
        let id: UUID
        let yearsAgo: Int
        let year: Int
        let stay: Stay
        let dayStays: [Stay]
    }

    struct ReunionMoment: Identifiable {
        let id: UUID
        let placeName: String
        let lastVisitDate: Date
        let daysSinceLastVisit: Int
        let totalVisits: Int
    }

    private static func isRoutineStay(_ stay: Stay) -> Bool {
        stay.category == .home || stay.category == .work
    }

    /// Finds stays on the same month & day from previous years.
    /// Prioritizes non-home/non-work stays (especially travel/scenic spots) over routine home stays.
    static func onThisDay(date: Date = Date(), stays: [Stay]) -> [OnThisDayMemory] {
        let cal = Calendar.current
        let target = cal.dateComponents([.year, .month, .day], from: date)
        guard let curYear = target.year, let month = target.month, let day = target.day else { return [] }

        var groupedByYear: [Int: [Stay]] = [:]
        for stay in stays {
            let c = cal.dateComponents([.year, .month, .day], from: stay.arrival)
            guard let y = c.year, y < curYear, c.month == month, c.day == day else { continue }
            groupedByYear[y, default: []].append(stay)
        }

        return groupedByYear.compactMap { year, list -> OnThisDayMemory? in
            let prioritized = list.sorted { lhs, rhs in
                let lRoutine = isRoutineStay(lhs)
                let rRoutine = isRoutineStay(rhs)
                if lRoutine != rRoutine { return !lRoutine }
                if lhs.isLandmark != rhs.isLandmark { return lhs.isLandmark }
                return lhs.duration > rhs.duration
            }
            guard let primary = prioritized.first else { return nil }
            return OnThisDayMemory(
                id: primary.id,
                yearsAgo: curYear - year,
                year: year,
                stay: primary,
                dayStays: prioritized
            )
        }.sorted { $0.year > $1.year }
    }

    /// Detects if any stay today is a "Reunion" — returning to a spot after >= 365 days away.
    static func reunion(todayStays: [Stay], allStays: [Stay]) -> ReunionMoment? {
        for todayStay in todayStays.reversed() {
            // Skip home/work routine spots
            if todayStay.category == .home || todayStay.category == .work { continue }

            let earlier = allStays.filter { other in
                other.id != todayStay.id &&
                other.arrival < todayStay.arrival.addingTimeInterval(-86_400) &&
                other.location.distance(from: todayStay.location) <= 200
            }.sorted { $0.arrival > $1.arrival }

            guard let lastVisit = earlier.first else { continue }
            let daysGap = Int(todayStay.arrival.timeIntervalSince(lastVisit.arrival) / 86_400)
            if daysGap >= 365 {
                return ReunionMoment(
                    id: todayStay.id,
                    placeName: todayStay.displayName,
                    lastVisitDate: lastVisit.arrival,
                    daysSinceLastVisit: daysGap,
                    totalVisits: earlier.count + 1
                )
            }
        }
        return nil
    }
}
