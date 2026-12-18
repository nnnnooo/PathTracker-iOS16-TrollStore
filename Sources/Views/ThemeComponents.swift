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

// MARK: - iOS 16 Half-Sheet Detent Enforcer (Prevents Occasional Full-Screen Sheet Bug)

/// 真正的毛玻璃背景。iOS 16.0/16.1 没有 `.presentationBackground`，SwiftUI 的 `.thinMaterial`
/// 在 sheet 里经常被系统实色底盖住看不出来，所以直接塞一个 `UIVisualEffectView`。
struct WayFrostedSheetBackground: UIViewRepresentable {
    var style: UIBlurEffect.Style = .systemThinMaterial

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        if context.coordinator.style != style {
            context.coordinator.style = style
            uiView.effect = UIBlurEffect(style: style)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(style: style) }

    final class Coordinator {
        var style: UIBlurEffect.Style
        init(style: UIBlurEffect.Style) { self.style = style }
    }
}

/// ⚠️ 会把 sheet 的 detents **强制**成 `[.medium()]`。只想清空容器实色底（保留自己的
/// `.presentationDetents`）时不要用它 —— 例如固定 340pt 高的弹窗一旦挂上它就会变成半屏。
struct WaySheetMediumEnforcer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EnforcerVC {
        EnforcerVC()
    }

    func updateUIViewController(_ uiViewController: EnforcerVC, context: Context) {
        uiViewController.enforceMediumDetent()
    }

    final class EnforcerVC: UIViewController {
        private var hasConfiguredSheet = false

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enforceMediumDetent()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            enforceMediumDetent()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enforceMediumDetent()
        }

        func enforceMediumDetent() {
            var current: UIViewController? = self
            while let vc = current {
                // 背景要每次布局都清：sheet 容器在转场和旋转时会重建实色底，
                // 只在首次清一次的话毛玻璃会时有时无。
                vc.view.backgroundColor = .clear
                if let sheet = vc.sheetPresentationController {
                    if sheet.selectedDetentIdentifier != .medium {
                        sheet.detents = [.medium()]
                        sheet.selectedDetentIdentifier = .medium
                    }
                    if !hasConfiguredSheet {
                        hasConfiguredSheet = true
                        if !sheet.prefersGrabberVisible {
                            sheet.prefersGrabberVisible = true
                        }
                        if sheet.prefersScrollingExpandsWhenScrolledToEdge {
                            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
                        }
                    }
                    // iOS 16.0/16.1 没有 .presentationBackground，只能手动清空 sheet 容器实色背景，
                    // 让自己的 UIVisualEffectView 能透出下方页面
                    sheet.presentedView?.backgroundColor = .clear
                    sheet.presentedViewController.view.backgroundColor = .clear
                    break
                }
                current = vc.parent
            }
        }
    }
}

/// 只清空 sheet 容器实色底，**不改** detents。
/// iOS 16.0/16.1 没有 `.presentationBackground`：系统会给 sheet 容器铺一层实色底，
/// 不清掉的话自己的 `WayFrostedSheetBackground` 会被盖住，模糊完全看不出来。
/// 需要保留自定义高度（例如固定 340pt）时用这个，而不是 `WaySheetMediumEnforcer`。
struct WaySheetClearBackgroundEnforcer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EnforcerVC {
        EnforcerVC()
    }

    func updateUIViewController(_ uiViewController: EnforcerVC, context: Context) {
        uiViewController.clearContainerBackground()
    }

    final class EnforcerVC: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            clearContainerBackground()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            clearContainerBackground()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            clearContainerBackground()
        }

        func clearContainerBackground() {
            var current: UIViewController? = self
            while let vc = current {
                // 每次布局都要清：sheet 容器在转场和旋转时会重建实色底，只清一次会时有时无。
                vc.view.backgroundColor = .clear
                if let sheet = vc.sheetPresentationController {
                    sheet.presentedView?.backgroundColor = .clear
                    sheet.presentedViewController.view.backgroundColor = .clear
                    break
                }
                current = vc.parent
            }
        }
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

/// 顶栏「加号」按钮：今天页的补录、旅程页的新建菜单共用同一个符号、字重和视觉尺寸，
/// 只有点击行为不同。两处的视觉大小都由这里统一，避免各写各的。
struct WayToolbarPlusLabel: View {
    /// 视觉字号。
    var size: CGFloat = 22
    /// 强制点击区域边长；`nil` 表示交给外层（导航栏工具项本身已有标准点击区域）。
    var hitSize: CGFloat? = 44

    var body: some View {
        let icon = Image(systemName: "plus.circle")
            .font(.system(size: size, weight: .semibold))
            .foregroundColor(.accentColor)
        if let hitSize {
            icon
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        } else {
            icon
        }
    }
}
