import SwiftUI

// MARK: - 常用地点类型（用户自定义菜单）

/// 第一层菜单里的一个类型条目。
/// `kindRawValue` 不为 nil 时表示这是内置的 `StayDetailSheet.PlaceKind`（家 / 公司 / 学校…），
/// 选中后走「顺带改名」的旧逻辑；否则按苹果原生 rawValue 直接写入 `categoryRaw`。
struct PlaceTypeEntry: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let kindRawValue: String?

    var category: PlaceCategory { PlaceCategory(rawValue: id) }
    var tint: Color { category == .other ? .gray : category.tint }
}

/// 类型菜单的选择结果
enum PlaceTypeSelection: Equatable {
    case kind(String)
    case raw(String)
}

/// 轻量持久化配置：用户置顶的常用地点类型（存 `[String]` rawValue）
final class PlaceCategoryPreferences: ObservableObject {
    static let shared = PlaceCategoryPreferences()

    static let storageKey = "wt16.place.pinnedCategories"

    /// 默认 8 项，与 `PlaceCategory` / `PlaceKind` 的 rawValue 保持一致
    static let defaultPinned: [String] = [
        "home", "work", "school",
        "MKPOICategoryRestaurant", "MKPOICategoryCafe",
        "mall", "MKPOICategoryHotel", "sight",
    ]

    /// 内置 PlaceKind 的展示表（与 StayDetailSheet.PlaceKind 一一对应）
    static let kindEntries: [PlaceTypeEntry] = [
        PlaceTypeEntry(id: "home", title: "家", symbol: "house.fill", kindRawValue: "home"),
        PlaceTypeEntry(id: "work", title: "公司", symbol: "briefcase.fill", kindRawValue: "work"),
        PlaceTypeEntry(id: "school", title: "学校", symbol: "graduationcap.fill", kindRawValue: "school"),
        PlaceTypeEntry(id: "restaurant", title: "餐厅", symbol: "fork.knife", kindRawValue: "restaurant"),
        PlaceTypeEntry(id: "cafe", title: "咖啡厅", symbol: "cup.and.saucer.fill", kindRawValue: "cafe"),
        PlaceTypeEntry(id: "mall", title: "商场", symbol: "bag.fill", kindRawValue: "mall"),
        PlaceTypeEntry(id: "hotel", title: "酒店", symbol: "bed.double.fill", kindRawValue: "hotel"),
        PlaceTypeEntry(id: "sight", title: "景点", symbol: "binoculars.fill", kindRawValue: "sight"),
    ]

    @Published private(set) var pinned: [String]

    private init() {
        let stored = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
        pinned = Self.normalized(stored)
    }

    // MARK: 解析

    /// 把任意 rawValue 解析成可展示的条目（内置类型 → 原生 POI → 兜底大写）
    static func entry(for id: String) -> PlaceTypeEntry {
        if let kind = kindEntries.first(where: { $0.id == id }) { return kind }
        if let option = PlaceCategory.option(forRawValue: id) {
            return PlaceTypeEntry(id: id, title: option.title, symbol: option.symbol, kindRawValue: nil)
        }
        let category = PlaceCategory(rawValue: id)
        return PlaceTypeEntry(id: id, title: category.label, symbol: category.symbol, kindRawValue: nil)
    }

    /// 去重（同 id 与同中文名都只保留第一次出现），并保证至少 1 项
    static func normalized(_ list: [String]) -> [String] {
        var seenIDs = Set<String>()
        var seenTitles = Set<String>()
        var result: [String] = []
        for raw in list {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !seenIDs.contains(id) else { continue }
            let title = entry(for: id).title
            guard !seenTitles.contains(title) else { continue }
            seenIDs.insert(id)
            seenTitles.insert(title)
            result.append(id)
        }
        return result.isEmpty ? defaultPinned : result
    }

    // MARK: 读取

    var pinnedEntries: [PlaceTypeEntry] { pinned.map { Self.entry(for: $0) } }

    /// 尚未置顶的内置类型（放进「更多类型 → 个人与常用」）；
    /// 同中文名已被置顶时自动跳过，避免「餐厅」出现两次
    var remainingKindEntries: [PlaceTypeEntry] {
        let pinnedTitles = Set(pinnedEntries.map { $0.title })
        return Self.kindEntries.filter { !pinned.contains($0.id) && !pinnedTitles.contains($0.title) }
    }

    /// 某个分组里尚未置顶的原生类型
    func remainingOptions(in group: PlaceCategoryGroup) -> [PlaceCategoryOption] {
        group.options.filter { !pinned.contains($0.id) }
    }

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    // MARK: 写入

    func setPinned(_ list: [String]) {
        let cleaned = Self.normalized(list)
        guard cleaned != pinned else { return }
        pinned = cleaned
        UserDefaults.standard.set(cleaned, forKey: Self.storageKey)
    }

    func togglePin(_ id: String) {
        if let index = pinned.firstIndex(of: id) {
            // 至少保留 1 项
            guard pinned.count > 1 else { return }
            var next = pinned
            next.remove(at: index)
            setPinned(next)
        } else {
            // 同中文名的旧条目（如「餐厅」的两种 rawValue）直接替换，避免第一层出现重复项
            let title = Self.entry(for: id).title
            var next = pinned.filter { Self.entry(for: $0).title != title }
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
}
