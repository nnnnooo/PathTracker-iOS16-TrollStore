import SwiftUI
import MapKit

final class StyledPolyline: MKPolyline {
    var color: UIColor = .systemBlue
    var isDashed: Bool = false
    var lineWidth: CGFloat = 4
}

final class StayAnnotation: NSObject, MKAnnotation {
    let stay: Stay
    let coordinate: CLLocationCoordinate2D
    var title: String? { stay.displayName }
    var subtitle: String? { stay.subtitle }

    init(stay: Stay) {
        self.stay = stay
        self.coordinate = stay.coordinate.onMap
    }
}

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
    let currentLocation: CLLocation?
    var isSleeping: Bool = false
    var sleepingStayID: UUID? = nil
    var isFollowingUser: Binding<Bool> = .constant(false)
    var centerOnUserToken: Int = 0

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .realistic)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.delegate = context.coordinator
        map.showsUserLocation = (currentLocation != nil && !isSleeping)
        map.showsCompass = true
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        // 保持双指缩放与单指拖动始终可用
        map.isZoomEnabled = true
        map.isScrollEnabled = true

        let showLive = (currentLocation != nil && !isSleeping)
        if map.showsUserLocation != showLive {
            map.showsUserLocation = showLive
        }

        let activeSleepID = isSleeping ? sleepingStayID : nil
        context.coordinator.sleepingStayID = activeSleepID
        let staysSig = stays.map { "\($0.id.uuidString):\($0.displayName):\($0.categoryRaw ?? ""):\($0.isLandmark)" }.joined(separator: ",")
        let signature = "\(chunks.map(\.id.uuidString).joined())|\(pendingPoints.count)|\(staysSig)|\(showLive)|\(activeSleepID?.uuidString ?? "")"
        var allCoords: [CLLocationCoordinate2D] = []

        // 轨迹/停留点/实时点有变化时，只刷新绘制内容，不动视角
        if context.coordinator.lastSignature != signature {
            context.coordinator.lastSignature = signature

            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })

            var lastTrackCoord: CLLocationCoordinate2D?

            for chunk in chunks {
                let pts = chunk.points
                guard pts.count >= 2 else { continue }
                var coords = pts.map { $0.coordinate.onMap }
                let poly = StyledPolyline(coordinates: &coords, count: coords.count)
                poly.color = chunk.mode.uiColor
                poly.isDashed = (chunk.mode == .subway || chunk.mode == .flying)
                poly.lineWidth = chunk.mode == .flying ? 2.5 : 4.5
                map.addOverlay(poly)
                allCoords.append(contentsOf: coords)
                lastTrackCoord = coords.last
            }

            if pendingPoints.count >= 2 {
                var coords = pendingPoints.map { $0.coordinate.onMap }
                let poly = StyledPolyline(coordinates: &coords, count: coords.count)
                poly.color = .systemBlue
                poly.lineWidth = 4.5
                map.addOverlay(poly)
                allCoords.append(contentsOf: coords)
                lastTrackCoord = coords.last
            } else if let pending = pendingPoints.last {
                let pt = pending.coordinate.onMap
                allCoords.append(pt)
                if let prev = lastTrackCoord {
                    var bridge = [prev, pt]
                    let poly = StyledPolyline(coordinates: &bridge, count: 2)
                    poly.color = UIColor.systemBlue.withAlphaComponent(0.6)
                    poly.isDashed = true
                    poly.lineWidth = 3.0
                    map.addOverlay(poly)
                }
                lastTrackCoord = pt
            }

            // Visually bridge small live GPS gap (<= 2.5 km) to user's current blue dot
            if let loc = currentLocation {
                let liveCoord = loc.coordinate.onMap
                allCoords.append(liveCoord)
                if let last = lastTrackCoord {
                    let d = CLLocation(latitude: last.latitude, longitude: last.longitude)
                        .distance(from: CLLocation(latitude: liveCoord.latitude, longitude: liveCoord.longitude))
                    if d > 30 && d < 2_500 {
                        var bridge = [last, liveCoord]
                        let poly = StyledPolyline(coordinates: &bridge, count: 2)
                        poly.color = UIColor.systemBlue.withAlphaComponent(0.55)
                        poly.isDashed = true
                        poly.lineWidth = 3.0
                        map.addOverlay(poly)
                    }
                }
            }

            for stay in stays {
                let ann = StayAnnotation(stay: stay)
                map.addAnnotation(ann)
                allCoords.append(ann.coordinate)
            }
        }

        // 苹果地图同款跟随模式：开启时使用 MKUserTrackingMode.follow 平滑跟随蓝点，手动拖动地图后自动解除
        if isFollowingUser.wrappedValue {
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

        // 仅在首次加载（或外部通过 .id 重置 Coordinator）时自动取景一次。
        // 此后无论 pendingPoints / currentLocation 如何刷新，都不再重置用户视角。
        guard !context.coordinator.hasFittedInitialRegion else { return }

        // 使用支持跨日界线且严格限幅的安全区域计算，防止跨洲轨迹触发 MKMapView Invalid Region 闪退
        if let region = MKCoordinateRegion.safeFitting(allCoords, paddingFactor: 1.55, minDelta: 0.008) {
            map.setRegion(region, animated: false)
            context.coordinator.hasFittedInitialRegion = true
        } else if let loc = currentLocation, CLLocationCoordinate2DIsValid(loc.coordinate.onMap) {
            let region = MKCoordinateRegion(center: loc.coordinate.onMap, latitudinalMeters: 2000, longitudinalMeters: 2000)
            map.setRegion(region, animated: false)
            context.coordinator.hasFittedInitialRegion = true
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: DayRouteMapView
        var lastSignature: String = ""
        /// 是否已经完成首次自动取景（只允许一次）
        var hasFittedInitialRegion = false
        var lastCenterUserToken: Int = 0
        /// 用户是否手动拖动/缩放过地图
        var userHasInteracted = false
        /// 休眠态下需要挂 Zzz 睡眠动画的当前停留点 ID
        var sleepingStayID: UUID?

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
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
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
        let config = MKStandardMapConfiguration(elevationStyle: .realistic, emphasisStyle: .muted)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.showsCompass = false
        map.showsScale = false
        map.isPitchEnabled = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let sig = "\(stays.count)|\(chunks.count)|\(showRoutes)"
        guard context.coordinator.lastSignature != sig else { return }
        context.coordinator.lastSignature = sig

        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)

        var coords: [CLLocationCoordinate2D] = []

        if showRoutes {
            for chunk in chunks {
                let pts = chunk.points.simplified(tolerance: 30)
                guard pts.count >= 2 else { continue }
                var line = pts.map { $0.coordinate.onMap }
                let poly = StyledPolyline(coordinates: &line, count: line.count)
                poly.color = chunk.mode.uiColor.withAlphaComponent(0.75)
                poly.isDashed = (chunk.mode == .flying)
                poly.lineWidth = 2.5
                map.addOverlay(poly)
                if let first = line.first { coords.append(first) }
                if let last = line.last { coords.append(last) }
            }
        } else {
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
        }

        if !coords.isEmpty {
            let lats = coords.map(\.latitude).sorted()
            let lons = coords.map(\.longitude).sorted()
            if let firstLat = lats.first, let lastLat = lats.last,
               let firstLon = lons.first, let lastLon = lons.last {
                let rawLonSpan = lastLon - firstLon
                if rawLonSpan > 150 {
                    let medLat = lats[lats.count / 2]
                    let medLon = lons[lons.count / 2]
                    let localCoords = coords.filter { abs($0.longitude - medLon) < 60 }
                    let localLats = localCoords.map(\.latitude)
                    let localLons = localCoords.map(\.longitude)
                    let minLat = localLats.min() ?? medLat - 15
                    let maxLat = localLats.max() ?? medLat + 15
                    let minLon = localLons.min() ?? medLon - 20
                    let maxLon = localLons.max() ?? medLon + 20
                    let region = MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
                        span: MKCoordinateSpan(
                            latitudeDelta: min(75, max(24, (maxLat - minLat) * 1.4)),
                            longitudeDelta: min(95, max(30, (maxLon - minLon) * 1.4))
                        )
                    )
                    map.setRegion(region, animated: false)
                } else {
                    let region = MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: (firstLat + lastLat) / 2, longitude: (firstLon + lastLon) / 2),
                        span: MKCoordinateSpan(
                            latitudeDelta: min(120, max(12, (lastLat - firstLat) * 1.4)),
                            longitudeDelta: min(175, max(16, rawLonSpan * 1.4))
                        )
                    )
                    map.setRegion(region, animated: false)
                }
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastSignature = ""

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
