import Foundation
import CoreLocation

// MARK: - Legacy Backup Compatibility Model (used by DataStore SQLite Backup)

struct BoardingPass: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var placeID: String
    var placeName: String
    var placeNameEn: String
    var region: String
    var latitude: Double
    var longitude: Double
    var kindRaw: String
    var distanceKm: Double?
    var horizonTitle: String
    var reason: String
    var drawnAt: Date
    var isSaved: Bool = false
    var arrivedAt: Date? = nil
}

// MARK: - 1:1 Upstream BlindBox Model (iOS 16 Adapted)

enum BlindBox {
    /// How much time there is, which decides how far the box may reach.
    enum Span: String, Codable, CaseIterable, Identifiable, Sendable {
        case day, weekend, holiday, long

        var id: String { rawValue }

        var range: ClosedRange<Double> {
            switch self {
            case .day: return 10...150
            case .weekend: return 60...700
            case .holiday: return 200...2_500
            case .long: return 800...25_000
            }
        }

        var farthest: Double {
            switch self {
            case .day: return 150
            case .weekend: return 1_200
            case .holiday: return 4_000
            case .long: return .infinity
            }
        }

        var days: Int {
            switch self {
            case .day: return 1
            case .weekend: return 2
            case .holiday: return 4
            case .long: return 7
            }
        }

        var stopCount: Int {
            switch self {
            case .day: return 0
            case .weekend: return 1
            case .holiday: return 2
            case .long: return 3
            }
        }

        var stopReach: Double { self == .weekend ? 120 : 350 }

        var symbol: String {
            switch self {
            case .day: return "sun.max.fill"
            case .weekend: return "tent.fill"
            case .holiday: return "suitcase.rolling.fill"
            case .long: return "airplane"
            }
        }

        var title: String {
            switch self {
            case .day: return "周边一天"
            case .weekend: return "一个周末"
            case .holiday: return "小长假"
            case .long: return "长假"
            }
        }

        var detail: String {
            switch self {
            case .day: return "当天来回"
            case .weekend: return "两天，不用走太远"
            case .holiday: return "三到五天"
            case .long: return "一周左右，走远一点"
            }
        }
    }

    /// How the person wants the trip to feel.
    enum Mood: String, Codable, CaseIterable, Identifiable, Sendable {
        case any, quiet, climb, history, city

        var id: String { rawValue }

        var kinds: Set<MustSeePlace.Kind> {
            switch self {
            case .any: return [.heritage, .mountain, .water, .city, .wild]
            case .quiet: return [.water, .wild]
            case .climb: return [.mountain, .wild]
            case .history: return [.heritage]
            case .city: return [.city]
            }
        }

        var symbol: String {
            switch self {
            case .any: return "sparkles"
            case .quiet: return "water.waves"
            case .climb: return "mountain.2.fill"
            case .history: return "building.columns.fill"
            case .city: return "cup.and.saucer.fill"
            }
        }

        var title: String {
            switch self {
            case .any: return "都行"
            case .quiet: return "放空"
            case .climb: return "出点汗"
            case .history: return "看老东西"
            case .city: return "人间烟火"
            }
        }
    }

    /// A place the box can give: one of the two hundred, or somewhere nearby from Apple Maps.
    struct Place: Codable, Hashable, Identifiable, Sendable {
        let id: String
        let name: String
        let region: String
        let latitude: Double
        let longitude: Double
        let kind: String
        var mustSeeID: String?
        var radius: Double = 1.5
        var countryCode: String?

        init(id: String, name: String, region: String, latitude: Double, longitude: Double, kind: MustSeePlace.Kind) {
            self.id = id
            self.name = name
            self.region = region
            self.latitude = latitude
            self.longitude = longitude
            self.kind = kind.rawValue
        }

        init(_ place: MustSeePlace) {
            self.init(id: place.id, name: place.name, region: place.region, latitude: place.latitude, longitude: place.longitude, kind: place.kind)
            self.mustSeeID = place.id
            self.radius = place.radius
            self.countryCode = place.countryCode
        }

        var mustSee: MustSeePlace? { mustSeeID.flatMap(BlindBox.mustSee(id:)) }
        var localizedName: String { mustSee?.name ?? name }
        var localizedRegion: String { mustSee?.region ?? region }
        var placeKind: MustSeePlace.Kind { MustSeePlace.Kind(rawValue: kind) ?? .wild }
        var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }

        /// Results from Apple Maps are already map coordinates; the lists hold GPS ones.
        var mapCoordinate: CLLocationCoordinate2D {
            let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            return mustSeeID == nil ? coordinate : coordinate.onMap
        }
    }

    /// Why this place. Always true of the person's own data.
    enum Reason: Codable, Hashable, Sendable {
        case wished
        case visa(name: String, until: Date)
        case mood(Mood)
        case nearby(Double)
        case weekendAway(Double)
        case farther(Double)
        case newKind(String, lit: Int)
        case favourite(String)
        case untouchedRegion
        case none

        func text(for place: Place) -> String {
            switch self {
            case .wished:
                return "这是你亲手收进想去清单的地方。它等你很久了。"
            case let .visa(name, until):
                let year = Calendar.current.component(.year, from: until)
                return "你的卡包里有一张\(name)签证，到 \(year) 年都有效。别让它白白等着。"
            case .mood(.quiet):
                return "你说想放空。这里有足够大的风景，装得下你的心事。"
            case .mood(.climb):
                return "你说想出点汗。走到这里，脑子就安静了。"
            case .mood(.history):
                return "你想看老东西。这里的时间，比所有烦恼都长。"
            case .mood(.city):
                return "你想要点人间烟火。那就去热闹里走走。"
            case .mood(.any):
                return "你说都行。那这次，就听盲盒的。"
            case let .nearby(metres):
                return "离你只有 \(BlindBox.formatDistance(metres))，可你还从没来过。最近的远方，常常就在这里。"
            case let .weekendAway(metres):
                return "只有 \(BlindBox.formatDistance(metres))，一个周末刚刚好。"
            case let .farther(metres):
                return "这里比你到过最远的地方，还要再远 \(BlindBox.formatDistance(metres))。该刷新一下纪录了。"
            case let .newKind(kind, lit):
                return Self.newKindText(MustSeePlace.Kind(rawValue: kind) ?? .wild, lit: lit)
            case let .favourite(kind):
                return Self.favouriteText(MustSeePlace.Kind(rawValue: kind) ?? .wild)
            case .untouchedRegion:
                let region = place.localizedRegion
                return "\(region)的必去之地，你一处都还没点亮。就从这里开始吧。"
            case .none:
                return "没有理由。这就是盲盒。"
            }
        }

        private static func newKindText(_ kind: MustSeePlace.Kind, lit: Int) -> String {
            switch kind {
            case .mountain: return "你点亮了 \(lit) 处地方，里面还没有一座山。"
            case .water: return "你点亮了 \(lit) 处地方，里面还没有一片水。"
            case .heritage: return "你点亮了 \(lit) 处地方，里面还没有一处古迹。"
            case .city: return "你点亮了 \(lit) 处地方，里面还没有一座城。"
            case .wild: return "你点亮了 \(lit) 处地方，里面还没有一片荒野。"
            }
        }

        private static func favouriteText(_ kind: MustSeePlace.Kind) -> String {
            switch kind {
            case .mountain: return "你点亮最多的是山。这一座，大概也会喜欢你。"
            case .water: return "你点亮最多的是水。这里的水，你应该也会喜欢。"
            case .heritage: return "你点亮最多的是古迹。这一处，你应该也会喜欢。"
            case .city: return "你点亮最多的是城市。这一座，你应该也会喜欢。"
            case .wild: return "你点亮最多的是荒野。这一片，你应该也会喜欢。"
            }
        }
    }

    struct Draw: Codable, Hashable, Identifiable, Sendable {
        var id: String { place.id }
        let place: Place
        let reason: Reason
        let span: Span
        let distance: Double?
        var stops: [String] = []
    }

    struct Ticket: Codable, Identifiable, Hashable, Sendable {
        var id: String { draw.place.id }
        let draw: Draw
        let kept: Date
        var arrived: Date?
    }

    struct Context: Sendable {
        var visited: Set<String> = []
        var wishes: Set<String> = []
        var here: CLLocation?
        var farthest: Double = 0
        var visas: [String: (name: String, until: Date)] = [:]
        var recent: Set<String> = []

        func lit(_ kind: MustSeePlace.Kind) -> Int { litByKind[kind, default: 0] }
        var litTotal: Int { visited.count }
        var favourite: MustSeePlace.Kind? {
            let top = litByKind.max { $0.value < $1.value }
            return (top?.value ?? 0) >= 3 ? top?.key : nil
        }

        private var litByKind: [MustSeePlace.Kind: Int] {
            var counts: [MustSeePlace.Kind: Int] = [:]
            for id in visited {
                if let place = BlindBox.mustSee(id: id) {
                    counts[place.kind, default: 0] += 1
                }
            }
            return counts
        }
    }

    static let leftOut: Set<String> = ["jerusalem", "red-square", "baikal", "bagan"]

    private static let byID: [String: MustSeePlace] = Dictionary(
        (MustSee.china + MustSee.world).map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    static func mustSee(id: String) -> MustSeePlace? { byID[id] }

    static func formatDistance(_ metres: Double) -> String {
        if metres >= 1000 {
            let km = Int((metres / 1000).rounded())
            return "\(km) 公里"
        }
        return "\(Int(metres.rounded())) 米"
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = max(1, Int((seconds / 60).rounded()))
        let h = mins / 60
        let m = mins % 60
        if h > 0 && m > 0 { return "\(h) 小时 \(m) 分钟" }
        if h > 0 { return "\(h) 小时" }
        return "\(m) 分钟"
    }

    static func countries(of place: MustSeePlace) -> Set<String> {
        if let code = place.countryCode { return [code] }
        return Set(place.regionEn.components(separatedBy: " / ").compactMap { regionCodes[$0] })
    }

    static func countries(of place: Place) -> Set<String> {
        guard let must = place.mustSee else { return [] }
        guard MustSee.china.contains(where: { $0.id == must.id }) else { return countries(of: must) }
        switch must.regionEn {
        case "Hong Kong": return ["HK"]
        case "Macao": return ["MO"]
        case "Taiwan": return ["TW"]
        default: return ["CN"]
        }
    }

    private static let regionCodes: [String: String] = {
        let english = Locale(identifier: "en")
        var codes: [String: String] = [
            "UAE": "AE", "Czechia": "CZ", "Türkiye": "TR", "Vatican City": "VA",
            "South Korea": "KR", "United States": "US", "United Kingdom": "GB", "Myanmar": "MM"
        ]
        for region in Locale.Region.isoRegions where region.identifier.count == 2 {
            let id = region.identifier
            if let name = english.localizedString(forRegionCode: id), codes[name] == nil {
                codes[name] = id
            }
        }
        return codes
    }()

    // MARK: Drawing

    static func draw(
        span: Span,
        mood: Mood,
        context: Context,
        nearby: [Place] = [],
        using generator: inout some RandomNumberGenerator
    ) -> Draw? {
        let unseen = (MustSee.china + MustSee.world)
            .filter { !context.visited.contains($0.id) && !leftOut.contains($0.id) }
            .map(Place.init)
        let all = unseen + nearby
        var pool = all
        if let here = context.here {
            func kilometres(_ place: Place) -> Double { here.distance(from: place.location) / 1000 }
            let fresh = all.filter { !context.recent.contains($0.id) }
            let inRange = fresh.filter { span.range.contains(kilometres($0)) }
            let suited = inRange.filter { mood.kinds.contains($0.placeKind) }
            let within = fresh.filter { kilometres($0) <= span.range.upperBound }
            let stretched = Array(fresh.filter { kilometres($0) <= span.farthest }.sorted { kilometres($0) < kilometres($1) }.prefix(6))
            let seenBefore = all.filter { span.range.contains(kilometres($0)) }
            pool = [suited, inRange, within, stretched, seenBefore].first { !$0.isEmpty } ?? []
        } else if span == .day || span == .weekend {
            return nil
        } else {
            let suited = pool.filter { mood.kinds.contains($0.placeKind) }
            if !suited.isEmpty { pool = suited }
            let fresh = pool.filter { !context.recent.contains($0.id) }
            if !fresh.isEmpty { pool = fresh }
        }
        guard let place = weightedPick(pool, mood: mood, context: context, using: &generator) else { return nil }
        let distance = context.here.map { $0.distance(from: place.location) }
        let reason = reason(for: place, span: span, mood: mood, distance: distance, context: context, using: &generator)
        return Draw(place: place, reason: reason, span: span, distance: distance, stops: stops(around: place, span: span, context: context))
    }

    private static func weightedPick(
        _ pool: [Place],
        mood: Mood,
        context: Context,
        using generator: inout some RandomNumberGenerator
    ) -> Place? {
        let favourite = context.favourite
        let weights = pool.map { place -> Double in
            var weight = 1.0
            if context.wishes.contains(place.id) { weight *= 6 }
            if visa(for: place, context: context) != nil { weight *= 3 }
            if mood == .any {
                if place.placeKind == favourite { weight *= 2 }
                if context.litTotal >= 3, context.lit(place.placeKind) == 0 { weight *= 1.5 }
            }
            return weight
        }
        let total = weights.reduce(0, +)
        guard total > 0 else { return nil }
        var roll = Double.random(in: 0..<total, using: &generator)
        for (place, weight) in zip(pool, weights) {
            roll -= weight
            if roll < 0 { return place }
        }
        return pool.last
    }

    private static func visa(for place: Place, context: Context) -> (name: String, until: Date)? {
        guard let mustSee = place.mustSee else { return nil }
        return countries(of: mustSee).lazy.compactMap { context.visas[$0] }.first
    }

    private static func reason(
        for place: Place,
        span: Span,
        mood: Mood,
        distance: Double?,
        context: Context,
        using generator: inout some RandomNumberGenerator
    ) -> Reason {
        var options: [Reason] = []
        if context.wishes.contains(place.id) { options.append(.wished) }
        if let visa = visa(for: place, context: context) { options.append(.visa(name: visa.name, until: visa.until)) }
        if mood != .any, mood.kinds.contains(place.placeKind) { options.append(.mood(mood)) }
        if let distance {
            if span == .day { options.append(.nearby(distance)) }
            if span == .weekend { options.append(.weekendAway(distance)) }
            if context.farthest > 0, distance > context.farthest + 100_000 { options.append(.farther(distance - context.farthest)) }
        }
        if context.litTotal >= 3, context.lit(place.placeKind) == 0 { options.append(.newKind(place.placeKind.rawValue, lit: context.litTotal)) }
        if place.placeKind == context.favourite { options.append(.favourite(place.placeKind.rawValue)) }
        if let mustSee = place.mustSee, context.litTotal > 0,
           !MustSee.allPlaces.contains(where: { $0.region == mustSee.region && context.visited.contains($0.id) }) {
            options.append(.untouchedRegion)
        }
        if mood == .any, options.isEmpty, Bool.random(using: &generator) { options.append(.mood(.any)) }
        guard !options.isEmpty else { return .none }
        return options[Int.random(in: 0..<min(2, options.count), using: &generator)]
    }

    static func stops(around place: Place, span: Span, context: Context) -> [String] {
        guard span.stopCount > 0, place.mustSeeID != nil else { return [] }
        let side = countries(of: place)
        var left = (MustSee.china + MustSee.world).filter {
            $0.id != place.id && $0.countryCode == nil && !context.visited.contains($0.id) && !leftOut.contains($0.id)
                && place.location.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) <= span.stopReach * 1000
                && !countries(of: Place($0)).isDisjoint(with: side)
        }
        var result: [String] = []
        var from = place.location
        while result.count < span.stopCount, !left.isEmpty {
            guard let index = left.indices.min(by: {
                from.distance(from: CLLocation(latitude: left[$0].latitude, longitude: left[$0].longitude))
                    < from.distance(from: CLLocation(latitude: left[$1].latitude, longitude: left[$1].longitude))
            }) else { break }
            let next = left.remove(at: index)
            result.append(next.id)
            from = CLLocation(latitude: next.latitude, longitude: next.longitude)
        }
        return result
    }

    static func itinerary(days: Int, places: Int) -> [ClosedRange<Int>] {
        guard places > 0, days >= places else { return places > 0 ? [1...max(days, 1)] : [] }
        var result: [ClosedRange<Int>] = []
        var next = 1
        let each = days / places, extra = days % places
        for index in 0..<places {
            let length = each + (index == 0 ? extra : 0)
            result.append(next...(next + length - 1))
            next += length
        }
        return result
    }

    static func dayOut(from now: Date = Date(), calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: now)
        return calendar.component(.hour, from: now) < 11 ? start : (calendar.date(byAdding: .day, value: 1, to: start) ?? start)
    }

    static func departure(early: Double, night: Double) -> Int {
        if early >= 0.2 { return 7 * 60 + 30 }
        if night >= 0.2 { return 10 * 60 }
        return 8 * 60 + 30
    }

    static func arrival(of ticket: Ticket, in stays: [Stay]) -> Date? {
        let place = ticket.draw.place
        return stays.lazy.filter { stay in
            guard stay.arrival >= ticket.kept else { return false }
            if let code = place.countryCode { return stay.countryCode == code }
            return stay.location.distance(from: place.location) <= place.radius * 1000
        }.map(\.arrival).min()
    }
}

// MARK: - Holidays & Moment

struct Holiday: Equatable, Sendable {
    let name: String
    let date: Date
    let span: BlindBox.Span

    func daysAway(from now: Date, calendar: Calendar = .current) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    static func next(after now: Date, calendar: Calendar = .current) -> Holiday? {
        let today = calendar.startOfDay(for: now)
        func solar(_ month: Int, _ day: Int) -> Date? {
            calendar.nextDate(after: today.addingTimeInterval(-1), matching: DateComponents(month: month, day: day), matchingPolicy: .nextTime)
        }
        func lunar(_ month: Int, _ day: Int) -> Date? {
            var chinese = Calendar(identifier: .chinese)
            chinese.timeZone = calendar.timeZone
            var parts = DateComponents(month: month, day: day)
            parts.isLeapMonth = false
            return chinese.nextDate(after: today.addingTimeInterval(-1), matching: parts, matchingPolicy: .nextTime)
        }
        let all: [(String, Date?, BlindBox.Span)] = [
            ("元旦", solar(1, 1), .holiday),
            ("春节", lunar(1, 1), .long),
            ("清明", solar(4, 5), .holiday),
            ("五一", solar(5, 1), .holiday),
            ("端午", lunar(5, 5), .holiday),
            ("中秋", lunar(8, 15), .holiday),
            ("国庆", solar(10, 1), .long),
        ]
        return all.compactMap { name, date, span in date.map { Holiday(name: name, date: $0, span: span) } }
            .min { $0.date < $1.date }
    }
}

struct BlindBoxMoment: Equatable {
    let line: String
    let span: BlindBox.Span

    private static let holidayHorizon = 21

    static func at(_ now: Date, holiday: Holiday?, calendar: Calendar = .current) -> BlindBoxMoment {
        if let holiday {
            let days = holiday.daysAway(from: now, calendar: calendar)
            if days == 0 {
                return BlindBoxMoment(line: "今天就是\(holiday.name)。出门走走吧，别辜负了。", span: .day)
            }
            if days <= holidayHorizon {
                return BlindBoxMoment(line: "离\(holiday.name)还有 \(days) 天。去哪儿，现在想正好。", span: holiday.span)
            }
        }
        let weekday = calendar.component(.weekday, from: now)
        let hour = calendar.component(.hour, from: now)
        switch weekday {
        case 7 where hour < 11, 1 where hour < 11:
            return BlindBoxMoment(line: "今天有空。不如现在就出门。", span: .day)
        case 7:
            return BlindBoxMoment(line: "今天有点晚了，明天还来得及。", span: .day)
        case 1:
            return BlindBoxMoment(line: "这个周末快过完了。下一个，交给盲盒吧。", span: .weekend)
        case 6:
            return BlindBoxMoment(line: "快到周末了。这次，别又在家躺过去。", span: .weekend)
        default:
            let left = 7 - weekday
            return BlindBoxMoment(line: "还有 \(left) 天到周末。先给自己留个念想。", span: .weekend)
        }
    }
}

// MARK: - Ideas & Missions (1:1 Upstream)

enum BlindBoxIdeas {
    static func ideas(for place: BlindBox.Place) -> (tips: [String], mission: String) {
        let seed = place.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        let all = tips(place.placeKind)
        let picked = [all[seed % all.count], all[(seed + 1) % all.count]]
        let allMissions = missions()
        return (picked, allMissions[seed % allMissions.count])
    }

    private static func tips(_ kind: MustSeePlace.Kind) -> [String] {
        switch kind {
        case .water:
            return ["绕着水边慢慢走一圈，不用赶。", "带块野餐垫，找片草地坐一下午。", "日落前一小时到，水面最好看。"]
        case .mountain:
            return ["早点上山，人少，空气也好。", "不用登顶，走到舒服的地方就够了。", "带点吃的，在山上吃什么都香。"]
        case .wild:
            return ["手机调成静音，听一会儿风。", "穿双好走的鞋，往人少的地方多走几步。", "留到天黑，抬头看看星星。"]
        case .heritage:
            return ["找个角落坐下，想想几百年前这里的人在做什么。", "别跳过讲解牌，一个小故事就够记很久。", "早点到，或者晚点走，就能躲开人潮。"]
        case .city:
            return ["先不看攻略，拐进第一条让你好奇的小巷。", "问问路边的店家，他们自己常去哪家吃。", "找家老店坐坐，看街上的人来人往。"]
        }
    }

    private static func missions() -> [String] {
        [
            "拍一张只有你知道在哪儿的照片。",
            "带一样这里才有的小东西回家。",
            "给很久没联系的人寄一张明信片。",
            "记下今天听到的最有意思的一句话。",
            "吃一样你从没吃过的东西。"
        ]
    }
}

// MARK: - Store (iOS 16 ObservableObject + Backup Compatibility)

@MainActor
final class BlindBoxStore: ObservableObject {
    static let shared = BlindBoxStore()
    static let dailyLimit = 3

    private static let ticketsKey = "wt16.blindbox.tickets.v2"
    private static let legacyKey = "wt16.blindbox.passes"
    private static let openKey = "wt16.blindbox.open.v2"
    private static let dayKey = "wt16.blindbox.day"
    private static let countKey = "wt16.blindbox.count"
    private static let recentKey = "wt16.blindbox.recent"

    @Published private(set) var tickets: [BlindBox.Ticket] = []
    @Published private(set) var open: BlindBox.Draw?
    @Published private(set) var openedToday: Int = 0

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.ticketsKey),
           let decoded = try? JSONDecoder().decode([BlindBox.Ticket].self, from: data) {
            tickets = decoded
        } else if let legacyData = defaults.data(forKey: Self.legacyKey),
                  let legacyPasses = try? JSONDecoder().decode([BoardingPass].self, from: legacyData) {
            tickets = legacyPasses.map(Self.ticket(from:))
            saveTickets()
        }
        open = defaults.data(forKey: Self.openKey).flatMap { try? JSONDecoder().decode(BlindBox.Draw.self, from: $0) }
        openedToday = defaults.string(forKey: Self.dayKey) == Self.today ? defaults.integer(forKey: Self.countKey) : 0
    }

    private static var today: String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    var waiting: [BlindBox.Ticket] { tickets.filter { $0.arrived == nil }.sorted { $0.kept > $1.kept } }
    var arrived: [BlindBox.Ticket] { tickets.filter { $0.arrived != nil }.sorted { ($0.arrived ?? .distantPast) > ($1.arrived ?? .distantPast) } }

    var remainingToday: Int {
        refreshDay()
        return max(Self.dailyLimit - openedToday, 0)
    }

    private func refreshDay() {
        if UserDefaults.standard.string(forKey: Self.dayKey) != Self.today, openedToday != 0 {
            openedToday = 0
        }
    }

    var recent: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []).union(tickets.map(\.id))
    }

    func record(_ draw: BlindBox.Draw) {
        refreshDay()
        openedToday += 1
        let defaults = UserDefaults.standard
        defaults.set(Self.today, forKey: Self.dayKey)
        defaults.set(openedToday, forKey: Self.countKey)
        defaults.set(Array(([draw.id] + (defaults.stringArray(forKey: Self.recentKey) ?? [])).prefix(20)), forKey: Self.recentKey)
        open = draw
        saveOpen()
    }

    @discardableResult
    func keep() -> BlindBox.Ticket? {
        guard let draw = open else { return nil }
        let ticket = BlindBox.Ticket(draw: draw, kept: Date())
        tickets.removeAll { $0.id == ticket.id }
        tickets.append(ticket)
        saveTickets()
        if let id = draw.place.mustSeeID {
            MustSeeUserStore.shared.addWish(id)
        }
        open = nil
        saveOpen()
        return ticket
    }

    func putBack() {
        open = nil
        saveOpen()
    }

    func remove(_ ticket: BlindBox.Ticket) {
        tickets.removeAll { $0.id == ticket.id }
        saveTickets()
    }

    func settle(stays: [Stay]) {
        var changed = false
        for idx in tickets.indices where tickets[idx].arrived == nil {
            if let date = BlindBox.arrival(of: tickets[idx], in: stays) {
                tickets[idx].arrived = date
                changed = true
            }
        }
        if changed { saveTickets() }
    }

    // MARK: - DataStore Backup Compatibility Bridge

    var savedPasses: [BoardingPass] {
        tickets.map { t in
            BoardingPass(
                placeID: t.draw.place.id,
                placeName: t.draw.place.localizedName,
                placeNameEn: t.draw.place.mustSee?.nameEn ?? "",
                region: t.draw.place.localizedRegion,
                latitude: t.draw.place.latitude,
                longitude: t.draw.place.longitude,
                kindRaw: t.draw.place.kind,
                distanceKm: t.draw.distance.map { $0 / 1000.0 },
                horizonTitle: t.draw.span.title,
                reason: t.draw.reason.text(for: t.draw.place),
                drawnAt: t.kept,
                isSaved: true,
                arrivedAt: t.arrived
            )
        }
    }

    func replaceAll(_ passes: [BoardingPass]) {
        tickets = passes.map(Self.ticket(from:))
        saveTickets()
    }

    /// 合并恢复备份中的盲盒登机牌（本机同 ID 保留，补充备份中缺失的登机牌）
    func mergeFromBackup(_ passes: [BoardingPass]) {
        var existingIDs = Set(tickets.map(\.id))
        var added = false
        for pass in passes {
            let converted = Self.ticket(from: pass)
            if existingIDs.insert(converted.id).inserted {
                tickets.append(converted)
                added = true
            }
        }
        if added { saveTickets() }
    }

    private static func ticket(from pass: BoardingPass) -> BlindBox.Ticket {
        let place: BlindBox.Place
        if let must = BlindBox.mustSee(id: pass.placeID) {
            place = BlindBox.Place(must)
        } else {
            place = BlindBox.Place(
                id: pass.placeID,
                name: pass.placeName,
                region: pass.region,
                latitude: pass.latitude,
                longitude: pass.longitude,
                kind: MustSeePlace.Kind(rawValue: pass.kindRaw) ?? .wild
            )
        }
        let span: BlindBox.Span
        switch pass.horizonTitle {
        case "周边一天", "一天": span = .day
        case "小长假": span = .holiday
        case "长假": span = .long
        default: span = .weekend
        }
        let draw = BlindBox.Draw(
            place: place,
            reason: .none,
            span: span,
            distance: pass.distanceKm.map { $0 * 1000.0 },
            stops: []
        )
        return BlindBox.Ticket(draw: draw, kept: pass.drawnAt, arrived: pass.arrivedAt)
    }

    private func saveTickets() {
        if let data = try? JSONEncoder().encode(tickets) {
            UserDefaults.standard.set(data, forKey: Self.ticketsKey)
        }
    }

    private func saveOpen() {
        UserDefaults.standard.set(open.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.openKey)
    }
}
