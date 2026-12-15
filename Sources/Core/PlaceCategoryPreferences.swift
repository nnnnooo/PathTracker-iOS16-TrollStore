import SwiftUI
import UIKit

// MARK: - 自定义颜色表（跨视图 & 备份统一）

enum PlaceCategoryColor: String, CaseIterable, Codable, Identifiable, Sendable {
    case blue, indigo, purple, pink, red, orange, yellow, green, mint, teal, cyan, brown, gray

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blue: return "海蓝"
        case .indigo: return "靛蓝"
        case .purple: return "紫罗兰"
        case .pink: return "樱花粉"
        case .red: return "朱红"
        case .orange: return "暖橙"
        case .yellow: return "琥珀黄"
        case .green: return "翠绿"
        case .mint: return "薄荷绿"
        case .teal: return "青绿"
        case .cyan: return "天青"
        case .brown: return "咖啡棕"
        case .gray: return "石板灰"
        }
    }

    var color: Color {
        switch self {
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        case .pink: return .pink
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .mint: return .mint
        case .teal: return .teal
        case .cyan: return .cyan
        case .brown: return .brown
        case .gray: return .gray
        }
    }

    var uiColor: UIColor {
        switch self {
        case .blue: return .systemBlue
        case .indigo: return .systemIndigo
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .mint: return .systemMint
        case .teal: return .systemTeal
        case .cyan: return .systemCyan
        case .brown: return .systemBrown
        case .gray: return .systemGray
        }
    }

    static var selectableCases: [PlaceCategoryColor] {
        [.blue, .indigo, .purple, .pink, .red, .orange, .yellow, .green, .mint, .teal, .cyan, .brown]
    }
}

// MARK: - 自定义地点类型与样式覆盖

/// 用户新建的自定义地点类型
struct CustomPlaceCategory: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var title: String
    var symbol: String
    var colorRaw: String
    /// 自动匹配关键词（商户名命中任意关键词时自动归类为此类型）
    var customKeywords: [String]? = nil

    init(
        id: String = "custom.\(UUID().uuidString)",
        title: String,
        symbol: String,
        color: PlaceCategoryColor,
        customKeywords: [String]? = nil
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.colorRaw = color.rawValue
        self.customKeywords = customKeywords
    }

    var colorOption: PlaceCategoryColor {
        PlaceCategoryColor(rawValue: colorRaw) ?? .blue
    }

    var tint: Color { colorOption.color }
}

/// 对任意内置类型的自定义覆盖（修改名称 / 图标 / 颜色 / 自动匹配关键词，保留原 rawValue 不影响自动识别）
struct PlaceCategoryStyleOverride: Codable, Equatable, Hashable, Sendable {
    var title: String?
    var symbol: String?
    var colorRaw: String?
    var customKeywords: [String]? = nil

    var colorOption: PlaceCategoryColor? {
        colorRaw.flatMap(PlaceCategoryColor.init(rawValue:))
    }

    var isEmpty: Bool {
        title == nil && symbol == nil && colorRaw == nil && customKeywords == nil
    }
}

/// 用户自定义的地点类型分组（可自由往里面添加已有内置类型或自定义类型）
struct CustomCategoryGroup: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var symbol: String
    var itemIDs: [String]

    init(id: String = UUID().uuidString, title: String, symbol: String = "folder.fill", itemIDs: [String] = []) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.itemIDs = itemIDs
    }
}

/// 完整备份快照（写入 SQLite `app_backup_state`）
struct PlaceCategoryBackupPayload: Codable, Equatable, Sendable {
    var pinned: [String]
    var customCategories: [CustomPlaceCategory]
    var overrides: [String: PlaceCategoryStyleOverride]
    var sectionOrders: [String: [String]]? = nil
    var customGroups: [CustomCategoryGroup]? = nil
    var hiddenIDs: [String]? = nil
}

// MARK: - 常用地点类型条目

/// 菜单里的一个类型条目。
/// `kindRawValue` 不为 nil 时表示这是内置的 `StayDetailSheet.PlaceKind`（家 / 公司 / 学校…），
/// 选中后走「顺带改名」的旧逻辑；否则按 rawValue 直接写入 `categoryRaw`。
struct PlaceTypeEntry: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let tint: Color
    let kindRawValue: String?
    let isCustom: Bool

    init(
        id: String,
        title: String,
        symbol: String,
        tint: Color? = nil,
        kindRawValue: String? = nil,
        isCustom: Bool = false
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        let fallbackCat = PlaceCategory(rawValue: id)
        self.tint = tint ?? (fallbackCat == .other ? .gray : fallbackCat.tint)
        self.kindRawValue = kindRawValue
        self.isCustom = isCustom
    }

    var category: PlaceCategory { PlaceCategory(rawValue: id) }
}

/// 类型菜单的选择结果
enum PlaceTypeSelection: Equatable {
    case kind(String)
    case raw(String)
}

// MARK: - 线程安全的只读快照（供 PlaceCategory 全局样式解析随时读取）

private final class CategoryStyleCache: @unchecked Sendable {
    static let shared = CategoryStyleCache()
    private let lock = NSLock()
    private var customList: [CustomPlaceCategory] = []
    private var customByID: [String: CustomPlaceCategory] = [:]
    private var overridesByID: [String: PlaceCategoryStyleOverride] = [:]

    func update(custom: [CustomPlaceCategory], overrides: [String: PlaceCategoryStyleOverride]) {
        lock.lock()
        customList = custom
        customByID = Dictionary(uniqueKeysWithValues: custom.map { ($0.id, $0) })
        overridesByID = overrides
        lock.unlock()
    }

    func custom(for id: String) -> CustomPlaceCategory? {
        lock.lock()
        defer { lock.unlock() }
        return customByID[id]
    }

    func override(for id: String) -> PlaceCategoryStyleOverride? {
        lock.lock()
        defer { lock.unlock() }
        return overridesByID[id]
    }

    func snapshot() -> (custom: [CustomPlaceCategory], overrides: [String: PlaceCategoryStyleOverride]) {
        lock.lock()
        defer { lock.unlock() }
        return (customList, overridesByID)
    }
}

// MARK: - 地点类型配置中心

/// 持久化配置：主菜单置顶类型 + 用户新建自定义类型 + 内置类型名称/图标/颜色自定义
final class PlaceCategoryPreferences: ObservableObject {
    static let shared = PlaceCategoryPreferences()

    static let storageKey = "wt16.place.pinnedCategories"
    static let customStorageKey = "wt16.place.customCategories"
    static let overridesStorageKey = "wt16.place.categoryOverrides"
    static let sectionOrderStorageKey = "wt16.place.sectionOrders"
    static let customGroupsStorageKey = "wt16.place.customGroups"
    static let hiddenIDsStorageKey = "wt16.place.hiddenCategories"
    static let kindSectionKey = "kind"

    static let defaultPinned: [String] = [
        "home", "work", "school",
        "MKPOICategoryRestaurant", "MKPOICategoryCafe",
        "mall", "MKPOICategoryHotel", "sight",
    ]

    /// 内置 PlaceKind 的默认展示表
    static let defaultKindEntries: [PlaceTypeEntry] = [
        PlaceTypeEntry(id: "home", title: "家", symbol: "house.fill", tint: .blue, kindRawValue: "home"),
        PlaceTypeEntry(id: "work", title: "公司", symbol: "briefcase.fill", tint: .indigo, kindRawValue: "work"),
        PlaceTypeEntry(id: "school", title: "学校", symbol: "graduationcap.fill", tint: .indigo, kindRawValue: "school"),
        PlaceTypeEntry(id: "restaurant", title: "餐厅", symbol: "fork.knife", tint: .orange, kindRawValue: "restaurant"),
        PlaceTypeEntry(id: "cafe", title: "咖啡厅", symbol: "cup.and.saucer.fill", tint: .brown, kindRawValue: "cafe"),
        PlaceTypeEntry(id: "mall", title: "商场", symbol: "bag.fill", tint: .pink, kindRawValue: "mall"),
        PlaceTypeEntry(id: "hotel", title: "酒店", symbol: "bed.double.fill", tint: .cyan, kindRawValue: "hotel"),
        PlaceTypeEntry(id: "sight", title: "景点", symbol: "binoculars.fill", tint: .yellow, kindRawValue: "sight"),
    ]

    /// 保持向后兼容的静态属性（读取时已叠加用户自定义排序与名称/图标/颜色）
    static var kindEntries: [PlaceTypeEntry] {
        shared.orderedKindEntries
    }

    /// 内置商户名自动匹配关键词表（编辑页直接展示且支持用户增删修改）
    static let defaultMatchKeywords: [String: [String]] = [
        "MKPOICategoryHospital": ["医院", "中医院", "急救中心", "诊所", "卫生院", "卫生服务中心", "门诊", "保健院", "口腔", "牙科", "医馆"],
        "MKPOICategoryPharmacy": ["药店", "大药房", "药房"],
        "hair_salon": ["理发", "美发", "剪发", "造型", "barber", "hair", "salon"],
        "car_service": ["洗车", "汽修", "修车", "保养", "轮胎", "4s", "汽车服务", "汽车美容"],
        "express": ["菜鸟", "驿站", "快递", "丰巢", "速递", "邮局代收"],
        "wellness": ["足浴", "足疗", "按摩", "推拿", "spa", "美容", "美甲", "养生", "采耳"],
        "supermarket": ["超市", "便利店", "便利", "罗森", "全家", "7-11", "711", "盒马", "山姆", "永辉", "华润", "物美", "十足"],
        "entertainment": ["ktv", "棋牌", "麻将", "茶楼", "桌游", "电玩", "网吧", "台球"],
        "MKPOICategoryCafe": ["咖啡", "星巴克", "瑞幸", "库迪", "奶茶", "茶饮", "霸王茶姬", "喜茶", "奈雪", "古茗", "茶百道"],
        "MKPOICategoryRestaurant": ["餐厅", "饭店", "酒楼", "火锅", "烧烤", "面馆", "小吃", "粥", "鱼头", "菜馆", "快餐", "私房菜", "食堂", "大排档", "拉面", "料理"],
        "MKPOICategoryHotel": ["酒店", "宾馆", "民宿", "客栈", "招待所", "度假村", "旅馆"],
        "MKPOICategoryBank": ["银行", "农商行", "信用社"],
        "MKPOICategorySchool": ["学校", "小学", "中学", "高中", "幼儿园", "大学", "学院"]
    ]

    /// 内置关键词匹配优先级顺序（更具体的医疗/生活服务优先于泛餐厅/商店）
    private static let defaultMatchOrder: [String] = [
        "MKPOICategoryHospital", "MKPOICategoryPharmacy",
        "hair_salon", "car_service", "express", "wellness", "supermarket", "entertainment",
        "MKPOICategoryCafe", "MKPOICategoryRestaurant", "MKPOICategoryHotel",
        "MKPOICategoryBank", "MKPOICategorySchool"
    ]

    /// 按分类组织的系统 SF Symbols 图标库（运行时自动按当前 iOS 版本过滤，确保不出现空白格；每类默认显示两行 + 末尾「更多」原位展开）
    static let symbolPalette: [(group: String, symbols: [String])] = {
        let raw: [(String, [String])] = [
            ("生活与居住", [
                "house.fill", "building.2.fill", "bed.double.fill", "sofa.fill",
                "pawprint.fill", "heart.fill", "person.2.fill", "figure.2.and.child.holdinghands",
                "scissors", "shippingbox.fill", "tshirt.fill", "wrench.and.screwdriver.fill",
                "house.lodge.fill", "building.fill", "key.fill", "door.left.hand.open",
                "chair.lounge.fill", "lamp.desk.fill", "bathtub.fill", "shower.fill",
                "washer.fill", "refrigerator.fill", "stove.fill", "tv.fill",
                "wifi", "lock.fill", "lightbulb.fill", "stroller.fill",
                "teddybear.fill", "person.fill", "person.3.fill", "hammer.fill"
            ]),
            ("餐饮与消费", [
                "fork.knife", "cup.and.saucer.fill", "takeoutbag.and.cup.and.straw.fill", "birthday.cake.fill",
                "wineglass.fill", "mug.fill", "cart.fill", "bag.fill",
                "basket.fill", "gift.fill", "creditcard.fill", "banknote.fill",
                "storefront.fill", "fork.knife.circle.fill", "carrot.fill", "frying.pan.fill",
                "popcorn.fill", "waterbottle.fill", "flame.fill", "snowflake",
                "yensign.circle.fill", "dollarsign.circle.fill", "giftcard.fill", "eyeglasses",
                "comb.fill", "ticket.fill", "qrcode", "barcode.viewfinder",
                "tag.circle.fill", "bag.circle.fill", "cart.circle.fill", "handbag.fill"
            ]),
            ("工作与学习", [
                "briefcase.fill", "laptopcomputer", "building.columns.fill", "graduationcap.fill",
                "book.fill", "books.vertical.fill", "pencil.and.ruler.fill", "doc.text.fill",
                "envelope.fill", "phone.fill", "calendar", "clock.fill",
                "desktopcomputer", "ipad", "iphone", "keyboard.fill",
                "printer.fill", "server.rack", "book.closed.fill", "newspaper.fill",
                "folder.fill", "paperclip", "ruler.fill", "backpack.fill",
                "studentdesk", "chart.bar.fill", "chart.pie.fill", "network"
            ]),
            ("运动与娱乐", [
                "dumbbell.fill", "figure.run", "figure.walk", "bicycle",
                "sportscourt.fill", "gamecontroller.fill", "film.fill", "music.note",
                "theatermasks.fill", "mic.fill", "camera.fill", "paintbrush.fill",
                "figure.hiking", "figure.pool.swim", "figure.yoga", "figure.basketball",
                "figure.badminton", "figure.tennis", "figure.table.tennis", "figure.skiing.downhill",
                "figure.golf", "figure.bowling", "figure.fishing", "figure.climbing",
                "soccerball", "basketball.fill", "tennisball.fill", "trophy.fill",
                "medal.fill", "headphones", "guitars.fill", "party.popper.fill",
                "balloon.fill", "photo.fill", "paintpalette.fill", "dice.fill"
            ]),
            ("出行与自然", [
                "car.fill", "bus.fill", "tram.fill", "airplane",
                "ferry.fill", "fuelpump.fill", "bolt.car.fill", "parkingsign.circle.fill",
                "tree.fill", "mountain.2.fill", "leaf.fill", "fish.fill",
                "tent.fill", "binoculars.fill", "beach.umbrella.fill", "sun.max.fill",
                "car.2.fill", "cablecar.fill", "sailboat.fill", "scooter",
                "ev.charger.fill", "map.fill", "signpost.right.fill", "suitcase.rolling.fill",
                "moon.stars.fill", "cloud.sun.fill", "water.waves", "bird.fill",
                "hare.fill", "tortoise.fill", "ladybug.fill", "globe.asia.australia.fill"
            ]),
            ("健康与标记", [
                "cross.case.fill", "pills.fill", "stethoscope", "star.fill",
                "flag.fill", "mappin.circle.fill", "sparkles", "tag.fill",
                "cross.fill", "pill.fill", "syringe.fill", "bandage.fill",
                "heart.text.square.fill", "waveform.path.ecg", "lungs.fill", "eye.fill",
                "facemask.fill", "medical.thermometer.fill", "bookmark.fill", "crown.fill",
                "bell.fill", "pin.fill", "rosette", "seal.fill",
                "shield.fill", "bolt.fill", "gearshape.fill", "wand.and.stars",
                "circle.fill", "square.fill", "triangle.fill", "diamond.fill"
            ])
        ]
        return raw.compactMap { group, symbols in
            let valid = symbols.filter { UIImage(systemName: $0) != nil }
            return valid.isEmpty ? nil : (group, valid)
        }
    }()

    @Published private(set) var pinned: [String]
    @Published private(set) var customCategories: [CustomPlaceCategory]
    @Published private(set) var overrides: [String: PlaceCategoryStyleOverride]
    /// 内置分组的自定义排序（key 为 "kind" 或 PlaceCategoryGroup.rawValue）
    @Published private(set) var sectionOrders: [String: [String]]
    @Published private(set) var customGroups: [CustomCategoryGroup]
    @Published private(set) var hiddenIDs: Set<String>

    private init() {
        let ud = UserDefaults.standard
        let loadedCustom: [CustomPlaceCategory]
        if let data = ud.data(forKey: Self.customStorageKey),
           let decoded = try? JSONDecoder().decode([CustomPlaceCategory].self, from: data) {
            loadedCustom = decoded
        } else {
            loadedCustom = []
        }

        let loadedOverrides: [String: PlaceCategoryStyleOverride]
        if let data = ud.data(forKey: Self.overridesStorageKey),
           let decoded = try? JSONDecoder().decode([String: PlaceCategoryStyleOverride].self, from: data) {
            loadedOverrides = decoded
        } else {
            loadedOverrides = [:]
        }

        let loadedOrders: [String: [String]]
        if let data = ud.data(forKey: Self.sectionOrderStorageKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            loadedOrders = decoded
        } else {
            loadedOrders = [:]
        }

        let loadedGroups: [CustomCategoryGroup]
        if let data = ud.data(forKey: Self.customGroupsStorageKey),
           let decoded = try? JSONDecoder().decode([CustomCategoryGroup].self, from: data) {
            loadedGroups = decoded
        } else {
            loadedGroups = []
        }

        let loadedHidden = Set(ud.stringArray(forKey: Self.hiddenIDsStorageKey) ?? [])

        let stored = ud.stringArray(forKey: Self.storageKey) ?? []
        self.customCategories = loadedCustom
        self.overrides = loadedOverrides
        self.sectionOrders = loadedOrders
        self.customGroups = loadedGroups
        self.hiddenIDs = loadedHidden
        self.pinned = Self.normalized(stored, custom: loadedCustom, overrides: loadedOverrides)
        CategoryStyleCache.shared.update(custom: loadedCustom, overrides: loadedOverrides)
    }

    private func syncCache() {
        CategoryStyleCache.shared.update(custom: customCategories, overrides: overrides)
    }

    // MARK: - 全局解析（供 PlaceCategory 与各视图调用）

    nonisolated static func resolvedCustom(for rawValue: String) -> CustomPlaceCategory? {
        CategoryStyleCache.shared.custom(for: rawValue)
    }

    nonisolated static func resolvedOverride(for rawValue: String) -> PlaceCategoryStyleOverride? {
        CategoryStyleCache.shared.override(for: rawValue)
    }

    /// 解析文本输入为去重后的关键词数组（支持中英文逗号、顿号、空格、换行分隔）
    static func parseKeywords(_ rawText: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，、;；\n\t ")
        var seen = Set<String>()
        var result: [String] = []
        for token in rawText.components(separatedBy: separators) {
            let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    /// 读取某类型的当前生效关键词（用户已自定义则优先，否则返回内置默认关键词）
    func keywords(for id: String) -> [String] {
        if let custom = customCategories.first(where: { $0.id == id }) {
            return custom.customKeywords ?? []
        }
        if let ovKeywords = overrides[id]?.customKeywords {
            return ovKeywords
        }
        return Self.defaultMatchKeywords[id] ?? []
    }

    /// 负向排除：商户名命中这些词时，即使包含某类型的关键词也不归入该类型。
    /// 例：「旅游驿站」包含「驿站」，但它不是快递驿站。
    static let defaultMatchExclusions: [String: [String]] = [
        "express": ["旅游", "游客", "集散", "服务区", "景区", "景点"]
    ]

    /// 按商户名关键词自动匹配地点类型：优先匹配用户自定义类型与自定义覆盖关键词，其次内置默认关键词
    nonisolated static func matchCategoryRawValue(forMerchantName name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        let text = name.lowercased()
        let snap = CategoryStyleCache.shared.snapshot()

        func hit(_ words: [String]) -> Bool {
            words.contains { !$0.isEmpty && text.contains($0.lowercased()) }
        }

        func excluded(_ rawID: String) -> Bool {
            guard let words = defaultMatchExclusions[rawID], !words.isEmpty else { return false }
            return hit(words)
        }

        // 1. 优先匹配用户自建类型配置的关键词
        for custom in snap.custom {
            if let words = custom.customKeywords, !words.isEmpty, hit(words), !excluded(custom.id) {
                return custom.id
            }
        }

        // 2. 匹配所有用户覆盖了关键词的非默认内置类型
        let defaultKeys = defaultMatchOrder
        for (rawID, ov) in snap.overrides where !defaultKeys.contains(rawID) {
            if let words = ov.customKeywords, !words.isEmpty, hit(words), !excluded(rawID) {
                return rawID
            }
        }

        // 3. 按优先级匹配内置类型（若用户编辑过则以用户关键词为准，支持清空关闭）
        for rawID in defaultKeys {
            let words = snap.overrides[rawID]?.customKeywords ?? defaultMatchKeywords[rawID] ?? []
            if !words.isEmpty, hit(words), !excluded(rawID) {
                return rawID
            }
        }
        return nil
    }

    /// 获取内置类型的原始默认样式（未叠加用户覆盖）
    static func defaultStyle(for id: String) -> (title: String, symbol: String, color: PlaceCategoryColor, kindRawValue: String?) {
        if let kind = defaultKindEntries.first(where: { $0.id == id }) {
            return (kind.title, kind.symbol, colorOption(for: kind.category), kind.kindRawValue)
        }
        if let option = PlaceCategory.option(forRawValue: id) {
            return (option.title, option.symbol, colorOption(for: option.category), nil)
        }
        let cat = PlaceCategory(rawValue: id)
        return (cat.label, cat.symbol, colorOption(for: cat), nil)
    }

    static func colorOption(for category: PlaceCategory) -> PlaceCategoryColor {
        switch category {
        case .home: return .blue
        case .school, .work: return .indigo
        case .food, .express: return .orange
        case .cafe: return .brown
        case .nightlife, .entertainment, .arcade: return .purple
        case .shopping, .hairSalon: return .pink
        case .landmark, .museum: return .yellow
        case .park, .nature, .wellness: return .green
        case .sports, .supermarket: return .mint
        case .transport, .airport, .carService: return .teal
        case .hotel: return .cyan
        case .health: return .red
        case .other: return .gray
        }
    }

    static func entry(for id: String) -> PlaceTypeEntry {
        shared.entry(for: id)
    }

    func entry(for id: String) -> PlaceTypeEntry {
        if let custom = customCategories.first(where: { $0.id == id }) {
            return PlaceTypeEntry(
                id: custom.id,
                title: custom.title,
                symbol: custom.symbol,
                tint: custom.tint,
                kindRawValue: nil,
                isCustom: true
            )
        }
        let def = Self.defaultStyle(for: id)
        let ov = overrides[id]
        return PlaceTypeEntry(
            id: id,
            title: ov?.title?.nilIfEmpty ?? def.title,
            symbol: ov?.symbol?.nilIfEmpty ?? def.symbol,
            tint: ov?.colorOption?.color ?? def.color.color,
            kindRawValue: def.kindRawValue,
            isCustom: false
        )
    }

    static func normalized(
        _ list: [String],
        custom: [CustomPlaceCategory] = shared.customCategories,
        overrides: [String: PlaceCategoryStyleOverride] = shared.overrides
    ) -> [String] {
        let validCustomIDs = Set(custom.map(\.id))
        var seenIDs = Set<String>()
        var seenTitles = Set<String>()
        var result: [String] = []
        for raw in list {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !seenIDs.contains(id) else { continue }
            // 如果某个 custom.xxx 已经被删除，过滤掉避免出现空壳条目
            if id.hasPrefix("custom."), !validCustomIDs.contains(id) { continue }
            let title: String
            if let c = custom.first(where: { $0.id == id }) {
                title = c.title
            } else {
                title = overrides[id]?.title?.nilIfEmpty ?? defaultStyle(for: id).title
            }
            guard !seenTitles.contains(title) else { continue }
            seenIDs.insert(id)
            seenTitles.insert(title)
            result.append(id)
        }
        return result.isEmpty ? defaultPinned : result
    }

    // MARK: - 读取

    var pinnedEntries: [PlaceTypeEntry] { pinned.map { entry(for: $0) } }

    var customEntries: [PlaceTypeEntry] {
        customCategories.map { entry(for: $0.id) }
    }

    /// 尚未置顶且未隐藏的自定义类型（放进「更多类型 → 自定义类型」）
    var remainingCustomEntries: [PlaceTypeEntry] {
        customEntries.filter { !pinned.contains($0.id) && !isHidden($0.id) }
    }

    /// 按用户自定义顺序排列的「个人与常用」内置类型
    var orderedKindEntries: [PlaceTypeEntry] {
        let defaultIDs = Self.defaultKindEntries.map(\.id)
        return orderedIDs(forSectionKey: Self.kindSectionKey, defaultIDs: defaultIDs).map { entry(for: $0) }
    }

    /// 按用户自定义顺序排列的指定分组内置类型
    func orderedEntries(in group: PlaceCategoryGroup) -> [PlaceTypeEntry] {
        let defaultIDs = group.options.map(\.id)
        return orderedIDs(forSectionKey: group.rawValue, defaultIDs: defaultIDs).map { entry(for: $0) }
    }

    private func orderedIDs(forSectionKey key: String, defaultIDs: [String]) -> [String] {
        guard let saved = sectionOrders[key], !saved.isEmpty else { return defaultIDs }
        let allowed = Set(defaultIDs)
        var seen = Set<String>()
        var result: [String] = []
        for id in saved where allowed.contains(id) && seen.insert(id).inserted {
            result.append(id)
        }
        for id in defaultIDs where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    /// 尚未置顶且未隐藏的内置类型（放进「更多类型 → 个人与常用」，按自定义顺序排列）
    var remainingKindEntries: [PlaceTypeEntry] {
        let pinnedTitles = Set(pinnedEntries.map { $0.title })
        return orderedKindEntries
            .filter { !pinned.contains($0.id) && !pinnedTitles.contains($0.title) && !isHidden($0.id) }
    }

    /// 某个分组里尚未置顶且未隐藏的原生类型（已叠加自定义排序与名称/图标/颜色）
    func remainingEntries(in group: PlaceCategoryGroup) -> [PlaceTypeEntry] {
        guard !isGroupHidden(group) else { return [] }
        let pinnedTitles = Set(pinnedEntries.map { $0.title })
        return orderedEntries(in: group)
            .filter { !pinned.contains($0.id) && !pinnedTitles.contains($0.title) && !isHidden($0.id) }
    }

    /// 解析自定义分组内的可见条目
    func entries(in customGroup: CustomCategoryGroup) -> [PlaceTypeEntry] {
        customGroup.itemIDs.filter { !isHidden($0) }.map { entry(for: $0) }
    }

    /// 供「添加已有类型」多选器使用的全部候选类型（自定义 + 个人与常用 + 全部内置大类，按标题去重）
    func allSelectableEntries() -> [PlaceTypeEntry] {
        allReassignCandidates(excluding: "")
    }

    static func groupHiddenKey(for group: PlaceCategoryGroup) -> String {
        "group:\(group.rawValue)"
    }

    func isHidden(_ id: String) -> Bool { hiddenIDs.contains(id) }

    func isGroupHidden(_ group: PlaceCategoryGroup) -> Bool {
        hiddenIDs.contains(Self.groupHiddenKey(for: group))
    }

    func toggleHidden(_ id: String) {
        if hiddenIDs.contains(id) {
            hiddenIDs.remove(id)
        } else {
            hiddenIDs.insert(id)
        }
        persistHiddenIDs()
    }

    func toggleGroupHidden(_ group: PlaceCategoryGroup) {
        let key = Self.groupHiddenKey(for: group)
        if hiddenIDs.contains(key) {
            hiddenIDs.remove(key)
        } else {
            hiddenIDs.insert(key)
        }
        persistHiddenIDs()
    }

    func addCustomGroup(title: String, symbol: String = "folder.fill", itemIDs: [String] = []) {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = CustomCategoryGroup(
            title: cleaned.isEmpty ? "自定义分组" : cleaned,
            symbol: symbol.nilIfEmpty ?? "folder.fill",
            itemIDs: itemIDs
        )
        customGroups.append(group)
        persistCustomGroups()
    }

    func updateCustomGroup(id: String, title: String, symbol: String, itemIDs: [String]) {
        guard let idx = customGroups.firstIndex(where: { $0.id == id }) else { return }
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        customGroups[idx].title = cleaned.isEmpty ? customGroups[idx].title : cleaned
        customGroups[idx].symbol = symbol.nilIfEmpty ?? customGroups[idx].symbol
        customGroups[idx].itemIDs = itemIDs
        persistCustomGroups()
    }

    func deleteCustomGroup(id: String) {
        customGroups.removeAll { $0.id == id }
        persistCustomGroups()
    }

    func moveCustomGroups(from source: IndexSet, to destination: Int) {
        customGroups.move(fromOffsets: source, toOffset: destination)
        persistCustomGroups()
    }

    func remainingOptions(in group: PlaceCategoryGroup) -> [PlaceCategoryOption] {
        group.options.filter { !pinned.contains($0.id) }
    }

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    func isCustom(_ id: String) -> Bool {
        customCategories.contains { $0.id == id }
    }

    func hasOverride(for id: String) -> Bool {
        guard let ov = overrides[id] else { return false }
        return !ov.isEmpty
    }

    /// 供删除自定义类型时迁移目标选择使用（全部可用类型，排除指定 id，按自定义顺序排列）
    func allReassignCandidates(excluding excludedID: String) -> [PlaceTypeEntry] {
        var seen = Set<String>()
        var result: [PlaceTypeEntry] = []
        let allIDs = customCategories.map(\.id)
            + orderedKindEntries.map(\.id)
            + PlaceCategoryGroup.allCases.flatMap { orderedEntries(in: $0).map(\.id) }
        for id in allIDs where id != excludedID {
            let e = entry(for: id)
            if seen.insert(e.title).inserted {
                result.append(e)
            }
        }
        return result
    }

    // MARK: - 写入：置顶主菜单

    func setPinned(_ list: [String]) {
        let cleaned = Self.normalized(list, custom: customCategories, overrides: overrides)
        guard cleaned != pinned else { return }
        pinned = cleaned
        UserDefaults.standard.set(cleaned, forKey: Self.storageKey)
    }

    func togglePin(_ id: String) {
        if let index = pinned.firstIndex(of: id) {
            guard pinned.count > 1 else { return }
            var next = pinned
            next.remove(at: index)
            setPinned(next)
        } else {
            let title = entry(for: id).title
            var next = pinned.filter { entry(for: $0).title != title }
            next.append(id)
            setPinned(next)
        }
    }

    func move(from source: IndexSet, to destination: Int) {
        var next = pinned
        next.move(fromOffsets: source, toOffset: destination)
        setPinned(next)
    }

    func remove(at offsets: IndexSet) {
        let removing = offsets.map { pinned[$0] }
        guard pinned.count - removing.count >= 1 else { return }
        var next = pinned
        for index in offsets.sorted(by: >) {
            next.remove(at: index)
        }
        setPinned(next)
    }

    func resetToDefault() {
        setPinned(Self.defaultPinned)
    }

    // MARK: - 写入：自定义类型 CRUD

    @discardableResult
    func addCustomCategory(
        title: String,
        symbol: String,
        color: PlaceCategoryColor,
        pinToMainMenu: Bool = true,
        keywords: [String] = []
    ) -> CustomPlaceCategory {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cat = CustomPlaceCategory(
            title: cleanedTitle.isEmpty ? "自定义类型" : cleanedTitle,
            symbol: symbol.nilIfEmpty ?? "tag.fill",
            color: color,
            customKeywords: keywords.isEmpty ? nil : keywords
        )
        customCategories.append(cat)
        persistCustomCategories()
        if pinToMainMenu {
            var next = pinned
            next.append(cat.id)
            setPinned(next)
        }
        return cat
    }

    func updateCustomCategory(id: String, title: String, symbol: String, color: PlaceCategoryColor, keywords: [String]? = nil) {
        guard let idx = customCategories.firstIndex(where: { $0.id == id }) else { return }
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTitle.isEmpty else { return }
        customCategories[idx].title = cleanedTitle
        customCategories[idx].symbol = symbol.nilIfEmpty ?? customCategories[idx].symbol
        customCategories[idx].colorRaw = color.rawValue
        if let keywords {
            customCategories[idx].customKeywords = keywords.isEmpty ? nil : keywords
        }
        persistCustomCategories()
    }

    func deleteCustomCategory(id: String) {
        customCategories.removeAll { $0.id == id }
        persistCustomCategories()
        if pinned.contains(id) {
            let next = pinned.filter { $0 != id }
            setPinned(next)
        }
    }

    func moveCustomCategories(from source: IndexSet, to destination: Int) {
        customCategories.move(fromOffsets: source, toOffset: destination)
        persistCustomCategories()
    }

    // MARK: - 写入：内置类型分组自定义排序

    func moveKindEntries(from source: IndexSet, to destination: Int) {
        var ids = orderedKindEntries.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        sectionOrders[Self.kindSectionKey] = ids
        persistSectionOrders()
    }

    func moveEntries(in group: PlaceCategoryGroup, from source: IndexSet, to destination: Int) {
        var ids = orderedEntries(in: group).map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        sectionOrders[group.rawValue] = ids
        persistSectionOrders()
    }

    func resetSectionOrders() {
        guard !sectionOrders.isEmpty else { return }
        sectionOrders.removeAll()
        persistSectionOrders()
    }

    // MARK: - 写入：内置类型自定义名称 / 图标 / 颜色

    func setOverride(for id: String, title: String, symbol: String, color: PlaceCategoryColor, keywords: [String]? = nil) {
        let def = Self.defaultStyle(for: id)
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultKW = Self.defaultMatchKeywords[id] ?? []
        let resolvedKW: [String]?
        if let keywords {
            resolvedKW = (keywords == defaultKW) ? nil : keywords
        } else {
            resolvedKW = overrides[id]?.customKeywords
        }
        let ov = PlaceCategoryStyleOverride(
            title: (!cleanedTitle.isEmpty && cleanedTitle != def.title) ? cleanedTitle : nil,
            symbol: (symbol != def.symbol) ? symbol : nil,
            colorRaw: (color != def.color) ? color.rawValue : nil,
            customKeywords: resolvedKW
        )
        if ov.isEmpty {
            overrides.removeValue(forKey: id)
        } else {
            overrides[id] = ov
        }
        persistOverrides()
    }

    func clearOverride(for id: String) {
        guard overrides.removeValue(forKey: id) != nil else { return }
        persistOverrides()
    }

    func clearAllOverrides() {
        guard !overrides.isEmpty else { return }
        overrides.removeAll()
        persistOverrides()
    }

    private func persistCustomCategories() {
        syncCache()
        if let data = try? JSONEncoder().encode(customCategories) {
            UserDefaults.standard.set(data, forKey: Self.customStorageKey)
        }
    }

    private func persistOverrides() {
        syncCache()
        if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.standard.set(data, forKey: Self.overridesStorageKey)
        }
    }

    private func persistSectionOrders() {
        if let data = try? JSONEncoder().encode(sectionOrders) {
            UserDefaults.standard.set(data, forKey: Self.sectionOrderStorageKey)
        }
    }

    private func persistCustomGroups() {
        if let data = try? JSONEncoder().encode(customGroups) {
            UserDefaults.standard.set(data, forKey: Self.customGroupsStorageKey)
        }
    }

    private func persistHiddenIDs() {
        UserDefaults.standard.set(Array(hiddenIDs).sorted(), forKey: Self.hiddenIDsStorageKey)
    }

    // MARK: - 本地 SQLite 备份与恢复

    func exportBackupSnapshot() -> PlaceCategoryBackupPayload {
        PlaceCategoryBackupPayload(
            pinned: pinned,
            customCategories: customCategories,
            overrides: overrides,
            sectionOrders: sectionOrders.isEmpty ? nil : sectionOrders,
            customGroups: customGroups.isEmpty ? nil : customGroups,
            hiddenIDs: hiddenIDs.isEmpty ? nil : Array(hiddenIDs).sorted()
        )
    }

    func restoreFromBackup(_ payload: PlaceCategoryBackupPayload, merge: Bool) {
        if merge {
            // 合并自定义类型（保留本机，补充备份中缺失的）
            var existingIDs = Set(customCategories.map(\.id))
            for item in payload.customCategories where existingIDs.insert(item.id).inserted {
                customCategories.append(item)
            }
            // 合并覆盖样式（本机优先，补充备份中缺失的）
            for (k, v) in payload.overrides where overrides[k] == nil {
                overrides[k] = v
            }
            // 合并内置分组排序（本机优先，补充备份中缺失的）
            if let backupOrders = payload.sectionOrders {
                for (k, v) in backupOrders where sectionOrders[k] == nil {
                    sectionOrders[k] = v
                }
                persistSectionOrders()
            }
            // 合并自定义分组（保留本机，补充备份中缺失的）
            if let backupGroups = payload.customGroups {
                var existingGroupIDs = Set(customGroups.map(\.id))
                for g in backupGroups where existingGroupIDs.insert(g.id).inserted {
                    customGroups.append(g)
                }
                persistCustomGroups()
            }
            if let backupHidden = payload.hiddenIDs {
                hiddenIDs.formUnion(backupHidden)
                persistHiddenIDs()
            }
            persistCustomCategories()
            persistOverrides()
            // 合并主菜单置顶（本机顺序优先，追加备份中有但本机未置顶的）
            let mergedPinned = pinned + payload.pinned.filter { !pinned.contains($0) }
            setPinned(mergedPinned)
        } else {
            customCategories = payload.customCategories
            overrides = payload.overrides
            sectionOrders = payload.sectionOrders ?? [:]
            customGroups = payload.customGroups ?? []
            hiddenIDs = Set(payload.hiddenIDs ?? [])
            persistCustomCategories()
            persistOverrides()
            persistSectionOrders()
            persistCustomGroups()
            persistHiddenIDs()
            setPinned(payload.pinned)
        }
    }

    /// 彻底重置所有自定义地点类型、样式覆盖、排序与主菜单置顶
    func resetAll() {
        customCategories.removeAll()
        overrides.removeAll()
        sectionOrders.removeAll()
        customGroups.removeAll()
        hiddenIDs.removeAll()
        pinned = Self.defaultPinned
        let ud = UserDefaults.standard
        ud.removeObject(forKey: Self.customStorageKey)
        ud.removeObject(forKey: Self.overridesStorageKey)
        ud.removeObject(forKey: Self.sectionOrderStorageKey)
        ud.removeObject(forKey: Self.customGroupsStorageKey)
        ud.removeObject(forKey: Self.hiddenIDsStorageKey)
        ud.removeObject(forKey: Self.storageKey)
        syncCache()
    }
}
