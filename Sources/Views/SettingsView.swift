import SwiftUI
import UIKit
import Photos
import PhotosUI
import CoreMotion
import UniformTypeIdentifiers

/// 1:1 Original PathTracker (漫迹) Settings Page adapted for iOS 16 & TrollStore.
struct SettingsView: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @EnvironmentObject private var tagger: PlaceTagger
    @Environment(\.dismiss) private var dismiss

    @AppStorage("wt16.profile.name") private var profileName: String = "漫迹旅人"
    @AppStorage("wt16.profile.subtitle") private var profileSubtitle: String = "记录走过的每一步"
    @AppStorage("wt16.profile.nationality") private var nationalityCode: String = ""
    @AppStorage("wt16.passport.theme") private var passportThemeRaw: String = PassportTheme.obsidian.rawValue
    @AppStorage("wt16.settings.language") private var appLanguage: String = "system"
    @AppStorage(Haptics.enabledKey) private var hapticsEnabled: Bool = true
    @AppStorage("wt16.notify.arrivals") private var notifyArrivals: Bool = true
    @AppStorage("wt16.notify.milestones") private var notifyMilestones: Bool = true
    @AppStorage("wt16.notify.weekly") private var notifyWeekly: Bool = true
    @AppStorage(PhotoFootprints.autoImportEnabledKey) private var autoImportPhotos: Bool = false
    @AppStorage(StintPhotoFetcher.locatedOnlyKey) private var photosLocatedOnly: Bool = false
    @AppStorage("wt16.onThisDay.enabled") private var showOnThisDay: Bool = true

    private enum ImportKind: Identifiable {
        case gpx, backup
        var id: Int { self == .gpx ? 0 : 1 }
    }

    @State private var showProfileEdit = false
    @State private var showPhotoImport = false
    @State private var showClearConfirm = false
    @State private var retagged = false
    private struct ShareFileItem: Identifiable {
        let id = UUID()
        let url: URL
    }
    @State private var shareFileItem: ShareFileItem?
    @State private var activePicker: ImportKind?
    @State private var pendingBackupURL: URL?
    @State private var showRestoreModeDialog = false
    @State private var isImportingGPX = false
    @State private var importProgressText: String?
    @State private var alertMessage: String?
    @State private var motionAuthStatus: CMAuthorizationStatus = CMPedometer.authorizationStatus()

    private var passportTheme: PassportTheme {
        PassportTheme(rawValue: passportThemeRaw) ?? .obsidian
    }

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                languageSection
                memorySection
                passportStyleSection
                trackingSection
                notificationsSection
                permissionsSection
                photosSection
                privacyZonesSection
                dataSection
                aboutSection
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.selection()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $showProfileEdit) {
                ProfileEditorSheet(name: $profileName, subtitle: $profileSubtitle, nationalityCode: $nationalityCode)
            }
            .sheet(isPresented: $showPhotoImport) {
                PhotoImportSheet()
            }
            .sheet(item: $activePicker) { kind in
                NativeDocumentPicker(allowMultiple: kind == .gpx) { urls in
                    guard !urls.isEmpty else { return }
                    Task { @MainActor in
                        if kind == .gpx {
                            isImportingGPX = true
                            importProgressText = "正在读取文件…"
                            let s = await GPXImporter.importFiles(at: urls, into: store) { status in
                                importProgressText = status
                            }
                            isImportingGPX = false
                            importProgressText = nil
                            tagger.enqueue()
                            if let err = s.errorMessage {
                                alertMessage = "GPX 导入未成功：\(err)"
                            } else {
                                alertMessage = "导入完成：共解析 \(s.totalPoints) 个点，新增 \(s.addedChunks) 段轨迹、\(s.addedStays) 个地点（跳过重复 \(s.skippedDuplicates) 项）。"
                            }
                        } else {
                            if let first = urls.first {
                                if !store.chunks.isEmpty || !store.stays.isEmpty {
                                    let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("wt16-pending-restore-\(UUID().uuidString).sqlite")
                                    try? FileManager.default.removeItem(at: tempCopy)
                                    if (try? FileManager.default.copyItem(at: first, to: tempCopy)) != nil {
                                        pendingBackupURL = tempCopy
                                        showRestoreModeDialog = true
                                    } else {
                                        pendingBackupURL = first
                                        showRestoreModeDialog = true
                                    }
                                } else {
                                    runOverwriteRestore(from: first)
                                }
                            } else {
                                alertMessage = "未选择任何备份文件。"
                            }
                        }
                    }
                }
            }
            .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .sheet(item: $shareFileItem) { item in
                NativeActivityShareSheet(items: [item.url])
            }
            .confirmationDialog("选择备份恢复方式", isPresented: $showRestoreModeDialog, titleVisibility: .visible) {
                Button("合并恢复（保留本机今日与已有记录）") {
                    if let url = pendingBackupURL {
                        let res = store.mergeBackup(from: url)
                        if res.success {
                            engine.reloadAfterRestore()
                            tagger.enqueue()
                        }
                        alertMessage = res.summary
                        pendingBackupURL = nil
                    }
                }
                Button("完全覆盖恢复（清空本机并替换）", role: .destructive) {
                    if let url = pendingBackupURL {
                        runOverwriteRestore(from: url)
                        pendingBackupURL = nil
                    }
                }
                Button("取消", role: .cancel) {
                    pendingBackupURL = nil
                }
            } message: {
                Text("当前设备已有轨迹或地点记录。推荐使用「合并恢复」，避免覆盖今天刚记录的轨迹。")
            }
            .confirmationDialog("删除所有数据？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("删除所有数据", role: .destructive) {
                    store.deleteAllData()
                    engine.reloadAfterClear()
                    shareFileItem = nil
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("所有轨迹、地点、旅程和隐私区域都会从这台设备永久删除，且无法恢复。")
            }
            .onAppear {
                motionAuthStatus = CMPedometer.authorizationStatus()
            }
        }
    }

    // MARK: - 1. Account Card

    private var accountSection: some View {
        Section {
            Button {
                showProfileEdit = true
            } label: {
                HStack(spacing: 14) {
                    ProfileAvatarView(size: 58, fontSize: 26)
                        .overlay(Circle().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(profileName.nilIfEmpty ?? "漫迹旅人")
                            .font(.title3.weight(.semibold))
                            .foregroundColor(.primary)
                        Text(profileSubtitle.nilIfEmpty ?? "设置头像、名字和个人信息")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                        Label("本地数据模式 · iOS 16", systemImage: "iphone")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 2. Language

    private var languageSection: some View {
        Section {
            Picker(selection: $appLanguage) {
                Text("跟随系统").tag("system")
                Text("简体中文").tag("zh-Hans")
                Text("English").tag("en")
            } label: {
                Label("语言", systemImage: "globe")
            }
            Toggle(isOn: $hapticsEnabled) {
                Label("触感反馈", systemImage: "iphone.radiowaves.left.and.right")
            }
            .onChange(of: hapticsEnabled) { enabled in
                if enabled { Haptics.selection() }
            }
        } footer: {
            Text("系统权限弹窗的语言会在下次打开 App 时更新。关闭触感反馈后，全应用按钮与交互震动都会停止。")
        }
    }

    // MARK: - 2.5 Memory & Place Categories

    private var memorySection: some View {
        Section {
            Toggle(isOn: $showOnThisDay) {
                Label("显示「那年今日」", systemImage: "clock.arrow.circlepath")
            }
            .onChange(of: showOnThisDay) { enabled in
                if enabled { Haptics.selection() }
            }
            NavigationLink {
                PlaceCategoryPreferencesView()
            } label: {
                Label("地点类型管理", systemImage: "tag.fill")
            }
        } footer: {
            Text("在「今天」页顶部展示往年今日的足迹回忆，并可自定义地点类型名称、图标、配色与主菜单顺序（支持本地备份恢复）。")
        }
    }

    // MARK: - 3. Passport Style (4 Miniature Covers)

    private var passportStyleSection: some View {
        Section {
            HStack(spacing: 14) {
                ForEach(PassportTheme.allCases) { item in
                    let isSelected = passportTheme == item
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                            passportThemeRaw = item.rawValue
                        }
                    } label: {
                        VStack(spacing: 7) {
                            miniPassportCover(item, selected: isSelected)
                                .frame(width: 56, height: 78)
                                .scaleEffect(isSelected ? 1.05 : 0.96)
                                .shadow(color: .black.opacity(isSelected ? 0.28 : 0.14), radius: isSelected ? 7 : 3, y: 3)
                            Text(item.title)
                                .font(.caption.weight(isSelected ? .bold : .regular))
                                .foregroundColor(isSelected ? .primary : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 8)
        } header: {
            Text("护照样式")
        } footer: {
            Text("封面和内页的纸张、底纹会一起换。")
        }
    }

    private func miniPassportCover(_ theme: PassportTheme, selected: Bool) -> some View {
        let shape = BookCornerRect(topLeading: 2, bottomLeading: 2, bottomTrailing: 6, topTrailing: 6)
        return ZStack {
            shape.fill(theme.leather)
            VStack(spacing: 3) {
                Text("护照")
                    .font(.system(size: 7.5, weight: .semibold))
                    .tracking(1.5)
                Text("PASSPORT")
                    .font(.system(size: 4.5, weight: .medium, design: .serif))
                    .tracking(0.8)
                ZStack {
                    Circle().stroke(lineWidth: 0.7)
                    Image(systemName: theme.emblem)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 13, height: 13)
                }
                .frame(width: 24, height: 24)
                .padding(.vertical, 2)
                Text("漫迹")
                    .font(.system(size: 5, weight: .semibold))
                    .tracking(1)
            }
            .foregroundStyle(theme.foilGradient)
            Rectangle()
                .fill(Color.black.opacity(0.22))
                .frame(width: 2.5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .clipShape(shape)
        .overlay {
            if selected {
                shape.stroke(Color.accentColor, lineWidth: 2)
            }
        }
    }

    // MARK: - 4. Tracking

    private var trackingSection: some View {
        Section {
            Picker(selection: $engine.isEnabled) {
                Text("全天自动").tag(true)
                Text("仅手动").tag(false)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "location.fill")
                        .foregroundColor(.blue)
                        .frame(width: 24)
                    Text("记录方式")
                }
            }
            .onChange(of: engine.isEnabled) { _ in
                Haptics.medium()
            }

            LabeledContent {
                HStack(spacing: 8) {
                    if engine.isEnabled && engine.currentLocation != nil {
                        GPSSignalBadge(location: engine.currentLocation)
                    }
                    Text(statusText).foregroundColor(.secondary)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundColor(.blue)
                        .frame(width: 24)
                    Text("当前状态")
                }
            }

            if engine.isEnabled {
                Picker(selection: $engine.precision) {
                    ForEach(LocationEngine.Precision.allCases) { p in
                        Text(p.title).tag(p)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "scope")
                            .foregroundColor(.blue)
                            .frame(width: 24)
                        Text("记录精度")
                    }
                }
                .onChange(of: engine.precision) { _ in
                    Haptics.selection()
                }

                Picker(selection: $engine.defaultFenceRadius) {
                    Text("自动（均衡150m/精细80m）").tag(0.0)
                    Text("50 米").tag(50.0)
                    Text("80 米").tag(80.0)
                    Text("100 米").tag(100.0)
                    Text("150 米").tag(150.0)
                    Text("200 米").tag(200.0)
                    Text("300 米").tag(300.0)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "circle.dashed")
                            .foregroundColor(.indigo)
                            .frame(width: 24)
                        Text("默认围栏半径")
                    }
                }
                .onChange(of: engine.defaultFenceRadius) { _ in
                    Haptics.selection()
                }

                if engine.precision != .battery {
                    Toggle(isOn: $engine.shortRangeWakeEnabled) {
                        HStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .foregroundColor(.teal)
                                .frame(width: 24)
                            Text("近距离地点防漏")
                        }
                    }
                    .onChange(of: engine.shortRangeWakeEnabled) { enabled in
                        if enabled { Haptics.selection() }
                    }
                }
            }

            if engine.isPaused {
                Button {
                    engine.resume()
                } label: {
                    Label(engine.isPausedIndefinitely ? "继续记录" : "恢复记录", systemImage: "play.circle")
                }
            }

            if engine.activeTrip != nil {
                Label("手动记录进行中，使用高精度定位", systemImage: "record.circle")
                    .foregroundColor(.orange)
            }

            NavigationLink {
                LocationDiagnosticsView()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "bolt.batteryblock.fill")
                        .foregroundColor(.green)
                        .frame(width: 24)
                    Text("定位与耗电诊断")
                    Spacer()
                    Text(engine.isUpdatingGPS ? "GPS 运行中" : (engine.isShortRangePatrol ? "短距巡检中" : (engine.isSettled ? "围栏休眠中" : "低功耗")))
                        .font(.caption)
                        .foregroundColor(engine.isUpdatingGPS ? .orange : (engine.isShortRangePatrol ? .teal : .secondary))
                }
            }
        } header: {
            Text("记录")
        } footer: {
            Text(precisionFooter)
        }
    }

    // MARK: - 5. Notifications

    private var notificationsSection: some View {
        Section {
            Toggle(isOn: $notifyArrivals) {
                Label("第一次到达新地方", systemImage: "mappin.and.ellipse")
            }
            Toggle(isOn: $notifyMilestones) {
                Label("达成里程碑", systemImage: "flag.checkered")
            }
            Toggle(isOn: $notifyWeekly) {
                Label("每周一回顾上周", systemImage: "calendar")
            }
        } header: {
            Text("通知")
        } footer: {
            Text("第一次到达新的国家、省份或城市，达成里程碑，以及每周一早上回顾上周。通知在手机上生成，不经过任何服务器。")
        }
    }

    // MARK: - 6. Permissions & Local Backup

    private var permissionsSection: some View {
        Section("权限与备份") {
            permissionRow(
                title: "位置",
                symbol: "location.circle.fill",
                tint: .blue,
                value: locationText,
                needsAction: !engine.hasAnyPermission || (engine.isEnabled && !engine.hasAlwaysPermission) || !engine.isPreciseLocation
            ) {
                switch engine.authorization {
                case .notDetermined: engine.requestWhenInUse()
                case .authorizedWhenInUse: engine.requestAlways()
                default: openSystemSettings()
                }
            }

            permissionRow(
                title: "运动与步数",
                symbol: "figure.walk.circle.fill",
                tint: .pink,
                value: motionAuthText,
                needsAction: motionAuthStatus != .authorized
            ) {
                requestOrOpenMotion()
            }

            permissionRow(
                title: "照片（时间线）",
                symbol: "photo.circle.fill",
                tint: .orange,
                value: photosAuthText,
                needsAction: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .denied
            ) {
                if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                    Task { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
                } else {
                    openSystemSettings()
                }
            }

            Button {
                Haptics.selection()
                if let url = store.exportBackupFile() {
                    shareFileItem = ShareFileItem(url: url)
                } else {
                    alertMessage = "导出本地数据库失败，请稍后重试。"
                }
            } label: {
                HStack {
                    Label {
                        Text("本地数据库备份").foregroundColor(.primary)
                    } icon: {
                        Image(systemName: "icloud.fill").foregroundColor(.blue)
                    }
                    Spacer()
                    Text("导出 .sqlite")
                        .font(.subheadline)
                        .foregroundColor(.blue)
                }
            }

            Button {
                activePicker = .backup
            } label: {
                Label("从备份文件恢复数据库", systemImage: "arrow.triangle.2.circlepath.icloud")
            }
        }
    }

    // MARK: - 6.5 Photos Filter

    private var photosSection: some View {
        Section {
            Toggle(isOn: $photosLocatedOnly) {
                Label("只显示带位置信息的照片", systemImage: "mappin.circle.fill")
            }
            .onChange(of: photosLocatedOnly) { _ in
                Task { await StintPhotoFetcher.shared.invalidateCaches() }
            }
        } footer: {
            Text("打开后，没有位置信息的图片（比如下载或保存的图片）不会出现在时间线、地点和旅程里。如果相机关闭了定位，拍的照片也没有位置，同样不会显示。")
        }
    }

    // MARK: - 7. Privacy Zones

    private var privacyZonesSection: some View {
        Section {
            if store.privacyZones.isEmpty {
                Text("还没有隐私区域")
                    .foregroundColor(.secondary)
            } else {
                ForEach(store.privacyZones) { zone in
                    Label(zone.name, systemImage: "eye.slash")
                }
                .onDelete { offsets in
                    let ids = offsets.compactMap { store.privacyZones.indices.contains($0) ? store.privacyZones[$0].id : nil }
                    for id in ids {
                        store.deletePrivacyZone(id: id)
                    }
                }
            }
        } header: {
            Text("隐私区域")
        } footer: {
            Text("在地点详情里打开“分享和导出时隐藏这里”即可添加，左滑可以删除。隐私区域内的轨迹不会出现在分享图片和 GPX 文件里。")
        }
    }

    // MARK: - 8. Data Management

    private var failedStaysCount: Int {
        store.stays.filter { Self.isUnresolvedStay($0) }.count
    }

    fileprivate static func isUnresolvedStay(_ stay: Stay) -> Bool {
        if stay.tagState == .failed { return true }
        if stay.customName == nil && (stay.countryCode == nil || (stay.city == nil && stay.placeName == nil)) {
            return true
        }
        return false
    }

    private var dataSection: some View {
        Section {
            LabeledContent {
                Text("\(store.chunks.count)").monospacedDigit().foregroundColor(.secondary)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "point.topleft.down.curvedto.point.filled.bottomright.up")
                        .foregroundColor(.blue)
                        .frame(width: 24)
                    Text("轨迹片段")
                }
            }

            LabeledContent {
                Text("\(store.stays.count)").monospacedDigit().foregroundColor(.secondary)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "mappin.and.ellipse")
                        .foregroundColor(.pink)
                        .frame(width: 24)
                    Text("到访记录")
                }
            }

            LabeledContent {
                Text("\(store.trips.count)").monospacedDigit().foregroundColor(.secondary)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "suitcase.rolling.fill")
                        .foregroundColor(.indigo)
                        .frame(width: 24)
                    Text("旅程与记录")
                }
            }

            Button {
                Haptics.selection()
                if let url = GPXExporter.export(
                    chunks: store.chunks,
                    stays: store.stays,
                    privacyZones: store.privacyZones
                ) {
                    shareFileItem = ShareFileItem(url: url)
                }
            } label: {
                Label("导出全部轨迹（GPX）", systemImage: "square.and.arrow.up")
            }
            .disabled(store.chunks.isEmpty && store.stays.isEmpty)

            NavigationLink {
                CalendarExportView()
            } label: {
                Label {
                    Text("导出至日历")
                } icon: {
                    Image(systemName: "calendar")
                        .foregroundColor(.red)
                        .frame(width: 24)
                }
            }

            Button {
                activePicker = .gpx
            } label: {
                HStack {
                    Label("导入 GPX 文件", systemImage: "square.and.arrow.down")
                    Spacer()
                    if isImportingGPX {
                        ProgressView()
                    } else if let status = importProgressText {
                        Text(status).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .disabled(isImportingGPX)

            Toggle(isOn: $autoImportPhotos) {
                Label("自动获取新增照片", systemImage: "photo.on.rectangle.angled")
            }
            .onChange(of: autoImportPhotos) { enabled in
                if enabled {
                    Task {
                        await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger, force: true)
                    }
                }
            }

            Button {
                showPhotoImport = true
            } label: {
                Label("重新从相册导入", systemImage: "photo.stack")
            }

            NavigationLink {
                FailedTaggedStaysView()
            } label: {
                HStack {
                    Label("识别失败 / 未命名地点", systemImage: "exclamationmark.triangle")
                    Spacer()
                    Text("\(failedStaysCount)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(failedStaysCount > 0 ? .orange : .secondary)
                }
            }

            Button {
                retagged = true
                tagger.retryFailed()
                tagger.enqueue()
            } label: {
                HStack(spacing: 8) {
                    Label {
                        if tagger.isTagging {
                            Text(tagger.progressText ?? "正在识别地点（剩余 \(tagger.pendingCount) 条）…")
                                .foregroundColor(.primary)
                        } else if retagged && tagger.pendingCount == 0 {
                            Text("地点识别已完成")
                                .foregroundColor(.green)
                        } else {
                            Text("重新识别未命名的地点")
                        }
                    } icon: {
                        if tagger.isTagging {
                            ProgressView()
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: (retagged && tagger.pendingCount == 0) ? "checkmark.circle.fill" : "arrow.clockwise")
                                .foregroundColor((retagged && tagger.pendingCount == 0) ? .green : .blue)
                        }
                    }
                    Spacer()
                    if tagger.isTagging && tagger.pendingCount > 0 {
                        Text("剩 \(tagger.pendingCount) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }
            .disabled(tagger.isTagging)

            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label("删除所有数据", systemImage: "trash")
            }
        } header: {
            Text("数据")
        } footer: {
            Text("开启“自动获取新增照片”后，每次打开或切回 App 时会自动增量导入（仅检查新照片元数据，冷却 5 分钟，几乎不耗电）。识别区域进度按 10km 网格合并计数。")
        }
    }

    // MARK: - 9. About

    private var aboutSection: some View {
        Section {
            NavigationLink {
                LocalPrivacyPolicyView()
            } label: {
                Label("隐私政策", systemImage: "hand.raised.fill")
            }

            LabeledContent("版本", value: appVersionText)
        } header: {
            Text("关于")
        } footer: {
            Text("漫迹 Waytrace · iOS 16 适配版")
                .font(.caption2)
                .foregroundColor(Color(.tertiaryLabel))
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
        }
    }

    // MARK: - Helpers

    private func permissionRow(
        title: String,
        symbol: String,
        tint: Color,
        value: String,
        needsAction: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Label {
                    Text(title)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } icon: {
                    Image(systemName: symbol).foregroundColor(tint)
                }
                Spacer(minLength: 8)
                Text(value)
                    .foregroundColor(needsAction ? .orange : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
        }
        .buttonStyle(.plain)
    }

    private var motionAuthText: String {
        guard CMPedometer.isStepCountingAvailable() else { return "此设备不支持" }
        switch motionAuthStatus {
        case .authorized: return "已允许"
        case .denied, .restricted: return "未允许"
        case .notDetermined: return "轻点授权"
        @unknown default: return "去设置"
        }
    }

    private func requestOrOpenMotion() {
        guard CMPedometer.isStepCountingAvailable() else {
            alertMessage = "当前设备不支持运动协处理器计步。"
            return
        }
        if motionAuthStatus == .notDetermined {
            let pedometer = CMPedometer()
            let now = Date()
            let start = Calendar.current.startOfDay(for: now)
            pedometer.queryPedometerData(from: start, to: now) { _, _ in
                Task { @MainActor in
                    self.motionAuthStatus = CMPedometer.authorizationStatus()
                }
            }
        } else {
            openSystemSettings()
        }
    }

    private var precisionFooter: String {
        guard engine.isEnabled else {
            return "仅手动：只在你从“今天”页开始记录时使用位置，结束后完全不定位。不需要“始终允许”位置权限。"
        }
        var text = engine.precision.subtitle
        if engine.precision != .battery {
            if engine.shortRangeWakeEnabled {
                text += " 已开启「近距离地点防漏」：休眠期保持 100m 低功耗巡检，适合相距 100~200 米的近距离通勤。"
            } else {
                text += " 若两个常用地点相距小于 200 米且后台不唤醒，可开启「近距离地点防漏」。"
            }
        }
        return text
    }

    private var locationText: String {
        switch engine.authorization {
        case .authorizedAlways:
            return engine.isPreciseLocation ? "始终允许" : "精确位置已关闭"
        case .authorizedWhenInUse:
            return "使用期间"
        case .denied:
            return "已拒绝"
        case .restricted:
            return "受限制"
        default:
            return "未设置"
        }
    }

    private var statusText: String {
        if engine.isPaused && engine.activeTrip == nil { return "已暂停" }
        guard engine.isEnabled || engine.activeTrip != nil else { return "未在记录" }
        switch engine.activity {
        case .moving: return "移动中"
        case .stationary: return "静止"
        case .starting: return "启动中"
        case .unavailable: return "无法定位"
        case .off: return "等待权限"
        }
    }

    private var photosAuthText: String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return "全部照片"
        case .limited: return "部分照片"
        case .denied, .restricted: return "未允许"
        default: return "未开启"
        }
    }

    private var appVersionText: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.6"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "16"
        return "\(ver) (\(build))"
    }

    private func runOverwriteRestore(from url: URL) {
        let res = store.restoreBackup(from: url)
        if res.success {
            engine.reloadAfterRestore()
            tagger.enqueue()
            let base = "数据库已覆盖恢复：共载入 \(store.chunks.count) 段轨迹、\(store.stays.count) 个地点、\(store.trips.count) 段旅程"
            if let extras = res.errorMessage, !extras.isEmpty {
                alertMessage = "\(base)，并同步恢复了 \(extras)。"
            } else {
                alertMessage = "\(base)。"
            }
        } else {
            alertMessage = res.errorMessage ?? "恢复失败，请确认选择的是有效的 Waytrace16-Backup.sqlite 文件。"
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - Profile Editor Sheet

private struct ProfileEditorSheet: View {
    @Binding var name: String
    @Binding var subtitle: String
    @Binding var nationalityCode: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var avatarStore = ProfileAvatarStore.shared
    @State private var selectedPhotoItem: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let hasAvatar = avatarStore.avatarImage != nil
                    VStack(spacing: 12) {
                        ProfileAvatarView(size: 84, fontSize: 36)
                            .overlay(Circle().stroke(Color.primary.opacity(0.10), lineWidth: 1))
                            .shadow(color: .black.opacity(0.10), radius: 6, y: 3)

                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            Label(hasAvatar ? "更换头像照片" : "选择头像照片", systemImage: "photo.on.rectangle")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if hasAvatar {
                            Button("恢复默认首字头像", role: .destructive) {
                                Haptics.selection()
                                avatarStore.removeAvatar()
                            }
                            .font(.footnote)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .listRowBackground(Color.clear)

                Section("个人资料") {
                    TextField("昵称（未设照片时显示首字）", text: $name)
                    TextField("个人简介 / 签名", text: $subtitle)
                }
                Section {
                    CountryPickerRow(
                        title: "国籍",
                        selection: $nationalityCode,
                        leading: [CountryChoice(code: "", flag: "", name: "自动（停留最久的国家）")]
                    )
                } footer: {
                    Text("用于护照页判断本国与出入境章。选择“自动”时按停留最久的国家计算。")
                }
            }
            .navigationTitle("编辑个人资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.selection()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onChange(of: selectedPhotoItem) { newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self) {
                        await MainActor.run {
                            avatarStore.save(imageData: data)
                            Haptics.success()
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Built-in Privacy Policy View

private struct LocalPrivacyPolicyView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("你的足迹只属于你")
                    .font(.title3.bold())
                Text("漫迹16 所有轨迹、停留地点、旅程笔记、护照与签证信息均完全保存在你的设备本地数据库中，不会上传到任何第三方服务器。")
                Text("相册导入与签证识别均在手机本地完成，照片本身不会被上传或复制出系统相册。")
                Text("当你手动使用“导出 GPX”或“本地数据库备份”时，文件仅由你主动决定分享或保存位置。")
            }
            .font(.body)
            .foregroundColor(.primary.opacity(0.88))
            .padding(20)
        }
        .navigationTitle("隐私政策")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Native UIDocumentPickerViewController with `asCopy: true`:
/// 100% reliable on iOS 16 inside sheets & TrollStore (no security-scope or iCloud permission failures).
// MARK: - Failed / Unresolved Photo & Location Stays Manager

private struct FailedTaggedStaysView: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger
    @State private var editingStay: Stay?

    private var failedStays: [Stay] {
        store.stays
            .filter { SettingsView.isUnresolvedStay($0) }
            .sorted { $0.arrival > $1.arrival }
    }

    var body: some View {
        Group {
            if failedStays.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 44))
                        .foregroundColor(.green)
                    Text("没有识别失败的地点")
                        .font(.headline)
                    Text("所有定位与相册足迹都已成功识别或手动命名。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
            } else {
                List {
                    Section {
                        ForEach(failedStays) { stay in
                            Button {
                                editingStay = stay
                            } label: {
                                FailedStayRow(stay: stay)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.deleteStay(id: stay.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        Text("共 \(failedStays.count) 条 · 点击可手动命名或删除")
                    } footer: {
                        Text("多为海上、偏远无网络区域或海外坐标超出离线边界的照片，点击即可手动填写地点名称，或左滑删除。")
                    }
                }
            }
        }
        .navigationTitle("识别失败的地点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !failedStays.isEmpty {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("重试识别") {
                        tagger.retryFailed()
                    }
                    .disabled(tagger.isTagging)
                }
            }
        }
        .sheet(item: $editingStay) { stay in
            StayDetailSheet(stay: stay)
        }
    }
}

private struct FailedStayRow: View {
    let stay: Stay
    @State private var thumb: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(.tertiarySystemFill)
                    Image(systemName: stay.isFromPhotos ? "photo" : "mappin.slash")
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(stay.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(stay.isFromPhotos ? "相册" : "定位")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(stay.isFromPhotos ? .pink : .blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((stay.isFromPhotos ? Color.pink : Color.blue).opacity(0.12), in: Capsule())
                }
                Text("\(Formatters.dayTitle(stay.arrival)) \(Formatters.timeHM(stay.arrival))")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                Text(String(format: "%.4f, %.4f", stay.latitude, stay.longitude))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(Color(.tertiaryLabel))
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.vertical, 2)
        .task(id: stay.id) {
            let items = await StintPhotoFetcher.shared.stayPhotoItems(for: stay)
            thumb = items.first?.thumbnail
        }
    }
}

private struct NativeDocumentPicker: UIViewControllerRepresentable {
    let allowMultiple: Bool
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = allowMultiple
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

private struct NativeActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Location & Battery Diagnostics Panel

private struct LocationDiagnosticsView: View {
    @EnvironmentObject private var engine: LocationEngine
    @EnvironmentObject private var tagger: PlaceTagger
    @State private var snapshot: LocationDiagnostics = LocationDiagnostics.empty()
    @State private var showResetConfirm = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Form {
            liveStatusSection
            todaySummarySection
            modeBreakdownSection
            eventLogSection
        }
        .navigationTitle("定位与耗电诊断")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    Haptics.selection()
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                Button {
                    Haptics.selection()
                    showResetConfirm = true
                } label: {
                    Image(systemName: "trash")
                }
            }
        }
        .confirmationDialog("重置今日诊断统计？", isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("重置统计", role: .destructive) {
                engine.resetDiagnostics()
                refresh()
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear { refresh() }
    }

    private var liveStatusSection: some View {
        Section {
            LabeledContent("GPS 芯片状态") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(engine.isUpdatingGPS ? Color.orange : (engine.isShortRangePatrol ? Color.teal : (engine.isSettled ? Color.green : Color.secondary)))
                        .frame(width: 8, height: 8)
                    Text(engine.isUpdatingGPS ? "连续定位中" : (engine.isShortRangePatrol ? "短距巡检中（低功耗）" : (engine.isSettled ? "已关闭（围栏休眠）" : "已关闭")))
                        .foregroundColor(engine.isUpdatingGPS ? .orange : (engine.isShortRangePatrol ? .teal : .primary))
                }
            }
            LabeledContent("当前围栏半径", value: engine.currentActiveFenceRadiusLabel)
            LabeledContent("当前期望精度", value: engine.currentAccuracyLabel)
            LabeledContent("距离过滤阈值", value: engine.currentDistanceFilterLabel)
            LabeledContent("系统自动暂停", value: engine.pausesAutomaticallyEnabled ? "已开启" : "已关闭")
            LabeledContent("后台监听源") {
                Text("围栏 \(engine.activeFenceCount) · 显著位置\(engine.isMonitoringSignificant ? "开" : "关") · 到访\(engine.isMonitoringVisits ? "开" : "关")")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            LabeledContent("待解析停留点") {
                Text("\(tagger.pendingCount) 条\(tagger.isTagging ? "（解析中）" : "")")
                    .monospacedDigit()
                    .foregroundColor(tagger.pendingCount > 0 ? .orange : .secondary)
            }
            if engine.isRecording {
                Button {
                    Haptics.medium()
                    engine.checkOutOfFenceNow()
                    refresh()
                } label: {
                    Label("立即检测当前位置 / 唤醒定位", systemImage: "location.magnifyingglass")
                }
            }
        } header: {
            Text("实时定位引擎")
        } footer: {
            Text("静止 4 分钟（均衡）或系统判定静止后，GPS 芯片状态应自动变为“已关闭（围栏休眠）”。后台状态下已屏蔽相册批量反地理编码，防止额外唤醒耗电。")
        }
    }

    private var todaySummarySection: some View {
        Section {
            LabeledContent("连续 GPS 累计开启", value: formatDuration(snapshot.gpsActiveSeconds))
            LabeledContent("围栏休眠累计时长", value: formatDuration(snapshot.settledSeconds))
            LabeledContent("定位回调 / 落盘点数") {
                Text("\(snapshot.totalLocationCallbacks) 次 / \(snapshot.totalSavedPoints) 点")
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            LabeledContent("休眠与唤醒计数") {
                Text("系统暂停 \(snapshot.systemPauseCount) · 出围栏 \(snapshot.fenceExitCount) · 到访 \(snapshot.visitCallbackCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("今日耗电代理指标（\(snapshot.dayKey)）")
        } footer: {
            Text("连续 GPS 开启时长与定位回调次数是决定后台耗电的核心指标。切换省电/均衡/精细各测一天，即可对比真实差异。")
        }
    }

    private var modeBreakdownSection: some View {
        let rows: [(key: String, title: String)] = [
            ("battery", "省电模式"),
            ("balanced", "均衡模式"),
            ("precise", "精细模式"),
            ("manual", "手动记录")
        ]
        return Section("按模式对比（今日）") {
            ForEach(rows, id: \.key) { row in
                let usage = snapshot.modeStats[row.key] ?? LocationModeUsage()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(row.title)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("GPS \(formatDuration(usage.gpsSeconds))")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(usage.gpsSeconds > 0 ? .orange : .secondary)
                    }
                    Text("唤醒 \(usage.wakeEvents) 次 · 回调 \(usage.locationCallbacks) 次 · 存点 \(usage.savedPoints) 个")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var eventLogSection: some View {
        Section {
            if snapshot.recentEvents.isEmpty {
                Text("今日暂无定位状态流转记录")
                    .foregroundColor(.secondary)
            } else {
                ForEach(snapshot.recentEvents) { event in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(event.kind)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(eventColor(for: event.kind))
                            Spacer()
                            if let pct = event.batteryPercent {
                                Text("\(pct)%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Text(Self.timeFormatter.string(from: event.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        Text(event.detail)
                            .font(.caption)
                            .foregroundColor(.primary.opacity(0.85))
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("最近状态流转（最多 40 条）")
        }
    }

    private func refresh() {
        snapshot = engine.diagnosticsSnapshot()
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) 秒" }
        let mins = total / 60
        let secs = total % 60
        if mins < 60 { return secs == 0 ? "\(mins) 分钟" : "\(mins) 分 \(secs) 秒" }
        let hrs = mins / 60
        let remMins = mins % 60
        return "\(hrs) 小时 \(remMins) 分"
    }

    private func eventColor(for kind: String) -> Color {
        switch kind {
        case "进入休眠", "恢复休眠", "系统暂停", "巡航省电", "省电监听": return .green
        case "启动 GPS", "离开围栏", "手动记录": return .orange
        default: return .blue
        }
    }
}

// MARK: - 地点类型管理页（自定义类型 + 自定义名称/图标/颜色 + 主菜单排序 + 安全删除迁移）

private enum PlaceCategorySectionKind: Equatable {
    case kind
    case group(PlaceCategoryGroup)
}

private struct PlaceCategoryPrefsSection: Identifiable {
    let kind: PlaceCategorySectionKind
    let title: String
    let entries: [PlaceTypeEntry]
    var id: String { title }
}

private enum CategoryEditorTarget: Identifiable {
    case create
    case editCustom(CustomPlaceCategory)
    case editBuiltIn(String)

    var id: String {
        switch self {
        case .create: return "create"
        case .editCustom(let c): return "custom.\(c.id)"
        case .editBuiltIn(let raw): return "builtin.\(raw)"
        }
    }
}

private struct PendingCustomDelete: Identifiable {
    let category: CustomPlaceCategory
    let stayCount: Int
    let ruleCount: Int
    var id: String { category.id }
    var isInUse: Bool { stayCount > 0 || ruleCount > 0 }
}

/// 自定义「地点类型」管理页：支持新建自定义类型、修改任意类型名称/图标/颜色、无需点编辑直接拖动原生三道杠排序（主菜单/自定义/全部内置类型），并纳入本地 SQLite 备份
struct PlaceCategoryPreferencesView: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared

    @State private var editorTarget: CategoryEditorTarget?
    @State private var pendingDelete: PendingCustomDelete?
    @State private var reassigningCategory: CustomPlaceCategory?
    @State private var showResetPinnedConfirm = false
    @State private var showResetStylesConfirm = false
    @State private var showResetOrderConfirm = false

    private var allSections: [PlaceCategoryPrefsSection] {
        var sections: [PlaceCategoryPrefsSection] = [
            PlaceCategoryPrefsSection(kind: .kind, title: "个人与常用", entries: prefs.orderedKindEntries),
        ]
        for group in PlaceCategoryGroup.allCases {
            sections.append(PlaceCategoryPrefsSection(kind: .group(group), title: group.title, entries: prefs.orderedEntries(in: group)))
        }
        return sections
    }

    var body: some View {
        Form {
            // 1. 主菜单置顶区（原生三道杠直接拖动排序 / 点击编辑样式 / 点减号取消置顶）
            Section {
                ForEach(prefs.pinnedEntries) { entry in
                    HStack(spacing: 12) {
                        Button {
                            Haptics.selection()
                            openEditor(for: entry.id)
                        } label: {
                            HStack(spacing: 12) {
                                categoryBadge(symbol: entry.symbol, tint: entry.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(entry.title)
                                            .foregroundColor(.primary)
                                        if entry.isCustom {
                                            tagPill("自定义", color: .accentColor)
                                        } else if prefs.hasOverride(for: entry.id) {
                                            tagPill("已改", color: .orange)
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if prefs.pinned.count > 1 {
                            Button {
                                Haptics.selection()
                                prefs.togglePin(entry.id)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .font(.body)
                                    .foregroundColor(Color(.tertiaryLabel))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消置顶")
                        }
                    }
                }
                .onMove { source, destination in
                    prefs.move(from: source, to: destination)
                }
                .deleteDisabled(true)
            } header: {
                Text("主菜单常用类型（\(prefs.pinned.count)）")
            } footer: {
                Text("按住右侧三道杠可直接拖动排序，点击名称可改名/图标/颜色，点减号取消置顶（至少保留 1 项）。所有配置都会随本地数据库一起备份。")
            }

            // 2. 我的自定义类型区（支持新建、直接拖动排序、编辑、置顶、长按或进入详情安全删除）
            Section {
                if prefs.customCategories.isEmpty {
                    Button {
                        Haptics.selection()
                        editorTarget = .create
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("新建自定义类型")
                                    .font(.body.weight(.medium))
                                    .foregroundColor(.primary)
                                Text("比如「老家」「健身房」「钓点」「客户公司」")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(prefs.customCategories) { custom in
                        HStack(spacing: 12) {
                            Button {
                                Haptics.selection()
                                editorTarget = .editCustom(custom)
                            } label: {
                                HStack(spacing: 12) {
                                    categoryBadge(symbol: custom.symbol, tint: custom.tint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(custom.title)
                                            .foregroundColor(.primary)
                                        let used = usageCount(for: custom.id)
                                        if used.stays > 0 || used.rules > 0 {
                                            Text("已用于 \(used.stays) 条记录")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                Haptics.selection()
                                prefs.togglePin(custom.id)
                            } label: {
                                Image(systemName: prefs.isPinned(custom.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundColor(prefs.isPinned(custom.id) ? .accentColor : Color(.tertiaryLabel))
                            }
                            .buttonStyle(.plain)
                        }
                        .contextMenu {
                            Button {
                                editorTarget = .editCustom(custom)
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                Haptics.warning()
                                requestDelete(custom)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                    .onMove { source, destination in
                        prefs.moveCustomCategories(from: source, to: destination)
                    }
                    .deleteDisabled(true)

                    Button {
                        Haptics.selection()
                        editorTarget = .create
                    } label: {
                        Label("新建自定义类型", systemImage: "plus")
                    }
                }
            } header: {
                Text("我的自定义类型（\(prefs.customCategories.count)）")
            } footer: {
                Text("按住三道杠可直接调整顺序，点击左侧可修改样式或删除，点右侧圆圈置顶到主菜单；删除时若已有地点使用，可选择迁移到其他类型或清除标记。")
            }

            // 3. 内置类型全列表（原生三道杠直接拖动排序 + 点左侧改样式 + 点右侧置顶）
            ForEach(allSections) { section in
                Section {
                    ForEach(section.entries) { entry in
                        HStack(spacing: 12) {
                            Button {
                                Haptics.selection()
                                editorTarget = .editBuiltIn(entry.id)
                            } label: {
                                HStack(spacing: 12) {
                                    categoryBadge(symbol: entry.symbol, tint: entry.tint)
                                    Text(entry.title)
                                        .foregroundColor(.primary)
                                    if prefs.hasOverride(for: entry.id) {
                                        tagPill("已改", color: .orange)
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                Haptics.selection()
                                prefs.togglePin(entry.id)
                            } label: {
                                Image(systemName: prefs.isPinned(entry.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundColor(prefs.isPinned(entry.id) ? .accentColor : Color(.tertiaryLabel))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .onMove { source, destination in
                        switch section.kind {
                        case .kind:
                            prefs.moveKindEntries(from: source, to: destination)
                        case .group(let group):
                            prefs.moveEntries(in: group, from: source, to: destination)
                        }
                    }
                    .deleteDisabled(true)
                } header: {
                    Text(section.title)
                }
            }

            Section {
            } footer: {
                Text("每个分组都可直接拖动三道杠自定义排序（选择地点类型时同步生效）；点击左侧可改名/图标/配色，点右侧圆圈置顶到主菜单。")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("类型管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Haptics.selection()
                    editorTarget = .create
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("恢复默认主菜单") {
                        Haptics.selection()
                        showResetPinnedConfirm = true
                    }
                    Button("恢复内置类型默认排序") {
                        Haptics.selection()
                        showResetOrderConfirm = true
                    }
                    .disabled(prefs.sectionOrders.isEmpty)
                    Button("恢复内置类型默认样式") {
                        Haptics.selection()
                        showResetStylesConfirm = true
                    }
                    .disabled(prefs.overrides.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $editorTarget) { target in
            PlaceCategoryEditorSheet(target: target) { customToDelete in
                editorTarget = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    requestDelete(customToDelete)
                }
            }
        }
        .sheet(item: $reassigningCategory) { custom in
            ReassignCategorySheet(deleting: custom) { targetID in
                store.reassignCategory(from: custom.id, to: targetID)
                prefs.deleteCustomCategory(id: custom.id)
                Haptics.success()
            }
        }
        .confirmationDialog(
            pendingDelete.map { "删除「\($0.category.title)」？" } ?? "",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { item in
            if item.isInUse {
                Button("迁移到其他类型并删除") {
                    let cat = item.category
                    pendingDelete = nil
                    reassigningCategory = cat
                }
                Button("清除这些地点的类型并删除", role: .destructive) {
                    store.reassignCategory(from: item.category.id, to: nil)
                    prefs.deleteCustomCategory(id: item.category.id)
                    pendingDelete = nil
                    Haptics.success()
                }
            } else {
                Button("删除", role: .destructive) {
                    prefs.deleteCustomCategory(id: item.category.id)
                    pendingDelete = nil
                    Haptics.success()
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { item in
            if item.isInUse {
                Text("当前有 \(item.stayCount) 条停留记录、\(item.ruleCount) 个地点规则正在使用此类型。你可以把它们批量迁移到另一个类型，或直接清除类型标记。")
            } else {
                Text("尚无地点使用此自定义类型，删除后不会影响现有记录。")
            }
        }
        .confirmationDialog("恢复默认主菜单？", isPresented: $showResetPinnedConfirm, titleVisibility: .visible) {
            Button("恢复默认", role: .destructive) {
                prefs.resetToDefault()
                Haptics.success()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将主菜单恢复为默认 8 项，不会删除你的自定义类型。")
        }
        .confirmationDialog("恢复内置类型默认排序？", isPresented: $showResetOrderConfirm, titleVisibility: .visible) {
            Button("恢复默认排序", role: .destructive) {
                prefs.resetSectionOrders()
                Haptics.success()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将「个人与常用」及各内置分组的类型顺序恢复为默认排列，不影响主菜单置顶和自定义样式。")
        }
        .confirmationDialog("恢复内置类型默认样式？", isPresented: $showResetStylesConfirm, titleVisibility: .visible) {
            Button("恢复默认样式", role: .destructive) {
                prefs.clearAllOverrides()
                Haptics.success()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除所有内置类型的自定义名称、图标和颜色，自定义类型不受影响。")
        }
    }

    private func categoryBadge(symbol: String, tint: Color) -> some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.16))
                .frame(width: 30, height: 30)
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(tint)
        }
    }

    private func tagPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func openEditor(for id: String) {
        if let custom = prefs.customCategories.first(where: { $0.id == id }) {
            editorTarget = .editCustom(custom)
        } else {
            editorTarget = .editBuiltIn(id)
        }
    }

    private func usageCount(for categoryID: String) -> (stays: Int, rules: Int) {
        let stays = store.stays.filter { $0.categoryRaw == categoryID }.count
        let rules = store.placeRules.filter { $0.categoryRaw == categoryID }.count
        return (stays, rules)
    }

    private func requestDelete(_ custom: CustomPlaceCategory) {
        let used = usageCount(for: custom.id)
        pendingDelete = PendingCustomDelete(category: custom, stayCount: used.stays, ruleCount: used.rules)
    }
}

// MARK: - 新建 / 编辑地点类型弹窗

private struct PlaceCategoryEditorSheet: View {
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    let target: CategoryEditorTarget
    let onRequestDeleteCustom: (CustomPlaceCategory) -> Void

    @State private var title: String = ""
    @State private var symbol: String = "tag.fill"
    @State private var color: PlaceCategoryColor = .blue
    @State private var pinToMainMenu: Bool = true
    @State private var hasLoaded = false

    private var navTitle: String {
        switch target {
        case .create: return "新建自定义类型"
        case .editCustom: return "编辑自定义类型"
        case .editBuiltIn: return "自定义类型样式"
        }
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(color.color.gradient)
                                .frame(width: 52, height: 52)
                                .shadow(color: color.color.opacity(0.28), radius: 6, y: 3)
                            Image(systemName: symbol)
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "类型名称")
                                .font(.headline)
                            Text("将在时间线、地图大头针与地点详情中生效")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }

                Section("名称") {
                    TextField("输入类型名称（如：健身房、老家、钓点）", text: $title)
                    if case .create = target {
                        Toggle("创建后同时置顶到主菜单", isOn: $pinToMainMenu)
                    }
                }

                Section("颜色") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 12) {
                        ForEach(PlaceCategoryColor.selectableCases) { item in
                            let selected = item == color
                            Button {
                                Haptics.selection()
                                color = item
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(item.color.gradient)
                                        .frame(width: 34, height: 34)
                                    if selected {
                                        Circle()
                                            .strokeBorder(Color.primary, lineWidth: 2.5)
                                            .frame(width: 42, height: 42)
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundColor(.white)
                                    }
                                }
                                .frame(height: 44)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                ForEach(PlaceCategoryPreferences.symbolPalette, id: \.group) { group in
                    Section(group.group) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 10) {
                            ForEach(group.symbols, id: \.self) { sym in
                                let selected = sym == symbol
                                Button {
                                    Haptics.selection()
                                    symbol = sym
                                } label: {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(selected ? color.color.opacity(0.18) : Color(.tertiarySystemFill))
                                            .frame(height: 40)
                                        Image(systemName: sym)
                                            .font(.system(size: 17, weight: .semibold))
                                            .foregroundColor(selected ? color.color : .primary)
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(selected ? color.color : .clear, lineWidth: 1.5)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if case .editBuiltIn(let rawID) = target, prefs.hasOverride(for: rawID) {
                    Section {
                        Button("恢复此类型的默认名称与图标", role: .destructive) {
                            prefs.clearOverride(for: rawID)
                            Haptics.success()
                            dismiss()
                        }
                    }
                }

                if case .editCustom(let custom) = target {
                    Section {
                        Button("删除此自定义类型", role: .destructive) {
                            onRequestDeleteCustom(custom)
                        }
                    }
                }
            }
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        save()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                guard !hasLoaded else { return }
                hasLoaded = true
                switch target {
                case .create:
                    title = ""
                    symbol = "star.fill"
                    color = .blue
                    pinToMainMenu = true
                case .editCustom(let c):
                    title = c.title
                    symbol = c.symbol
                    color = c.colorOption
                case .editBuiltIn(let id):
                    let entry = prefs.entry(for: id)
                    let def = PlaceCategoryPreferences.defaultStyle(for: id)
                    let ov = prefs.overrides[id]
                    title = entry.title
                    symbol = entry.symbol
                    color = ov?.colorOption ?? def.color
                }
            }
        }
    }

    private func save() {
        switch target {
        case .create:
            prefs.addCustomCategory(title: title, symbol: symbol, color: color, pinToMainMenu: pinToMainMenu)
        case .editCustom(let c):
            prefs.updateCustomCategory(id: c.id, title: title, symbol: symbol, color: color)
        case .editBuiltIn(let id):
            prefs.setOverride(for: id, title: title, symbol: symbol, color: color)
        }
        Haptics.success()
        dismiss()
    }
}

// MARK: - 删除自定义类型时的迁移目标选择器

private struct ReassignCategorySheet: View {
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    let deleting: CustomPlaceCategory
    let onSelectTarget: (String) -> Void

    @State private var searchText = ""

    private var candidates: [PlaceTypeEntry] {
        let all = prefs.allReassignCandidates(excluding: deleting.id)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List(candidates) { entry in
                Button {
                    onSelectTarget(entry.id)
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(entry.tint.opacity(0.16))
                                .frame(width: 30, height: 30)
                            Image(systemName: entry.symbol)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(entry.tint)
                        }
                        Text(entry.title)
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                }
            }
            .navigationTitle("迁移「\(deleting.title)」到…")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索目标类型")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
