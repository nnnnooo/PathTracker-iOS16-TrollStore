import Foundation
import Combine
import EventKit
import CoreLocation
import SwiftUI

/// 导出到系统日历（iOS 16 兼容：仅使用 requestAccess(to: .event)，不使用 iOS 17 的全新授权 API）
@MainActor
final class CalendarExportService: ObservableObject {
    static let shared = CalendarExportService()

    // MARK: - 偏好类型

    enum CalendarMode: String, CaseIterable, Identifiable {
        case single
        case byCategory

        var id: String { rawValue }
        var title: String {
            switch self {
            case .single: return "单一日历"
            case .byCategory: return "按类型选择"
            }
        }
    }

    enum TitleFormat: String, CaseIterable, Identifiable {
        case categoryDashPlace
        case placeOnly
        case categoryDashPlaceWithNote
        case categoryDashDuration
        case categoryOnly

        var id: String { rawValue }

        var title: String {
            switch self {
            case .categoryDashPlace: return "类型 - 地点"
            case .placeOnly: return "地点"
            case .categoryDashPlaceWithNote: return "类型 - 地点 #备注"
            case .categoryDashDuration: return "类型 - 停留时长"
            case .categoryOnly: return "类型"
            }
        }

        /// 菜单里展示的样例，便于用户直接看出差异
        var example: String {
            switch self {
            case .categoryDashPlace: return "公司 - 某某大厦"
            case .placeOnly: return "某某大厦"
            case .categoryDashPlaceWithNote: return "餐厅 - 楼外楼 #和同事聚餐"
            case .categoryDashDuration: return "商场 - 1小时30分钟"
            case .categoryOnly: return "家"
            }
        }
    }

    enum ExportMode {
        case unsyncedOnly
        case dateRange
        case all
    }

    // MARK: - 持久化键

    private enum Keys {
        static let mode = "wt16.calendar.mode"
        static let defaultCalendar = "wt16.calendar.defaultCalendarID"
        static let byCategory = "wt16.calendar.byCategory"
        static let titleFormat = "wt16.calendar.titleFormat"
        static let includeDetails = "wt16.calendar.includeDetailsInNotes"
        static let includeUnlabeled = "wt16.calendar.includeUnlabeledStays"
        static let includePhotoShortStays = "wt16.calendar.includePhotoShortStays"
        static let excluded = "wt16.calendar.excludedCategories"
        static let showAction = "wt16.calendar.showActionInStayDetail"
        static let exportedIDs = "wt16.calendar.exportedStayIDs"
    }

    private let defaults = UserDefaults.standard
    let eventStore = EKEventStore()

    private init() {}

    // MARK: - 偏好属性（直接读写 UserDefaults，setter 主动通知刷新）

    var calendarMode: CalendarMode {
        get { CalendarMode(rawValue: defaults.string(forKey: Keys.mode) ?? "") ?? .single }
        set {
            objectWillChange.send()
            defaults.set(newValue.rawValue, forKey: Keys.mode)
        }
    }

    var defaultCalendarID: String {
        get { defaults.string(forKey: Keys.defaultCalendar) ?? "" }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.defaultCalendar)
        }
    }

    var calendarByCategory: [String: String] {
        get {
            guard let data = defaults.data(forKey: Keys.byCategory),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
            return decoded
        }
        set {
            objectWillChange.send()
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Keys.byCategory)
            }
        }
    }

    var titleFormat: TitleFormat {
        get { TitleFormat(rawValue: defaults.string(forKey: Keys.titleFormat) ?? "") ?? .categoryDashPlace }
        set {
            objectWillChange.send()
            defaults.set(newValue.rawValue, forKey: Keys.titleFormat)
        }
    }

    var includeDetailsInNotes: Bool {
        get { defaults.object(forKey: Keys.includeDetails) as? Bool ?? true }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.includeDetails)
        }
    }

    var includeUnlabeledStays: Bool {
        get { defaults.object(forKey: Keys.includeUnlabeled) as? Bool ?? true }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.includeUnlabeled)
        }
    }

    /// 是否导出相册补录的短拍照点（时长 < 3 分钟），默认关闭避免路上拍照刷屏日历
    var includePhotoShortStays: Bool {
        get { defaults.object(forKey: Keys.includePhotoShortStays) as? Bool ?? false }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.includePhotoShortStays)
        }
    }

    var excludedCategories: Set<String> {
        get { Set(defaults.stringArray(forKey: Keys.excluded) ?? []) }
        set {
            objectWillChange.send()
            defaults.set(Array(newValue).sorted(), forKey: Keys.excluded)
        }
    }

    var showActionInStayDetail: Bool {
        get { defaults.object(forKey: Keys.showAction) as? Bool ?? true }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.showAction)
        }
    }

    var exportedStayIDs: Set<String> {
        Set(defaults.stringArray(forKey: Keys.exportedIDs) ?? [])
    }

    var exportedCount: Int { exportedStayIDs.count }

    func markExported(_ identifiers: Set<String>) {
        guard !identifiers.isEmpty else { return }
        objectWillChange.send()
        let merged = exportedStayIDs.union(identifiers)
        defaults.set(Array(merged).sorted(), forKey: Keys.exportedIDs)
    }

    func clearExportedMarkers() {
        objectWillChange.send()
        defaults.removeObject(forKey: Keys.exportedIDs)
    }

    func setCalendar(_ identifier: String?, for categoryRaw: String) {
        var map = calendarByCategory
        if let identifier, !identifier.isEmpty {
            map[categoryRaw] = identifier
        } else {
            map.removeValue(forKey: categoryRaw)
        }
        calendarByCategory = map
    }

    // MARK: - 权限（iOS 16 兼容）

    var hasAccess: Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17.0, *) {
            // iOS 17 起授权成功后的状态是 .fullAccess，旧的 == .authorized 判断会永远返回 false。
            // 本服务只「写」日历（仅 eventStore.save），不读事件，.writeOnly 足够用。
            // 旧实现不认 .writeOnly，老用户升级后导出功能失效且不会再弹授权窗，只能手动去设置。
            return status == .fullAccess || status == .writeOnly || status == .authorized
        }
        return status == .authorized
    }

    func requestAccessIfNeeded() async -> Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17.0, *) {
            switch status {
            case .fullAccess, .writeOnly:
                return true
            case .notDetermined:
                return (try? await eventStore.requestFullAccessToEvents()) ?? false
            default:
                return false
            }
        }
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                // iOS 16 及以下唯一可用的授权入口；iOS 17 起标记为弃用但仍可编译运行
                eventStore.requestAccess(to: .event) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    // MARK: - 日历

    func writableCalendars() -> [EKCalendar] {
        eventStore.calendars(for: .event)
            .filter { $0.allowsContentModifications }
            .sorted {
                let lhs = "\($0.source?.title ?? "")\($0.title)"
                let rhs = "\($1.source?.title ?? "")\($1.title)"
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
    }

    /// 归一化匹配键：同时兼容手动标记键（如 restaurant/cafe/hotel/sight）与苹果原生 MKPOICategory 键
    private static func matchingCategoryKeys(for stay: Stay) -> [String] {
        var keys: [String] = []
        func appendUnique(_ key: String) {
            if !keys.contains(key) { keys.append(key) }
        }
        if let raw = stay.categoryRaw, !raw.isEmpty {
            appendUnique(raw)
            switch raw {
            case "restaurant": appendUnique("MKPOICategoryRestaurant")
            case "MKPOICategoryRestaurant": appendUnique("restaurant")
            case "cafe": appendUnique("MKPOICategoryCafe")
            case "MKPOICategoryCafe": appendUnique("cafe")
            case "hotel": appendUnique("MKPOICategoryHotel")
            case "MKPOICategoryHotel": appendUnique("hotel")
            case "school":
                appendUnique("MKPOICategorySchool")
                appendUnique("MKPOICategoryUniversity")
            case "MKPOICategorySchool", "MKPOICategoryUniversity":
                appendUnique("school")
            case "mall": appendUnique("MKPOICategoryStore")
            case "MKPOICategoryStore": appendUnique("mall")
            case "sight", "MKPOICategoryLandmark", "MKPOICategoryNationalMonument", "MKPOICategoryScenicView":
                appendUnique("sight")
                appendUnique("MKPOICategoryLandmark")
            default: break
            }
        }
        if stay.isLandmark {
            appendUnique("sight")
            appendUnique("MKPOICategoryLandmark")
        }
        return keys
    }

    private func targetCalendar(for stay: Stay?, in calendars: [EKCalendar]) -> EKCalendar? {
        let list = calendars.isEmpty ? writableCalendars() : calendars

        if calendarMode == .byCategory, let stay {
            for key in Self.matchingCategoryKeys(for: stay) {
                if let identifier = calendarByCategory[key],
                   let matched = list.first(where: { $0.calendarIdentifier == identifier }) {
                    return matched
                }
            }
        }

        if !defaultCalendarID.isEmpty,
           let matched = list.first(where: { $0.calendarIdentifier == defaultCalendarID }) {
            return matched
        }
        if let systemDefault = eventStore.defaultCalendarForNewEvents,
           systemDefault.allowsContentModifications {
            return systemDefault
        }
        return list.first
    }

    // MARK: - 候选筛选

    func candidateStays(
        from allStays: [Stay],
        mode: ExportMode,
        range: ClosedRange<Date>? = nil
    ) -> [Stay] {
        let alreadyExported = exportedStayIDs
        let excluded = excludedCategories
        let requireLabel = !includeUnlabeledStays
        let allowPhotoShort = includePhotoShortStays

        let filtered = allStays.filter { stay in
            // 未离开的进行中停留不导出
            guard let departure = stay.departure else { return false }
            let duration = departure.timeIntervalSince(stay.arrival)
            // 时长不足 1 分钟视为异常记录
            guard duration >= 60 else { return false }
            // 默认跳过相册补录的短拍照点（< 3 分钟）
            if !allowPhotoShort && stay.isFromPhotos && duration < 180 { return false }

            if requireLabel {
                let hasExplicitCategory = stay.categoryRaw != nil || stay.isLandmark
                if !hasExplicitCategory { return false }
            }
            if Self.matchingCategoryKeys(for: stay).contains(where: { excluded.contains($0) }) { return false }

            switch mode {
            case .unsyncedOnly:
                return !alreadyExported.contains(stay.id.uuidString)
            case .dateRange:
                guard let range else { return true }
                return range.contains(stay.arrival) || range.contains(departure)
            case .all:
                return true
            }
        }
        return filtered.sorted { $0.arrival > $1.arrival }
    }

    // MARK: - 标题 / 备注

    func title(for stay: Stay) -> String {
        let place = stay.displayName
        let hasCategory = stay.categoryRaw != nil || stay.isLandmark
        let category = hasCategory ? stay.categoryDisplayTitle : nil

        switch titleFormat {
        case .categoryDashPlace:
            if let category, category != place { return "\(category) - \(place)" }
            return place
        case .placeOnly:
            return place
        case .categoryDashPlaceWithNote:
            let base = category.map { "\($0) - \(place)" } ?? place
            if let note = stay.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                return "\(base) #\(note)"
            }
            return base
        case .categoryDashDuration:
            let seconds = stay.departure.map { $0.timeIntervalSince(stay.arrival) } ?? stay.duration
            return "\(category ?? "停留") - \(Self.durationText(seconds))"
        case .categoryOnly:
            return category ?? place
        }
    }

    private func notes(for stay: Stay) -> String? {
        guard includeDetailsInNotes else { return nil }
        var lines: [String] = []

        let address = [stay.city, stay.street]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .removingDuplicates()
            .joined(separator: " ")
        if !address.isEmpty { lines.append("地址：\(address)") }

        if let departure = stay.departure {
            lines.append("停留：\(Self.dateTimeText(stay.arrival)) – \(Self.dateTimeText(departure))（\(Self.durationText(departure.timeIntervalSince(stay.arrival)))）")
        }
        if let moodRaw = stay.moodRaw, let mood = StayMood(rawValue: moodRaw) {
            // 只写 Emoji，不再输出「心情：开心」这类文字
            lines.insert(mood.emoji, at: 0)
        }
        if let note = stay.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            lines.append("备注：\(note)")
        }
        lines.append("由漫迹16导出")
        return lines.joined(separator: "\n")
    }

    // MARK: - 导出

    func exportStays(_ stays: [Stay]) async -> (exported: Int, failed: Int, errorMessage: String?) {
        guard !stays.isEmpty else { return (0, 0, nil) }

        guard await requestAccessIfNeeded() else {
            return (0, stays.count, "未获得日历权限，请在「设置 > 隐私与安全性 > 日历」中允许漫迹16访问。")
        }

        let calendars = writableCalendars()
        guard !calendars.isEmpty else {
            return (0, stays.count, "没有可写入的日历，请先在系统「日历」中创建一个可编辑的日历。")
        }

        var exported = 0
        var failed = 0
        var firstError: String?
        var newlyExported: Set<String> = []

        for stay in stays {
            guard let calendar = targetCalendar(for: stay, in: calendars) else {
                failed += 1
                if firstError == nil { firstError = "找不到可写入的日历" }
                continue
            }
            let event = makeEvent(for: stay, calendar: calendar)
            do {
                try eventStore.save(event, span: .thisEvent)
                newlyExported.insert(stay.id.uuidString)
                exported += 1
            } catch {
                failed += 1
                if firstError == nil { firstError = error.localizedDescription }
            }
        }

        markExported(newlyExported)
        return (exported, failed, firstError)
    }

    func exportSingleStay(_ stay: Stay) async -> (success: Bool, message: String) {
        guard let departure = stay.departure else {
            return (false, "这条停留还没有结束，暂时不能导出。")
        }
        if departure.timeIntervalSince(stay.arrival) < 60 {
            return (false, "停留时间不足 1 分钟，已跳过。")
        }

        let result = await exportStays([stay])
        if result.exported > 0 {
            return (true, "「\(title(for: stay))」已导出到系统日历。")
        }
        return (false, result.errorMessage ?? "导出失败，请稍后重试。")
    }

    private func makeEvent(for stay: Stay, calendar: EKCalendar) -> EKEvent {
        let event = EKEvent(eventStore: eventStore)
        event.title = title(for: stay)
        event.startDate = stay.arrival
        let minimumEnd = stay.arrival.addingTimeInterval(60)
        event.endDate = max(stay.departure ?? minimumEnd, minimumEnd)
        event.location = stay.displayName

        // 结构化地点：必须传原始 WGS-84 坐标，系统日历会自动做中国区偏移；
        // 若传 .onMap（GCJ-02）会被二次偏移约 550 米。
        let structured = EKStructuredLocation(title: stay.displayName)
        structured.geoLocation = stay.location
        event.structuredLocation = structured

        event.url = URL(string: "waytrace16://stay?id=\(stay.id.uuidString)")
        if let notes = notes(for: stay) {
            event.notes = notes
        }
        event.calendar = calendar
        return event
    }

    // MARK: - 备份

    func exportBackupSnapshot() -> [String] {
        Array(exportedStayIDs).sorted()
    }

    func restoreFromBackup(_ ids: [String], merge: Bool) {
        objectWillChange.send()
        let incoming = Set(ids)
        let final = merge ? exportedStayIDs.union(incoming) : incoming
        defaults.set(Array(final).sorted(), forKey: Keys.exportedIDs)
    }

    // MARK: - 文本格式化

    static func dateTimeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    static func rangeText(arrival: Date, departure: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(arrival, inSameDayAs: departure) {
            let timeFormatter = DateFormatter()
            timeFormatter.locale = Locale(identifier: "zh_CN")
            timeFormatter.dateFormat = "HH:mm"
            return "\(dateTimeText(arrival)) – \(timeFormatter.string(from: departure))"
        }
        return "\(dateTimeText(arrival)) – \(dateTimeText(departure))"
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 {
            return hours > 0 ? "\(days)天\(hours)小时" : "\(days)天"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)小时\(minutes)分钟" : "\(hours)小时"
        }
        if minutes > 0 { return "\(minutes)分钟" }
        return "不足 1 分钟"
    }
}
