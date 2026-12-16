import SwiftUI
import MapKit

final class StyledPolyline: MKPolyline {
    var color: UIColor = .systemBlue
    var isDashed: Bool = false
    var lineWidth: CGFloat = 4
    var isLiveOverlay: Bool = false
}

final class StyledMultiPolyline: MKMultiPolyline {
    let color: UIColor
    let isDashed: Bool
    let lineWidth: CGFloat

    init(_ polylines: [MKPolyline], color: UIColor, isDashed: Bool, lineWidth: CGFloat) {
        self.color = color
        self.isDashed = isDashed
        self.lineWidth = lineWidth
        super.init(polylines)
    }
}

final class StayAnnotation: NSObject, MKAnnotation {
    let stay: Stay
    let coordinate: CLLocationCoordinate2D
    var title: String? { stay.displayName }
    var subtitle: String? { stay.subtitle }

    /// `displayCoordinate`：命中活跃地点规则时传规则位置，同一地点的多次到访在地图上只显示一个标记
    init(stay: Stay, displayCoordinate: CLLocationCoordinate2D? = nil) {
        self.stay = stay
        self.coordinate = (displayCoordinate ?? stay.coordinate).onMap
    }
}

#if DEBUG
/// 仅 Debug 模拟时显示的虚拟定位光标（摇杆模式下显示独立小人指示）
final class DebugCursorAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var isWalker: Bool
    var speedKmh: Double
    var isMoving: Bool

    init(coordinate: CLLocationCoordinate2D, isWalker: Bool = false, speedKmh: Double = 0, isMoving: Bool = false) {
        self.coordinate = coordinate
        self.isWalker = isWalker
        self.speedKmh = speedKmh
        self.isMoving = isMoving
        super.init()
    }
}

/// 摇杆模式下的模拟 GPS 精度半径圆
final class DebugAccuracyCircle: MKCircle {
    var strokeUIColor: UIColor = .systemGreen
}

final class DebugCursorAnnotationView: MKAnnotationView {
    private let halo = UIView()
    private let badge = UIView()
    private let iconView = UIImageView()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        canShowCallout = false
        displayPriority = .required

        halo.frame = CGRect(x: 2, y: 2, width: 36, height: 36)
        halo.layer.cornerRadius = 18
        addSubview(halo)

        badge.frame = CGRect(x: 7, y: 7, width: 26, height: 26)
        badge.layer.cornerRadius = 13
        badge.layer.borderWidth = 2.5
        badge.layer.borderColor = UIColor.white.cgColor
        badge.layer.shadowColor = UIColor.black.cgColor
        badge.layer.shadowOpacity = 0.28
        badge.layer.shadowRadius = 4
        badge.layer.shadowOffset = CGSize(width: 0, height: 1.5)
        addSubview(badge)

        iconView.frame = CGRect(x: 5, y: 5, width: 16, height: 16)
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        badge.addSubview(iconView)

        applyStyle(from: annotation as? DebugCursorAnnotation)
    }

    func applyStyle(from ann: DebugCursorAnnotation?) {
        let isWalker = ann?.isWalker ?? false
        if isWalker {
            let speed = ann?.speedKmh ?? 0
            let moving = ann?.isMoving ?? false
            let symbol = !moving ? "figure.stand" : (speed >= 30 ? "car.fill" : (speed >= 12 ? "bicycle" : "figure.walk"))
            let tint: UIColor = moving ? .systemOrange : .systemIndigo
            halo.backgroundColor = tint.withAlphaComponent(0.24)
            badge.backgroundColor = tint
            badge.frame = CGRect(x: 5, y: 5, width: 30, height: 30)
            badge.layer.cornerRadius = 15
            iconView.frame = CGRect(x: 6, y: 6, width: 18, height: 18)
            iconView.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(weight: .bold))
            iconView.isHidden = false
        } else {
            halo.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.22)
            badge.backgroundColor = .systemBlue
            badge.frame = CGRect(x: 12, y: 12, width: 16, height: 16)
            badge.layer.cornerRadius = 8
            iconView.isHidden = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
#endif

extension MKCoordinateRegion {
    /// 计算防崩溃、支持跨太平洋/跨日界线的安全地图取景范围（绝不触发 MKMapView setRegion Invalid Region 异常）
    static func safeFitting(
        _ coordinates: [CLLocationCoordinate2D],
        paddingFactor: Double = 1.55,
        minDelta: Double = 0.008
    ) -> MKCoordinateRegion? {
        let valid = coordinates.filter { CLLocationCoordinate2DIsValid($0) && $0.latitude.isFinite && $0.longitude.isFinite }
        guard !valid.isEmpty else { return nil }

        let lats = valid.map(\.latitude)
        guard let minLat = lats.min(), let maxLat = lats.max() else { return nil }
        let centerLat = max(-85.0, min(85.0, (minLat + maxLat) / 2.0))
        let latDelta = min(160.0, max(minDelta, (maxLat - minLat) * paddingFactor))

        let lons = valid.map(\.longitude).sorted()
        var widestGap = (lons[0] + 360.0) - lons[lons.count - 1]
        var westLon = lons[0]
        for i in 0..<(lons.count - 1) {
            let gap = lons[i + 1] - lons[i]
            if gap > widestGap {
                widestGap = gap
                westLon = lons[i + 1]
            }
        }
        let coveredLon = max(0.0, 360.0 - widestGap)
        var centerLon = westLon + coveredLon / 2.0
        if centerLon > 180.0 { centerLon -= 360.0 }
        if centerLon < -180.0 { centerLon += 360.0 }
        // MapKit 在 longitudeDelta > 180° 时会出现相机缩放异常，跨洲时收敛系数并严格限制在 175° 以内
        let effectiveLonPad = coveredLon > 60.0 ? 1.32 : paddingFactor
        let lonDelta = min(175.0, max(minDelta, coveredLon * effectiveLonPad))

        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
    }
}

struct DayRouteMapView: UIViewRepresentable {
    let chunks: [TrackChunk]
    let pendingPoints: [TrackPoint]
    let stays: [Stay]
    /// 命中活跃地点规则的停留统一画在规则位置上，避免同一地点的多次到访出现两个标记
    var stayDisplayCoordinates: [UUID: CLLocationCoordinate2D] = [:]
    let currentLocation: CLLocation?
    var dayKey: Date? = nil
    var useFlatElevation: Bool = false
    var isSleeping: Bool = false
    var sleepingStayID: UUID? = nil
    var isFollowingUser: Binding<Bool> = .constant(false)
    var centerOnUserToken: Int = 0
    var isDebugSimulating: Bool = false
    var isDebugWalker: Bool = false
    var debugWalkerMoving: Bool = false
    var debugWalkerSpeedKmh: Double = 0
    /// 系统罗盘固定在地图右上角，会和叠加在右上角的自定义按钮重叠；小地图上不需要方向复位。
    var showsCompass: Bool = true

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: useFlatElevation ? .flat : .realistic)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.delegate = context.coordinator
        map.showsUserLocation = (currentLocation != nil && !isDebugSimulating)
        map.showsCompass = showsCompass
        return map
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        coordinator.pendingRegionWorkItem?.cancel()
        coordinator.pendingRegionWorkItem = nil
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        map.delegate = nil
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        // 保持双指缩放与单指拖动始终可用
        map.isZoomEnabled = true
        map.isScrollEnabled = true

        let showLive = (currentLocation != nil && !isDebugSimulating)
        if map.showsUserLocation != showLive {
            map.showsUserLocation = showLive
        }
        #if DEBUG
        context.coordinator.syncDebugCursor(
            map: map,
            active: isDebugSimulating,
            coordinate: currentLocation?.coordinate.onMap,
            isWalker: isDebugWalker,
            speedKmh: debugWalkerSpeedKmh,
            isMoving: debugWalkerMoving,
            accuracyMeters: isDebugWalker ? (currentLocation?.horizontalAccuracy ?? 0) : 0
        )
        #endif

        // 切换日期时直接复用同一个 MKMapView（不再通过 .id 销毁重建），仅重置取景标记并取消未执行的旧取景任务
        let isDaySwitch = (dayKey != context.coordinator.lastDayKey)
        let hadPreviousDay = (context.coordinator.lastDayKey != nil)
        if isDaySwitch {
            context.coordinator.lastDayKey = dayKey
            context.coordinator.hasFittedInitialRegion = false
            context.coordinator.userHasInteracted = false
            context.coordinator.pendingRegionWorkItem?.cancel()
            context.coordinator.pendingRegionWorkItem = nil
        }

        let activeSleepID = isSleeping ? sleepingStayID : nil
        context.coordinator.sleepingStayID = activeSleepID
        let chunksSig = chunks.map {
            "\($0.id.uuidString):\($0.pointCount):\(SafeNumber.int($0.distance, rounding: .toNearestOrAwayFromZero)):\($0.modeRaw)"
        }.joined(separator: ",")
        // 标注的实际落点（命中规则时是规则圆心）也要进签名：改了地点规则圆心后图钉要跟着挪过去
        let stayCoordSig = stays.map { stay -> String in
            let c = stayDisplayCoordinates[stay.id] ?? stay.coordinate
            return "\(stay.id.uuidString):\(c.latitude),\(c.longitude)"
        }.joined(separator: ";")
        let staysSig = stays.map { "\($0.id.uuidString):\($0.displayName):\($0.categoryRaw ?? ""):\($0.isLandmark)" }.joined(separator: ",") + "|\(activeSleepID?.uuidString ?? "")" + "|\(stayCoordSig)"
        let visiblePendingPoints: [TrackPoint]
        if let dayKey {
            let dayStart = Calendar.current.startOfDay(for: dayKey)
            let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
            visiblePendingPoints = pendingPoints.filter { $0.timestamp >= dayStart && $0.timestamp < dayEnd }
        } else {
            visiblePendingPoints = pendingPoints
        }
        let liveCoordKey = currentLocation.map { String(format: "%.5f,%.5f", $0.coordinate.latitude, $0.coordinate.longitude) } ?? ""
        let daySig = dayKey.map { "\(Int($0.timeIntervalSince1970))" } ?? ""
        let liveSig = "\(daySig)|\(isSleeping)|\(visiblePendingPoints.count)|\(liveCoordKey)|\(chunks.last?.id.uuidString ?? "")|\(chunks.last?.pointCount ?? 0)"
        var allCoords: [CLLocationCoordinate2D] = []

        // 分离历史轨迹层、实时轨迹层与停留标注层：GPS 刷新时不再全量重建历史轨迹与标注
        if context.coordinator.lastChunksSignature != chunksSig {
            context.coordinator.lastChunksSignature = chunksSig
            let oldChunks = map.overlays.compactMap { $0 as? StyledPolyline }.filter { !$0.isLiveOverlay }
            if !oldChunks.isEmpty { map.removeOverlays(oldChunks) }

            var lastCoord: CLLocationCoordinate2D?
            for chunk in chunks {
                let pts = chunk.points
                guard pts.count >= 2 else { continue }
                var coords = pts.map { $0.coordinate.onMap }
                let poly = StyledPolyline(coordinates: &coords, count: coords.count)
                poly.color = chunk.mode.uiColor
                poly.isDashed = (chunk.mode == .subway || chunk.mode == .flying)
                poly.lineWidth = chunk.mode == .flying ? 2.5 : 4.5
                poly.isLiveOverlay = false
                map.addOverlay(poly)
                if !context.coordinator.hasFittedInitialRegion {
                    allCoords.append(contentsOf: coords)
                }
                lastCoord = coords.last
            }
            context.coordinator.lastChunkEndCoord = lastCoord
        }

        if context.coordinator.lastLiveSignature != liveSig {
            context.coordinator.lastLiveSignature = liveSig
            let oldLive = map.overlays.compactMap { $0 as? StyledPolyline }.filter { $0.isLiveOverlay }
            if !oldLive.isEmpty { map.removeOverlays(oldLive) }

            var lastTrackCoord = context.coordinator.lastChunkEndCoord
            if visiblePendingPoints.count >= 2 {
                var coords = visiblePendingPoints.map { $0.coordinate.onMap }
                let poly = StyledPolyline(coordinates: &coords, count: coords.count)
                poly.color = .systemBlue
                poly.lineWidth = 4.5
                poly.isLiveOverlay = true
                map.addOverlay(poly)
                if !context.coordinator.hasFittedInitialRegion {
                    allCoords.append(contentsOf: coords)
                }
                lastTrackCoord = coords.last
            } else if let pending = visiblePendingPoints.last, !isSleeping {
                let pt = pending.coordinate.onMap
                if !context.coordinator.hasFittedInitialRegion { allCoords.append(pt) }
                if let prev = lastTrackCoord {
                    var bridge = [prev, pt]
                    let poly = StyledPolyline(coordinates: &bridge, count: 2)
                    poly.color = UIColor.systemBlue.withAlphaComponent(0.6)
                    poly.isDashed = true
                    poly.lineWidth = 3.0
                    poly.isLiveOverlay = true
                    map.addOverlay(poly)
                }
                lastTrackCoord = pt
            }

            if let loc = currentLocation {
                let liveCoord = loc.coordinate.onMap
                if !context.coordinator.hasFittedInitialRegion { allCoords.append(liveCoord) }
                if !isSleeping, let last = lastTrackCoord {
                    let d = CLLocation(latitude: last.latitude, longitude: last.longitude)
                        .distance(from: CLLocation(latitude: liveCoord.latitude, longitude: liveCoord.longitude))
                    if d > 30 && d < 2_500 {
                        var bridge = [last, liveCoord]
                        let poly = StyledPolyline(coordinates: &bridge, count: 2)
                        poly.color = UIColor.systemBlue.withAlphaComponent(0.55)
                        poly.isDashed = true
                        poly.lineWidth = 3.0
                        poly.isLiveOverlay = true
                        map.addOverlay(poly)
                    }
                }
            }
        }

        if context.coordinator.lastStaysSignature != staysSig {
            context.coordinator.lastStaysSignature = staysSig
            let oldStays = map.annotations.filter { $0 is StayAnnotation }
            if !oldStays.isEmpty { map.removeAnnotations(oldStays) }
            for stay in stays {
                let ann = StayAnnotation(stay: stay, displayCoordinate: stayDisplayCoordinates[stay.id])
                map.addAnnotation(ann)
                if !context.coordinator.hasFittedInitialRegion {
                    allCoords.append(ann.coordinate)
                }
            }
        }

        // 苹果地图同款跟随模式：开启时使用 MKUserTrackingMode.follow 平滑跟随蓝点，手动拖动地图后自动解除
        if isFollowingUser.wrappedValue {
            #if DEBUG
            if isDebugSimulating {
                if let target = currentLocation?.coordinate.onMap, CLLocationCoordinate2DIsValid(target) {
                    if centerOnUserToken != context.coordinator.lastCenterUserToken {
                        context.coordinator.lastCenterUserToken = centerOnUserToken
                        let region = MKCoordinateRegion(center: target, latitudinalMeters: 900, longitudinalMeters: 900)
                        map.setRegion(region, animated: true)
                    } else {
                        map.setCenter(target, animated: true)
                    }
                    context.coordinator.hasFittedInitialRegion = true
                }
                return
            }
            #endif
            if map.showsUserLocation {
                if map.userTrackingMode != .follow {
                    map.setUserTrackingMode(.follow, animated: true)
                }
                context.coordinator.hasFittedInitialRegion = true
                return
            } else if centerOnUserToken != context.coordinator.lastCenterUserToken {
                // 休眠态蓝点已关闭：单次平滑飞到当前停留点后自动退出跟随态
                context.coordinator.lastCenterUserToken = centerOnUserToken
                if let target = currentLocation?.coordinate.onMap ?? pendingPoints.last?.coordinate.onMap ?? stays.last?.coordinate.onMap,
                   CLLocationCoordinate2DIsValid(target) {
                    let region = MKCoordinateRegion(center: target, latitudinalMeters: 1200, longitudinalMeters: 1200)
                    map.setRegion(region, animated: true)
                    context.coordinator.hasFittedInitialRegion = true
                }
                let binding = isFollowingUser
                DispatchQueue.main.async { binding.wrappedValue = false }
                return
            }
        } else if map.userTrackingMode != .none {
            map.setUserTrackingMode(.none, animated: false)
        }

        // 仅在首次加载或切换日期时自动取景一次；此后无论 pendingPoints / currentLocation 如何刷新，都不再重置用户视角。
        guard !context.coordinator.hasFittedInitialRegion else { return }

        if allCoords.isEmpty && !stays.isEmpty {
            allCoords = stays.map { $0.coordinate.onMap }
        }

        // 使用支持跨日界线且严格限幅的安全区域计算，防止跨洲轨迹触发 MKMapView Invalid Region 闪退
        let targetRegion: MKCoordinateRegion?
        if let region = MKCoordinateRegion.safeFitting(allCoords, paddingFactor: 1.55, minDelta: 0.008) {
            targetRegion = region
        } else if let loc = currentLocation, CLLocationCoordinate2DIsValid(loc.coordinate.onMap) {
            targetRegion = MKCoordinateRegion(center: loc.coordinate.onMap, latitudinalMeters: 2000, longitudinalMeters: 2000)
        } else {
            targetRegion = nil
        }

        if let region = targetRegion {
            context.coordinator.hasFittedInitialRegion = true
            context.coordinator.pendingRegionWorkItem?.cancel()
            if isDaySwitch && hadPreviousDay {
                // 快速连点翻天时对地图取景做 90ms 防抖，避免中间一闪而过的日期反复拉取地图瓦片导致 CPU 飙升与发热
                let coordinator = context.coordinator
                let work = DispatchWorkItem { [weak map, weak coordinator] in
                    guard let map, let coordinator, !coordinator.userHasInteracted else { return }
                    map.setRegion(region, animated: false)
                }
                coordinator.pendingRegionWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
            } else {
                map.setRegion(region, animated: false)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: DayRouteMapView
        var lastDayKey: Date?
        var pendingRegionWorkItem: DispatchWorkItem?
        var lastChunksSignature: String = ""
        var lastLiveSignature: String = ""
        var lastStaysSignature: String = ""
        var lastChunkEndCoord: CLLocationCoordinate2D?
        /// 是否已经完成首次自动取景（只允许一次）
        var hasFittedInitialRegion = false
        var lastCenterUserToken: Int = 0
        /// 用户是否手动拖动/缩放过地图
        var userHasInteracted = false
        /// 休眠态下需要挂 Zzz 睡眠动画的当前停留点 ID
        var sleepingStayID: UUID?
        #if DEBUG
        private var debugCursorAnnotation: DebugCursorAnnotation?
        private var debugAccuracyCircle: DebugAccuracyCircle?
        private var lastDebugCircleCoord: CLLocationCoordinate2D?
        private var lastDebugCircleAccuracy: Double = 0

        func syncDebugCursor(
            map: MKMapView,
            active: Bool,
            coordinate: CLLocationCoordinate2D?,
            isWalker: Bool = false,
            speedKmh: Double = 0,
            isMoving: Bool = false,
            accuracyMeters: Double = 0
        ) {
            guard active, let coord = coordinate, CLLocationCoordinate2DIsValid(coord) else {
                if let existing = debugCursorAnnotation {
                    map.removeAnnotation(existing)
                    debugCursorAnnotation = nil
                }
                if let circle = debugAccuracyCircle {
                    map.removeOverlay(circle)
                    debugAccuracyCircle = nil
                }
                lastDebugCircleCoord = nil
                lastDebugCircleAccuracy = 0
                return
            }
            if let existing = debugCursorAnnotation {
                let coordChanged = abs(existing.coordinate.latitude - coord.latitude) > 1e-6
                    || abs(existing.coordinate.longitude - coord.longitude) > 1e-6
                let styleChanged = existing.isWalker != isWalker || existing.isMoving != isMoving || abs(existing.speedKmh - speedKmh) > 0.5
                existing.isWalker = isWalker
                existing.speedKmh = speedKmh
                existing.isMoving = isMoving
                if coordChanged {
                    UIView.animate(withDuration: 0.35) {
                        existing.coordinate = coord
                    }
                }
                if styleChanged, let view = map.view(for: existing) as? DebugCursorAnnotationView {
                    view.applyStyle(from: existing)
                }
            } else {
                let ann = DebugCursorAnnotation(coordinate: coord, isWalker: isWalker, speedKmh: speedKmh, isMoving: isMoving)
                debugCursorAnnotation = ann
                map.addAnnotation(ann)
            }
            let targetAccuracy = isWalker ? accuracyMeters : 0
            let circleChanged: Bool = {
                if targetAccuracy <= 0 { return debugAccuracyCircle != nil }
                guard let prev = lastDebugCircleCoord, debugAccuracyCircle != nil else { return true }
                return abs(prev.latitude - coord.latitude) > 1e-6
                    || abs(prev.longitude - coord.longitude) > 1e-6
                    || abs(lastDebugCircleAccuracy - targetAccuracy) > 0.5
            }()
            if circleChanged {
                if let oldCircle = debugAccuracyCircle {
                    map.removeOverlay(oldCircle)
                    debugAccuracyCircle = nil
                }
                if targetAccuracy > 0 {
                    let circle = DebugAccuracyCircle(center: coord, radius: targetAccuracy)
                    circle.strokeUIColor = targetAccuracy <= 15 ? .systemGreen : (targetAccuracy <= 45 ? .systemYellow : (targetAccuracy <= 150 ? .systemOrange : .systemRed))
                    debugAccuracyCircle = circle
                    lastDebugCircleCoord = coord
                    lastDebugCircleAccuracy = targetAccuracy
                    map.addOverlay(circle)
                } else {
                    lastDebugCircleCoord = nil
                    lastDebugCircleAccuracy = 0
                }
            }
        }
        #endif

        init(parent: DayRouteMapView) {
            self.parent = parent
        }

        func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
            if mode == .none, parent.isFollowingUser.wrappedValue {
                let binding = parent.isFollowingUser
                DispatchQueue.main.async {
                    binding.wrappedValue = false
                }
            }
        }

        private static let sleepLayerName = "waytrace.sleepZzz"

        /// 判断地图（含子视图）当前是否有手势正在进行，用来区分「用户操作」与「代码 setRegion」
        private static func hasActiveGesture(in view: UIView, depth: Int = 0) -> Bool {
            if depth > 3 { return false }
            for recognizer in view.gestureRecognizers ?? [] {
                if recognizer.state == .began || recognizer.state == .changed {
                    return true
                }
            }
            for sub in view.subviews {
                if hasActiveGesture(in: sub, depth: depth + 1) { return true }
            }
            return false
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            if Self.hasActiveGesture(in: mapView) {
                userHasInteracted = true
                #if DEBUG
                if parent.isDebugSimulating && parent.isFollowingUser.wrappedValue {
                    let binding = parent.isFollowingUser
                    DispatchQueue.main.async { binding.wrappedValue = false }
                }
                #endif
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            #if DEBUG
            if let circle = overlay as? DebugAccuracyCircle {
                let r = MKCircleRenderer(circle: circle)
                r.fillColor = circle.strokeUIColor.withAlphaComponent(0.12)
                r.strokeColor = circle.strokeUIColor.withAlphaComponent(0.65)
                r.lineWidth = 1.5
                return r
            }
            #endif
            if let poly = overlay as? StyledPolyline {
                let renderer = MKPolylineRenderer(polyline: poly)
                renderer.strokeColor = poly.color
                renderer.lineWidth = poly.lineWidth
                renderer.lineCap = .round
                renderer.lineJoin = .round
                if poly.isDashed { renderer.lineDashPattern = [6, 6] }
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            #if DEBUG
            if let debugAnn = annotation as? DebugCursorAnnotation {
                let id = "debugCursor"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? DebugCursorAnnotationView)
                    ?? DebugCursorAnnotationView(annotation: debugAnn, reuseIdentifier: id)
                view.annotation = debugAnn
                view.applyStyle(from: debugAnn)
                return view
            }
            #endif
            guard let stayAnn = annotation as? StayAnnotation else { return nil }
            let id = "stayPin"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: stayAnn, reuseIdentifier: id)
            view.annotation = stayAnn
            view.markerTintColor = UIColor(stayAnn.stay.categoryDisplayTint)
            view.glyphImage = UIImage(systemName: stayAnn.stay.categoryDisplaySymbol)
            view.canShowCallout = true
            let shouldSleep = (sleepingStayID != nil && stayAnn.stay.id == sleepingStayID)
            Self.applySleepZzz(on: view, enabled: shouldSleep)
            return view
        }

        /// 在休眠中的当前停留点上方挂轻柔漂浮的 Zzz 动画（纯 CoreAnimation，零额外耗电）
        private static func applySleepZzz(on view: MKMarkerAnnotationView, enabled: Bool) {
            view.layer.sublayers?.removeAll(where: { $0.name == sleepLayerName })
            guard enabled else { return }
            let container = CALayer()
            container.name = sleepLayerName
            container.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
            container.zPosition = 10

            let specs: [(text: String, fontSize: CGFloat, delay: CFTimeInterval, startX: CGFloat)] = [
                ("z", 10, 0.0, 22),
                ("z", 12, 0.75, 25),
                ("Z", 14, 1.5, 28)
            ]
            let now = CACurrentMediaTime()
            let scale = UIScreen.main.scale
            for spec in specs {
                let textLayer = CATextLayer()
                textLayer.string = spec.text
                textLayer.font = UIFont.systemFont(ofSize: spec.fontSize, weight: .bold)
                textLayer.fontSize = spec.fontSize
                textLayer.foregroundColor = UIColor.systemIndigo.cgColor
                textLayer.alignmentMode = .center
                textLayer.contentsScale = scale
                textLayer.frame = CGRect(x: spec.startX, y: -4, width: 16, height: 18)
                textLayer.opacity = 0

                let moveY = CABasicAnimation(keyPath: "transform.translation.y")
                moveY.fromValue = 0
                moveY.toValue = -18

                let moveX = CABasicAnimation(keyPath: "transform.translation.x")
                moveX.fromValue = 0
                moveX.toValue = 7

                let pop = CABasicAnimation(keyPath: "transform.scale")
                pop.fromValue = 0.72
                pop.toValue = 1.08

                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0.0, 0.92, 0.75, 0.0]
                fade.keyTimes = [0.0, 0.25, 0.68, 1.0]

                let group = CAAnimationGroup()
                group.animations = [moveY, moveX, pop, fade]
                group.duration = 2.4
                group.beginTime = now + spec.delay
                group.repeatCount = .infinity
                group.isRemovedOnCompletion = false
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)

                textLayer.add(group, forKey: "sleepFloat")
                container.addSublayer(textLayer)
            }
            view.layer.addSublayer(container)
        }
    }
}

struct WorldFootprintMapView: UIViewRepresentable {
    let stays: [Stay]
    let chunks: [TrackChunk]
    let showRoutes: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        let config = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.showsCompass = false
        map.showsScale = false
        map.isPitchEnabled = false
        return map
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        coordinator.routeBuildTask?.cancel()
        coordinator.routeBuildTask = nil
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        map.delegate = nil
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let sig = "\(stays.count)|\(chunks.count)|\(showRoutes)"
        guard context.coordinator.lastSignature != sig else { return }
        context.coordinator.lastSignature = sig
        context.coordinator.routeBuildTask?.cancel()

        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)

        if showRoutes {
            // 后台抽稀并按交通方式合并为最多 ~6 个 MKMultiPolyline，彻底消除主线程 800ms+ 卡顿与数百个独立瓦片缓存暴涨
            let chunksSnap = chunks
            let coordinator = context.coordinator
            coordinator.routeBuildTask = Task.detached(priority: .userInitiated) { [weak map, weak coordinator] in
                var grouped: [MovementMode: [MKPolyline]] = [:]
                var coords: [CLLocationCoordinate2D] = []
                for chunk in chunksSnap {
                    if Task.isCancelled { return }
                    let pts = chunk.points.simplified(tolerance: 120)
                    guard pts.count >= 2 else { continue }
                    var line = pts.map { $0.coordinate.onMap }
                    let poly = (chunk.mode == .flying)
                        ? MKGeodesicPolyline(coordinates: &line, count: line.count)
                        : MKPolyline(coordinates: &line, count: line.count)
                    grouped[chunk.mode, default: []].append(poly)
                    if let first = line.first { coords.append(first) }
                    if let last = line.last { coords.append(last) }
                }
                let overlays: [MKOverlay] = grouped.map { mode, polys in
                    StyledMultiPolyline(
                        polys,
                        color: mode.uiColor.withAlphaComponent(0.75),
                        isDashed: mode == .flying,
                        lineWidth: 2.5
                    )
                }
                let region = Self.computeRegion(for: coords)
                await MainActor.run { [weak map, weak coordinator] in
                    guard let map, let coordinator, !Task.isCancelled, coordinator.lastSignature == sig else { return }
                    map.removeOverlays(map.overlays)
                    if !overlays.isEmpty {
                        map.addOverlays(overlays)
                    }
                    if let region {
                        map.setRegion(region, animated: false)
                    }
                }
            }
        } else {
            var coords: [CLLocationCoordinate2D] = []
            // Use fine ~0.18° grid (~18 km) so intercontinental footprints (e.g. China + Canada) don't over-collapse domestic cities
            let validStays = stays.filter { $0.latitude.isFinite && $0.longitude.isFinite }
            let cell = 0.18
            var buckets: [String: Stay] = [:]
            for stay in validStays {
                let key = "\(Int((stay.latitude / cell).rounded()))_\(Int((stay.longitude / cell).rounded()))"
                if let existing = buckets[key] {
                    if stay.isLandmark && !existing.isLandmark { buckets[key] = stay }
                } else {
                    buckets[key] = stay
                }
            }
            for stay in buckets.values.prefix(500) {
                let ann = StayAnnotation(stay: stay)
                map.addAnnotation(ann)
                coords.append(ann.coordinate)
            }
            if let region = Self.computeRegion(for: coords) {
                map.setRegion(region, animated: false)
            }
        }
    }

    nonisolated private static func computeRegion(for coords: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        let valid = coords.filter { CLLocationCoordinate2DIsValid($0) && $0.latitude.isFinite && $0.longitude.isFinite }
        guard !valid.isEmpty else { return nil }
        let lats = valid.map(\.latitude).sorted()
        let lons = valid.map(\.longitude).sorted()
        guard let firstLat = lats.first, let lastLat = lats.last,
              let firstLon = lons.first, let lastLon = lons.last else { return nil }
        let rawLonSpan = lastLon - firstLon
        if rawLonSpan > 150 {
            let medLat = lats[lats.count / 2]
            let medLon = lons[lons.count / 2]
            let localCoords = valid.filter { abs($0.longitude - medLon) < 60 }
            let localLats = localCoords.map(\.latitude)
            let localLons = localCoords.map(\.longitude)
            let minLat = localLats.min() ?? medLat - 15
            let maxLat = localLats.max() ?? medLat + 15
            let minLon = localLons.min() ?? medLon - 20
            let maxLon = localLons.max() ?? medLon + 20
            let centerLat = max(-85, min(85, (minLat + maxLat) / 2))
            let centerLon = max(-180, min(180, (minLon + maxLon) / 2))
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
                span: MKCoordinateSpan(
                    latitudeDelta: min(75, max(24, (maxLat - minLat) * 1.4)),
                    longitudeDelta: min(95, max(30, (maxLon - minLon) * 1.4))
                )
            )
        } else {
            let centerLat = max(-85, min(85, (firstLat + lastLat) / 2))
            let centerLon = max(-180, min(180, (firstLon + lastLon) / 2))
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
                span: MKCoordinateSpan(
                    latitudeDelta: min(120, max(12, (lastLat - firstLat) * 1.4)),
                    longitudeDelta: min(175, max(16, rawLonSpan * 1.4))
                )
            )
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastSignature = ""
        var routeBuildTask: Task<Void, Never>?

        private lazy var footprintDotImage: UIImage = Self.makeFootprintDotImage()

        private static func makeFootprintDotImage() -> UIImage {
            let outerDiameter: CGFloat = 18
            let innerDiameter: CGFloat = 12
            let inset = (outerDiameter - innerDiameter) / 2
            return UIGraphicsImageRenderer(size: CGSize(width: outerDiameter, height: outerDiameter)).image { _ in
                // Soft translucent sky-blue outer halo (no solid white stroke)
                let outerRect = CGRect(x: 0, y: 0, width: outerDiameter, height: outerDiameter)
                UIColor(red: 0.22, green: 0.62, blue: 1.0, alpha: 0.22).setFill()
                UIBezierPath(ovalIn: outerRect).fill()

                // Translucent sky-blue core so overlapping footprints naturally deepen
                let innerRect = CGRect(x: inset, y: inset, width: innerDiameter, height: innerDiameter)
                UIColor(red: 0.14, green: 0.54, blue: 0.96, alpha: 0.48).setFill()
                UIBezierPath(ovalIn: innerRect).fill()
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let multi = overlay as? StyledMultiPolyline {
                let r = MKMultiPolylineRenderer(multiPolyline: multi)
                r.strokeColor = multi.color
                r.lineWidth = multi.lineWidth
                r.lineCap = .round
                r.lineJoin = .round
                if multi.isDashed { r.lineDashPattern = [5, 5] }
                return r
            }
            if let poly = overlay as? StyledPolyline {
                let r = MKPolylineRenderer(polyline: poly)
                r.strokeColor = poly.color
                r.lineWidth = poly.lineWidth
                if poly.isDashed { r.lineDashPattern = [5, 5] }
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let stayAnn = annotation as? StayAnnotation else { return nil }
            let id = "worldFootprintDot"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id)
                ?? MKAnnotationView(annotation: stayAnn, reuseIdentifier: id)
            view.annotation = stayAnn
            view.canShowCallout = true
            view.image = footprintDotImage
            view.displayPriority = .required
            return view
        }
    }
}
