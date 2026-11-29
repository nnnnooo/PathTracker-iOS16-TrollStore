import SwiftUI

enum StayMood: String, CaseIterable, Identifiable, Codable, Sendable {
    case party
    case ecstatic
    case happy
    case neutral
    case sad
    case frustrated
    case angry

    var id: String { rawValue }

    var title: String {
        switch self {
        case .party: return "超开心"
        case .ecstatic: return "大笑"
        case .happy: return "愉快"
        case .neutral: return "平淡"
        case .sad: return "难过"
        case .frustrated: return "崩溃"
        case .angry: return "生气"
        }
    }

    /// 标准系统 Emoji，用于导出日历备注、分享文案等纯文本场景
    var emoji: String {
        switch self {
        case .party: return "🥳"
        case .ecstatic: return "😆"
        case .happy: return "😄"
        case .neutral: return "😐"
        case .sad: return "😢"
        case .frustrated: return "😫"
        case .angry: return "😡"
        }
    }
}

/// Pure SwiftUI 3D-gradient vector animated mood emoji driven by `TimelineView`
/// (zero `.repeatForever` transactions so it never leaks into iOS 16 NavigationStack/Sheet toolbars).
struct AnimatedMoodEmoji: View {
    let mood: StayMood
    var size: CGFloat = 34
    var isAnimated: Bool = true

    private var sphereColors: [Color] {
        switch mood {
        case .angry:
            return [
                Color(red: 1.0, green: 0.42, blue: 0.34),
                Color(red: 0.94, green: 0.19, blue: 0.22),
                Color(red: 0.72, green: 0.08, blue: 0.14)
            ]
        default:
            return [
                Color(red: 1.0, green: 0.90, blue: 0.36),
                Color(red: 1.0, green: 0.72, blue: 0.22),
                Color(red: 0.96, green: 0.48, blue: 0.36)
            ]
        }
    }

    private var angularSpeed: Double {
        switch mood {
        case .angry, .frustrated: return 14.0
        case .ecstatic, .party: return 5.2
        case .sad: return 3.0
        default: return 3.6
        }
    }

    var body: some View {
        if isAnimated {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let wave = (sin(t * angularSpeed) + 1.0) * 0.5
                let cycle = t.truncatingRemainder(dividingBy: 3.4)
                let blinkAmount = (cycle > 3.2) ? sin(((cycle - 3.2) / 0.2) * .pi) : 0.0
                emojiContent(wave: wave, blinkAmount: blinkAmount)
            }
        } else {
            emojiContent(wave: 0.0, blinkAmount: 0.0)
        }
    }

    private func emojiContent(wave: Double, blinkAmount: Double) -> some View {
        let scale: CGFloat = (mood == .ecstatic || mood == .party)
            ? (1.0 + 0.06 * wave)
            : ((mood == .angry || mood == .frustrated) ? (1.0 + 0.03 * wave) : 1.0)
        let offsetY: CGFloat = (mood == .happy || mood == .ecstatic) ? -CGFloat(wave) * size * 0.035 : 0

        return ZStack {
            // 3D soft-gel sphere base
            Circle()
                .fill(
                    RadialGradient(
                        colors: sphereColors,
                        center: UnitPoint(x: 0.36, y: 0.28),
                        startRadius: size * 0.05,
                        endRadius: size * 0.62
                    )
                )
                .shadow(color: sphereColors.last!.opacity(0.28), radius: size * 0.08, y: size * 0.06)

            // Top glossy specular highlight
            Ellipse()
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.55), .white.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: size * 0.56, height: size * 0.28)
                .offset(y: -size * 0.28)

            // Expressive face features per mood
            faceLayer(wave: wave, blinkAmount: blinkAmount)
        }
        .frame(width: size, height: size)
        .scaleEffect(scale)
        .offset(y: offsetY)
    }

    @ViewBuilder
    private func faceLayer(wave: Double, blinkAmount: Double) -> some View {
        switch mood {
        case .party:
            partyFace(wave: wave)
        case .ecstatic:
            ecstaticFace(wave: wave)
        case .happy:
            happyFace(blinkAmount: blinkAmount)
        case .neutral:
            neutralFace(wave: wave)
        case .sad:
            sadFace(wave: wave)
        case .frustrated:
            frustratedFace(wave: wave)
        case .angry:
            angryFace
        }
    }

    // 1. Party 🥳
    private func partyFace(wave: Double) -> some View {
        ZStack {
            TriangleShape()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.30, green: 0.54, blue: 1.0), Color(red: 0.85, green: 0.26, blue: 0.58)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: size * 0.42, height: size * 0.44)
                .rotationEffect(.degrees(-34))
                .offset(x: -size * 0.26, y: -size * 0.34)

            HStack(spacing: size * 0.22) {
                ArcEye(upward: true, strokeWidth: size * 0.065)
                    .frame(width: size * 0.16, height: size * 0.10)
                ArcEye(upward: true, strokeWidth: size * 0.065)
                    .frame(width: size * 0.16, height: size * 0.10)
            }
            .offset(y: -size * 0.05)

            Capsule()
                .fill(LinearGradient(colors: [.cyan, .blue], startPoint: .leading, endPoint: .trailing))
                .frame(width: size * (0.24 + 0.10 * wave), height: size * 0.10)
                .rotationEffect(.degrees(-14))
                .offset(x: size * 0.24, y: size * 0.13)

            Circle()
                .fill(Color.pink)
                .frame(width: size * 0.09, height: size * 0.09)
                .offset(x: size * (0.36 + 0.08 * wave), y: size * (0.05 - 0.07 * wave))
                .opacity(0.7 + 0.3 * wave)
        }
    }

    // 2. Ecstatic 😄
    private func ecstaticFace(wave: Double) -> some View {
        ZStack {
            HStack(spacing: size * 0.20) {
                ArcEye(upward: true, strokeWidth: size * 0.07)
                    .frame(width: size * 0.18, height: size * 0.11)
                ArcEye(upward: true, strokeWidth: size * 0.07)
                    .frame(width: size * 0.18, height: size * 0.11)
            }
            .offset(y: -size * 0.14)

            DShapeMouth()
                .fill(Color(red: 0.48, green: 0.12, blue: 0.36))
                .frame(width: size * 0.54, height: size * (0.25 + 0.05 * wave))
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(Color.white)
                        .frame(width: size * 0.44, height: size * 0.06)
                        .offset(y: size * 0.01)
                }
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(Color(red: 1.0, green: 0.34, blue: 0.56))
                        .frame(width: size * 0.28, height: size * 0.09)
                        .offset(y: -size * 0.02)
                }
                .clipShape(DShapeMouth())
                .offset(y: size * 0.16)
        }
    }

    // 3. Happy 😊
    private func happyFace(blinkAmount: Double) -> some View {
        let eyeH = size * (0.10 - 0.06 * blinkAmount)
        return ZStack {
            HStack(spacing: size * 0.46) {
                Circle().fill(Color.pink.opacity(0.32)).frame(width: size * 0.18, height: size * 0.12)
                Circle().fill(Color.pink.opacity(0.32)).frame(width: size * 0.18, height: size * 0.12)
            }
            .offset(y: size * 0.06)

            HStack(spacing: size * 0.22) {
                ArcEye(upward: true, strokeWidth: size * 0.065)
                    .frame(width: size * 0.16, height: eyeH)
                ArcEye(upward: true, strokeWidth: size * 0.065)
                    .frame(width: size * 0.16, height: eyeH)
            }
            .offset(y: -size * 0.08)

            ArcEye(upward: false, strokeWidth: size * 0.07)
                .frame(width: size * 0.32, height: size * 0.15)
                .offset(y: size * 0.16)
        }
    }

    // 4. Neutral 😐
    private func neutralFace(wave: Double) -> some View {
        let pupilX = size * (-0.02 + 0.05 * wave)
        return ZStack {
            HStack(spacing: size * 0.12) {
                whiteEye(pupilOffsetX: pupilX)
                whiteEye(pupilOffsetX: pupilX)
            }
            .offset(y: -size * 0.08)

            Capsule()
                .fill(Color(red: 0.30, green: 0.16, blue: 0.08))
                .frame(width: size * 0.34, height: size * 0.07)
                .offset(y: size * 0.19)
        }
    }

    // 5. Sad 😢
    private func sadFace(wave: Double) -> some View {
        ZStack {
            HStack(spacing: size * 0.14) {
                whiteEye(pupilOffsetX: 0, pupilOffsetY: size * 0.02)
                whiteEye(pupilOffsetX: 0, pupilOffsetY: size * 0.02)
            }
            .offset(y: -size * 0.08)

            Capsule()
                .fill(LinearGradient(colors: [.cyan, .blue], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.10, height: size * 0.15)
                .offset(x: -size * 0.24, y: size * (0.06 + 0.12 * wave))
                .opacity(0.65 + 0.30 * wave)

            ArcEye(upward: true, strokeWidth: size * 0.07)
                .frame(width: size * 0.28, height: size * 0.12)
                .offset(y: size * 0.20)
        }
    }

    // 6. Frustrated 😫
    private func frustratedFace(wave: Double) -> some View {
        ZStack {
            HStack(spacing: size * 0.16) {
                ChevronEye(pointingRight: true, strokeWidth: size * 0.065)
                    .frame(width: size * 0.18, height: size * 0.16)
                ChevronEye(pointingRight: false, strokeWidth: size * 0.065)
                    .frame(width: size * 0.18, height: size * 0.16)
            }
            .offset(y: -size * 0.13)

            RoundedRectangle(cornerRadius: size * 0.14, style: .continuous)
                .fill(Color(red: 0.56, green: 0.10, blue: 0.42))
                .frame(width: size * 0.50, height: size * (0.23 + 0.05 * wave))
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(Color(red: 1.0, green: 0.32, blue: 0.58))
                        .frame(width: size * 0.34, height: size * 0.09)
                        .offset(y: -size * 0.02)
                }
                .offset(y: size * 0.18)
        }
    }

    // 7. Angry 😠
    private var angryFace: some View {
        ZStack {
            HStack(spacing: size * 0.10) {
                whiteEye(pupilOffsetX: 0, pupilOffsetY: 0, scale: 0.92)
                whiteEye(pupilOffsetX: 0, pupilOffsetY: 0, scale: 0.92)
            }
            .offset(y: size * 0.04)

            HStack(spacing: size * 0.04) {
                Capsule()
                    .fill(Color(red: 0.34, green: 0.04, blue: 0.08))
                    .frame(width: size * 0.24, height: size * 0.07)
                    .rotationEffect(.degrees(22))
                Capsule()
                    .fill(Color(red: 0.34, green: 0.04, blue: 0.08))
                    .frame(width: size * 0.24, height: size * 0.07)
                    .rotationEffect(.degrees(-22))
            }
            .offset(y: -size * 0.11)

            ArcEye(upward: true, strokeWidth: size * 0.065)
                .frame(width: size * 0.22, height: size * 0.09)
                .offset(y: size * 0.26)
        }
    }

    private func whiteEye(pupilOffsetX: CGFloat, pupilOffsetY: CGFloat = 0, scale: CGFloat = 1.0) -> some View {
        ZStack {
            Circle()
                .fill(Color.white)
                .frame(width: size * 0.23 * scale, height: size * 0.23 * scale)
            Circle()
                .fill(Color(red: 0.18, green: 0.12, blue: 0.10))
                .frame(width: size * 0.11 * scale, height: size * 0.11 * scale)
                .offset(x: pupilOffsetX, y: pupilOffsetY)
        }
    }
}

private struct ArcEye: View {
    let upward: Bool
    let strokeWidth: CGFloat

    var body: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                if upward {
                    path.move(to: CGPoint(x: 0, y: h))
                    path.addQuadCurve(to: CGPoint(x: w, y: h), control: CGPoint(x: w / 2, y: -h * 0.4))
                } else {
                    path.move(to: CGPoint(x: 0, y: 0))
                    path.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w / 2, y: h * 1.4))
                }
            }
            .stroke(Color(red: 0.26, green: 0.14, blue: 0.08), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))
        }
    }
}

private struct ChevronEye: View {
    let pointingRight: Bool
    let strokeWidth: CGFloat

    var body: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                if pointingRight {
                    path.move(to: CGPoint(x: 0, y: 0))
                    path.addLine(to: CGPoint(x: w, y: h / 2))
                    path.addLine(to: CGPoint(x: 0, y: h))
                } else {
                    path.move(to: CGPoint(x: w, y: 0))
                    path.addLine(to: CGPoint(x: 0, y: h / 2))
                    path.addLine(to: CGPoint(x: w, y: h))
                }
            }
            .stroke(Color(red: 0.26, green: 0.14, blue: 0.08), style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))
        }
    }
}

private struct DShapeMouth: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addCurve(
            to: CGPoint(x: rect.minX, y: rect.minY),
            control1: CGPoint(x: rect.maxX, y: rect.maxY * 1.35),
            control2: CGPoint(x: rect.minX, y: rect.maxY * 1.35)
        )
        p.closeSubpath()
        return p
    }
}

private struct TriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

/// Rond-style horizontal 7-mood animated picker bar with blue underline indicator.
struct MoodPickerBar: View {
    @Binding var selectedMood: StayMood?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(StayMood.allCases) { mood in
                let isSelected = selectedMood == mood
                Button {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                        selectedMood = isSelected ? nil : mood
                    }
                } label: {
                    VStack(spacing: 6) {
                        AnimatedMoodEmoji(mood: mood, size: 34, isAnimated: true)
                            .scaleEffect(isSelected ? 1.14 : 0.94)
                            .opacity(selectedMood == nil || isSelected ? 1.0 : 0.65)
                        Capsule()
                            .fill(isSelected ? Color.accentColor : Color.clear)
                            .frame(width: 24, height: 3)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
