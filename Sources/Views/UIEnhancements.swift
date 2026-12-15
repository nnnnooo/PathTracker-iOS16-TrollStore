import SwiftUI
import UIKit
import CoreLocation

// MARK: - Fog of World (世界迷雾) Style 4-Bar GPS Signal Badge + Floating Popover

struct GPSSignalBadge: View {
    let location: CLLocation?
    var showAccuracyText: Bool = false
    var isBatteryMode: Bool = false
    var onRefresh: (() -> Void)? = nil

    @State private var popoverTrigger = 0
    @State private var showHelp = false

    private var accuracy: Double? {
        guard let acc = location?.horizontalAccuracy, acc > 0 else { return nil }
        return acc
    }

    private var level: Int {
        guard let acc = accuracy else { return 0 }
        if acc <= 15 { return 4 }
        if acc <= 35 { return 3 }
        if acc <= 80 { return 2 }
        return 1
    }

    private var barColor: Color {
        switch level {
        case 4: return Color(red: 0.30, green: 0.85, blue: 0.24)
        case 3: return Color(red: 0.56, green: 0.82, blue: 0.20)
        case 2: return .orange
        case 1: return .red
        default: return .secondary
        }
    }

    private var statusTitle: String {
        switch level {
        case 4: return "信号极佳"
        case 3: return "信号良好"
        case 2: return "信号一般"
        case 1: return "信号较弱"
        default: return isBatteryMode ? "待检测" : "等待定位"
        }
    }

    var body: some View {
        Button {
            Haptics.selection()
            showHelp = false
            popoverTrigger &+= 1
        } label: {
            HStack(spacing: 5) {
                HStack(alignment: .bottom, spacing: 2.2) {
                    ForEach(1...4, id: \.self) { idx in
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(idx <= level ? barColor : Color.secondary.opacity(0.22))
                            .frame(width: 3.4, height: CGFloat(4 + idx * 3))
                    }
                }
                if showAccuracyText {
                    if let acc = accuracy {
                        Text("\(statusTitle) · \(Int(acc.rounded())) 米")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    } else {
                        Text(statusTitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            AlwaysPopoverAnchor(trigger: popoverTrigger, layoutTrigger: showHelp, width: 296) {
                GPSSignalPopoverContent(
                    location: location,
                    level: level,
                    barColor: barColor,
                    statusTitle: statusTitle,
                    isBatteryMode: isBatteryMode,
                    onRefresh: onRefresh,
                    showHelp: $showHelp
                )
            }
        )
        .accessibilityLabel("定位信号 \(statusTitle)")
    }
}

private struct GPSSignalPopoverContent: View {
    let location: CLLocation?
    let level: Int
    let barColor: Color
    let statusTitle: String
    let isBatteryMode: Bool
    let onRefresh: (() -> Void)?
    @Binding var showHelp: Bool

    @State private var copied = false
    @State private var probing = false

    private var accuracyMetersText: String {
        guard let acc = location?.horizontalAccuracy, acc > 0 else { return "--" }
        return "\(Int(acc.rounded()))"
    }

    private var coordText: String {
        guard let loc = location else { return "暂无坐标" }
        return String(format: "%.5f, %.5f", loc.coordinate.latitude, loc.coordinate.longitude)
    }

    private var timeText: String {
        guard let ts = location?.timestamp else { return "—" }
        return Formatters.string(ts, format: "yyyy-MM-dd HH:mm:ss", localeID: "en_US_POSIX")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(spacing: 1) {
                    Text("精度")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Text(accuracyMetersText)
                        .font(.system(size: 23, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .fixedSize(horizontal: true, vertical: false)
                    Text("米")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .frame(minWidth: 62)
                .fixedSize(horizontal: true, vertical: false)

                Divider()
                    .frame(height: 54)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Text(statusTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(barColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        Spacer(minLength: 4)
                        if let onRefresh {
                            Button {
                                Haptics.selection()
                                probing = true
                                onRefresh()
                                Task {
                                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                                    await MainActor.run { probing = false }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    ZStack {
                                        if probing {
                                            ProgressView().scaleEffect(0.65)
                                        } else {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.system(size: 11, weight: .semibold))
                                        }
                                    }
                                    .frame(width: 12, height: 12)
                                    Text(probing ? "检测中" : "测信号")
                                        .font(.system(size: 11, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .foregroundColor(.blue)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.12), in: Capsule())
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.plain)
                            .disabled(probing)
                        }
                        Button {
                            Haptics.selection()
                            showHelp.toggle()
                        } label: {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 15))
                                .foregroundColor(.blue)
                        }
                        .buttonStyle(.plain)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            guard location != nil else { return }
                            UIPasteboard.general.string = coordText
                            Haptics.light()
                            withAnimation { copied = true }
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                await MainActor.run { withAnimation { copied = false } }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "location.north.fill")
                                    .font(.system(size: 10))
                                    .foregroundColor(.primary)
                                Text(copied ? "已复制坐标" : coordText)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .foregroundColor(copied ? .green : .primary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 5) {
                            Image(systemName: "clock.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.primary)
                            Text(timeText)
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                        }
                    }
                }
            }

            if showHelp {
                Text(isBatteryMode
                     ? "省电模式不常驻 GPS，此处显示最近一次定位信号；点击「测信号」可单次测试当前定位精度（≤15m 极佳，≤35m 良好，≤80m 一般），测完即关不增耗电。"
                     : "精度表示 GPS 水平误差半径（米）。≤15 米为极佳，≤35 米为良好，≤80 米为一般；室内或省电模式下数值可能偏大。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 296, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .transaction { $0.animation = nil }
    }
}

/// Tracks popover disappearance regardless of whether dismissal was interactive or programmatic.
private final class PopoverHostingController<Content: View>: UIHostingController<Content> {
    var onDisappear: (() -> Void)?
    var fixedPopoverWidth: CGFloat = 286

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let fitted = sizeThatFits(in: CGSize(width: fixedPopoverWidth, height: CGFloat.greatestFiniteMagnitude))
        let target = CGSize(width: fixedPopoverWidth, height: max(44, ceil(fitted.height)))
        if abs(preferredContentSize.width - target.width) > 1 || abs(preferredContentSize.height - target.height) > 1 {
            UIView.performWithoutAnimation {
                preferredContentSize = target
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            onDisappear?()
        }
    }
}

/// Single shared popover presenter for iPhone on iOS 16+.
/// Handles rapid taps, mid-dismissal transitions, and swapping between popovers without ever getting stuck.
@MainActor
private final class PopoverPresenter: NSObject, UIPopoverPresentationControllerDelegate {
    static let shared = PopoverPresenter()

    private(set) weak var activeController: UIViewController?
    private(set) weak var activeAnchor: UIView?
    private var requestID: Int = 0

    func present<Content: View>(from anchor: UIView, width: CGFloat, content: Content) {
        requestID &+= 1
        let currentID = requestID

        guard let window = anchor.window,
              var presenter = anchor.nearestViewController ?? window.rootViewController else { return }
        while let parent = presenter.presentingViewController,
              (presenter.modalPresentationStyle == .popover || presenter.isBeingDismissed) {
            presenter = parent
        }

        let doPresent: () -> Void = { [weak self, weak anchor, weak presenter] in
            guard let self, self.requestID == currentID, let anchor, anchor.window != nil, let presenter else { return }
            guard !presenter.isBeingDismissed, !presenter.isBeingPresented, presenter.transitionCoordinator == nil, presenter.presentedViewController == nil else { return }
            let host = PopoverHostingController(rootView: content)
            host.fixedPopoverWidth = width
            host.sizingOptions = [.preferredContentSize]
            host.modalPresentationStyle = .popover
            host.view.backgroundColor = .clear
            let fitted = host.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
            host.preferredContentSize = CGSize(width: width, height: max(44, ceil(fitted.height)))
            host.onDisappear = { [weak self, weak host] in
                guard let self else { return }
                if self.activeController === host {
                    self.activeController = nil
                    self.activeAnchor = nil
                }
            }
            if let pop = host.popoverPresentationController {
                pop.sourceView = anchor
                pop.sourceRect = anchor.bounds.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 1) : anchor.bounds
                pop.permittedArrowDirections = [.up, .down]
                pop.delegate = self
            }
            self.activeController = host
            self.activeAnchor = anchor
            presenter.present(host, animated: true)
        }

        if let existing = presenter.presentedViewController {
            // 严禁越权 dismiss 非本 PopoverPresenter 持有的 SwiftUI Sheet / Alert / Menu
            guard existing === self.activeController else { return }
            if existing.isBeingDismissed {
                if let tc = existing.transitionCoordinator {
                    tc.animate(alongsideTransition: nil) { _ in
                        DispatchQueue.main.async { doPresent() }
                    }
                }
            } else if existing.isBeingPresented {
                if let tc = existing.transitionCoordinator {
                    tc.animate(alongsideTransition: nil) { _ in
                        DispatchQueue.main.async {
                            guard self.requestID == currentID else { return }
                            existing.dismiss(animated: false) { doPresent() }
                        }
                    }
                }
            } else {
                existing.dismiss(animated: false) {
                    doPresent()
                }
            }
        } else {
            doPresent()
        }
    }

    func updateIfActive<Content: View>(anchor: UIView, width: CGFloat, content: Content, resize: Bool) {
        guard activeAnchor === anchor, let host = activeController as? PopoverHostingController<Content> else { return }
        UIView.performWithoutAnimation {
            host.rootView = content
            if resize {
                host.view.invalidateIntrinsicContentSize()
                host.view.layoutIfNeeded()
                let fitted = host.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
                host.preferredContentSize = CGSize(width: width, height: max(44, ceil(fitted.height)))
            }
        }
    }

    func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle {
        .none
    }
}

/// Presents a true floating popover bubble (with arrow) on iPhone on iOS 16+.
/// Driven by a monotonically increasing `trigger` counter so every tap is guaranteed to fire.
struct AlwaysPopoverAnchor<PopoverContent: View>: UIViewRepresentable {
    let trigger: Int
    var layoutTrigger: Bool = false
    var width: CGFloat = 260
    let content: () -> PopoverContent

    func makeCoordinator() -> Coordinator { Coordinator(initialTrigger: trigger) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if trigger != context.coordinator.lastTrigger {
            context.coordinator.lastTrigger = trigger
            context.coordinator.lastLayoutTrigger = layoutTrigger
            let body = content()
            DispatchQueue.main.async {
                PopoverPresenter.shared.present(from: uiView, width: width, content: body)
            }
        } else {
            let shouldResize = context.coordinator.lastLayoutTrigger != layoutTrigger
            context.coordinator.lastLayoutTrigger = layoutTrigger
            let body = content()
            DispatchQueue.main.async {
                PopoverPresenter.shared.updateIfActive(anchor: uiView, width: width, content: body, resize: shouldResize)
            }
        }
    }

    final class Coordinator {
        var lastTrigger: Int
        var lastLayoutTrigger: Bool = false

        init(initialTrigger: Int) {
            self.lastTrigger = initialTrigger
        }
    }
}

private extension UIView {
    var nearestViewController: UIViewController? {
        var next: UIResponder? = self
        while let current = next {
            if let vc = current as? UIViewController { return vc }
            next = current.next
        }
        return nil
    }
}

// MARK: - On This Day Memory Card with Local Photo Thumbnail

struct OnThisDayMemoryCard: View {
    let memory: MemoriesEngine.OnThisDayMemory
    @State private var photoItem: PhotoPreviewItem?
    @State private var displayedStay: Stay?
    @State private var didLoadPhoto = false

    private var activeStay: Stay { displayedStay ?? memory.stay }

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                if let item = photoItem {
                    Image(uiImage: item.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .onTapGesture {
                            PhotoLightboxPresenter.present(items: [item])
                        }
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(.tertiarySystemFill))
                    if didLoadPhoto {
                        PlaceIcon(category: activeStay.category, categoryRaw: activeStay.categoryRaw, isLandmark: activeStay.isLandmark, size: 26)
                    } else {
                        Image(systemName: "photo")
                            .font(.subheadline)
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text("\(String(memory.year)) 年（\(memory.yearsAgo) 年前）")
                    .font(.caption2.bold())
                    .foregroundColor(.orange)
                Text(activeStay.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if let sub = activeStay.subtitle {
                    Text(sub)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 2)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(12)
        .frame(minWidth: 178, maxWidth: 240, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .task(id: memory.id) {
            let candidates = memory.dayStays.isEmpty ? [memory.stay] : memory.dayStays
            for candidate in candidates {
                if Task.isCancelled { return }
                if let first = await StintPhotoFetcher.shared.stayPhotoItems(for: candidate, among: candidates).first {
                    displayedStay = candidate
                    photoItem = PhotoPreviewItem(
                        id: first.id,
                        assetID: first.assetID,
                        thumbnail: first.thumbnail,
                        caption: "\(memory.year)年 · \(candidate.displayName)"
                    )
                    didLoadPhoto = true
                    return
                }
            }
            displayedStay = memory.stay
            photoItem = nil
            didLoadPhoto = true
        }
    }
}

// MARK: - MustSee Place Thumbnail (Strict Uniform Square + Custom Cover + Tap to Zoom)

struct MustSeePlaceThumbnail: View {
    let place: MustSeePlace
    let litDate: Date?
    @ObservedObject private var userStore = MustSeeUserStore.shared
    @State private var photoItem: PhotoPreviewItem?

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            Group {
                if let item = photoItem {
                    Image(uiImage: item.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: side, height: side)
                        .clipped()
                        .onTapGesture {
                            PhotoLightboxPresenter.present(items: [item])
                        }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                litDate != nil
                                ? AnyShapeStyle(LinearGradient(colors: [Color(red: 1, green: 0.78, blue: 0.35), .orange], startPoint: .topLeading, endPoint: .bottomTrailing))
                                : AnyShapeStyle(Color.secondary.opacity(0.12))
                            )
                        Image(systemName: place.kind.symbol)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(litDate != nil ? .white : .secondary)
                    }
                    .frame(width: side, height: side)
                }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: "\(place.id)-\(litDate?.timeIntervalSince1970 ?? 0)-\(userStore.coverRevision)") {
            if let customImg = userStore.customCoverImage(for: place.id) {
                let caption = litDate.map { "\(place.name) · \(Formatters.dayTitle($0))" } ?? place.name
                photoItem = PhotoPreviewItem(id: "custom-cover-\(place.id)-\(userStore.coverRevision)", assetID: nil, thumbnail: customImg, caption: caption)
                return
            }
            guard let date = litDate else { photoItem = nil; return }
            photoItem = await StintPhotoFetcher.shared.placePhotoItem(for: place, around: date)
        }
    }
}

// MARK: - Passport Recognized Data Editor Sheet (Border Crossings + Countries + Cities)

struct PassportDataEditorSheet: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var borderOverrides = BorderStampOverrideStore.shared
    @Environment(\.dismiss) private var dismiss

    enum Tab: Int, Hashable { case borders = 0, countries = 1, cities = 2 }

    @State private var tab: Tab = .borders
    @State private var searchText = ""
    @State private var borderStamps: [PassportStamp] = []
    @State private var hiddenAutoStamps: [PassportStamp] = []
    @State private var countryGroups: [CountryGroup] = []
    @State private var cityGroups: [CityGroup] = []
    @State private var isLoading = true

    private enum ActiveSheet: Identifiable {
        case editBorder(BorderStampRecord)
        case addBorder

        var id: String {
            switch self {
            case .editBorder(let r): return "edit.\(r.id)"
            case .addBorder: return "add"
            }
        }
    }

    private enum ActiveAlert: Identifiable {
        case renameCity(CityGroup)
        case confirmDelete(DeleteTarget)

        var id: String {
            switch self {
            case .renameCity(let c): return "rename.\(c.id)"
            case .confirmDelete(let t): return "delete.\(t.id.uuidString)"
            }
        }

        var title: String {
            switch self {
            case .renameCity: return "批量修改城市名称"
            case .confirmDelete: return "确定删除吗？"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var activeAlert: ActiveAlert?
    @State private var newCityName = ""

    struct CountryGroup: Identifiable, Sendable {
        let id: String // code
        let name: String
        let flag: String
        let stayCount: Int
        let stayIDs: Set<UUID>
    }

    struct CityGroup: Identifiable, Sendable {
        let id: String
        let city: String
        let countryCode: String?
        let stayCount: Int
        let stayIDs: Set<UUID>
    }

    struct DeleteTarget: Identifiable {
        let id = UUID()
        let title: String
        let stayIDs: Set<UUID>
    }

    private var filteredCities: [CityGroup] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return cityGroups }
        return cityGroups.filter { $0.city.localizedCaseInsensitiveContains(q) }
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("编辑类别", selection: $tab) {
                    Text("出入境 (\(borderStamps.count))").tag(Tab.borders)
                    Text("国家 (\(countryGroups.count))").tag(Tab.countries)
                    Text("城市 (\(cityGroups.count))").tag(Tab.cities)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .onChange(of: tab) { _ in
                    Haptics.selection()
                }

                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取识别数据…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if tab == .borders {
                            bordersSection
                        } else if tab == .countries {
                            countriesSection
                        } else {
                            citiesSection
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("编辑护照数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if tab == .borders {
                        Button {
                            Haptics.selection()
                            activeSheet = .addBorder
                        } label: {
                            Label("添加", systemImage: "plus")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.selection()
                        dismiss()
                    }
                }
            }
            .task(id: "\(store.placesRevision)-\(borderOverrides.revision)") {
                await reloadData()
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .editBorder(let record):
                    BorderStampEditForm(
                        initial: record,
                        isNew: false,
                        visitedCountryCodes: countryGroups.map(\.id)
                    ) { saved in
                        borderOverrides.saveStamp(saved)
                        Haptics.success()
                    }
                case .addBorder:
                    let defaultCode = countryGroups.first(where: { $0.id != "CN" })?.id ?? "JP"
                    BorderStampEditForm(
                        initial: BorderStampRecord(
                            id: "manual.\(UUID().uuidString)",
                            isEntry: true,
                            countryCode: defaultCode,
                            date: Date(),
                            port: "",
                            byAir: true,
                            days: 1
                        ),
                        isNew: true,
                        visitedCountryCodes: countryGroups.map(\.id)
                    ) { saved in
                        borderOverrides.saveStamp(saved)
                        Haptics.success()
                    }
                }
            }
            .alert(
                activeAlert?.title ?? "",
                isPresented: Binding(get: { activeAlert != nil }, set: { if !$0 { activeAlert = nil } }),
                presenting: activeAlert
            ) { alert in
                switch alert {
                case .renameCity(let target):
                    TextField("新的城市名", text: $newCityName)
                    Button("取消", role: .cancel) { activeAlert = nil }
                    Button("保存") {
                        let cleaned = newCityName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty && cleaned != target.city {
                            let updated = store.stays.filter { target.stayIDs.contains($0.id) }.map { stay -> Stay in
                                var copy = stay
                                copy.city = cleaned
                                return copy
                            }
                            store.updateStaysBatch(updated)
                            Haptics.success()
                        }
                        activeAlert = nil
                    }
                case .confirmDelete(let target):
                    Button("确认删除", role: .destructive) {
                        store.deleteStays(ids: target.stayIDs)
                        Haptics.success()
                        activeAlert = nil
                    }
                    Button("取消", role: .cancel) { activeAlert = nil }
                }
            } message: { alert in
                switch alert {
                case .renameCity(let target):
                    Text("将「\(target.city)」的 \(target.stayCount) 条记录统一修改为新名称（与已有城市同名则自动合并）。")
                case .confirmDelete(let target):
                    Text("将删除\(target.title)，且照片记录不会再次自动导入。此操作不可撤销。")
                }
            }
        }
    }

    // MARK: - Section 1: 出入境章编辑

    @ViewBuilder
    private var bordersSection: some View {
        Section {
            if borderStamps.isEmpty {
                VStack(spacing: 8) {
                    Text("暂无出入境章记录")
                        .font(.subheadline.weight(.semibold))
                    Text("点击左上角「+」可手动补录入境或出境章。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else {
                ForEach(borderStamps) { stamp in
                    let code = stamp.countryCode ?? ""
                    let isEntry = stamp.kind == .entry
                    let isManual = borderOverrides.isManual(id: stamp.id)
                    let isEdited = borderOverrides.isEditedAuto(id: stamp.id)

                    HStack(spacing: 12) {
                        Text(CountryText.flag(for: code))
                            .font(.title2)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(CountryText.localizedName(code: code))
                                    .font(.body.weight(.semibold))
                                Text(isEntry ? "入境" : "出境")
                                    .font(.caption2.weight(.bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(isEntry ? Color.blue : Color.orange, in: Capsule())
                                if isManual {
                                    Text("手动")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                } else if isEdited {
                                    Text("已改")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                            HStack(spacing: 6) {
                                Text(Self.dateFmt.string(from: stamp.date))
                                if let port = stamp.port, !port.isEmpty {
                                    Text("· \(port)")
                                }
                                Text(stamp.byAir ? "✈️" : "🚗")
                                if !isEntry && stamp.days > 0 {
                                    Text("· \(stamp.days)天")
                                }
                            }
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Button {
                            Haptics.selection()
                            activeSheet = .editBorder(BorderStampRecord.from(stamp))
                        } label: {
                            Image(systemName: "pencil")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.accentColor)
                                .padding(7)
                                .background(Color.accentColor.opacity(0.12), in: Circle())
                        }
                        .buttonStyle(.borderless)

                        Button(role: .destructive) {
                            Haptics.medium()
                            borderOverrides.deleteStamp(id: stamp.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.red)
                                .padding(7)
                                .background(Color.red.opacity(0.12), in: Circle())
                        }
                        .buttonStyle(.borderless)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Haptics.medium()
                            borderOverrides.deleteStamp(id: stamp.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        } footer: {
            Text("点击铅笔可修改国家、出入境方向、日期、口岸与交通方式；点击垃圾桶或左滑可直接删除误识别的出入境章，护照本会实时更新。")
        }

        if borderOverrides.hasAnyOverrides {
            Section {
                Button("恢复所有被隐藏/修改的自动识别记录", role: .destructive) {
                    Haptics.warning()
                    borderOverrides.resetAutoOverrides()
                }
            }
        }

        if !hiddenAutoStamps.isEmpty {
            Section {
                ForEach(hiddenAutoStamps) { stamp in
                    let code = stamp.countryCode ?? ""
                    let isEntry = stamp.kind == .entry
                    HStack(spacing: 12) {
                        Text(CountryText.flag(for: code))
                            .font(.title2)
                            .opacity(0.65)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(CountryText.localizedName(code: code))
                                    .font(.body.weight(.medium))
                                    .foregroundColor(.secondary)
                                Text(isEntry ? "入境" : "出境")
                                    .font(.caption2.weight(.bold))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                            HStack(spacing: 6) {
                                Text(Self.dateFmt.string(from: stamp.date))
                                if let port = stamp.port, !port.isEmpty {
                                    Text("· \(port)")
                                }
                                Text(stamp.byAir ? "✈️" : "🚗")
                                if !isEntry && stamp.days > 0 {
                                    Text("· \(stamp.days)天")
                                }
                            }
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Button {
                            Haptics.success()
                            borderOverrides.restoreHiddenStamp(id: stamp.id)
                        } label: {
                            Text("恢复")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("已删除的自动识别记录（\(hiddenAutoStamps.count)）")
            } footer: {
                Text("误删的出入境章可以点击右侧「恢复」单独找回，不会影响其他已修改的记录。")
            }
        }
    }

    // MARK: - Section 2: 国家和地区

    @ViewBuilder
    private var countriesSection: some View {
        Section {
            ForEach(countryGroups) { group in
                HStack(spacing: 12) {
                    Text(group.flag).font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name).font(.body.weight(.semibold))
                        Text("\(group.stayCount) 条停留记录").font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        Haptics.warning()
                        activeAlert = .confirmDelete(DeleteTarget(
                            title: "「\(group.name)」的全部 \(group.stayCount) 条记录",
                            stayIDs: group.stayIDs
                        ))
                    } label: {
                        Text("删除")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.red)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.borderless)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        activeAlert = .confirmDelete(DeleteTarget(
                            title: "「\(group.name)」的全部 \(group.stayCount) 条记录",
                            stayIDs: group.stayIDs
                        ))
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        } footer: {
            Text("如果某个国家是国境线漂移或误识别产生的，可以直接在此删除该国家的全部停留记录。")
        }
    }

    // MARK: - Section 3: 城市

    @ViewBuilder
    private var citiesSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("搜索城市名称…", text: $searchText)
                    .textInputAutocapitalization(.never)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }

        Section {
            ForEach(filteredCities) { group in
                HStack(spacing: 12) {
                    Text(group.countryCode.map { CountryText.flag(for: $0) } ?? "📍")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.city).font(.body.weight(.semibold))
                        Text("\(group.stayCount) 条停留记录").font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button {
                        Haptics.selection()
                        newCityName = group.city
                        activeAlert = .renameCity(group)
                    } label: {
                        Text("改名")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.borderless)

                    Button(role: .destructive) {
                        Haptics.warning()
                        activeAlert = .confirmDelete(DeleteTarget(
                            title: "「\(group.city)」的全部 \(group.stayCount) 条记录",
                            stayIDs: group.stayIDs
                        ))
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.red)
                            .padding(7)
                            .background(Color.red.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.borderless)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        activeAlert = .confirmDelete(DeleteTarget(
                            title: "「\(group.city)」的全部 \(group.stayCount) 条记录",
                            stayIDs: group.stayIDs
                        ))
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        } footer: {
            Text("改名可将一个城市的全部记录批量重命名或合并到另一个城市名下。")
        }
    }

    // MARK: - Async Data Loader (Zero Main-Thread Blocking on Open/Dismiss)

    private func reloadData() async {
        let staysSnap = store.stays
        let hiddenIDs = borderOverrides.payload.hiddenAutoIDs
        let result = await Task.detached(priority: .userInitiated) { () -> ([PassportStamp], [PassportStamp], [CountryGroup], [CityGroup]) in
            let summary = PassportEngine.build(stays: staysSnap, chunks: [])
            let stamps = summary.passportStamps.reversed().map { $0 }
            let hidden = summary.rawAutoBorderStamps.filter { hiddenIDs.contains($0.id) }.reversed().map { $0 }

            let byCountry = Dictionary(grouping: staysSnap.filter { $0.countryCode != nil }) { $0.countryCode! }
            let countries = byCountry.map { code, list in
                CountryGroup(
                    id: code,
                    name: CountryText.localizedName(code: code),
                    flag: CountryText.flag(for: code),
                    stayCount: list.count,
                    stayIDs: Set(list.map(\.id))
                )
            }.sorted { $0.stayCount > $1.stayCount }

            let byCity = Dictionary(grouping: staysSnap.filter { ($0.city?.isEmpty == false) }) {
                "\($0.countryCode ?? "")|\($0.city!)"
            }
            let cities = byCity.map { key, items -> CityGroup in
                let first = items.first!
                return CityGroup(
                    id: key,
                    city: first.city!,
                    countryCode: first.countryCode,
                    stayCount: items.count,
                    stayIDs: Set(items.map(\.id))
                )
            }.sorted { $0.stayCount > $1.stayCount }

            return (stamps, hidden, countries, cities)
        }.value

        borderStamps = result.0
        hiddenAutoStamps = result.1
        countryGroups = result.2
        cityGroups = result.3
        isLoading = false
    }
}

// MARK: - Add / Edit Single Entry/Exit Border Stamp Form

private struct BorderStampEditForm: View {
    @Environment(\.dismiss) private var dismiss

    let isNew: Bool
    let visitedCountryCodes: [String]
    let onSave: (BorderStampRecord) -> Void

    @State private var id: String
    @State private var isEntry: Bool
    @State private var countryCode: String
    @State private var date: Date
    @State private var port: String
    @State private var byAir: Bool
    @State private var days: Int

    private static let commonCodes: [String] = [
        "CN", "HK", "MO", "TW",
        "JP", "KR", "SG", "TH", "MY", "VN", "ID", "PH", "KH",
        "CA", "US", "AU", "NZ",
        "GB", "FR", "DE", "IT", "ES", "CH", "NL", "AT", "CZ", "GR", "IS", "NO", "SE", "FI", "DK", "RU", "TR", "AE", "EG"
    ]

    private var pickerCodes: [String] {
        var list: [String] = []
        var seen = Set<String>()
        for c in ([countryCode] + visitedCountryCodes + Self.commonCodes) where !c.isEmpty {
            let up = c.uppercased()
            if seen.insert(up).inserted { list.append(up) }
        }
        return list
    }

    init(initial: BorderStampRecord, isNew: Bool, visitedCountryCodes: [String], onSave: @escaping (BorderStampRecord) -> Void) {
        self.isNew = isNew
        self.visitedCountryCodes = visitedCountryCodes
        self.onSave = onSave
        _id = State(initialValue: initial.id)
        _isEntry = State(initialValue: initial.isEntry)
        _countryCode = State(initialValue: initial.countryCode)
        _date = State(initialValue: initial.date)
        _port = State(initialValue: initial.port)
        _byAir = State(initialValue: initial.byAir)
        _days = State(initialValue: max(1, initial.days))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("出入境类型") {
                    Picker("类型", selection: $isEntry) {
                        Text("入境章 (ENTRY)").tag(true)
                        Text("出境章 (EXIT)").tag(false)
                    }
                    .pickerStyle(.segmented)
                }

                Section("国家与口岸") {
                    Picker("国家 / 地区", selection: $countryCode) {
                        ForEach(pickerCodes, id: \.self) { code in
                            Text("\(CountryText.flag(for: code)) \(CountryText.localizedName(code: code)) (\(code))")
                                .tag(code)
                        }
                    }

                    DatePicker("日期", selection: $date, displayedComponents: .date)

                    TextField("口岸或城市（如：多伦多、羽田机场）", text: $port)

                    Toggle("航空出入境（显示飞机图标）", isOn: $byAir)

                    if !isEntry {
                        Stepper("本次停留天数：\(days) 天", value: $days, in: 1...3650)
                    }
                }
            }
            .navigationTitle(isNew ? "添加出入境记录" : "编辑出入境记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let record = BorderStampRecord(
                            id: id,
                            isEntry: isEntry,
                            countryCode: countryCode,
                            date: date,
                            port: port.trimmingCharacters(in: .whitespacesAndNewlines),
                            byAir: byAir,
                            days: isEntry ? 0 : days
                        )
                        onSave(record)
                        Haptics.success()
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 单日 GPX 导出分享

/// 待分享的 GPX 文件
struct GPXShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// 统一系统分享面板（供全应用图片、GPX、数据库备份分享复用）
struct SystemShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

typealias GPXActivityShareSheet = SystemShareSheet

// MARK: - iOS 16.1 Compatible Frosted Glass Sheet Backdrop

/// 清空系统 Sheet 容器的实色背景，让 SwiftUI `.ultraThinMaterial` 在 iOS 16.0/16.1 上透出下方页面
struct FrostedSheetBackdrop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ClearSheetVC { ClearSheetVC() }

    func updateUIViewController(_ uiViewController: ClearSheetVC, context: Context) {
        uiViewController.clearSheetBackground()
    }

    final class ClearSheetVC: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            clearSheetBackground()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            clearSheetBackground()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            clearSheetBackground()
        }

        func clearSheetBackground() {
            view.backgroundColor = .clear
            var current: UIViewController? = self
            while let vc = current {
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

// MARK: - Native UIKit Year + Month Unified Wheel Picker (Single Full-Width Selection Bar)

/// 原生 UIPickerView 双列年月滚轮（与系统日历一致的整条高亮选区，兼容 iOS 16）
struct NativeYearMonthWheelPicker: UIViewRepresentable {
    @Binding var displayedMonth: Date
    var minYear: Int = 1970
    var maxDate: Date = Date()

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIPickerView {
        let picker = UIPickerView()
        picker.dataSource = context.coordinator
        picker.delegate = context.coordinator
        picker.backgroundColor = .clear
        context.coordinator.syncSelection(in: picker, animated: false)
        return picker
    }

    func updateUIView(_ picker: UIPickerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncSelection(in: picker, animated: false)
    }

    final class Coordinator: NSObject, UIPickerViewDataSource, UIPickerViewDelegate {
        var parent: NativeYearMonthWheelPicker
        private let cal = Calendar.current
        private var lastSyncedYear: Int = -1
        private var lastSyncedMonth: Int = -1

        init(parent: NativeYearMonthWheelPicker) {
            self.parent = parent
        }

        private var maxYear: Int { max(parent.minYear, cal.component(.year, from: parent.maxDate)) }
        private var maxMonthInMaxYear: Int { cal.component(.month, from: parent.maxDate) }
        private var years: [Int] { Array(parent.minYear...maxYear) }

        private func selectedYear(in picker: UIPickerView) -> Int {
            let idx = max(0, min(years.count - 1, picker.selectedRow(inComponent: 0)))
            return years[idx]
        }

        private func maxMonth(for year: Int) -> Int {
            year >= maxYear ? maxMonthInMaxYear : 12
        }

        func syncSelection(in picker: UIPickerView, animated: Bool) {
            let y = max(parent.minYear, min(maxYear, cal.component(.year, from: parent.displayedMonth)))
            let m = max(1, min(maxMonth(for: y), cal.component(.month, from: parent.displayedMonth)))
            guard y != lastSyncedYear || m != lastSyncedMonth else { return }
            let yearChanged = (y != lastSyncedYear)
            lastSyncedYear = y
            lastSyncedMonth = m
            if let yIdx = years.firstIndex(of: y) {
                picker.selectRow(yIdx, inComponent: 0, animated: animated)
            }
            if yearChanged {
                picker.reloadComponent(1)
            }
            picker.selectRow(m - 1, inComponent: 1, animated: animated)
        }

        func numberOfComponents(in pickerView: UIPickerView) -> Int { 2 }

        func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
            if component == 0 { return years.count }
            return maxMonth(for: selectedYear(in: pickerView))
        }

        func pickerView(_ pickerView: UIPickerView, titleForRow row: Int, forComponent component: Int) -> String? {
            if component == 0 {
                guard row >= 0 && row < years.count else { return nil }
                return "\(years[row])年"
            }
            return "\(row + 1)月"
        }

        func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
            let y = selectedYear(in: pickerView)
            if component == 0 {
                pickerView.reloadComponent(1)
            }
            let allowedMax = maxMonth(for: y)
            let rawMonth = pickerView.selectedRow(inComponent: 1) + 1
            let clampedMonth = max(1, min(allowedMax, rawMonth))
            if clampedMonth != rawMonth {
                pickerView.selectRow(clampedMonth - 1, inComponent: 1, animated: true)
            }
            lastSyncedYear = y
            lastSyncedMonth = clampedMonth
            if let next = cal.date(from: DateComponents(year: y, month: clampedMonth, day: 1)) {
                let maxMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: parent.maxDate)) ?? parent.maxDate
                parent.displayedMonth = min(next, maxMonthStart)
            }
        }
    }
}
