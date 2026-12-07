import SwiftUI
import UIKit

/// Centralized toggleable haptic feedback helper (controlled in Settings).
enum Haptics {
    static let enabledKey = "wt16.haptics.enabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private static func notifyDebugActionHandled() {
        #if DEBUG
        Task { @MainActor in
            DebugPerfMonitor.shared.markActionHandled()
        }
        #endif
    }

    static func selection() {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    static func light() {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func medium() {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func heavy() {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
    }

    static func soft(_ intensity: CGFloat = 0.5) {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: intensity)
    }

    static func success() {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        notifyDebugActionHandled()
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

/// Upstream Waytrace visual components adapted for iOS 16.0+.

struct WaytraceCard<Content: View>: View {
    var padding: CGFloat = 16
    var cornerRadius: CGFloat = 24
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct SectionHeader: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.bold())
            Spacer()
            if let trailing {
                Text(trailing).font(.subheadline).foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 8)
    }
}

/// 2x2 grouped metric card separated by hairlines (matches upstream MetricGrid).
struct MetricGrid2x2<T1: View, T2: View, T3: View, T4: View>: View {
    let topLeft: T1
    let topRight: T2
    let bottomLeft: T3
    let bottomRight: T4

    init(
        @ViewBuilder topLeft: () -> T1,
        @ViewBuilder topRight: () -> T2,
        @ViewBuilder bottomLeft: () -> T3,
        @ViewBuilder bottomRight: () -> T4
    ) {
        self.topLeft = topLeft()
        self.topRight = topRight()
        self.bottomLeft = bottomLeft()
        self.bottomRight = bottomRight()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                topLeft.frame(maxWidth: .infinity, alignment: .leading)
                Divider().padding(.vertical, 14)
                topRight.frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.horizontal, 16)
            HStack(spacing: 0) {
                bottomLeft.frame(maxWidth: .infinity, alignment: .leading)
                Divider().padding(.vertical, 14)
                bottomRight.frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    let symbol: String
    let tint: Color
    var showsChevron: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption.weight(.bold))
                    .foregroundColor(tint)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if showsChevron {
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
            }
            Text(value)
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 整块都可点：格子内任意空白、数字、文字、图标都能响应外层 NavigationLink
        .contentShape(Rectangle())
    }
}

struct PlaceIcon: View {
    let category: PlaceCategory
    var categoryRaw: String? = nil
    var isLandmark = false
    var size: CGFloat = 36
    @ObservedObject private var categoryPrefs = PlaceCategoryPreferences.shared

    private var effectiveRawValue: String? {
        if let categoryRaw, !categoryRaw.isEmpty { return categoryRaw }
        return category.defaultRawValue
    }

    private var resolvedSymbol: String {
        if isLandmark { return "star.fill" }
        if let raw = effectiveRawValue {
            return PlaceCategory.displaySymbol(forRawValue: raw)
        }
        return category.symbol
    }

    private var resolvedTint: Color {
        if isLandmark { return PlaceCategory.displayTint(forRawValue: "sight") }
        if let raw = effectiveRawValue {
            return PlaceCategory.displayTint(forRawValue: raw)
        }
        return category.tint
    }

    var body: some View {
        Image(systemName: resolvedSymbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(resolvedTint.gradient))
    }
}

/// 纯 CoreAnimation 驱动的呼吸圆点（零 SwiftUI 动画事务、零主线程帧重绘、不泄漏到 iOS 16 NavigationStack 导航栏）
struct PulsingDot: UIViewRepresentable {
    var color: Color = .green

    func makeUIView(context: Context) -> PulseView {
        let v = PulseView()
        v.setContentHuggingPriority(.required, for: .horizontal)
        v.setContentHuggingPriority(.required, for: .vertical)
        v.setContentCompressionResistancePriority(.required, for: .horizontal)
        v.setContentCompressionResistancePriority(.required, for: .vertical)
        v.applyColor(UIColor(color))
        return v
    }

    func updateUIView(_ uiView: PulseView, context: Context) {
        uiView.applyColor(UIColor(color))
    }

    final class PulseView: UIView {
        private let coreLayer = CALayer()
        private let ringLayer = CALayer()
        private var currentColor: UIColor = .systemGreen

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            clipsToBounds = false
            layer.addSublayer(ringLayer)
            layer.addSublayer(coreLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var intrinsicContentSize: CGSize { CGSize(width: 8, height: 8) }

        func applyColor(_ uiColor: UIColor) {
            currentColor = uiColor
            coreLayer.backgroundColor = uiColor.cgColor
            ringLayer.backgroundColor = uiColor.withAlphaComponent(0.42).cgColor
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let rect = CGRect(x: (bounds.width - 8) / 2, y: (bounds.height - 8) / 2, width: 8, height: 8)
            coreLayer.frame = rect
            coreLayer.cornerRadius = 4
            ringLayer.frame = rect
            ringLayer.cornerRadius = 4
            startPulseIfNeeded()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                startPulseIfNeeded()
            } else {
                ringLayer.removeAnimation(forKey: "wt16.pulse")
            }
        }

        private func startPulseIfNeeded() {
            guard !UIAccessibility.isReduceMotionEnabled else {
                ringLayer.removeAnimation(forKey: "wt16.pulse")
                ringLayer.opacity = 0
                return
            }
            guard window != nil, ringLayer.animation(forKey: "wt16.pulse") == nil else { return }
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.0
            scale.toValue = 2.6

            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 1.0
            opacity.toValue = 0.0

            let group = CAAnimationGroup()
            group.animations = [scale, opacity]
            group.duration = 1.4
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.isRemovedOnCompletion = false
            ringLayer.add(group, forKey: "wt16.pulse")
        }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// Persistent local avatar photo manager (stored in Application Support/profile-avatar.jpg).
@MainActor
final class ProfileAvatarStore: ObservableObject {
    static let shared = ProfileAvatarStore()

    @Published private(set) var avatarImage: UIImage?

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("profile-avatar.jpg")
    }

    private init() {
        loadFromDisk()
    }

    func loadFromDisk() {
        if let data = try? Data(contentsOf: Self.fileURL), let img = UIImage(data: data) {
            avatarImage = img
        } else {
            avatarImage = nil
        }
    }

    func save(imageData: Data) {
        guard let raw = ImageDecoder.downsample(data: imageData, maxPixelSize: 1024) else { return }
        let cropped = Self.squareResize(raw, targetSide: 512)
        guard let jpeg = cropped.jpegData(compressionQuality: 0.86) else { return }
        let url = Self.fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? jpeg.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        avatarImage = cropped
    }

    func removeAvatar() {
        try? FileManager.default.removeItem(at: Self.fileURL)
        avatarImage = nil
    }

    private static func squareResize(_ image: UIImage, targetSide: CGFloat) -> UIImage {
        let w = image.size.width
        let h = image.size.height
        let side = min(w, h)
        let origin = CGPoint(x: (w - side) / 2, y: (h - side) / 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetSide, height: targetSide), format: format)
        return renderer.image { _ in
            let scale = targetSide / max(side, 1)
            let drawRect = CGRect(
                x: -origin.x * scale,
                y: -origin.y * scale,
                width: w * scale,
                height: h * scale
            )
            image.draw(in: drawRect)
        }
    }
}

/// Reusable circular avatar view (shows custom photo if set, otherwise initial letter on blue gradient).
struct ProfileAvatarView: View {
    var size: CGFloat = 32
    var fontSize: CGFloat? = nil

    @AppStorage("wt16.profile.name") private var profileName: String = "漫迹旅人"
    @ObservedObject private var avatarStore = ProfileAvatarStore.shared

    var body: some View {
        let initial = String(profileName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased().nilIfEmpty ?? "F"
        Group {
            if let img = avatarStore.avatarImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.14, green: 0.62, blue: 1.0), Color.blue],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Text(initial)
                        .font(.system(size: fontSize ?? (size * 0.45), weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// Top-right avatar button that opens Settings sheet, with generous HIG hit target.
struct ProfileToolbarButton: View {
    @Binding var showingSettings: Bool
    var avatarSize: CGFloat = 30

    var body: some View {
        Button {
            Haptics.selection()
            showingSettings = true
        } label: {
            ProfileAvatarView(size: avatarSize)
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .frame(width: avatarSize, height: avatarSize)
                .contentShape(Circle().inset(by: -6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("设置与个人资料")
    }
}

/// Apple App Store / Health style large title header bar:
/// places 34pt bold title on the left and trailing actions/avatar vertically aligned on the same row.
struct AppStoreHeaderBar<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 34, weight: .bold))
                .foregroundColor(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(alignment: .center, spacing: 12) {
                trailing
            }
        }
        .frame(minHeight: 44)
        .padding(.top, 12)
        .padding(.bottom, 2)
    }
}

/// Apple iOS Settings HIG style 28x28 rounded-square colored icon badge.
struct SettingsIconBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(color.gradient)
                .frame(width: 28, height: 28)
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
        }
        .frame(width: 28, height: 28)
    }
}

/// Uniform Settings row label combining `SettingsIconBadge` with primary title so every row aligns cleanly.
struct SettingsRowLabel: View {
    let title: String
    let symbol: String
    let color: Color
    var titleColor: Color = .primary

    var body: some View {
        HStack(spacing: 12) {
            SettingsIconBadge(symbol: symbol, color: color)
            Text(title)
                .foregroundColor(titleColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }
}

