import Foundation
import SwiftUI
import CoreLocation
import MapKit

struct TrackChunk: Identifiable, Hashable, Sendable {
    var id: UUID
    var startDate: Date
    var endDate: Date
    var distance: Double
    var pointCount: Int
    var minLatitude: Double
    var maxLatitude: Double
    var minLongitude: Double
    var maxLongitude: Double
    var modeRaw: String
    var tripID: UUID?
    var pointsData: Data
    /// 轨迹来源（见 `TrackChunkSource`）。不同来源的轨迹不会被自动连成一段；nil 表示历史数据。
    var sourceRaw: String?

    init(id: UUID = UUID(), points: [TrackPoint], mode: MovementMode, tripID: UUID? = nil, sourceRaw: String? = nil) {
        self.id = id
        self.startDate = points.first?.timestamp ?? Date()
        self.endDate = points.last?.timestamp ?? Date()
        self.pointCount = points.count
        self.distance = TrackPoint.distance(of: points)
        self.modeRaw = mode.rawValue
        self.tripID = tripID
        self.minLatitude = points.map(\.latitude).min() ?? 0
        self.maxLatitude = points.map(\.latitude).max() ?? 0
        self.minLongitude = points.map(\.longitude).min() ?? 0
        self.maxLongitude = points.map(\.longitude).max() ?? 0
        self.pointsData = TrackCodec.encode(points)
        self.sourceRaw = sourceRaw
    }

    init(
        id: UUID,
        startDate: Date,
        endDate: Date,
        distance: Double,
        pointCount: Int,
        minLatitude: Double,
        maxLatitude: Double,
        minLongitude: Double,
        maxLongitude: Double,
        modeRaw: String,
        tripID: UUID? = nil,
        pointsData: Data,
        sourceRaw: String? = nil
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.distance = distance
        self.pointCount = pointCount
        self.minLatitude = minLatitude
        self.maxLatitude = maxLatitude
        self.minLongitude = minLongitude
        self.maxLongitude = maxLongitude
        self.modeRaw = modeRaw
        self.tripID = tripID
        self.pointsData = pointsData
        self.sourceRaw = sourceRaw
    }

    /// 仅停留模式专用的无轨迹点交通段（pointCount = 0，不在地图绘制乱线，时间线仅展示交通图标与时长）
    init(
        id: UUID = UUID(),
        startDate: Date,
        endDate: Date,
        mode: MovementMode,
        distance: Double = 0,
        tripID: UUID? = nil,
        sourceRaw: String? = nil
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.distance = distance
        self.pointCount = 0
        self.minLatitude = 0
        self.maxLatitude = 0
        self.minLongitude = 0
        self.maxLongitude = 0
        self.modeRaw = mode.rawValue
        self.tripID = tripID
        self.pointsData = Data()
        self.sourceRaw = sourceRaw
    }

    var mode: MovementMode { MovementMode(rawValue: modeRaw) ?? .unknown }
    var points: [TrackPoint] { TrackCodec.decode(pointsData) }
    var hasTrack: Bool { pointCount >= 2 }
    var duration: TimeInterval { max(0, endDate.timeIntervalSince(startDate)) }
    var averageSpeed: Double { duration > 0 ? distance / duration : 0 }
    var maxSpeed: Double { points.map(\.speed).max() ?? averageSpeed }
}

/// 轨迹切片来源：不同来源的轨迹不会被自动连成一段（时间线合并、地图连线都按来源区分）。
enum TrackChunkSource {
    /// app 自己记录的
    static let recording = "recording"
    /// GPX / CSV 导入的
    static let gpxImport = "gpx_import"
    /// 运动记录（Workout）导入的
    static let workoutImport = "workout_import"

    /// 两条轨迹是否属于同一来源。历史数据（nil）按"来源未知"处理，不阻止合并。
    static func isSame(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return true }
        return lhs == rhs
    }
}

enum TagState: Int, Sendable {
    case pending = 0
    case tagged = 1
    case failed = 2
}

struct Stay: Identifiable, Hashable, Sendable {
    var id: UUID
    var arrival: Date
    var departure: Date?
    var latitude: Double
    var longitude: Double
    var sampleCount: Int

    var placeName: String?
    var categoryRaw: String?
    var street: String?
    var city: String?
    var district: String?
    var region: String?
    var country: String?
    var countryCode: String?
    var isLandmark: Bool
    var tagStateRaw: Int

    var customName: String?
    var note: String?
    var moodRaw: String?
    var sourceRaw: String?
    var timeZoneID: String?
    var isUserLabeled: Bool = false

    init(
        id: UUID = UUID(),
        arrival: Date,
        departure: Date? = nil,
        coordinate: CLLocationCoordinate2D,
        sampleCount: Int = 1,
        sourceRaw: String? = nil
    ) {
        self.id = id
        self.arrival = arrival
        self.departure = departure
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.sampleCount = sampleCount
        self.isLandmark = false
        self.tagStateRaw = TagState.pending.rawValue
        self.sourceRaw = sourceRaw
        self.isUserLabeled = false
    }

    /// 是否由用户手动标记过（手动改名、手动修改类型、或归类为家/公司/学校）
    var isManuallyLabeled: Bool {
        if isUserLabeled { return true }
        if let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return true
        }
        if let raw = categoryRaw, ["home", "work", "school"].contains(raw) {
            return true
        }
        return false
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var location: CLLocation {
        CLLocation(latitude: latitude, longitude: longitude)
    }

    var tagState: TagState {
        get { TagState(rawValue: tagStateRaw) ?? .pending }
        set { tagStateRaw = newValue.rawValue }
    }

    var displayName: String {
        customName ?? placeName ?? street ?? city ?? "未知地点"
    }

    /// 城市 + 区县（如「某某市 某某县」「某某市 某某区」），自动去重同名
    var cityDistrictText: String? {
        let c = city?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let d = district?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        switch (c, d) {
        case (let c?, let d?) where c != d && !c.contains(d):
            return "\(c) \(d)"
        case (let c?, _):
            return c
        case (nil, let d?):
            return d
        default:
            return nil
        }
    }

    var subtitle: String? {
        let parts = [cityDistrictText ?? city, country].compactMap { $0 }.removingDuplicates()
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var duration: TimeInterval {
        max(0, (departure ?? Date()).timeIntervalSince(arrival))
    }

    var category: PlaceCategory {
        PlaceCategory(rawValue: categoryRaw)
    }

    var categoryDisplayTitle: String {
        isLandmark ? PlaceCategory.displayTitle(forRawValue: "sight") : PlaceCategory.displayTitle(forRawValue: categoryRaw)
    }

    var categoryDisplaySymbol: String {
        isLandmark ? "star.fill" : PlaceCategory.displaySymbol(forRawValue: categoryRaw)
    }

    var categoryDisplayTint: Color {
        isLandmark ? PlaceCategory.displayTint(forRawValue: "sight") : PlaceCategory.displayTint(forRawValue: categoryRaw)
    }

    var isFromPhotos: Bool {
        sourceRaw == PhotoFootprints.source
    }

    var isManual: Bool {
        sourceRaw == ManualVisit.source
    }

    var isFromTracks: Bool {
        sourceRaw == ImportedPlaces.source
    }

    /// Known from a photo or put in by hand rather than recorded live:
    /// lights up city/province/country/passport without acting as live position or triggering reunions/trips.
    var isRecalled: Bool {
        isFromPhotos || isManual
    }

    var cameInBulk: Bool {
        sourceRaw != nil
    }
}

enum ActivityType: String, CaseIterable, Identifiable, Sendable {
    case hiking, walking, running, cycling

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hiking: return "徒步"
        case .walking: return "步行"
        case .running: return "跑步"
        case .cycling: return "骑行"
        }
    }

    var emoji: String {
        switch self {
        case .hiking: return "🥾"
        case .walking: return "🚶"
        case .running: return "🏃"
        case .cycling: return "🚴"
        }
    }

    var symbol: String {
        switch self {
        case .hiking: return "figure.hiking"
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        }
    }
}

struct Trip: Identifiable, Hashable, Sendable {
    var id: UUID
    var title: String
    var startDate: Date
    var endDate: Date?
    var notes: String
    var coverEmoji: String
    var activityRaw: String?

    init(
        id: UUID = UUID(),
        title: String,
        startDate: Date = Date(),
        endDate: Date? = nil,
        notes: String = "",
        coverEmoji: String = "🧭",
        activityRaw: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.notes = notes
        self.coverEmoji = coverEmoji
        self.activityRaw = activityRaw
    }

    var isActive: Bool { endDate == nil }
    var activity: ActivityType? { activityRaw.flatMap(ActivityType.init(rawValue:)) }
    var isRecording: Bool { activityRaw != nil }
    var duration: TimeInterval { max(0, (endDate ?? Date()).timeIntervalSince(startDate)) }

    var dateRangeText: String {
        let cal = Calendar.current
        let end = max(startDate, (endDate ?? Date()).addingTimeInterval(-1))
        if cal.isDate(startDate, inSameDayAs: end) {
            return Formatters.string(startDate, format: "yyyy年M月d日")
        }
        let s1 = Formatters.string(startDate, format: "yyyy年M月d日")
        let endFmt = cal.isDate(startDate, equalTo: end, toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return "\(s1) – \(Formatters.string(end, format: endFmt))"
    }
}

struct PrivacyZone: Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var latitude: Double
    var longitude: Double
    var radius: Double

    init(id: UUID = UUID(), name: String, latitude: Double, longitude: Double, radius: Double = 300) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.radius = radius
    }

    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }

    func contains(_ coord: CLLocationCoordinate2D) -> Bool {
        location.distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude)) <= radius
    }
}

struct PlaceRule: Identifiable, Hashable, Codable, Sendable {
    var id: UUID
    var name: String
    var categoryRaw: String?
    var latitude: Double
    var longitude: Double
    var isActive: Bool
    var radius: Double
    var minDwellMinutes: Int

    init(
        id: UUID = UUID(),
        name: String,
        categoryRaw: String? = nil,
        latitude: Double,
        longitude: Double,
        isActive: Bool = true,
        radius: Double = 150,
        minDwellMinutes: Int = 10
    ) {
        self.id = id
        self.name = name
        self.categoryRaw = categoryRaw
        self.latitude = latitude
        self.longitude = longitude
        self.isActive = isActive
        self.radius = min(500, max(10, radius))
        self.minDwellMinutes = min(60, max(3, minDwellMinutes))
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var location: CLLocation {
        CLLocation(latitude: latitude, longitude: longitude)
    }

    var minDwellSeconds: TimeInterval {
        TimeInterval(minDwellMinutes) * 60
    }

    func contains(_ coord: CLLocationCoordinate2D) -> Bool {
        location.distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude)) <= radius
    }
}

enum MovementMode: String, CaseIterable, Sendable {
    case walking, running, cycling, automotive, subway, train, flying, unknown

    var title: String {
        switch self {
        case .walking: return "步行"
        case .running: return "跑步"
        case .cycling: return "骑行"
        case .automotive: return "乘车"
        case .subway: return "地铁"
        case .train: return "高铁/火车"
        case .flying: return "飞行"
        case .unknown: return "移动"
        }
    }

    var symbol: String {
        switch self {
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        case .automotive: return "car.fill"
        case .subway: return "tram.fill.tunnel"
        case .train: return "train.side.front.car"
        case .flying: return "airplane"
        case .unknown: return "location.north.line.fill"
        }
    }

    var uiColor: UIColor {
        switch self {
        case .walking: return .systemGreen
        case .running: return .systemOrange
        case .cycling: return .systemTeal
        case .automotive: return .systemBlue
        case .subway: return .systemIndigo
        case .train: return .systemCyan
        case .flying: return .systemPurple
        case .unknown: return .systemGray
        }
    }

    var color: Color { Color(uiColor) }
}

enum PlaceCategory: Equatable, Sendable {
    case home, school, work
    case food, cafe, nightlife, shopping
    case landmark, museum, park, nature, entertainment, sports
    case transport, airport, hotel, health, other
    /// 日常扩展类型（自动识别与手动选择共用同一套 rawValue）
    case hairSalon, carService, express, wellness, supermarket, arcade

    static let chosenRawValues: Set<String> = ["home", "school", "work", "restaurant", "cafe", "mall", "hotel", "sight"]

    init(rawValue: String?) {
        self = PlaceCategory.mapped(rawValue)
    }

    init(_ category: MKPointOfInterestCategory) {
        // 统一走 rawValue 字符串映射：不依赖具体枚举成员，避免 iOS 17+ 新增类型在 iOS 16 上编译失败
        self = PlaceCategory.mapped(category.rawValue)
    }

    private static func mapped(_ rawValue: String?) -> PlaceCategory {
        guard let rawValue, !rawValue.isEmpty else { return .other }
        switch rawValue {
        case "home": return .home
        case "work": return .work
        case "school", "MKPOICategorySchool", "MKPOICategoryUniversity": return .school
        case "mall", "MKPOICategoryStore": return .shopping
        case "restaurant", "MKPOICategoryRestaurant", "MKPOICategoryBakery", "MKPOICategoryFoodMarket",
             "MKPOICategoryBrewery", "MKPOICategoryWinery", "MKPOICategoryDistillery":
            return .food
        case "cafe", "MKPOICategoryCafe": return .cafe
        case "nightlife", "MKPOICategoryNightlife": return .nightlife
        case "sight", "MKPOICategoryLandmark", "MKPOICategoryNationalMonument",
             "MKPOICategoryCastle", "MKPOICategoryFortress", "MKPOICategoryScenicView":
            return .landmark
        case "MKPOICategoryMuseum", "MKPOICategoryLibrary": return .museum
        case "MKPOICategoryPark", "MKPOICategoryAmusementPark", "MKPOICategoryZoo", "MKPOICategoryAquarium":
            return .park
        case "MKPOICategoryNationalPark", "MKPOICategoryBeach", "MKPOICategoryCampground": return .nature
        case "MKPOICategoryTheater", "MKPOICategoryMovieTheater", "MKPOICategoryStadium": return .entertainment
        case "MKPOICategoryFitnessCenter": return .sports
        case "MKPOICategoryPublicTransport", "MKPOICategoryParking", "MKPOICategoryGasStation",
             "MKPOICategoryMarina", "MKPOICategoryCarRental", "MKPOICategoryEVCharger":
            return .transport
        case "MKPOICategoryAirport": return .airport
        case "hotel", "MKPOICategoryHotel": return .hotel
        case "MKPOICategoryHospital", "MKPOICategoryPharmacy": return .health
        // 日常扩展类型
        case "hair_salon": return .hairSalon
        case "car_service": return .carService
        case "express": return .express
        case "wellness": return .wellness
        case "supermarket": return .supermarket
        case "entertainment": return .arcade
        default: return .other
        }
    }

    /// 商户名关键词兜底识别：优先匹配用户自定义类型与自定义关键词，其次匹配内置关键词
    static func keywordRawValue(forMerchantName name: String?) -> String? {
        PlaceCategoryPreferences.matchCategoryRawValue(forMerchantName: name)
    }

    /// 地标类型（用 rawValue 构造，避免依赖不同系统版本才有的枚举成员）
    static let landmarkCategories: [MKPointOfInterestCategory] = [
        "MKPOICategoryMuseum", "MKPOICategoryNationalPark", "MKPOICategoryPark",
        "MKPOICategoryAmusementPark", "MKPOICategoryZoo", "MKPOICategoryAquarium",
        "MKPOICategoryBeach", "MKPOICategoryStadium", "MKPOICategoryTheater",
    ].compactMap { MKPointOfInterestCategory(rawValue: $0) }

    /// 干扰项：ATM、公厕、停车场、公交站、充电站、加油站等不适合作为"到访地点名称"的类型
    static let utilityCategories: Set<MKPointOfInterestCategory> = Set([
        "MKPOICategoryATM", "MKPOICategoryRestroom", "MKPOICategoryParking",
        "MKPOICategoryPublicTransport", "MKPOICategoryEVCharger", "MKPOICategoryGasStation",
    ].compactMap { MKPointOfInterestCategory(rawValue: $0) })

    private static let sightRawValues: Set<String> = [
        "MKPOICategoryMuseum", "MKPOICategoryNationalPark", "MKPOICategoryPark",
        "MKPOICategoryAmusementPark", "MKPOICategoryZoo", "MKPOICategoryAquarium",
        "MKPOICategoryBeach", "MKPOICategoryStadium", "MKPOICategoryTheater",
        "MKPOICategoryLandmark", "MKPOICategoryNationalMonument",
        "MKPOICategoryScenicView", "MKPOICategoryCastle", "MKPOICategoryFortress",
    ]

    static func isSight(_ category: MKPointOfInterestCategory?) -> Bool {
        guard let category else { return false }
        return sightRawValues.contains(category.rawValue)
    }

    static func rankingScore(_ category: MKPointOfInterestCategory?, distance: CLLocationDistance) -> Double {
        let handicap: Double
        switch category?.rawValue {
        case "MKPOICategoryMuseum", "MKPOICategoryNationalPark", "MKPOICategoryZoo",
             "MKPOICategoryAquarium", "MKPOICategoryStadium", "MKPOICategoryTheater":
            handicap = 60
        case "MKPOICategoryPark", "MKPOICategoryBeach":
            handicap = 90
        case "MKPOICategoryAmusementPark":
            handicap = 150
        case "MKPOICategoryLandmark", "MKPOICategoryNationalMonument":
            handicap = 0
        default:
            handicap = 120
        }
        return distance + handicap
    }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .school: return "graduationcap.fill"
        case .work: return "briefcase.fill"
        case .food: return "fork.knife"
        case .cafe: return "cup.and.saucer.fill"
        case .nightlife: return "wineglass.fill"
        case .shopping: return "bag.fill"
        case .landmark: return "building.columns.fill"
        case .museum: return "building.columns"
        case .park: return "tree.fill"
        case .nature: return "mountain.2.fill"
        case .entertainment: return "theatermasks.fill"
        case .sports: return "figure.run"
        case .transport: return "tram.fill"
        case .airport: return "airplane"
        case .hotel: return "bed.double.fill"
        case .health: return "cross.case.fill"
        case .hairSalon: return "scissors"
        case .carService: return "car.fill"
        case .express: return "shippingbox.fill"
        case .wellness: return "leaf.fill"
        case .supermarket: return "cart.fill"
        case .arcade: return "gamecontroller.fill"
        case .other: return "mappin"
        }
    }

    var tint: Color {
        switch self {
        case .home: return .blue
        case .school, .work: return .indigo
        case .food: return .orange
        case .cafe: return .brown
        case .nightlife: return .purple
        case .shopping: return .pink
        case .landmark, .museum: return .yellow
        case .park, .nature: return .green
        case .entertainment: return .purple
        case .sports: return .mint
        case .transport, .airport: return .teal
        case .hotel: return .cyan
        case .health: return .red
        case .hairSalon: return .pink
        case .carService: return .teal
        case .express: return .orange
        case .wellness: return .green
        case .supermarket: return .mint
        case .arcade: return .purple
        case .other: return .gray
        }
    }

    var label: String {
        switch self {
        case .home: return "家"
        case .school: return "学校"
        case .work: return "公司"
        case .food: return "餐厅"
        case .cafe: return "咖啡厅"
        case .nightlife: return "夜生活"
        case .shopping: return "商场"
        case .landmark: return "景点"
        case .museum: return "博物馆"
        case .park: return "公园"
        case .nature: return "自然"
        case .entertainment: return "娱乐"
        case .sports: return "运动"
        case .transport: return "交通"
        case .airport: return "机场"
        case .hotel: return "酒店"
        case .health: return "医疗"
        case .hairSalon: return "理发店"
        case .carService: return "汽车服务"
        case .express: return "快递驿站"
        case .wellness: return "美容足浴"
        case .supermarket: return "超市便利店"
        case .arcade: return "棋牌KTV"
        case .other: return "地点"
        }
    }

    // MARK: - 苹果原生 POI 类型目录（中文名 / 图标 / 分组）

    /// 全部常见苹果原生 MKPointOfInterestCategory 的展示信息，自动识别与手动菜单共用同一套命名
    static let optionCatalog: [PlaceCategoryOption] = PlaceCategoryGroup.allCases.flatMap { $0.options }

    static func option(forRawValue rawValue: String?) -> PlaceCategoryOption? {
        guard let rawValue, !rawValue.isEmpty else { return nil }
        return optionCatalog.first { $0.id == rawValue }
    }

    /// 具体类型的中文名（优先自定义类型与用户自定义覆盖名，其次原生 POI 中文名，最后退回大类名称）
    static func displayTitle(forRawValue rawValue: String?) -> String {
        if let rawValue, !rawValue.isEmpty {
            if let custom = PlaceCategoryPreferences.resolvedCustom(for: rawValue) {
                return custom.title
            }
            if let ovTitle = PlaceCategoryPreferences.resolvedOverride(for: rawValue)?.title, !ovTitle.isEmpty {
                return ovTitle
            }
        }
        if let match = option(forRawValue: rawValue) { return match.title }
        return PlaceCategory(rawValue: rawValue).label
    }

    /// 具体类型的图标（优先自定义类型与用户自定义覆盖图标，其次原生 POI 图标，最后退回大类图标）
    static func displaySymbol(forRawValue rawValue: String?) -> String {
        if let rawValue, !rawValue.isEmpty {
            if let custom = PlaceCategoryPreferences.resolvedCustom(for: rawValue) {
                return custom.symbol
            }
            if let ovSymbol = PlaceCategoryPreferences.resolvedOverride(for: rawValue)?.symbol, !ovSymbol.isEmpty {
                return ovSymbol
            }
        }
        if let match = option(forRawValue: rawValue) { return match.symbol }
        return PlaceCategory(rawValue: rawValue).symbol
    }

    /// 具体类型的主题色（优先自定义类型与用户自定义覆盖色，否则退回大类主题色）
    static func displayTint(forRawValue rawValue: String?) -> Color {
        if let rawValue, !rawValue.isEmpty {
            if let custom = PlaceCategoryPreferences.resolvedCustom(for: rawValue) {
                return custom.tint
            }
            if let ovColor = PlaceCategoryPreferences.resolvedOverride(for: rawValue)?.colorOption {
                return ovColor.color
            }
        }
        let cat = PlaceCategory(rawValue: rawValue)
        return cat == .other ? .gray : cat.tint
    }

    /// 兜底映射：当调用方仅传入 PlaceCategory 枚举而未传 rawValue 时，仍可查询用户自定义覆盖
    var defaultRawValue: String? {
        switch self {
        case .home: return "home"
        case .school: return "school"
        case .work: return "work"
        case .food: return "restaurant"
        case .cafe: return "cafe"
        case .nightlife: return "nightlife"
        case .shopping: return "mall"
        case .landmark: return "sight"
        case .museum: return "MKPOICategoryMuseum"
        case .park: return "MKPOICategoryPark"
        case .nature: return "MKPOICategoryNationalPark"
        case .entertainment: return "MKPOICategoryTheater"
        case .sports: return "MKPOICategoryFitnessCenter"
        case .transport: return "MKPOICategoryPublicTransport"
        case .airport: return "MKPOICategoryAirport"
        case .hotel: return "hotel"
        case .health: return "MKPOICategoryHospital"
        case .hairSalon: return "hair_salon"
        case .carService: return "car_service"
        case .express: return "express"
        case .wellness: return "wellness"
        case .supermarket: return "supermarket"
        case .arcade: return "entertainment"
        case .other: return nil
        }
    }
}

/// 单个苹果原生地图类型的展示信息
struct PlaceCategoryOption: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let symbol: String

    var category: PlaceCategory { PlaceCategory(rawValue: id) }
    var tint: Color { PlaceCategory.displayTint(forRawValue: id) }
}

/// 「更多类型」菜单的分组
enum PlaceCategoryGroup: String, CaseIterable, Identifiable, Sendable {
    case personalLife
    case dining
    case travel
    case outdoors
    case culture
    case healthEducation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .personalLife: return "个人与生活"
        case .dining: return "餐饮"
        case .travel: return "旅行"
        case .outdoors: return "公园与休闲"
        case .culture: return "文化与娱乐"
        case .healthEducation: return "健康与教育"
        }
    }

    var symbol: String {
        switch self {
        case .personalLife: return "person.crop.circle"
        case .dining: return "fork.knife"
        case .travel: return "airplane"
        case .outdoors: return "tree.fill"
        case .culture: return "building.columns"
        case .healthEducation: return "cross.case"
        }
    }

    var options: [PlaceCategoryOption] {
        switch self {
        case .personalLife:
            return [
                PlaceCategoryOption(id: "hair_salon", title: "理发店", symbol: "scissors"),
                PlaceCategoryOption(id: "car_service", title: "汽车服务", symbol: "car.fill"),
                PlaceCategoryOption(id: "express", title: "快递驿站", symbol: "shippingbox.fill"),
                PlaceCategoryOption(id: "wellness", title: "美容足浴", symbol: "leaf.fill"),
                PlaceCategoryOption(id: "supermarket", title: "超市便利店", symbol: "cart.fill"),
                PlaceCategoryOption(id: "entertainment", title: "棋牌KTV", symbol: "gamecontroller.fill"),
                PlaceCategoryOption(id: "MKPOICategoryBank", title: "银行", symbol: "building.columns.fill"),
                PlaceCategoryOption(id: "MKPOICategoryATM", title: "取款机", symbol: "banknote.fill"),
                PlaceCategoryOption(id: "MKPOICategoryPostOffice", title: "邮局", symbol: "envelope.fill"),
                PlaceCategoryOption(id: "MKPOICategoryLaundry", title: "洗衣店", symbol: "tshirt.fill"),
                PlaceCategoryOption(id: "MKPOICategoryRestroom", title: "公共厕所", symbol: "figure.stand"),
            ]
        case .dining:
            return [
                PlaceCategoryOption(id: "MKPOICategoryRestaurant", title: "餐厅", symbol: "fork.knife"),
                PlaceCategoryOption(id: "MKPOICategoryCafe", title: "咖啡厅", symbol: "cup.and.saucer.fill"),
                PlaceCategoryOption(id: "MKPOICategoryBakery", title: "面包甜点", symbol: "birthday.cake.fill"),
                PlaceCategoryOption(id: "MKPOICategoryNightlife", title: "酒吧夜生活", symbol: "wineglass.fill"),
                PlaceCategoryOption(id: "MKPOICategoryBrewery", title: "酿酒厂", symbol: "mug.fill"),
                PlaceCategoryOption(id: "MKPOICategoryWinery", title: "酒庄", symbol: "wineglass"),
                PlaceCategoryOption(id: "MKPOICategoryDistillery", title: "蒸馏酒厂", symbol: "flask.fill"),
                PlaceCategoryOption(id: "MKPOICategoryFoodMarket", title: "食品市场", symbol: "basket.fill"),
                PlaceCategoryOption(id: "MKPOICategoryStore", title: "商店", symbol: "bag.fill"),
            ]
        case .travel:
            return [
                PlaceCategoryOption(id: "MKPOICategoryHotel", title: "酒店", symbol: "bed.double.fill"),
                PlaceCategoryOption(id: "MKPOICategoryAirport", title: "机场", symbol: "airplane"),
                PlaceCategoryOption(id: "MKPOICategoryGasStation", title: "加油站", symbol: "fuelpump.fill"),
                PlaceCategoryOption(id: "MKPOICategoryEVCharger", title: "充电站", symbol: "bolt.car"),
                PlaceCategoryOption(id: "MKPOICategoryParking", title: "停车场", symbol: "parkingsign"),
                PlaceCategoryOption(id: "MKPOICategoryPublicTransport", title: "公共交通", symbol: "tram.fill"),
                PlaceCategoryOption(id: "MKPOICategoryCarRental", title: "租车", symbol: "car.fill"),
                PlaceCategoryOption(id: "MKPOICategoryMarina", title: "码头海港", symbol: "ferry.fill"),
            ]
        case .outdoors:
            return [
                PlaceCategoryOption(id: "MKPOICategoryPark", title: "公园", symbol: "tree.fill"),
                PlaceCategoryOption(id: "MKPOICategoryNationalPark", title: "国家公园", symbol: "mountain.2.fill"),
                PlaceCategoryOption(id: "MKPOICategoryBeach", title: "沙滩", symbol: "beach.umbrella.fill"),
                PlaceCategoryOption(id: "MKPOICategoryCampground", title: "露营地", symbol: "tent.fill"),
                PlaceCategoryOption(id: "MKPOICategoryAmusementPark", title: "游乐园", symbol: "ferris.wheel"),
                PlaceCategoryOption(id: "MKPOICategoryZoo", title: "动物园", symbol: "pawprint.fill"),
                PlaceCategoryOption(id: "MKPOICategoryAquarium", title: "水族馆", symbol: "fish.fill"),
                PlaceCategoryOption(id: "MKPOICategoryStadium", title: "体育场", symbol: "sportscourt.fill"),
                PlaceCategoryOption(id: "MKPOICategoryFitnessCenter", title: "健身中心", symbol: "dumbbell.fill"),
            ]
        case .culture:
            return [
                PlaceCategoryOption(id: "MKPOICategoryMuseum", title: "博物馆", symbol: "building.columns.fill"),
                PlaceCategoryOption(id: "MKPOICategoryTheater", title: "剧院", symbol: "theatermasks.fill"),
                PlaceCategoryOption(id: "MKPOICategoryMovieTheater", title: "电影院", symbol: "film.fill"),
                PlaceCategoryOption(id: "MKPOICategoryLibrary", title: "图书馆", symbol: "books.vertical.fill"),
                PlaceCategoryOption(id: "MKPOICategoryLandmark", title: "地标", symbol: "binoculars.fill"),
                PlaceCategoryOption(id: "MKPOICategoryCastle", title: "城堡", symbol: "building.2.fill"),
                PlaceCategoryOption(id: "MKPOICategoryFortress", title: "堡垒", symbol: "shield.fill"),
                PlaceCategoryOption(id: "MKPOICategoryNationalMonument", title: "国家纪念地", symbol: "flag.fill"),
            ]
        case .healthEducation:
            return [
                PlaceCategoryOption(id: "MKPOICategoryHospital", title: "医院", symbol: "cross.case.fill"),
                PlaceCategoryOption(id: "MKPOICategoryPharmacy", title: "药店", symbol: "pills.fill"),
                PlaceCategoryOption(id: "MKPOICategorySchool", title: "学校", symbol: "graduationcap.fill"),
                PlaceCategoryOption(id: "MKPOICategoryUniversity", title: "大学", symbol: "graduationcap.circle.fill"),
                PlaceCategoryOption(id: "MKPOICategoryFireStation", title: "消防站", symbol: "flame.fill"),
                PlaceCategoryOption(id: "MKPOICategoryPolice", title: "警察局", symbol: "shield.lefthalf.filled"),
            ]
        }
    }
}

extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum Formatters {
    static func distance(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", meters / 1000)
        }
        return "\(Int(meters.rounded())) m"
    }

    static func speed(_ metersPerSecond: Double) -> String {
        String(format: "%.1f km/h", max(0, metersPerSecond) * 3.6)
    }

    static func pace(distance meters: Double, duration seconds: TimeInterval) -> String {
        guard meters >= 50, seconds > 0 else { return "--'--\"" }
        let secPerKm = seconds / (meters / 1000.0)
        let mins = Int(secPerKm) / 60
        let secs = Int(secPerKm) % 60
        return String(format: "%d'%02d\"/km", mins, secs)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int(seconds / 60))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 {
            return "\(hours)小时\(minutes)分"
        } else if hours > 0 {
            return "\(hours)小时"
        }
        return "\(minutes)分钟"
    }

    private static let formatterLock = NSLock()
    private static var formatterCache: [String: DateFormatter] = [:]

    /// 线程安全的缓存 DateFormatter，避免视图滚动与刷新期间重复初始化 ICU 格式化器
    static func string(_ date: Date, format: String, localeID: String = "zh_CN") -> String {
        let key = "\(localeID)|\(format)"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let f: DateFormatter
        if let cached = formatterCache[key] {
            f = cached
        } else {
            let created = DateFormatter()
            created.locale = Locale(identifier: localeID)
            created.dateFormat = format
            formatterCache[key] = created
            f = created
        }
        return f.string(from: date)
    }

    static func timeHM(_ date: Date) -> String {
        string(date, format: "HH:mm", localeID: "en_US_POSIX")
    }

    static func dayTitle(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "今天" }
        if cal.isDateInYesterday(date) { return "昨天" }
        let fmt = cal.isDate(date, equalTo: Date(), toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return string(date, format: fmt)
    }

    static func weekdaySubtitle(_ date: Date) -> String {
        string(date, format: "yyyy年 · EEEE")
    }
}

/// 「同名地点」判据的唯一出口。
///
/// 展示层（地点管理页 / 地点地图）与备份合并层各用一套名称口径，**不要混用**：
/// - 展示层 `displayName(of:)`：只认 customName → placeName。
/// - 备份合并层 `canonicalName(of:)`：customName → placeName → street → city。
/// 距离上限同样按用途各自保留。
enum PlaceMatch {
    /// 展示层「同名也归入该规则」的距离上限（米）：规则半径更小时按它放宽。
    static let displaySameNameRadius: Double = 140
    /// 备份合并接续进行中停留的同名距离上限（米）。
    static let mergeSameNameRadius: Double = 300

    /// 停留的规范名称（备份合并层）：按 customName → placeName → street → city 取第一个非空值。
    /// 不能用 `displayName`：四个字段都为空时它回退成常量「未知地点」，
    /// 会把两个毫不相干的未命名地点判成同名。
    static func canonicalName(of stay: Stay) -> String? {
        for candidate in [stay.customName, stay.placeName, stay.street, stay.city] {
            guard let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            return name
        }
        return nil
    }

    /// 停留的展示名称（展示层）：只认 customName → placeName，**不认 street / city**。
    /// 街道名与城市名是「面」而不是「点」：规则名恰为某条街道或某座城市时，
    /// 用它们判同名会把该街道/城市 140m 内所有毫不相干的停留都并进同一个规则桶。
    /// 合并层仍用四字段口径（接续宁可宽一点，否则同地点的进行中停留会断成两条）。
    static func displayName(of stay: Stay) -> String? {
        for candidate in [stay.customName, stay.placeName] {
            guard let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            return name
        }
        return nil
    }

    /// 两条停留是否同名（备份合并接续用）。
    static func sameName(_ lhs: Stay, _ rhs: Stay) -> Bool {
        guard let l = canonicalName(of: lhs), let r = canonicalName(of: rhs) else { return false }
        return l == r
    }

    /// 停留与地点规则是否同名（展示层把停留归入规则桶用）。
    static func sameName(stay: Stay, ruleName: String) -> Bool {
        guard let name = displayName(of: stay) else { return false }
        return name == ruleName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 停留展示名与规则名是否一致（规则认领停留时用）。
    /// `Stay.displayName` 在四个字段都为空时会回退成常量「未知地点」，
    /// 直接拿它比会把所有未命名停留都判成与「未知地点」规则同名，所以这里走 `displayName(of:)`。
    static func sameDisplayName(stay: Stay, rule: PlaceRule) -> Bool {
        guard let name = displayName(of: stay) else { return false }
        return name == rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 检索用的扁平化文本：把行分隔符换成空格。
    /// 关键词/备注是用行分隔符 join 起来的，整串 `contains` 匹配时，含空格的查询
    /// （如「北京 朝阳」）永远跨不过分隔符，必须先拍平。
    static func searchableText(_ joined: String) -> String {
        joined
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
