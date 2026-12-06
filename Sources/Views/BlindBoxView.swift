import SwiftUI
import MapKit
import CoreLocation

/// A deep ink, for words set on the gold buttons and tags.
private let night = Color(red: 0.06, green: 0.07, blue: 0.13)
private let gold = LinearGradient(
    colors: [Color(red: 1, green: 0.88, blue: 0.55), Color(red: 1, green: 0.62, blue: 0.22)],
    startPoint: .top,
    endPoint: .bottom
)
/// The gold as one colour, for outlines and tints.
private let amber = Color(red: 1, green: 0.76, blue: 0.40)

// MARK: - iOS 16 Helper Shapes & Seeded RNG

private struct BlindBoxSeededRandom {
    private var state: UInt64
    init(_ seed: UInt64) { self.state = seed }
    mutating func unit() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(state >> 11) / Double(1 << 53)
    }
}

/// iOS 16 compatible replacement for UnevenRoundedRectangle.
private struct CustomCornerRect: InsettableShape {
    var topLeading: CGFloat
    var bottomLeading: CGFloat
    var bottomTrailing: CGFloat
    var topTrailing: CGFloat
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> CustomCornerRect {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let tl = max(0, topLeading - insetAmount)
        let tr = max(0, topTrailing - insetAmount)
        let bl = max(0, bottomLeading - insetAmount)
        let br = max(0, bottomTrailing - insetAmount)

        var p = Path()
        p.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        p.addArc(center: CGPoint(x: r.maxX - tr, y: r.minY + tr), radius: tr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        p.addArc(center: CGPoint(x: r.maxX - br, y: r.maxY - br), radius: br, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX + bl, y: r.maxY))
        p.addArc(center: CGPoint(x: r.minX + bl, y: r.maxY - bl), radius: bl, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        p.addArc(center: CGPoint(x: r.minX + tl, y: r.minY + tl), radius: tl, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

// MARK: - The Sky (1:1 Upstream)

private struct BlindBoxSky: View {
    var glow: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Star { let x, y, size, phase: Double }

    private static let stars: [Star] = {
        var seed: UInt64 = 2026
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        return (0..<90).map { _ in Star(x: next(), y: next() * 0.8, size: 0.6 + next() * 1.7, phase: next() * 2 * .pi) }
    }()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [.black, .black, Color(red: 0.04, green: 0.035, blue: 0.03)],
                startPoint: .top,
                endPoint: .bottom
            )
            TimelineView(.animation(minimumInterval: 1 / 15, paused: reduceMotion)) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                Canvas { context, size in
                    for star in Self.stars {
                        let twinkle = reduceMotion ? 0.6 : 0.35 + 0.65 * (0.5 + 0.5 * sin(time * 1.2 + star.phase))
                        let rect = CGRect(x: star.x * size.width, y: star.y * size.height, width: star.size, height: star.size)
                        context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.75 * twinkle)))
                    }
                }
            }
            GeometryReader { geo in
                Ellipse()
                    .fill(Color(red: 0.30, green: 0.52, blue: 1.0).opacity(0.07))
                    .frame(width: geo.size.width * 1.1, height: 300)
                    .blur(radius: 90)
                    .position(x: geo.size.width * 0.2, y: geo.size.height * 0.08)
                Ellipse()
                    .fill(Color(red: 1, green: 0.55, blue: 0.28).opacity(0.12 + glow * 0.28))
                    .frame(width: geo.size.width * 1.3, height: 340)
                    .blur(radius: 110)
                    .position(x: geo.size.width * 0.7, y: geo.size.height * 0.95)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.8), value: glow)
    }
}

// MARK: - Gold Confetti Burst (1:1 Upstream)

private struct RevealBurst: View {
    let start: Date
    private static let length = 1.6

    var body: some View {
        TimelineView(.animation(paused: Date().timeIntervalSince(start) > Self.length)) { timeline in
            let time = timeline.date.timeIntervalSince(start)
            Canvas { context, size in
                guard time < Self.length else { return }
                let center = CGPoint(x: size.width / 2, y: size.height * 0.32)
                let fade = max(0, 1 - time / Self.length)
                for index in 0..<34 {
                    let angle = Double(index) / 34 * 2 * .pi + Double(index % 3) * 0.17
                    let speed = 150 + Double((index * 37) % 120)
                    let distance = speed * time * (1 - time / 3.4)
                    let point = CGPoint(x: center.x + cos(angle) * distance, y: center.y + sin(angle) * distance + 60 * time * time)
                    let size = 2 + Double(index % 4) * 1.2
                    let rect = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
                    let colour = index % 5 == 0 ? Color.white : Color(red: 1, green: 0.82 - Double(index % 3) * 0.08, blue: 0.45)
                    context.fill(index % 2 == 0 ? Path(ellipseIn: rect) : Path(roundedRect: rect, cornerRadius: 1), with: .color(colour.opacity(fade)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Hold-to-Open Gesture with Rhythmic Escalating Haptics

private struct HoldToOpenModifier: ViewModifier {
    let disabled: Bool
    @Binding var progress: CGFloat
    let duration: Double
    let onComplete: () -> Void

    @State private var timer: Timer?
    @State private var startDate: Date?
    @State private var lastBeatIndex: Int = -1
    @State private var completedThisPress = false

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !disabled, !completedThisPress else { return }
                        if hypot(value.translation.width, value.translation.height) > 48 {
                            cancelHold()
                            return
                        }
                        if startDate == nil {
                            beginHold()
                        }
                    }
                    .onEnded { _ in
                        cancelHold()
                    }
            )
            .onDisappear {
                timer?.invalidate()
                timer = nil
            }
    }

    private func beginHold() {
        completedThisPress = false
        startDate = Date()
        lastBeatIndex = -1
        Haptics.light()

        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in
            guard let start = startDate else { return }
            let elapsed = Date().timeIntervalSince(start)
            let p = min(max(elapsed / duration, 0), 1)
            progress = CGFloat(p)

            // Rhythmic escalating haptics during the 1.2s hold (6 beats accelerating toward reveal)
            let beatThresholds: [Double] = [0.16, 0.34, 0.52, 0.68, 0.82, 0.93]
            for (idx, threshold) in beatThresholds.enumerated() where p >= threshold && idx > lastBeatIndex {
                lastBeatIndex = idx
                switch idx {
                case 0, 1: Haptics.soft(0.55)
                case 2, 3: Haptics.light()
                case 4: Haptics.medium()
                default: Haptics.heavy()
                }
            }

            if p >= 1.0 {
                completedThisPress = true
                timer?.invalidate()
                timer = nil
                startDate = nil
                onComplete()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func cancelHold() {
        timer?.invalidate()
        timer = nil
        startDate = nil
        lastBeatIndex = -1
        if !completedThisPress && progress > 0 {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                progress = 0
            }
        }
        completedThisPress = false
    }
}

private extension View {
    func holdToOpen(disabled: Bool, progress: Binding<CGFloat>, duration: Double, onComplete: @escaping () -> Void) -> some View {
        modifier(HoldToOpenModifier(disabled: disabled, progress: progress, duration: duration, onComplete: onComplete))
    }
}

// MARK: - Planner (iOS 16 MKLocalSearch + MKDirections)

private enum BlindBoxPlanner {
    @MainActor
    static func context(
        stays: [Stay],
        visited: Set<String>,
        fix: CLLocation?
    ) -> BlindBox.Context {
        var ctx = BlindBox.Context(visited: visited)
        ctx.wishes = MustSeeUserStore.shared.wishIDs
        ctx.recent = BlindBoxStore.shared.recent
        ctx.here = here(stays: stays, now: fix)
        if let here = ctx.here {
            ctx.farthest = stays.map { $0.location.distance(from: here) }.max() ?? 0
        }
        for doc in VisaStore.shared.visas where doc.kind != .passport && doc.remainingDays >= 30 {
            let codes: [String] = doc.isSchengen ? Array(VisaCatalog.schengenCodes) : [doc.countryCode]
            for code in codes {
                if let held = ctx.visas[code], held.until >= doc.expiryDate { continue }
                ctx.visas[code] = (doc.countryName, doc.expiryDate)
            }
        }
        return ctx
    }

    static func here(stays: [Stay], now fix: CLLocation?, at date: Date = Date()) -> CLLocation? {
        let recent = date.addingTimeInterval(-3 * 86_400)
        let latest = stays.first { !$0.isRecalled }
        if let latest, (latest.departure ?? date) > recent { return latest.location }
        if let fix, fix.timestamp > recent { return fix }
        if let photographed = stays.first, (photographed.departure ?? photographed.arrival) > recent { return photographed.location }
        return latest?.location ?? stays.first?.location ?? fix
    }

    @MainActor private static var searched: [String: (places: [BlindBox.Place], at: Date)] = [:]

    @MainActor
    static func nearby(around here: CLLocation, mood: BlindBox.Mood, stays: [Stay]) async -> [BlindBox.Place] {
        let key = String(format: "%.1f,%.1f,%@", here.coordinate.latitude, here.coordinate.longitude, mood.rawValue)
        if let kept = searched[key], kept.at.timeIntervalSinceNow > -3600 { return kept.places }

        let stayLocs = stays.map(\.location)
        let center = here.coordinate.onMap
        let origin = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let words = terms(for: mood)

        var searches: [(word: String, center: CLLocationCoordinate2D, metres: Double)] = []
        searches.append(("景点", center, 40_000))
        for word in words.prefix(2) { searches.append((word, center, 40_000)) }
        for word in words.prefix(4) { searches.append((word, center, 260_000)) }

        var items: [MKMapItem] = []
        var turnedAway = false
        for search in searches where !turnedAway {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = search.word
            request.resultTypes = .pointOfInterest
            request.region = MKCoordinateRegion(center: search.center, latitudinalMeters: search.metres, longitudinalMeters: search.metres)
            do {
                items += try await MKLocalSearch(request: request).start().mapItems
            } catch let error as MKError where error.code == .loadingThrottled {
                turnedAway = true
            } catch {}
        }

        var found: [BlindBox.Place] = []
        var names = Set<String>()
        for item in items {
            guard let location = item.placemark.location else { continue }
            let distance = location.distance(from: origin) / 1000
            guard let name = item.name, name.count >= 2, distance >= 3, distance <= BlindBox.Span.day.range.upperBound,
                  !isErrand(name, category: item.pointOfInterestCategory), names.insert(name).inserted else { continue }
            let coord = location.coordinate
            let id = String(format: "nearby-%.3f-%.3f", coord.latitude, coord.longitude)
            guard !found.contains(where: { $0.id == id }) else { continue }
            guard !stayLocs.contains(where: { $0.distance(from: location) < 1_500 }) else { continue }
            let regionText = item.placemark.locality ?? item.placemark.administrativeArea ?? ""
            found.append(BlindBox.Place(
                id: id,
                name: name,
                region: regionText,
                latitude: coord.latitude,
                longitude: coord.longitude,
                kind: kind(of: item.pointOfInterestCategory, query: mood)
            ))
        }
        if !found.isEmpty { searched[key] = (found, Date()) }
        return found
    }

    private static func terms(for mood: BlindBox.Mood) -> [String] {
        switch mood {
        case .quiet: return ["湖", "湿地公园", "海滩", "水库", "植物园", "温泉"]
        case .climb: return ["森林公园", "登山步道", "国家公园", "山风景区", "峡谷", "徒步"]
        case .history: return ["博物馆", "古迹", "古镇", "古村", "寺", "遗址"]
        case .city: return ["老街", "美术馆", "历史街区", "夜市", "动物园", "公园"]
        case .any: return ["风景区", "博物馆", "古镇", "森林公园", "湖", "步道"]
        }
    }

    private static func isErrand(_ name: String, category: MKPointOfInterestCategory?) -> Bool {
        let words = ["停车", "出口", "入口", "售票", "游客中心", "服务区", "公交", "地铁", "酒店", "宾馆", "民宿", "餐", "超市", "管理处", "检票", "公厕", "洗手间",
                     "Parking", "Entrance", "Exit", "Hotel", "Visitor Center"]
        if words.contains(where: { name.localizedCaseInsensitiveContains($0) }) { return true }
        guard let category else { return false }
        return [.hotel, .restaurant, .cafe, .store, .parking, .gasStation, .publicTransport, .airport, .bank, .atm, .hospital, .pharmacy, .school, .university].contains(category)
    }

    private static func kind(of category: MKPointOfInterestCategory?, query mood: BlindBox.Mood) -> MustSeePlace.Kind {
        switch category {
        case .beach: return .water
        case .nationalPark, .park, .campground: return mood == .climb ? .mountain : .wild
        case .museum, .library, .theater: return .heritage
        case .zoo, .aquarium, .amusementPark: return .city
        default:
            switch mood {
            case .quiet: return .water
            case .climb: return .mountain
            case .history: return .heritage
            case .city: return .city
            case .any: return .wild
            }
        }
    }

    static func drive(from here: CLLocation, to place: BlindBox.Place) async -> TimeInterval? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: here.coordinate.onMap))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: place.mapCoordinate))
        request.transportType = .automobile
        return try? await MKDirections(request: request).calculateETA().expectedTravelTime
    }
}

// MARK: - The Box (1:1 Upstream MysteryBox)

struct MysteryBox: View {
    /// 0 shut, 1 lid gone.
    var open: Double
    var glow: Double

    private static let kraft = Color(red: 0.80, green: 0.64, blue: 0.44)
    private static let kraftDark = Color(red: 0.60, green: 0.45, blue: 0.29)
    private static let string = Color(red: 0.95, green: 0.90, blue: 0.78)
    private static let light = Color(red: 1.0, green: 0.93, blue: 0.72)
    private static let postInk = Color(red: 0.62, green: 0.16, blue: 0.14)

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Color.orange.opacity(0.7), .clear], center: .center, startRadius: 4, endRadius: 150))
                .frame(width: 300, height: 300)
                .scaleEffect(0.6 + glow * 0.7)
                .opacity(0.25 + glow * 0.75)
                .offset(y: -20)
            base.offset(y: 32)
            // Light from inside, along the seam.
            Capsule()
                .fill(Self.light)
                .frame(width: 150, height: 7)
                .blur(radius: 7)
                .opacity(0.1 + glow * 0.9)
                .offset(y: -22)
            lid
                .rotationEffect(.degrees(open * -28), anchor: .leading)
                .offset(x: open * 40, y: -38 - open * 160)
                .opacity(1 - open)
            ForEach(0..<3, id: \.self) { index in
                Image(systemName: "sparkle")
                    .font(.system(size: [13, 9, 11][index], weight: .bold))
                    .foregroundStyle(gold)
                    .offset(x: [-98, 100, 88][index], y: [-52, -80, 30][index])
                    .opacity(0.3 + glow * 0.7)
                    .scaleEffect(0.8 + glow * 0.4)
            }
        }
        .frame(width: 200, height: 200)
        .accessibilityHidden(true)
    }

    private var base: some View {
        let shape = CustomCornerRect(topLeading: 4, bottomLeading: 10, bottomTrailing: 10, topTrailing: 4)
        return shape
            .fill(LinearGradient(colors: [Self.kraft, Self.kraftDark], startPoint: .top, endPoint: .bottom))
            .frame(width: 156, height: 112)
            .overlay { PaperFibres().opacity(0.55) }
            .overlay { LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.22)], startPoint: .leading, endPoint: .trailing) }
            .overlay(alignment: .top) { LinearGradient(colors: [.black.opacity(0.4), .clear], startPoint: .top, endPoint: .bottom).frame(height: 20) }
            .overlay(alignment: .bottomLeading) { postmark.offset(x: 12, y: -10) }
            .overlay { twine.frame(width: 3.5) }
            .overlay { twine.frame(height: 3.5).offset(y: 14) }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.black.opacity(0.18), lineWidth: 1) }
            .overlay(alignment: .topTrailing) { tag.offset(x: 4, y: 6) }
    }

    private var twine: some View {
        Rectangle().fill(Self.string)
            .overlay { Rectangle().fill(.black.opacity(0.12)).padding(.leading, 2).padding(.top, 2) }
            .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
    }

    private var postmark: some View {
        ZStack {
            Circle().strokeBorder(Self.postInk, lineWidth: 1.6)
            Circle().inset(by: 4).strokeBorder(Self.postInk, lineWidth: 0.7)
            Image(systemName: "airplane").font(.system(size: 13, weight: .bold)).foregroundStyle(Self.postInk).rotationEffect(.degrees(-45))
            ForEach(0..<3, id: \.self) { line in
                Capsule().fill(Self.postInk).frame(width: 30, height: 1.4).offset(x: 34, y: CGFloat(line - 1) * 6)
            }
        }
        .frame(width: 40, height: 40)
        .rotationEffect(.degrees(-14))
        .opacity(0.62)
        .blendMode(.multiply)
    }

    private var tag: some View {
        ZStack(alignment: .top) {
            Rectangle().fill(Self.string).frame(width: 1.4, height: 16).offset(y: -12)
            CustomCornerRect(topLeading: 9, bottomLeading: 3, bottomTrailing: 3, topTrailing: 9)
                .fill(Color(red: 0.98, green: 0.95, blue: 0.88))
                .frame(width: 30, height: 42)
                .overlay(alignment: .top) { Circle().fill(Self.kraftDark).frame(width: 5, height: 5).padding(.top, 5) }
                .overlay {
                    Text(verbatim: "?")
                        .font(.system(size: 20, weight: .bold, design: .serif))
                        .foregroundStyle(Color(red: 0.14, green: 0.13, blue: 0.20))
                        .offset(y: 5)
                }
                .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
        }
        .rotationEffect(.degrees(9), anchor: .top)
    }

    private var lid: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.87, green: 0.72, blue: 0.52), Color(red: 0.70, green: 0.54, blue: 0.36)], startPoint: .top, endPoint: .bottom))
                .frame(width: 176, height: 38)
                .overlay { PaperFibres().opacity(0.5) }
                .overlay { LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.2)], startPoint: .leading, endPoint: .trailing) }
                .overlay(alignment: .bottom) { AirmailStripes().frame(height: 6) }
                .overlay { twine.frame(width: 3.5) }
                .overlay(alignment: .top) { Capsule().fill(.white.opacity(0.4)).frame(height: 1.2).padding(.horizontal, 10).padding(.top, 2) }
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.black.opacity(0.18), lineWidth: 1) }
                .shadow(color: .black.opacity(0.4), radius: 5, y: 4)
            bow.offset(y: -22)
        }
    }

    private var bow: some View {
        ZStack {
            ForEach([-1.0, 1.0], id: \.self) { side in
                Capsule()
                    .fill(Self.string)
                    .frame(width: 2.6, height: 20)
                    .rotationEffect(.degrees(side * -34), anchor: .top)
                    .offset(x: side * 2, y: 10)
                Ellipse()
                    .strokeBorder(Self.string, lineWidth: 2.8)
                    .frame(width: 30, height: 17)
                    .rotationEffect(.degrees(side * -20))
                    .offset(x: side * 15, y: -3)
            }
            Circle().fill(Self.string).frame(width: 7, height: 7)
        }
        .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
    }
}

/// Backward-compatible alias used by WorldView's blind box entry card.
struct KraftParcelArt: View {
    var body: some View {
        MysteryBox(open: 0, glow: 0.2)
    }
}

private struct PaperFibres: View {
    var body: some View {
        Canvas { context, size in
            var random = BlindBoxSeededRandom(11)
            for _ in 0..<70 {
                let x = random.unit() * size.width, y = random.unit() * size.height
                let length = 3 + random.unit() * 9, slope = (random.unit() - 0.5) * 3
                var fibre = Path()
                fibre.move(to: CGPoint(x: x, y: y))
                fibre.addLine(to: CGPoint(x: x + length, y: y + slope))
                context.stroke(fibre, with: .color(random.unit() > 0.5 ? .white.opacity(0.22) : .black.opacity(0.16)), lineWidth: 0.6)
            }
        }
    }
}

private struct AirmailStripes: View {
    var body: some View {
        Canvas { context, size in
            let bar: CGFloat = 9
            var x: CGFloat = -size.height
            var index = 0
            while x < size.width {
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                path.addLine(to: CGPoint(x: x + size.height + bar, y: 0))
                path.addLine(to: CGPoint(x: x + bar, y: size.height))
                path.closeSubpath()
                if index % 2 == 0 {
                    context.fill(path, with: .color(index % 4 == 0 ? Color(red: 0.75, green: 0.20, blue: 0.18) : Color(red: 0.16, green: 0.27, blue: 0.55)))
                } else {
                    context.fill(path, with: .color(Color(red: 0.97, green: 0.94, blue: 0.87)))
                }
                x += bar
                index += 1
            }
        }
    }
}

// MARK: - The Ticket (1:1 Upstream BoardingPass)

private struct BoardingPassShape: Shape {
    let tear: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: 22, style: .continuous)
        let radius: CGFloat = 10
        path.addEllipse(in: CGRect(x: rect.minX - radius, y: tear - radius, width: radius * 2, height: radius * 2))
        path.addEllipse(in: CGRect(x: rect.maxX - radius, y: tear - radius, width: radius * 2, height: radius * 2))
        return path
    }
}

/// iOS 16 static hybrid map preview for nearby Apple Maps places without bundled cover photo.
private struct NearbySatellitePreview: UIViewRepresentable {
    let coordinate: CLLocationCoordinate2D

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.mapType = .hybrid
        map.pointOfInterestFilter = .excludingAll
        map.isUserInteractionEnabled = false
        map.showsCompass = false
        map.showsScale = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 4500, longitudinalMeters: 4500)
        map.setRegion(region, animated: false)
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: ()) {
        map.delegate = nil
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
    }
}

private struct BlindBoxBoardingPassCard: View {
    let draw: BlindBox.Draw
    var from: String?
    var arrived: Date?
    var stamped = true
    @State private var cover: UIImage?

    private let paper = Color(red: 0.98, green: 0.96, blue: 0.91)
    private let ink = Color(red: 0.14, green: 0.13, blue: 0.20)
    private let imageHeight: CGFloat = 150
    private let routeHeight: CGFloat = 112

    private var place: BlindBox.Place { draw.place }
    private var story: MustSeeStory? { place.mustSeeID.flatMap(MustSee.story) }

    var body: some View {
        VStack(spacing: 0) {
            picture.frame(height: imageHeight).clipped()
            route.frame(height: routeHeight)
            details
        }
        .foregroundStyle(ink)
        .background(paper)
        .clipShape(BoardingPassShape(tear: imageHeight + routeHeight), style: FillStyle(eoFill: true))
        .overlay(alignment: .topTrailing) {
            if let arrived, stamped {
                BlindBoxPostmark(date: arrived)
                    .rotationEffect(.degrees(-14))
                    .padding(.top, imageHeight - 50)
                    .padding(.trailing, 16)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
        .task(id: place.id) {
            if let id = place.mustSeeID {
                let image = await MustSeePhotos.cover(id)
                withAnimation(.easeOut(duration: 0.4)) { cover = image }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var picture: some View {
        ZStack(alignment: .topLeading) {
            if let cover {
                GeometryReader { geo in
                    Image(uiImage: cover)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            } else if place.mustSeeID == nil {
                NearbySatellitePreview(coordinate: place.mapCoordinate)
                    .allowsHitTesting(false)
            } else {
                LinearGradient(
                    colors: [Color(red: 0.10, green: 0.14, blue: 0.30), Color(red: 0.22, green: 0.27, blue: 0.46)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .center)
            HStack {
                Text(verbatim: "WAYTRACE").font(.caption2.weight(.heavy)).tracking(3)
                Spacer()
                Label(draw.span.title, systemImage: draw.span.symbol).font(.caption2.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(14)
        }
    }

    private var route: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let from, !from.isEmpty {
                Text("从\(from)出发").font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.55))
            } else {
                Text("下一站").font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.55))
            }
            Text(verbatim: place.localizedName)
                .font(.system(size: 28, weight: .bold, design: .serif))
                .lineLimit(2)
                .minimumScaleFactor(0.6)
            if !place.localizedRegion.isEmpty {
                Text(verbatim: place.localizedRegion).font(.subheadline).foregroundStyle(ink.opacity(0.6))
            }
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            Line().stroke(ink.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [5, 5])).frame(height: 1)
            HStack(alignment: .top, spacing: 16) {
                if let distance = draw.distance {
                    field("距离", value: "约 \(BlindBox.formatDistance(distance))")
                }
                if let season = story?.localizedSeason {
                    field("最好的时候", value: season)
                }
            }
            Text(verbatim: draw.reason.text(for: place))
                .font(.system(.body, design: .serif).weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 18)
    }

    private func field(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(ink.opacity(0.5))
            Text(verbatim: value).font(.footnote.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: rect.minX, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }
}

private struct BlindBoxPostmark: View {
    let date: Date
    private let red = Color(red: 0.76, green: 0.13, blue: 0.13)

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "dd MMM yyyy"
        return f
    }()

    var body: some View {
        VStack(spacing: 1) {
            Text("已到达").font(.system(size: 14, weight: .heavy))
            Text(verbatim: "ARRIVED").font(.system(size: 8, weight: .heavy)).tracking(1.5)
            Text(verbatim: Self.fmt.string(from: date).uppercased())
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(red)
        .frame(width: 90, height: 90)
        .background(Circle().fill(Color(red: 0.98, green: 0.96, blue: 0.91).opacity(0.85)))
        .overlay(Circle().strokeBorder(red, lineWidth: 2.5))
        .overlay(Circle().strokeBorder(red.opacity(0.7), lineWidth: 1).padding(5))
    }
}

// MARK: - Plan Cards (可以这样走 / 怎么去 + 到了可以这样玩 + 这一趟的小任务)

private struct BlindBoxPlanView: View {
    let draw: BlindBox.Draw
    let here: CLLocation?
    @State private var driveTime: TimeInterval?

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE"
        return f
    }()

    var body: some View {
        VStack(spacing: 12) {
            card {
                if draw.span == .day { dayOut } else { daysAway }
            }
            card { playIdeas }
            mission
        }
        .foregroundStyle(.white)
        .task(id: draw.id) {
            if draw.span == .day, let here {
                driveTime = await BlindBoxPlanner.drive(from: here, to: draw.place)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14, content: content)
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
    }

    private func heading(_ title: String, _ symbol: String) -> some View {
        Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(gold) }
            .font(.subheadline.weight(.bold))
    }

    private var playIdeas: some View {
        let ideas = BlindBoxIdeas.ideas(for: draw.place)
        return VStack(alignment: .leading, spacing: 12) {
            heading("到了可以这样玩", "sparkles")
            ForEach(ideas.tips, id: \.self) { tip in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: draw.place.placeKind.symbol)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(amber)
                        .frame(width: 28, height: 28)
                        .background(amber.opacity(0.14), in: Circle())
                    Text(verbatim: tip)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
        }
    }

    private var mission: some View {
        let ideas = BlindBoxIdeas.ideas(for: draw.place)
        let title = draw.span == .day ? "今天的小任务" : "这一趟的小任务"
        return HStack(alignment: .top, spacing: 14) {
            Image(systemName: "flag.fill")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(night)
                .frame(width: 36, height: 36)
                .background(gold, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption.weight(.bold)).foregroundStyle(amber)
                Text(verbatim: ideas.mission)
                    .font(.system(.body, design: .serif).weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .background(amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(amber.opacity(0.55), style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])))
    }

    private var dayOut: some View {
        let day = BlindBox.dayOut()
        let minutes = BlindBox.departure(early: 0, night: 0)
        let time = String(format: "%d:%02d", minutes / 60, minutes % 60)
        let date = Self.dayFmt.string(from: day)
        let calendar = Calendar.current
        let now = calendar.component(.hour, from: Date()) * 60 + calendar.component(.minute, from: Date())
        let underway = calendar.isDateInToday(day) && now >= minutes
        return VStack(alignment: .leading, spacing: 14) {
            heading("怎么去", "map.fill")
            if underway {
                row("clock.fill", "现在出发就正好", detail: "今天还长，天黑前能回来")
            } else {
                row("clock.fill", "\(date) \(time) 出发", detail: "不赶，吃完早饭再走")
            }
            if let drive = driveTime {
                row("car.fill", "开车约 \(BlindBox.formatDuration(drive))",
                    detail: drive < 3 * 3600 ? "当天能回来" : "有点远，住一晚也不错")
            }
        }
    }

    private var daysAway: some View {
        let places = [draw.place] + draw.stops.compactMap(BlindBox.mustSee(id:)).map(BlindBox.Place.init)
        let ranges = BlindBox.itinerary(days: draw.span.days, places: places.count)
        let stops = Array(zip(places, ranges))
        return VStack(alignment: .leading, spacing: 14) {
            heading("可以这样走", "point.topleft.down.curvedto.point.bottomright.up.fill")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(stops.enumerated()), id: \.element.0.id) { index, stop in
                    let (place, range) = stop
                    let last = index == stops.count - 1
                    HStack(alignment: .top, spacing: 14) {
                        VStack(spacing: 0) {
                            Circle()
                                .fill(index == 0 ? AnyShapeStyle(gold) : AnyShapeStyle(night))
                                .overlay(Circle().strokeBorder(amber, lineWidth: 2))
                                .frame(width: 14, height: 14)
                                .padding(.top, 3)
                            if !last {
                                Rectangle().fill(amber.opacity(0.35)).frame(width: 2).frame(maxHeight: .infinity)
                            }
                        }
                        .frame(width: 14)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: label(range))
                                .font(.caption2.weight(.heavy))
                                .foregroundStyle(amber)
                            Text(verbatim: place.localizedName).font(.body.weight(.semibold))
                            if let season = place.mustSeeID.flatMap(MustSee.story)?.localizedSeason {
                                Text(verbatim: season).font(.caption).foregroundStyle(.white.opacity(0.6))
                            }
                        }
                        .padding(.bottom, last ? 0 : 18)
                        Spacer(minLength: 0)
                    }
                }
            }
            Text("只是个建议。到了那里，想多待就多待。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
        }
    }

    private func label(_ range: ClosedRange<Int>) -> String {
        range.count == 1 ? "第 \(range.lowerBound) 天" : "第 \(range.lowerBound)–\(range.upperBound) 天"
    }

    private func row(_ symbol: String, _ title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(amber)
                .frame(width: 28, height: 28)
                .background(amber.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.subheadline.weight(.semibold))
                Text(verbatim: detail).font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            .padding(.top, 2)
        }
    }
}

// MARK: - Ticket Row Thumbnail (Real Bundled Cover Photo)

private struct BlindBoxTicketThumb: View {
    let place: MustSeePlace
    let lit: Bool
    @State private var thumb: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(lit ? AnyShapeStyle(gold) : AnyShapeStyle(Color.white.opacity(0.1)))
            if let thumb {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: place.kind.symbol)
                    .foregroundStyle(lit ? AnyShapeStyle(night) : AnyShapeStyle(gold))
            }
        }
        .frame(width: 54, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(lit ? amber : .clear, lineWidth: 1.5)
        )
        .task(id: place.id) {
            thumb = await MustSeePhotos.thumb(place.id)
        }
    }
}

// MARK: - Main Screen (1:1 Upstream BlindBoxView)

struct BlindBoxView: View {
    private enum Phase: Equatable { case choosing, opening, revealed(BlindBox.Draw), kept(BlindBox.Draw) }

    @EnvironmentObject private var dataStore: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @ObservedObject private var store = BlindBoxStore.shared
    @ObservedObject private var mustSeeUserStore = MustSeeUserStore.shared

    @State private var phase = Phase.choosing
    @State private var span = BlindBox.Span.weekend
    @AppStorage("wt16.blindBox.mood") private var moodRaw = BlindBox.Mood.any.rawValue
    @State private var moment = BlindBoxMoment(line: "", span: .weekend)
    @State private var holdProgress: CGFloat = 0
    @State private var holdStart: Date?
    @State private var lidOpen = 0.0
    @State private var flipped = false
    @State private var nothing: String?
    @State private var viewing: BlindBox.Ticket?
    @State private var here: CLLocation?
    @State private var burst: Date?
    @State private var floating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let holdDuration = 1.2
    private var mood: BlindBox.Mood { BlindBox.Mood(rawValue: moodRaw) ?? .any }

    private var startCity: String? {
        dataStore.stays.first(where: { !$0.isRecalled && ($0.city?.isEmpty == false) })?.city
            ?? dataStore.stays.first(where: { $0.city?.isEmpty == false })?.city
    }

    private static let headerDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE"
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                switch phase {
                case .choosing, .opening: chooser
                case let .revealed(draw): revealed(draw)
                case let .kept(draw): kept(draw)
                }
                if phase == .choosing, !store.tickets.isEmpty { ticketList }
            }
            .padding(.horizontal)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background { BlindBoxSky(glow: phase == .opening ? 1 : Double(holdProgress)) }
        .navigationTitle("旅行盲盒")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .environment(\.colorScheme, .dark)
        .onAppear(perform: setUp)
        .sheet(item: $viewing) { ticket in
            TicketSheet(ticket: ticket, here: here)
                .environmentObject(dataStore)
                .environmentObject(engine)
        }
    }

    private func setUp() {
        let now = Date()
        moment = BlindBoxMoment.at(now, holiday: Holiday.next(after: now))
        if phase == .choosing { span = moment.span }
        here = BlindBoxPlanner.here(stays: dataStore.stays, now: engine.currentLocation)
        store.settle(stays: dataStore.stays)
        if let open = store.open, phase == .choosing {
            flipped = true
            lidOpen = 1
            phase = .revealed(open)
        }
    }

    // MARK: Choosing

    private var chooser: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text(verbatim: Self.headerDateFmt.string(from: Date()))
                    .font(.caption.weight(.bold))
                    .tracking(1.5)
                    .foregroundStyle(amber)
                Text(verbatim: moment.line)
                    .font(.system(.title2, design: .serif).weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            .frame(maxWidth: .infinity)

            box

            VStack(alignment: .leading, spacing: 16) {
                spanPicker
                Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
                moodPicker
            }
            .padding(16)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
    }

    private func choice<S: InsettableShape>(_ selected: Bool, in shape: S) -> some View {
        shape.fill(selected ? Color.white.opacity(0.17) : Color.white.opacity(0.001))
            .overlay(shape.strokeBorder(.white.opacity(selected ? 0.16 : 0), lineWidth: 1))
            .shadow(color: .black.opacity(selected ? 0.25 : 0), radius: 4, y: 2)
    }

    private var spanPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                section("你有多少时间")
                Spacer()
                Text(verbatim: span.detail)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.6))
                    .id(span)
                    .transition(.opacity)
            }
            HStack(spacing: 2) {
                ForEach(BlindBox.Span.allCases) { option in
                    let selected = option == span
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            span = option
                            nothing = nil
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: option.symbol)
                                .font(.title3)
                                .foregroundStyle(selected ? AnyShapeStyle(gold) : AnyShapeStyle(Color.white.opacity(0.55)))
                                .frame(height: 24)
                            Text(verbatim: option.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white.opacity(selected ? 1 : 0.8))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .padding(.horizontal, 4)
                        .background { choice(selected, in: RoundedRectangle(cornerRadius: 15, style: .continuous)) }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .padding(4)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        }
    }

    private var moodPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            section("想要什么感觉")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(BlindBox.Mood.allCases) { option in
                        let selected = option == mood
                        Button {
                            Haptics.selection()
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                moodRaw = option.rawValue
                                nothing = nil
                            }
                        } label: {
                            Label {
                                Text(verbatim: option.title).foregroundStyle(.white)
                            } icon: {
                                Image(systemName: option.symbol)
                                    .foregroundStyle(selected ? AnyShapeStyle(gold) : AnyShapeStyle(Color.white.opacity(0.55)))
                            }
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(selected ? 0.17 : 0.07), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(selected ? 0.16 : 0), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, -16)
        }
    }

    private var box: some View {
        let canOpen = store.remainingToday > 0
        return VStack(spacing: 14) {
            ZStack {
                Circle().strokeBorder(.white.opacity(0.07), lineWidth: 1).frame(width: 262, height: 262)
                Circle().strokeBorder(.white.opacity(0.04), lineWidth: 1).frame(width: 310, height: 310)
                Circle()
                    .trim(from: 0, to: holdProgress)
                    .stroke(gold, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 259, height: 259)
                    .shadow(color: .orange.opacity(0.7), radius: 6)
                    .opacity(phase == .choosing ? 1 : 0)
                Ellipse()
                    .fill(.black.opacity(0.5))
                    .frame(width: floating ? 150 : 176, height: 18)
                    .blur(radius: 8)
                    .offset(y: 112)
                TimelineView(.animation(paused: holdStart == nil && phase != .opening)) { timeline in
                    let amount = shake(at: timeline.date)
                    MysteryBox(open: lidOpen, glow: phase == .opening ? 1 : max(amount, 0.25))
                        .rotationEffect(.degrees(reduceMotion ? 0 : sin(timeline.date.timeIntervalSinceReferenceDate * 48) * amount * 5))
                        .scaleEffect(1.22 + amount * 0.07)
                }
                .offset(y: floating && holdStart == nil && phase == .choosing ? -8 : 0)
            }
            .frame(height: 272)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) { floating = true } // audit-ignore: 独立盲盒卡片悬浮动画
            }
            .contentShape(Rectangle())
            .holdToOpen(disabled: !canOpen || phase != .choosing, progress: $holdProgress, duration: Self.holdDuration) { open() }
            .onChange(of: holdProgress) { newVal in
                holdStart = newVal > 0 ? (holdStart ?? Date()) : nil
            }
            .accessibilityElement()
            .accessibilityLabel("盲盒")
            .accessibilityHint("长按拆开")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if canOpen, phase == .choosing { open() } }

            if let nothing {
                Text(nothing)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else if phase == .opening {
                Text("正在替你想…").font(.subheadline).foregroundStyle(.white.opacity(0.7))
            } else if canOpen {
                VStack(spacing: 10) {
                    Label("长按拆开", systemImage: "hand.tap.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                    HStack(spacing: 6) {
                        ForEach(0..<BlindBoxStore.dailyLimit, id: \.self) { index in
                            Capsule()
                                .fill(index < store.remainingToday ? AnyShapeStyle(gold) : AnyShapeStyle(Color.white.opacity(0.15)))
                                .frame(width: 16, height: 4)
                        }
                        Text("今天还能拆 \(store.remainingToday) 次")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .monospacedDigit()
                            .padding(.leading, 4)
                    }
                }
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "moon.stars.fill").font(.title3).foregroundStyle(gold)
                    Text("今天的盒子拆完了，明天再来").font(.subheadline).foregroundStyle(.white.opacity(0.75))
                }
            }
        }
    }

    private func shake(at date: Date) -> Double {
        guard let holdStart else { return 0 }
        return min(max(date.timeIntervalSince(holdStart) / Self.holdDuration, 0), 1)
    }

    private func open() {
        guard phase == .choosing, store.remainingToday > 0 else { return }
        nothing = nil
        phase = .opening
        holdStart = nil
        Haptics.heavy()
        withAnimation(.spring(response: 0.55, dampingFraction: 0.72)) { lidOpen = 1 }

        let staysSnapshot = dataStore.stays
        let manual = mustSeeUserStore.manualVisits
        let excluded = mustSeeUserStore.excludedAutoIDs
        let fix = engine.currentLocation

        Task { @MainActor in
            let visitedIDs = await Task.detached(priority: .userInitiated) {
                let cn = MustSee.visitedMap(places: MustSee.china, stays: staysSnapshot, manual: manual, excluded: excluded)
                let wd = MustSee.visitedMap(places: MustSee.world, stays: staysSnapshot, manual: manual, excluded: excluded)
                return Set(cn.keys).union(wd.keys)
            }.value

            let context = BlindBoxPlanner.context(stays: staysSnapshot, visited: visitedIDs, fix: fix)
            here = context.here

            guard let draw = await bestDraw(context, stays: staysSnapshot) else {
                withAnimation(.easeInOut(duration: 0.3)) {
                    lidOpen = 0
                    holdProgress = 0
                    phase = .choosing
                    nothing = context.here == nil && span != .long && span != .holiday
                        ? "还不知道你在哪儿。带着手机出门走走，盲盒就知道该往哪儿找了。"
                        : span == .day ? "这附近一天能到的地方，暂时没找到。换个长一点的时间试试。"
                        : span == .weekend ? "一个周末能到的地方，暂时没找到。换个长一点的时间试试。"
                        : "两百处地方，你都走到了。接下来的路，你自己定。"
                }
                return
            }

            try? await Task.sleep(nanoseconds: 500_000_000)
            store.record(draw)
            flipped = false
            withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) {
                holdProgress = 0
                phase = .revealed(draw)
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            Haptics.success()
            if !reduceMotion { burst = Date() }
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.75, dampingFraction: 0.78)) {
                flipped = true
            }
        }
    }

    private func bestDraw(_ context: BlindBox.Context, stays: [Stay]) async -> BlindBox.Draw? {
        var generator = SystemRandomNumberGenerator()
        guard span == .day else {
            return BlindBox.draw(span: span, mood: mood, context: context, using: &generator)
        }
        guard let here = context.here else { return nil }
        var nearby = await BlindBoxPlanner.nearby(around: here, mood: mood, stays: stays)
        if nearby.isEmpty, mood != .any {
            nearby = await BlindBoxPlanner.nearby(around: here, mood: .any, stays: stays)
        }
        for _ in 0..<3 {
            guard let draw = BlindBox.draw(span: .day, mood: mood, context: context, nearby: nearby, using: &generator) else { return nil }
            guard let drive = await BlindBoxPlanner.drive(from: here, to: draw.place), drive > 3 * 3600 else { return draw }
            nearby.removeAll { $0.id == draw.id }
        }
        return BlindBox.draw(span: .day, mood: mood, context: context, nearby: nearby, using: &generator)
    }

    // MARK: Revealed

    private func revealed(_ draw: BlindBox.Draw) -> some View {
        VStack(spacing: 18) {
            sealable(draw)
            if flipped {
                Group {
                    BlindBoxPlanView(draw: draw, here: here)
                    decision(draw)
                    footnote(draw)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(.top, 8)
    }

    /// The back of the ticket, then the front, turning over like a card (1:1 Upstream).
    private func sealable(_ draw: BlindBox.Draw) -> some View {
        ZStack {
            BlindBoxBoardingPassCard(draw: draw, from: startCity)
                .opacity(flipped ? 1 : 0)
                .rotation3DEffect(.degrees(flipped ? 0 : -180), axis: (0, 1, 0), perspective: 0.5)
            sealed
                .opacity(flipped ? 0 : 1)
                .rotation3DEffect(.degrees(flipped ? 180 : 0), axis: (0, 1, 0), perspective: 0.5)
        }
        .overlay {
            if let burst { RevealBurst(start: burst).padding(-60) }
        }
    }

    /// The back of the ticket: same notches, a starry envelope, nothing given away (1:1 Upstream).
    private var sealed: some View {
        LinearGradient(
            colors: [Color(red: 0.16, green: 0.20, blue: 0.40), Color(red: 0.07, green: 0.08, blue: 0.18)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .frame(height: 400)
        .overlay {
            VStack(spacing: 14) {
                Image(systemName: "sparkle").font(.system(size: 54, weight: .bold)).foregroundStyle(gold)
                Text(verbatim: "WAYTRACE").font(.caption.weight(.heavy)).tracking(5).foregroundStyle(.white.opacity(0.7))
                Text(verbatim: "BOARDING PASS").font(.caption2.weight(.semibold)).tracking(3).foregroundStyle(.white.opacity(0.4))
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.18)).frame(height: 1).padding(.horizontal, 18).padding(.bottom, 138)
        }
        .clipShape(BoardingPassShape(tear: 262), style: FillStyle(eoFill: true))
    }

    private func decision(_ draw: BlindBox.Draw) -> some View {
        let left = store.remainingToday
        return VStack(spacing: 10) {
            Button {
                if store.keep() != nil {
                    Haptics.success()
                    withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) { phase = .kept(draw) }
                }
            } label: {
                Text("收下这张登机牌")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(gold, in: Capsule())
            }
            .buttonStyle(PressableStyle())

            HStack(spacing: 10) {
                if let must = draw.place.mustSee {
                    NavigationLink {
                        MustSeePlaceView(place: must, visitedDate: nil, userLocation: here)
                    } label: {
                        secondary("看看这里", "info.circle")
                    }
                } else {
                    Button { BlindBoxView.directions(to: draw.place) } label: {
                        secondary("导航过去", "arrow.triangle.turn.up.right.diamond")
                    }
                }
                Button {
                    Haptics.selection()
                    store.putBack()
                    lidOpen = 0
                    holdProgress = 0
                    burst = nil
                    withAnimation(.easeInOut(duration: 0.3)) { phase = .choosing }
                } label: {
                    if left > 0 {
                        secondary("再抽一次（还有 \(left) 次）", "arrow.clockwise")
                    } else {
                        secondary("放回去", "arrow.uturn.backward")
                    }
                }
            }
            .buttonStyle(PressableStyle())
        }
    }

    private func secondary(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Color.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 1))
    }

    private func crossesBorder(_ draw: BlindBox.Draw) -> Bool {
        let there = BlindBox.countries(of: draw.place)
        guard !there.isEmpty else { return false }
        guard let home = dataStore.stays.first(where: { !$0.isRecalled && $0.countryCode != nil })?.countryCode else { return true }
        return !there.contains(home)
    }

    private func footnote(_ draw: BlindBox.Draw) -> some View {
        VStack(spacing: 6) {
            if let id = draw.place.mustSeeID, let credit = MustSeePhotos.credit(id) {
                Link(destination: credit.page) {
                    Text("封面照片：\(credit.artist)，\(credit.license)，来自 Wikimedia Commons")
                }
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.4))
            }
            if crossesBorder(draw) {
                Text("出发前，请查看当地的入境要求、天气和安全提示。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.4))
            } else {
                Text("出发前，看一眼当地的天气和开放时间。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.4))
            }
        }
        .multilineTextAlignment(.center)
    }

    static func directions(to place: BlindBox.Place) {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: place.mapCoordinate))
        item.name = place.localizedName
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDefault])
    }

    // MARK: Kept

    private func kept(_ draw: BlindBox.Draw) -> some View {
        VStack(spacing: 20) {
            BlindBoxBoardingPassCard(draw: draw, from: startCity)
                .scaleEffect(0.86)
                .padding(.vertical, -24)
            VStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(gold)
                Text("收好了").font(.system(.title2, design: .serif).weight(.bold)).foregroundStyle(.white)
                Text("它不会过期，也不会催你。\n等你真的走到那里，漫迹会认出来。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                if draw.place.mustSee != nil {
                    Label("也放进了此生必去的“想去”", systemImage: "heart.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(amber)
                        .padding(.top, 4)
                }
            }
            HStack(spacing: 10) {
                Button { BlindBoxView.directions(to: draw.place) } label: { secondary("导航过去", "arrow.triangle.turn.up.right.diamond") }
                Button {
                    Haptics.selection()
                    lidOpen = 0
                    holdProgress = 0
                    burst = nil
                    withAnimation(.easeInOut(duration: 0.3)) { phase = .choosing }
                } label: { secondary("好", "checkmark") }
            }
            .buttonStyle(PressableStyle())
        }
        .padding(.top, 8)
    }

    // MARK: Kept Tickets

    private var ticketList: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("你的登机牌").font(.system(.title3, design: .serif).weight(.bold)).foregroundStyle(.white)
            if !store.waiting.isEmpty { ticketsSection(store.waiting, title: "在等你") }
            if !store.arrived.isEmpty { ticketsSection(store.arrived, title: "已经到了") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
    }

    private func ticketsSection(_ list: [BlindBox.Ticket], title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                section(title)
                Text(verbatim: "\(list.count)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }
            VStack(spacing: 0) {
                ForEach(list) { ticket in
                    Button {
                        Haptics.selection()
                        viewing = ticket
                    } label: {
                        ticketRow(ticket)
                    }
                    .buttonStyle(.plain)
                    if ticket.id != list.last?.id {
                        Divider().overlay(Color.white.opacity(0.06)).padding(.leading, 82)
                    }
                }
            }
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
        }
    }

    private func ticketRow(_ ticket: BlindBox.Ticket) -> some View {
        let place = ticket.draw.place
        return HStack(spacing: 14) {
            if let must = place.mustSee {
                BlindBoxTicketThumb(place: must, lit: ticket.arrived != nil)
            } else {
                Image(systemName: place.placeKind.symbol)
                    .foregroundStyle(gold)
                    .frame(width: 54, height: 54)
                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: place.localizedName).font(.body.weight(.semibold)).foregroundStyle(.white)
                Label(ticket.draw.span.title, systemImage: ticket.draw.span.symbol)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.5))
                Text(verbatim: status(ticket))
                    .font(.caption)
                    .foregroundStyle(ticket.arrived != nil ? AnyShapeStyle(gold) : AnyShapeStyle(Color.white.opacity(0.65)))
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.35))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func status(_ ticket: BlindBox.Ticket) -> String {
        if let arrived = ticket.arrived {
            let days = BlindBoxDays.between(ticket.kept, arrived)
            return days == 0 ? "当天就到了" : "\(days) 天后，你到了这里"
        }
        let days = BlindBoxDays.between(ticket.kept, Date())
        return days == 0 ? "今天收下的" : "还在等你 · 收下 \(days) 天了"
    }
}

private enum BlindBoxDays {
    static func between(_ start: Date, _ end: Date) -> Int {
        let calendar = Calendar.current
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end)).day ?? 0
    }
}

// MARK: - Ticket Detail Sheet (1:1 Upstream)

private struct TicketSheet: View {
    let ticket: BlindBox.Ticket
    let here: CLLocation?
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    private var place: BlindBox.Place { ticket.draw.place }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    BlindBoxBoardingPassCard(draw: ticket.draw, arrived: ticket.arrived)
                    if ticket.arrived == nil {
                        Button { BlindBoxView.directions(to: place) } label: {
                            Label("导航过去", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                                .font(.headline)
                                .foregroundStyle(night)
                                .frame(maxWidth: .infinity)
                                .frame(height: 54)
                                .background(gold, in: Capsule())
                        }
                        .buttonStyle(PressableStyle())
                    }
                    HStack(spacing: 10) {
                        if let must = place.mustSee {
                            NavigationLink {
                                MustSeePlaceView(place: must, visitedDate: ticket.arrived, userLocation: here)
                            } label: {
                                action("看看这里", "info.circle")
                            }
                        } else if ticket.arrived != nil {
                            Button { BlindBoxView.directions(to: place) } label: { action("在地图里看看", "map") }
                        }
                        if ticket.arrived == nil {
                            Button { confirming = true } label: { action("撕掉这张", "scissors") }
                        }
                    }
                    .buttonStyle(PressableStyle())
                    if ticket.arrived == nil { BlindBoxPlanView(draw: ticket.draw, here: here) }
                }
                .padding()
            }
            .background { BlindBoxSky(glow: 0.2) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .confirmationDialog("撕掉这张登机牌？", isPresented: $confirming, titleVisibility: .visible) {
                Button("撕掉", role: .destructive) {
                    Haptics.medium()
                    BlindBoxStore.shared.remove(ticket)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("没关系，想去的心情可以变。")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func action(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Color.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 1))
    }
}
