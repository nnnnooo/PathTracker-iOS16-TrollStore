import Foundation
import CoreLocation
import MapKit

/// 高德地图 Web 服务逆地理编码（regeo?extensions=all）纯 URLSession 轻量接入（零第三方 SDK）。
/// 仅在用户主动配置自己的免费高德「Web服务」Key 且停留点位于中国大陆时启用，
/// 用于解决苹果 MapKit 在大陆禁用 MKLocalPointsOfInterestRequest（MKErrorDomain 5 / GEOError -10）的问题。
enum AmapPOIService {
    static let apiKeyDefaultsKey = "wt16.amap.webKey"
    static let enabledDefaultsKey = "wt16.amap.enabled"

    static var apiKey: String {
        get {
            (UserDefaults.standard.string(forKey: apiKeyDefaultsKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            let cleaned = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(cleaned, forKey: apiKeyDefaultsKey)
            if !cleaned.isEmpty && UserDefaults.standard.object(forKey: enabledDefaultsKey) == nil {
                UserDefaults.standard.set(true, forKey: enabledDefaultsKey)
            }
        }
    }

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledDefaultsKey) == nil {
                return !apiKey.isEmpty
            }
            return UserDefaults.standard.bool(forKey: enabledDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledDefaultsKey)
        }
    }

    static var isConfigured: Bool {
        isEnabled && !apiKey.isEmpty
    }

    struct POI: Identifiable, Sendable {
        let id: String
        let name: String
        let type: String
        let distanceMeters: Double
        let address: String?
        let isExcludedUtility: Bool
        let isResidentialPenalized: Bool
        let effectiveScore: Double
        let mappedCategoryRaw: String?
    }

    struct AOI: Sendable {
        let name: String
        let type: String
        let distanceMeters: Double
    }

    struct RegeoResult: Sendable {
        let formattedAddress: String?
        let province: String?
        let city: String?
        let district: String?
        let street: String?
        let pois: [POI]
        let aois: [AOI]
        let selectedPOI: POI?
        let selectedFallbackAOI: String?
        let errorMessage: String?

        var bestPlaceName: String? {
            selectedPOI?.name ?? selectedFallbackAOI
        }

        var bestCategoryRaw: String? {
            if let poi = selectedPOI {
                return poi.mappedCategoryRaw ?? PlaceCategory.keywordRawValue(forMerchantName: poi.name)
            }
            if let aoi = selectedFallbackAOI {
                return PlaceCategory.keywordRawValue(forMerchantName: aoi)
            }
            return nil
        }

        var isLandmark: Bool {
            guard let raw = bestCategoryRaw else { return false }
            return PlaceCategory.isSight(MKPointOfInterestCategory(rawValue: raw))
        }
    }

    /// 请求高德逆地理编码接口（坐标需为 GCJ-02）
    static func reverseGeocode(
        gcj02: CLLocationCoordinate2D,
        radius: Int = 120,
        overrideKey: String? = nil
    ) async -> RegeoResult {
        let key = (overrideKey ?? apiKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return emptyError("未配置高德 Web 服务 Key")
        }

        let locParam = String(format: "%.6f,%.6f", gcj02.longitude, gcj02.latitude)
        var components = URLComponents(string: "https://restapi.amap.com/v3/geocode/regeo")!
        components.queryItems = [
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "location", value: locParam),
            URLQueryItem(name: "radius", value: "\(max(30, min(1000, radius)))"),
            URLQueryItem(name: "extensions", value: "all"),
            URLQueryItem(name: "output", value: "json"),
        ]
        guard let url = components.url else {
            return emptyError("高德请求 URL 构造失败")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return emptyError("HTTP \(http.statusCode)")
            }
            return parseRegeoJSON(data)
        } catch {
            return emptyError("网络请求失败：\(error.localizedDescription)")
        }
    }

    /// 设置页一键验证 Key 是否有效（以杭州宝龙城坐标测试）
    static func testKey(_ key: String) async -> (ok: Bool, message: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, "请先填入高德 Web 服务 Key。")
        }
        let sampleGCJ02 = CLLocationCoordinate2D(latitude: 30.186417, longitude: 120.167581)
        let res = await reverseGeocode(gcj02: sampleGCJ02, radius: 120, overrideKey: trimmed)
        if let err = res.errorMessage {
            return (false, err)
        }
        if let top = res.selectedPOI {
            return (true, "连接成功！已返回 \(res.pois.count) 条周边商户，示例命中「\(top.name)」（\(Int(top.distanceMeters.rounded()))m）。")
        }
        return (true, "连接成功！已返回 \(res.pois.count) 条周边数据。")
    }

    // MARK: - JSON Parsing (immune to Amap's []-for-empty-string quirk)

    private static func emptyError(_ message: String) -> RegeoResult {
        RegeoResult(
            formattedAddress: nil,
            province: nil,
            city: nil,
            district: nil,
            street: nil,
            pois: [],
            aois: [],
            selectedPOI: nil,
            selectedFallbackAOI: nil,
            errorMessage: message
        )
    }

    private static func cleanString(_ value: Any?) -> String? {
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let num = value as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    private static func cleanDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func parseRegeoJSON(_ data: Data) -> RegeoResult {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return emptyError("高德返回数据解析失败")
        }
        let status = cleanString(root["status"]) ?? "0"
        if status != "1" {
            let info = cleanString(root["info"]) ?? "未知错误"
            let code = cleanString(root["infocode"]) ?? "-"
            var hint = "高德接口报错：\(info) (\(code))"
            if code == "10001" || code == "10009" {
                hint += "。请确认使用的是「Web服务」平台的 Key（不是 iOS SDK Key）。"
            } else if code == "10003" || code == "10044" {
                hint += "。今日/本月免费配额已用完。"
            }
            return emptyError(hint)
        }

        guard let regeocode = root["regeocode"] as? [String: Any] else {
            return emptyError("高德返回缺少 regeocode 字段")
        }

        let formatted = cleanString(regeocode["formatted_address"])
        let addrComp = regeocode["addressComponent"] as? [String: Any]
        let province = cleanString(addrComp?["province"])
        let city = cleanString(addrComp?["city"]) ?? province
        let district = cleanString(addrComp?["district"])
        let streetNumberDict = addrComp?["streetNumber"] as? [String: Any]
        let streetName = cleanString(streetNumberDict?["street"])
        let streetNum = cleanString(streetNumberDict?["number"])
        let street = [streetName, streetNum].compactMap { $0 }.joined().nilIfEmpty

        // 解析 AOI
        let rawAOIs = regeocode["aois"] as? [[String: Any]] ?? []
        let aois: [AOI] = rawAOIs.compactMap { dict in
            guard let name = cleanString(dict["name"]) else { return nil }
            let type = cleanString(dict["type"]) ?? ""
            let dist = cleanDouble(dict["distance"]) ?? 999
            return AOI(name: name, type: type, distanceMeters: dist)
        }.sorted { $0.distanceMeters < $1.distanceMeters }

        // 解析 POI 列表
        let rawPOIs = regeocode["pois"] as? [[String: Any]] ?? []
        let pois: [POI] = rawPOIs.enumerated().compactMap { idx, dict in
            guard let name = cleanString(dict["name"]) else { return nil }
            let pid = cleanString(dict["id"]) ?? "amap_\(idx)_\(name)"
            let type = cleanString(dict["type"]) ?? ""
            let dist = cleanDouble(dict["distance"]) ?? 999
            let addr = cleanString(dict["address"])
            let isUtil = isUtilityPOI(type: type, name: name)
            let isRes = isResidentialOrGeneric(type: type, name: name)
            let score = dist + (isRes ? 30.0 : 0.0)
            let mappedCat = mapCategoryRaw(type: type, name: name)
            return POI(
                id: pid,
                name: name,
                type: type,
                distanceMeters: dist,
                address: addr,
                isExcludedUtility: isUtil,
                isResidentialPenalized: isRes,
                effectiveScore: score,
                mappedCategoryRaw: mappedCat
            )
        }.sorted { $0.distanceMeters < $1.distanceMeters }

        // 筛选最优商户：优先 65m 内有效候选（按小区+30m降权后的加权距离），其次 120m 内有效候选
        let validPOIs = pois.filter { !$0.isExcludedUtility }
        let winner65 = validPOIs.filter { $0.distanceMeters <= 65 }.min { $0.effectiveScore < $1.effectiveScore }
        let winner120 = validPOIs.filter { $0.distanceMeters <= 120 }.min { $0.effectiveScore < $1.effectiveScore }
        let selected = winner65 ?? winner120
        let fallbackAOI = selected == nil ? aois.first?.name : nil

        return RegeoResult(
            formattedAddress: formatted,
            province: province,
            city: city,
            district: district,
            street: street,
            pois: pois,
            aois: aois,
            selectedPOI: selected,
            selectedFallbackAOI: fallbackAOI,
            errorMessage: nil
        )
    }

    private static func isUtilityPOI(type: String, name: String) -> Bool {
        let excludedTypeTokens = [
            "公共厕所", "停车场", "出入口", "通行设施", "道路附属", "自动提款机",
            "ATM", "充电站", "公交车站", "地铁站", "地名地址信息;门牌信息",
            "地名地址信息;交通地名", "地名地址信息;普通地名"
        ]
        if excludedTypeTokens.contains(where: { type.contains($0) }) {
            return true
        }
        let excludedNameSuffixes = ["停车场", "地下车库", "公厕", "卫生间", "充电站", "ATM", "出入口", "(东门)", "(西门)", "(南门)", "(北门)", "东门", "西门", "南门", "北门", "大门"]
        if excludedNameSuffixes.contains(where: { name.hasSuffix($0) }) {
            return true
        }
        return false
    }

    private static func isResidentialOrGeneric(type: String, name: String) -> Bool {
        if type.contains("商务住宅") || type.contains("住宅区") || type.contains("楼宇") {
            return true
        }
        let suffixes = ["小区", "公寓", "花苑", "家园", "公馆", "华府", "御府", "锦苑", "名邸", "名城", "幢", "号楼", "单元", "期", "社区"]
        return suffixes.contains(where: { name.hasSuffix($0) })
    }

    /// 将高德三级分类（如「餐饮服务;咖啡厅;星巴克咖啡」）映射到漫迹16 原生 PlaceCategory rawValue
    static func mapCategoryRaw(type: String, name: String) -> String? {
        // 先检查用户自定义类型关键词
        if let customMatch = PlaceCategory.keywordRawValue(forMerchantName: name) {
            return customMatch
        }
        // 餐饮
        if type.contains("咖啡") || type.contains("茶艺") || type.contains("冷饮") {
            return "MKPOICategoryCafe"
        }
        if type.contains("糕饼") || type.contains("甜品") || type.contains("面包") {
            return "MKPOICategoryBakery"
        }
        if type.contains("餐饮服务") {
            return "MKPOICategoryRestaurant"
        }
        // 购物
        if type.contains("超级市场") || type.contains("便利店") || type.contains("便民商店") {
            return "supermarket"
        }
        if type.contains("商场") || type.contains("购物中心") || type.contains("百货") {
            return "mall"
        }
        if type.contains("购物服务") {
            return "MKPOICategoryStore"
        }
        // 医疗
        if type.contains("药房") || type.contains("药店") {
            return "MKPOICategoryPharmacy"
        }
        if type.contains("医疗保健") || type.contains("医院") || type.contains("诊所") {
            return "MKPOICategoryHospital"
        }
        // 住宿
        if type.contains("住宿服务") || type.contains("宾馆") || type.contains("酒店") {
            return "MKPOICategoryHotel"
        }
        // 生活服务
        if type.contains("美容美发") {
            return "hair_salon"
        }
        if type.contains("洗浴推拿") || type.contains("足疗") || type.contains("养生") {
            return "wellness"
        }
        if type.contains("物流速递") || type.contains("快递") {
            return "express"
        }
        if type.contains("洗衣") {
            return "MKPOICategoryLaundry"
        }
        if type.contains("邮局") {
            return "MKPOICategoryPostOffice"
        }
        // 汽车
        if type.contains("加油站") {
            return "MKPOICategoryGasStation"
        }
        if type.contains("汽车服务") || type.contains("汽车维修") || type.contains("汽车销售") {
            return "car_service"
        }
        // 金融
        if type.contains("银行") {
            return "MKPOICategoryBank"
        }
        // 运动休闲与娱乐
        if type.contains("影剧院") || type.contains("电影院") {
            return "MKPOICategoryMovieTheater"
        }
        if type.contains("KTV") || type.contains("棋牌") || type.contains("电玩") || type.contains("网吧") {
            return "entertainment"
        }
        if type.contains("酒吧") || type.contains("夜总会") {
            return "MKPOICategoryNightlife"
        }
        if type.contains("健身") || type.contains("运动场馆") || type.contains("体育") {
            return "MKPOICategoryFitnessCenter"
        }
        // 风景名胜与文化教育
        if type.contains("博物馆") || type.contains("展览馆") || type.contains("美术馆") {
            return "MKPOICategoryMuseum"
        }
        if type.contains("图书馆") {
            return "MKPOICategoryLibrary"
        }
        if type.contains("公园") || type.contains("植物园") {
            return "MKPOICategoryPark"
        }
        if type.contains("动物园") {
            return "MKPOICategoryZoo"
        }
        if type.contains("游乐场") {
            return "MKPOICategoryAmusementPark"
        }
        if type.contains("风景名胜") {
            return "MKPOICategoryLandmark"
        }
        if type.contains("高等院校") || type.contains("大学") {
            return "MKPOICategoryUniversity"
        }
        if type.contains("学校") || type.contains("科教文化") {
            return "MKPOICategorySchool"
        }
        // 交通
        if type.contains("机场") {
            return "MKPOICategoryAirport"
        }
        if type.contains("火车站") || type.contains("长途汽车") || type.contains("港口码头") {
            return "MKPOICategoryPublicTransport"
        }
        return nil
    }
}
