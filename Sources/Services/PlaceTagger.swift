import Foundation
import CoreLocation
import MapKit
import UIKit

/// iOS 16 compatible place tagger using CLGeocoder + MKLocalPointsOfInterestRequest.
/// Uses ~10 km grid bucketing for photo-imported stays so thousands of photos only need
/// one reverse-geocode request per city/area instead of thousands of requests.
@MainActor
final class PlaceTagger: ObservableObject {
    @Published private(set) var isTagging = false
    @Published private(set) var pendingCount = 0
    @Published private(set) var progressText: String?

    private let store: DataStore
    private let geocoder = CLGeocoder()
    private var needsAnotherPass = false

    init(store: DataStore) {
        self.store = store
        self.pendingCount = store.stays.filter { $0.tagState == .pending }.count
    }

    func enqueue() {
        pendingCount = store.stays.filter { $0.tagState == .pending }.count
        guard !isTagging else { needsAnotherPass = true; return }
        isTagging = true
        Task {
            repeat {
                needsAnotherPass = false
                await processPending()
            } while needsAnotherPass
            isTagging = false
            progressText = nil
            pendingCount = store.stays.filter { $0.tagState == .pending }.count
        }
    }

    func retryFailed() {
        let failed = store.stays.filter {
            $0.tagState == .failed || ($0.customName == nil && ($0.countryCode == nil || ($0.city == nil && $0.placeName == nil)))
        }.map { stay -> Stay in
            var copy = stay
            copy.tagState = .pending
            return copy
        }
        guard !failed.isEmpty else { return }
        store.updateStaysBatch(failed)
        enqueue()
    }

    private func processPending() async {
        let isBackground = UIApplication.shared.applicationState == .background

        // 0. Instant offline recovery for ANY stay missing a countryCode (foreground only to avoid background CPU spikes)
        let missingCountry = isBackground ? [] : store.stays.filter { $0.countryCode == nil && $0.tagState != .pending }
        if !missingCountry.isEmpty {
            let recovered = await Task.detached(priority: .userInitiated) { () -> [Stay] in
                missingCountry.compactMap { stay -> Stay? in
                    guard let code = CountryBorders.countryCode(containing: stay.coordinate) else { return nil }
                    var copy = stay
                    copy.countryCode = code
                    copy.country = CountryText.localizedName(code: code)
                    if copy.city == nil {
                        copy.city = OfflineOverseasCities.match(countryCode: code, location: stay.location)
                    }
                    copy.tagState = copy.city != nil ? .tagged : .pending
                    return copy
                }
            }.value
            if !recovered.isEmpty {
                store.updateStaysBatch(recovered)
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
            }
        }

        // 0.5 Instant offline city recovery for overseas stays (foreground only)
        let missingCity = isBackground ? [] : store.stays.filter { $0.countryCode != nil && $0.city == nil && $0.placeName == nil }
        if !missingCity.isEmpty {
            let fixed = await Task.detached(priority: .userInitiated) { () -> [Stay] in
                missingCity.compactMap { stay -> Stay? in
                    guard let code = stay.countryCode else { return nil }
                    if let matchedCity = OfflineOverseasCities.match(countryCode: code, location: stay.location) {
                        var copy = stay
                        copy.city = matchedCity
                        copy.tagState = .tagged
                        return copy
                    }
                    return nil
                }
            }.value
            if !fixed.isEmpty {
                store.updateStaysBatch(fixed)
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
            }
        }
        // 1. Always prioritize live-recorded stays first (with POI lookup)
        // In background, cap to 3 stays and avoid 62s rate-limit sleep so iOS can suspend quickly.
        let recordedPending = store.stays.filter { $0.tagState == .pending && !$0.isFromPhotos }
        let maxLiveBatch = isBackground ? 3 : 50
        for var stay in recordedPending.prefix(maxLiveBatch) {
            let outcome = await tagSingle(&stay, lookupPOI: true)
            if outcome == .rateLimited {
                if isBackground { return }
                try? await Task.sleep(nanoseconds: 62_000_000_000)
                let retry = await tagSingle(&stay, lookupPOI: true)
                if retry != .done { return }
            } else if outcome == .offline {
                return
            }
            // 回写前重新拉取最新记录，避免异步网络等待期间覆盖用户手动编辑或定位引擎写入的离开时间
            if var latest = store.stays.first(where: { $0.id == stay.id }) {
                latest.countryCode = stay.countryCode ?? latest.countryCode
                latest.country = stay.country ?? latest.country
                latest.region = stay.region ?? latest.region
                latest.city = stay.city ?? latest.city
                latest.street = stay.street ?? latest.street
                latest.timeZoneID = stay.timeZoneID ?? latest.timeZoneID
                latest.placeName = stay.placeName ?? latest.placeName
                if latest.categoryRaw == nil && !PlaceCategory.chosenRawValues.contains(latest.categoryRaw ?? "") {
                    latest.categoryRaw = stay.categoryRaw
                    latest.isLandmark = stay.isLandmark
                }
                latest.tagState = stay.tagState
                store.upsertStay(latest)
            }
            pendingCount = store.stays.filter { $0.tagState == .pending }.count
            if !isBackground {
                try? await Task.sleep(nanoseconds: 1_300_000_000)
            }
        }

        // 2. Fast area-bucketed tagging for photo-imported stays (foreground only to prevent background drain)
        guard !isBackground else { return }
        let photoPending = store.stays.filter { $0.tagState == .pending && $0.isFromPhotos }
        guard !photoPending.isEmpty else { return }

        let taggedSnapshot = store.stays.filter { $0.tagState == .tagged && $0.countryCode != nil }

        // Group pending photo stays into ~10 km cells off the main thread
        let plan = await Task.detached(priority: .userInitiated) { () -> (copied: [Stay], buckets: [[Stay]]) in
            var grid = AreaGrid(cellDegrees: 0.09) // ~10 km
            for stay in taggedSnapshot { grid.add(stay) }

            var copied: [Stay] = []
            var pendingBuckets: [Int64: [Stay]] = [:]

            for var stay in photoPending {
                if let neighbour = grid.nearest(to: stay, within: 10_000) {
                    stay.country = neighbour.country
                    stay.countryCode = neighbour.countryCode
                    stay.city = neighbour.city
                    stay.region = neighbour.region
                    stay.timeZoneID = neighbour.timeZoneID
                    stay.tagState = .tagged
                    copied.append(stay)
                } else {
                    let k = grid.bucketKey(lat: stay.latitude, lon: stay.longitude)
                    pendingBuckets[k, default: []].append(stay)
                }
            }
            // Largest buckets first so the most stays get named immediately
            let sortedBuckets = pendingBuckets.values.sorted { $0.count > $1.count }
            return (copied, sortedBuckets)
        }.value

        if !plan.copied.isEmpty {
            store.updateStaysBatch(plan.copied)
            pendingCount = store.stays.filter { $0.tagState == .pending }.count
        }

        let totalBuckets = plan.buckets.count
        guard totalBuckets > 0 else {
            _ = await PhotoFootprints.consolidate(in: store)
            return
        }

        var completedBuckets = 0
        var stagedUpdates: [Stay] = []

        for bucket in plan.buckets {
            guard var representative = bucket.first else { continue }
            progressText = "识别区域 \(completedBuckets + 1)/\(totalBuckets)"

            var outcome = await tagSingle(&representative, lookupPOI: false)
            if outcome == .rateLimited {
                // Flush what we already have, wait out Apple's 1-minute geocoder window, and continue
                if !stagedUpdates.isEmpty {
                    store.updateStaysBatch(stagedUpdates)
                    stagedUpdates.removeAll()
                    pendingCount = store.stays.filter { $0.tagState == .pending }.count
                }
                progressText = "触发苹果频率限制，等待 60 秒继续 (\(completedBuckets)/\(totalBuckets))"
                try? await Task.sleep(nanoseconds: 62_000_000_000)
                outcome = await tagSingle(&representative, lookupPOI: false)
            }

            if outcome != .done {
                if !stagedUpdates.isEmpty {
                    store.updateStaysBatch(stagedUpdates)
                    stagedUpdates.removeAll()
                }
                break
            }

            // Apply the geocoded country/region/city/timezone to ALL stays in this ~10 km bucket
            for var item in bucket {
                item.country = representative.country
                item.countryCode = representative.countryCode
                item.region = representative.region
                item.city = representative.city
                item.street = item.street ?? representative.street
                item.timeZoneID = representative.timeZoneID
                item.tagState = representative.tagState
                stagedUpdates.append(item)
            }

            completedBuckets += 1
            if completedBuckets % 25 == 0 || stagedUpdates.count >= 400 {
                store.updateStaysBatch(stagedUpdates)
                stagedUpdates.removeAll()
                pendingCount = store.stays.filter { $0.tagState == .pending }.count
            }

            // Stay just under Apple's 50 requests/minute limit (~46 req/min)
            try? await Task.sleep(nanoseconds: 1_300_000_000)
        }

        if !stagedUpdates.isEmpty {
            store.updateStaysBatch(stagedUpdates)
            stagedUpdates.removeAll()
        }
        _ = await PhotoFootprints.consolidate(in: store)
        pendingCount = store.stays.filter { $0.tagState == .pending }.count
    }

    private enum TagOutcome { case done, rateLimited, offline }

    private func tagSingle(_ stay: inout Stay, lookupPOI: Bool) async -> TagOutcome {
        let location = stay.location
        let geocodeCoord = stay.coordinate.onMap
        let geocodeLocation = CLLocation(latitude: geocodeCoord.latitude, longitude: geocodeCoord.longitude)
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(geocodeLocation, preferredLocale: Locale(identifier: "zh_CN"))
            if let p = placemarks.first {
                stay.countryCode = p.isoCountryCode
                stay.country = p.country
                stay.region = p.administrativeArea
                stay.city = normalizeCity(placemark: p)
                stay.street = [p.thoroughfare, p.subThoroughfare].compactMap { $0 }.joined().nilIfEmpty ?? p.name
                stay.timeZoneID = p.timeZone?.identifier
            }
        } catch let error as CLError {
            if error.code == .network {
                return .rateLimited
            }
            applyOfflineCountryFallback(&stay)
            return .done
        } catch let error as NSError where error.domain == NSURLErrorDomain {
            return .offline
        } catch {
            applyOfflineCountryFallback(&stay)
            return .done
        }

        if stay.countryCode == nil {
            applyOfflineCountryFallback(&stay)
        }

        if lookupPOI {
            let personal = PlaceCategory.chosenRawValues.contains(stay.categoryRaw ?? "")
            let overnight = stay.departure.map { $0.timeIntervalSince(stay.arrival) > 6 * 3600 } ?? false
            if !personal, !overnight, let landmark = await nearestLandmark(around: location) {
                stay.placeName = landmark.name
                stay.categoryRaw = landmark.pointOfInterestCategory?.rawValue
                stay.isLandmark = true
            } else if let poi = await nearestNearbyPOI(around: location) {
                stay.placeName = poi.name
                // 用户手动锁定过类型（家 / 公司 / 学校 / 餐厅 / 咖啡厅 / 商场 / 酒店 / 景点）时不覆盖，
                // 只有自动识别出来的类型（或尚无类型）才刷新
                if !PlaceCategory.chosenRawValues.contains(stay.categoryRaw ?? "") {
                    let nativeRaw = poi.pointOfInterestCategory?.rawValue
                    if let nativeRaw, nativeRaw != "MKPOICategoryStore" {
                        // 苹果原生类型足够具体，直接采用
                        stay.categoryRaw = nativeRaw
                    } else if let keywordRaw = PlaceCategory.keywordRawValue(forMerchantName: poi.name) {
                        // 原生类型缺失或只是通用「商店」时，用商户名关键词补全理发 / 汽修 / 快递 / 足浴 / 超市等日常类型
                        stay.categoryRaw = keywordRaw
                    } else if let nativeRaw {
                        stay.categoryRaw = nativeRaw
                    }
                }
            }
        }

        stay.tagState = (stay.country == nil && stay.city == nil) ? .failed : .tagged
        return .done
    }

    /// 两段式近距离优先的商户识别：
    /// 1) 35 米内严格按真实距离取最近商户，避免密集商业街被 90 米大圈里的远处 POI 截断；
    /// 2) 35 米内没有可命名商户时，退回 90 米兜底。
    /// 两段都排除 ATM / 公厕 / 停车场 / 公交站 / 充电站等干扰项。
    private func nearestNearbyPOI(around location: CLLocation) async -> MKMapItem? {
        if let precise = await nearestPOI(around: location,
                                          radius: 35,
                                          filter: .includingAll,
                                          excluding: PlaceCategory.utilityCategories,
                                          preferNearest: true) {
            return precise
        }
        return await nearestPOI(around: location,
                                radius: 90,
                                filter: .includingAll,
                                excluding: PlaceCategory.utilityCategories)
    }

    private func applyOfflineCountryFallback(_ stay: inout Stay) {
        guard let code = CountryBorders.countryCode(containing: stay.coordinate) else {
            stay.tagState = (stay.country == nil && stay.city == nil) ? .failed : .tagged
            return
        }
        stay.countryCode = code
        stay.country = CountryText.localizedName(code: code)
        if stay.city == nil {
            stay.city = OfflineOverseasCities.match(countryCode: code, location: stay.location)
        }
        stay.tagState = .tagged
    }

    private func normalizeCity(placemark p: CLPlacemark) -> String? {
        if p.isoCountryCode == "HK" { return "香港" }
        if p.isoCountryCode == "MO" { return "澳门" }
        if let city = p.locality, !city.isEmpty { return city }
        if let admin = p.administrativeArea, !admin.isEmpty { return admin }
        return p.subAdministrativeArea
    }

    private func nearestLandmark(around location: CLLocation) async -> MKMapItem? {
        // Convert WGS-84 to GCJ-02 onMap inside China so MapKit POI distances are not skewed by ~300–600m offset
        let mapCoord = location.coordinate.onMap
        let mapLoc = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude)

        if let item = await nearestPOI(around: location, radius: 120,
                                       filter: MKPointOfInterestFilter(including: PlaceCategory.landmarkCategories)) {
            return item
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = "景点"
        request.resultTypes = .pointOfInterest
        request.region = MKCoordinateRegion(center: mapCoord, latitudinalMeters: 600, longitudinalMeters: 600)
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }
        return response.mapItems
            .filter { PlaceCategory.isSight($0.pointOfInterestCategory) }
            .map { ($0, $0.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude) }
            .filter { $0.1 <= 220 }
            .min { PlaceCategory.rankingScore($0.0.pointOfInterestCategory, distance: $0.1)
                    < PlaceCategory.rankingScore($1.0.pointOfInterestCategory, distance: $1.1) }?.0
    }

    private func nearestPOI(
        around location: CLLocation,
        radius: CLLocationDistance,
        filter: MKPointOfInterestFilter,
        excluding excluded: Set<MKPointOfInterestCategory> = [],
        preferNearest: Bool = false
    ) async -> MKMapItem? {
        let mapCoord = location.coordinate.onMap
        let mapLoc = CLLocation(latitude: mapCoord.latitude, longitude: mapCoord.longitude)
        let request = MKLocalPointsOfInterestRequest(center: mapCoord, radius: radius)
        request.pointOfInterestFilter = filter
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }
        let ranked = response.mapItems
            .filter { item in item.pointOfInterestCategory.map { !excluded.contains($0) } ?? true }
            .map { ($0, $0.placemark.location?.distance(from: mapLoc) ?? .greatestFiniteMagnitude) }
            .filter { $0.1 <= radius }
        if preferNearest {
            // 严格按真实距离最近优先（35 米精准命中阶段）
            return ranked.min { $0.1 < $1.1 }?.0
        }
        return ranked.min { PlaceCategory.rankingScore($0.0.pointOfInterestCategory, distance: $0.1)
                            < PlaceCategory.rankingScore($1.0.pointOfInterestCategory, distance: $1.1) }?.0
    }
}

private struct AreaGrid {
    private var cells: [Int64: [Stay]] = [:]
    let cellDegrees: Double

    init(cellDegrees: Double) {
        self.cellDegrees = cellDegrees
    }

    private func cell(_ lat: Double, _ lon: Double) -> (Int64, Int64) {
        (Int64((lat / cellDegrees).rounded(.down)), Int64((lon / cellDegrees).rounded(.down)))
    }

    func bucketKey(lat: Double, lon: Double) -> Int64 {
        let c = cell(lat, lon)
        return c.0 &* 100_000 &+ c.1
    }

    mutating func add(_ stay: Stay) {
        cells[bucketKey(lat: stay.latitude, lon: stay.longitude), default: []].append(stay)
    }

    func nearest(to stay: Stay, within radius: CLLocationDistance) -> Stay? {
        let c = cell(stay.latitude, stay.longitude)
        var best: (Stay, CLLocationDistance)?
        var countries = Set<String>()
        for dy in -1...1 {
            for dx in -1...1 {
                let k = (c.0 + Int64(dy)) &* 100_000 &+ (c.1 + Int64(dx))
                for other in cells[k] ?? [] {
                    let d = other.location.distance(from: stay.location)
                    guard d <= radius else { continue }
                    if let code = other.countryCode { countries.insert(code) }
                    if d < (best?.1 ?? .infinity) { best = (other, d) }
                }
            }
        }
        return countries.count > 1 ? nil : best?.0
    }
}
