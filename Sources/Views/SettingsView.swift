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
    @EnvironmentObject private var liveActivity: LiveActivityManager
    @Environment(\.dismiss) private var dismiss

    @AppStorage("wt16.profile.name") private var profileName: String = "漫迹旅人"
    @AppStorage("wt16.profile.subtitle") private var profileSubtitle: String = "记录走过的每一步"
    @AppStorage("wt16.profile.nationality") private var nationalityCode: String = ""
    @AppStorage("wt16.passport.theme") private var passportThemeRaw: String = PassportTheme.obsidian.rawValue
    @AppStorage(Haptics.enabledKey) private var hapticsEnabled: Bool = true
    @AppStorage("wt16.notify.arrivals") private var notifyArrivals: Bool = true
    @AppStorage("wt16.notify.milestones") private var notifyMilestones: Bool = true
    @AppStorage("wt16.notify.weekly") private var notifyWeekly: Bool = true
    @AppStorage(RecordingWatch.settingKey) private var notifyInterruptions: Bool = false
    @AppStorage(PhotoFootprints.autoImportEnabledKey) private var autoImportPhotos: Bool = false
    @AppStorage(StintPhotoFetcher.locatedOnlyKey) private var photosLocatedOnly: Bool = false
    @AppStorage("wt16.onThisDay.enabled") private var showOnThisDay: Bool = true

    private enum ImportKind: Identifiable {
        case gpx, backup, rond
        var id: Int {
            switch self {
            case .gpx: return 0
            case .backup: return 1
            case .rond: return 2
            }
        }
    }

    private struct ShareFileItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct RestoreModeRequest: Identifiable {
        let id = UUID()
        let fileURL: URL
        let originalName: String
        let fileSize: Int64?
    }

    private enum ActiveSheet: Identifiable {
        case profileEdit
        case photoImport
        case addVisit
        case backupExport
        case gpxExport
        case selectiveDelete
        case picker(ImportKind)
        case restoreMode(RestoreModeRequest)
        case share(ShareFileItem)
        case gpxPreview(GPXImporter.Preview)
        case rondPreview(RondImporter.Preview)
        case tidyPreview(TrackTidy.Plan)
        case photoFixPreview([PhotoFootprints.ManualLocationFixCandidate])

        var id: String {
            switch self {
            case .profileEdit: return "profileEdit"
            case .photoImport: return "photoImport"
            case .addVisit: return "addVisit"
            case .backupExport: return "backupExport"
            case .gpxExport: return "gpxExport"
            case .selectiveDelete: return "selectiveDelete"
            case .picker(let kind): return "picker.\(kind.id)"
            case .restoreMode(let req): return "restoreMode.\(req.id.uuidString)"
            case .share(let item): return "share.\(item.id.uuidString)"
            case .gpxPreview(let p): return "gpxPreview.\(p.id.uuidString)"
            case .rondPreview(let p): return "rondPreview.\(p.id.uuidString)"
            case .tidyPreview(let p): return "tidyPreview.\(p.id.uuidString)"
            case .photoFixPreview(let items): return "photoFixPreview.\(items.count)"
            }
        }
    }

    private enum ActiveDialog: Identifiable {
        case clearConfirm

        var id: String { "clearConfirm" }
        var title: String { "删除所有数据？" }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var activeDialog: ActiveDialog?
    @State private var isHandlingDocumentPick = false
    @State private var retagged = false
    @State private var isImportingGPX = false
    @State private var importProgressText: String?
    @State private var isTidyingTracks = false
    @State private var tidyProgressText: String?
    @State private var isScanningPhotoFix = false
    @State private var photoFixProgressText: String?
    @State private var isCalibratingPhotoTimes = false
    @State private var isImportingWorkouts = false
    @State private var workoutProgressText: String?
    @State private var blockingTaskTitle: String?
    @State private var blockingTaskDetail: String?
    @State private var blockingTaskProgress: Double?
    @State private var alertMessage: String?
    @State private var motionAuthStatus: CMAuthorizationStatus = CMPedometer.authorizationStatus()
    @State private var showAllVisits = false

    private var passportTheme: PassportTheme {
        PassportTheme(rawValue: passportThemeRaw) ?? .obsidian
    }

    var body: some View {
        NavigationStack {
            Form {
                diagnosticsSection
                accountSection
                trackingSection
                photosEntrySection
                dataSection
                generalAndPrivacySection
                aboutSection
            }
            .navigationDestination(isPresented: $showAllVisits) {
                AllVisitsView()
            }
            .navigationTitle("设置")
            #if DEBUG
            .debugPerfTrackPage("设置")
            #endif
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
            .sheet(item: $activeSheet, onDismiss: {
                activeSheet = nil
            }) { sheet in
                switch sheet {
                case .profileEdit:
                    ProfileEditorSheet(name: $profileName, subtitle: $profileSubtitle, nationalityCode: $nationalityCode)
                case .photoImport:
                    PhotoImportSheet()
                case .addVisit:
                    AddVisitSheet()
                case .backupExport:
                    BackupExportSheet { url in
                        activeSheet = .share(ShareFileItem(url: url))
                    }
                case .gpxExport:
                    GPXExportSheet { url in
                        activeSheet = .share(ShareFileItem(url: url))
                    }
                case .picker(let kind):
                    NativeDocumentPicker(
                        allowMultiple: kind == .gpx,
                        onPick: { urls in
                            // 同步阶段立即锁定文件处理，彻底消除与 .sheet(onDismiss:) 的异步竞态
                            handlePickedDocuments(kind: kind, urls: urls)
                        },
                        onCancel: {
                            isHandlingDocumentPick = false
                            activeSheet = nil
                        }
                    )
                case .selectiveDelete:
                    SelectiveDeleteSheet { scope, dateRange in
                        if scope.contains(.stays) {
                            tagger.cancelAll()
                        }
                        if scope == .all && dateRange == nil {
                            retagged = false
                            if store.deleteAllData() {
                                engine.reloadAfterClear()
                                alertMessage = "已清空全部本机数据（清空前已自动创建本地快照）。"
                            } else {
                                Haptics.warning()
                                alertMessage = "清空数据时写入本地数据库失败（常见原因：磁盘空间不足或数据库被占用），数据未完全清除，请稍后重试。"
                                return
                            }
                        } else {
                            let removed = store.deleteData(scope: scope, dateRange: dateRange)
                            guard removed.success else {
                                Haptics.warning()
                                alertMessage = "删除所选数据时写入本地数据库失败（常见原因：磁盘空间不足或数据库被占用），数据未完全删除，请稍后重试。"
                                return
                            }
                            engine.reloadAfterRestore()
                            alertMessage = "已删除所选数据（清理 \(removed.chunks) 段轨迹、\(removed.stays) 个地点、\(removed.trips) 段旅程）。"
                        }
                        Haptics.success()
                    }
                case .restoreMode(let request):
                    BackupRestoreModeSheet(
                        fileURL: request.fileURL,
                        fileName: request.originalName,
                        fileSize: request.fileSize,
                        chunkCount: store.chunks.count,
                        stayCount: store.stays.count,
                        onMerge: { scope, dateRange in
                            activeSheet = nil
                            Task { @MainActor in
                                await PresentationScheduler.waitUntilIdle()
                                await runMergeRestore(from: request.fileURL, scope: scope, dateRange: dateRange, cleanupAfter: true)
                            }
                        },
                        onOverwrite: { scope, dateRange in
                            activeSheet = nil
                            Task { @MainActor in
                                await PresentationScheduler.waitUntilIdle()
                                await runOverwriteRestore(from: request.fileURL, scope: scope, dateRange: dateRange, cleanupAfter: true)
                            }
                        },
                        onCancel: {
                            try? FileManager.default.removeItem(at: request.fileURL)
                            activeSheet = nil
                        }
                    )
                case .share(let item):
                    SystemShareSheet(items: [item.url])
                case .gpxPreview(let preview):
                    GPXImportPreviewSheet(preview: preview) { options in
                        activeSheet = nil
                        Task { @MainActor in
                            await PresentationScheduler.waitUntilIdle()
                            await commitGPXImport(preview: preview, options: options)
                        }
                    }
                case .rondPreview(let preview):
                    RondImportPreviewSheet(preview: preview) { mappings, options in
                        activeSheet = nil
                        Task { @MainActor in
                            await PresentationScheduler.waitUntilIdle()
                            await commitRondImport(preview: preview, mappings: mappings, options: options)
                        }
                    }
                case .tidyPreview(let plan):
                    TrackTidyPreviewSheet(plan: plan) { selection in
                        activeSheet = nil
                        PresentationScheduler.afterDismiss {
                            commitTrackTidy(plan: plan, selection: selection)
                        }
                    }
                case .photoFixPreview(let candidates):
                    PhotoManualLocationFixPreviewSheet(candidates: candidates) { result in
                        activeSheet = nil
                        PresentationScheduler.afterDismiss {
                            presentPhotoManualLocationFixResult(result)
                        }
                    }
                }
            }
            .overlay {
                if let title = blockingTaskTitle {
                    blockingProgressOverlay(title: title, detail: blockingTaskDetail, progress: blockingTaskProgress)
                        .transition(.opacity)
                }
            }
            .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .confirmationDialog(
                activeDialog?.title ?? "",
                isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
                titleVisibility: .visible,
                presenting: activeDialog
            ) { dialog in
                switch dialog {
                case .clearConfirm:
                    Button("删除所有数据", role: .destructive) {
                        tagger.cancelAll()
                        retagged = false
                        store.deleteAllData()
                        engine.reloadAfterClear()
                        activeDialog = nil
                    }
                }
                Button("取消", role: .cancel) { activeDialog = nil }
            } message: { dialog in
                switch dialog {
                case .clearConfirm:
                    Text("所有轨迹、地点、旅程和隐私区域都会从这台设备永久删除，且无法恢复。")
                }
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
                activeSheet = .profileEdit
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
                        HStack(spacing: 4) {
                            Image(systemName: "iphone")
                                .font(.caption)
                            Text("本地数据模式 · iOS 16")
                                .font(.caption)
                        }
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

    // MARK: - 2. 记录与定位

    private var trackingSection: some View {
        Section {
            Picker(selection: $engine.isEnabled) {
                Text("全天自动").tag(true)
                Text("仅手动").tag(false)
            } label: {
                SettingsRowLabel(title: "记录方式", symbol: "location.fill", color: .blue)
            }
            .onChange(of: engine.isEnabled) { _ in
                Haptics.medium()
            }

            LabeledContent {
                HStack(spacing: 8) {
                    if engine.isEnabled {
                        GPSSignalBadge(
                            location: engine.currentLocation,
                            isBatteryMode: engine.precision == .stayOnly || engine.precision == .battery,
                            onRefresh: { engine.probeSignalNow() }
                        )
                    }
                    Text(statusText).foregroundColor(.secondary)
                }
            } label: {
                SettingsRowLabel(title: "当前状态", symbol: "waveform.path.ecg", color: .cyan)
            }

            if engine.isLockedByShortcut {
                Button {
                    Haptics.medium()
                    engine.resumeFromShortcutLock()
                } label: {
                    SettingsRowLabel(title: "解除停留锁定（恢复记录）", symbol: "lock.open.fill", color: .indigo, titleColor: .accentColor)
                }
            }

            if engine.isPaused {
                Button {
                    engine.resume()
                } label: {
                    SettingsRowLabel(title: engine.isPausedIndefinitely ? "继续记录" : "恢复记录", symbol: "play.fill", color: .green, titleColor: .accentColor)
                }
            }

            if engine.activeTrip != nil {
                SettingsRowLabel(title: "手动记录进行中，使用高精度定位", symbol: "record.circle", color: .orange, titleColor: .orange)
            }

            NavigationLink {
                trackingAdvancedPage
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(title: "定位高级设置", symbol: "slider.horizontal.3", color: .indigo)
                    Spacer(minLength: 8)
                    Text(engine.isEnabled ? engine.precision.title : "仅手动")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var trackingAdvancedPage: some View {
        Form {
            if engine.isEnabled {
                Section {
                    Picker(selection: $engine.precision) {
                        ForEach(LocationEngine.Precision.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    } label: {
                        SettingsRowLabel(title: "记录精度", symbol: "scope", color: .blue)
                    }
                    .onChange(of: engine.precision) { _ in
                        Haptics.selection()
                    }

                    NavigationLink {
                        AntiDriftSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(title: "防漂移与静默保护", symbol: "moon.stars.fill", color: .indigo)
                            Spacer()
                            Text(engine.isLockedByShortcut ? "已锁定" : engine.antiDriftConfig.enabledSummary)
                                .font(.subheadline)
                                .foregroundColor(engine.isLockedByShortcut ? .indigo : .secondary)
                                .lineLimit(1)
                        }
                    }

                    NavigationLink {
                        VisitDwellThresholdView(currentPrecision: engine.precision)
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(title: "多久算一次到访", symbol: "hourglass", color: .orange)
                            Spacer()
                            Text(VisitRule.summaryLabel(forModeRaw: engine.precision.rawValue))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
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
                        SettingsRowLabel(title: "默认围栏半径", symbol: "circle.dashed", color: .indigo)
                    }
                    .onChange(of: engine.defaultFenceRadius) { _ in
                        Haptics.selection()
                    }

                    if engine.precision != .stayOnly && engine.precision != .continuous {
                        Toggle(isOn: $engine.shortRangeWakeEnabled) {
                            SettingsRowLabel(title: "近距离地点防漏", symbol: "dot.radiowaves.left.and.right", color: .teal)
                        }
                        .onChange(of: engine.shortRangeWakeEnabled) { enabled in
                            if enabled { Haptics.selection() }
                        }
                    }
                } footer: {
                    Text(precisionFooter)
                }
            } else {
                Section {
                    Text("当前为「仅手动」模式，自动记录参数已隐藏；切回「全天自动」后可调整精度、防漂移与围栏参数。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            if #available(iOS 16.1, *) {
                Section {
                    Toggle(isOn: $liveActivity.isEnabled) {
                        SettingsRowLabel(title: "锁屏实时活动", symbol: "rectangle.topthird.inset.filled", color: .purple)
                    }
                    .onChange(of: liveActivity.isEnabled) { enabled in
                        if enabled { Haptics.selection() }
                    }
                }
            }
        }
        .navigationTitle("定位高级设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 3. 定位与耗电诊断（1 行）

    private var diagnosticsSection: some View {
        Section {
            NavigationLink {
                LocationDiagnosticsView()
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(title: "定位与耗电诊断", symbol: "bolt.batteryblock.fill", color: .green)
                    Spacer(minLength: 8)
                    Text(engine.isUpdatingGPS ? "GPS 运行中" : (engine.isShortRangePatrol ? "短距巡检中" : (engine.isSettled ? "围栏休眠中" : "低功耗")))
                        .font(.caption)
                        .foregroundColor(engine.isUpdatingGPS ? .orange : (engine.isShortRangePatrol ? .teal : .secondary))
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - 4. 相册与照片（1 行入口）

    private var photosEntrySection: some View {
        Section {
            NavigationLink {
                photoManagementPage
            } label: {
                SettingsRowLabel(title: "相册与照片管理", symbol: "photo.on.rectangle.angled", color: .orange)
            }
        }
    }

    private var photoManagementPage: some View {
        Form {
            Section {
                Toggle(isOn: $photosLocatedOnly) {
                    SettingsRowLabel(title: "只显示带位置信息的照片", symbol: "mappin", color: .orange)
                }
                .onChange(of: photosLocatedOnly) { _ in
                    Task { await StintPhotoFetcher.shared.invalidateCaches() }
                }

                Toggle(isOn: $autoImportPhotos) {
                    SettingsRowLabel(title: "自动获取新增照片", symbol: "photo.on.rectangle.angled", color: .orange)
                }
                .onChange(of: autoImportPhotos) { enabled in
                    if enabled {
                        Task {
                            await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger, force: true)
                        }
                    }
                }
            } footer: {
                Text("开启「只显示带位置信息的照片」后，无位置图片不会出现在时间线和地点里；开启「自动获取新增照片」后，每次打开或切回 App 时会自动增量导入（仅检查新照片元数据，冷却 5 分钟，几乎不耗电）。")
            }

            Section {
                Button {
                    activeSheet = .photoImport
                } label: {
                    SettingsRowLabel(title: "重新从相册导入", symbol: "photo.stack", color: .orange, titleColor: .accentColor)
                }

                NavigationLink {
                    PhotoBatchGeotagView()
                } label: {
                    SettingsRowLabel(title: "无定位筛选与批量补定位", symbol: "mappin.and.ellipse", color: .blue)
                }

                Button {
                    runPhotoManualLocationFixScan()
                } label: {
                    HStack(spacing: 8) {
                        SettingsRowLabel(title: "修复相册手动定位偏移", symbol: "location.north.line", color: .orange, titleColor: .accentColor)
                        Spacer(minLength: 6)
                        if isScanningPhotoFix {
                            if let text = photoFixProgressText {
                                Text(text)
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            ProgressView()
                        }
                    }
                }
                .disabled(isScanningPhotoFix || store.stays.isEmpty)

                Button {
                    runPhotoTimeCalibration()
                } label: {
                    HStack(spacing: 8) {
                        SettingsRowLabel(title: "校准新疆/西藏等照片时间", symbol: "clock.arrow.2.circlepath", color: .orange, titleColor: .accentColor)
                        Spacer(minLength: 6)
                        if isCalibratingPhotoTimes {
                            ProgressView()
                        }
                    }
                }
                .disabled(isCalibratingPhotoTimes || store.stays.isEmpty)
            } footer: {
                Text("「无定位筛选与批量补定位」支持按相机型号筛选无 GPS 照片、在地图上选点直接写入标准 WGS-84 EXIF（导出永久有效，且支持撤销）；「校准新疆/西藏等照片时间」可修正其他手机按北京时间拍摄但缺少时区标签时被相册按东六区推断导致的时间差 2 小时问题。")
            }
        }
        .navigationTitle("相册与照片管理")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 5. 数据管理（4 行）

    private var failedStaysCount: Int {
        store.stays.filter { Self.isUnresolvedStay($0) }.count
    }

    fileprivate static func isUnresolvedStay(_ stay: Stay) -> Bool {
        if PlaceTagger.isWaterBodyName(stay.placeName ?? stay.street) { return false }
        if stay.tagState == .failed { return true }
        if stay.customName == nil && (stay.countryCode == nil || (stay.city == nil && stay.placeName == nil)) {
            return true
        }
        return false
    }

    private var dataSection: some View {
        Section {
            compactDataStatsRow

            NavigationLink {
                backupAndRestorePage
            } label: {
                SettingsRowLabel(title: "备份与恢复", symbol: "icloud.and.arrow.up.fill", color: .blue)
            }

            NavigationLink {
                importAndExportPage
            } label: {
                SettingsRowLabel(title: "导入与导出", symbol: "arrow.up.arrow.down.square.fill", color: .teal)
            }

            NavigationLink {
                trackMaintenancePage
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(title: "轨迹维护与地点识别", symbol: "wand.and.stars", color: .purple)
                    Spacer(minLength: 8)
                    if failedStaysCount > 0 {
                        Text("\(failedStaysCount) 待处理")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.orange)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private var compactDataStatsRow: some View {
        HStack(spacing: 0) {
            VStack(spacing: 3) {
                Text("\(store.chunks.count)")
                    .font(.headline.monospacedDigit())
                    .foregroundColor(.primary)
                Text("轨迹片段")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)

            Divider()
                .frame(height: 28)

            Button {
                Haptics.selection()
                showAllVisits = true
            } label: {
                VStack(spacing: 3) {
                    Text("\(store.stays.count)")
                        .font(.headline.monospacedDigit())
                        .foregroundColor(.accentColor)
                    HStack(spacing: 2) {
                        Text("到访记录")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()
                .frame(height: 28)

            VStack(spacing: 3) {
                Text("\(store.trips.count)")
                    .font(.headline.monospacedDigit())
                    .foregroundColor(.primary)
                Text("旅程与记录")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 6)
    }

    private var backupAndRestorePage: some View {
        Form {
            Section {
                Button {
                    Haptics.selection()
                    activeSheet = .backupExport
                } label: {
                    HStack {
                        SettingsRowLabel(title: "本地数据库备份", symbol: "icloud.and.arrow.up.fill", color: .blue)
                        Spacer()
                        Text("选范围/时间")
                            .font(.subheadline)
                            .foregroundColor(.blue)
                    }
                }

                Button {
                    activeSheet = .picker(.backup)
                } label: {
                    SettingsRowLabel(title: "从备份文件恢复数据库", symbol: "arrow.triangle.2.circlepath", color: .teal, titleColor: .accentColor)
                }

                NavigationLink {
                    AutoBackupRestoreView()
                } label: {
                    SettingsRowLabel(title: "从自动快照恢复", symbol: "clock.arrow.circlepath", color: .mint)
                }
            } footer: {
                Text("支持按时间与数据类型筛选导出备份，或从本地自动快照随时回滚。")
            }

            Section {
                Button(role: .destructive) {
                    activeSheet = .selectiveDelete
                } label: {
                    SettingsRowLabel(title: "删除数据…", symbol: "trash.fill", color: .red, titleColor: .red)
                }
            } footer: {
                Text("支持按类别与时间范围选择性删除，也可一键清空全部数据；删除前会自动创建本地安全快照。")
            }
        }
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var importAndExportPage: some View {
        Form {
            Section("导入") {
                Button {
                    activeSheet = .picker(.gpx)
                } label: {
                    HStack(spacing: 8) {
                        SettingsRowLabel(title: "导入 GPX 或 CSV 文件", symbol: "square.and.arrow.down", color: .teal, titleColor: .accentColor)
                        Spacer(minLength: 6)
                        if isImportingGPX {
                            ProgressView()
                        } else if let status = importProgressText {
                            Text(status)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
                .disabled(isImportingGPX || blockingTaskTitle != nil)

                Button {
                    Haptics.selection()
                    activeSheet = .picker(.rond)
                } label: {
                    SettingsRowLabel(title: "导入 Rond 数据", symbol: "tray.and.arrow.down.fill", color: .orange, titleColor: .accentColor)
                }
                .disabled(blockingTaskTitle != nil)

                if WorkoutImporter.isAvailable {
                    Button {
                        runWorkoutImport()
                    } label: {
                        HStack(spacing: 8) {
                            SettingsRowLabel(title: "从「健康」导入体能训练", symbol: "figure.run", color: .green, titleColor: .accentColor)
                            Spacer(minLength: 6)
                            if isImportingWorkouts {
                                if let text = workoutProgressText {
                                    Text(text)
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isImportingWorkouts)
                }

                Button {
                    Haptics.selection()
                    activeSheet = .addVisit
                } label: {
                    SettingsRowLabel(title: "添加去过的地方", symbol: "mappin.and.ellipse", color: .indigo, titleColor: .accentColor)
                }
            }

            Section {
                Button {
                    Haptics.selection()
                    activeSheet = .gpxExport
                } label: {
                    SettingsRowLabel(title: "导出轨迹（GPX）", symbol: "square.and.arrow.up", color: .blue, titleColor: .accentColor)
                }
                .disabled(store.chunks.isEmpty && store.stays.isEmpty)

                NavigationLink {
                    CalendarExportView()
                } label: {
                    SettingsRowLabel(title: "导出至日历", symbol: "calendar", color: .red)
                }
            } header: {
                Text("导出")
            } footer: {
                Text("导入 Rond 数据支持 LifeEasy.sqlite 备份或导出的 CSV 文件。")
            }
        }
        .navigationTitle("导入与导出")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var trackMaintenancePage: some View {
        Form {
            Section {
                Button {
                    runTrackTidy()
                } label: {
                    HStack(spacing: 8) {
                        SettingsRowLabel(title: "整理已有轨迹（清漂移 / 补地点）", symbol: "wand.and.stars", color: .purple, titleColor: .accentColor)
                        Spacer(minLength: 6)
                        if isTidyingTracks {
                            if let text = tidyProgressText {
                                Text(text)
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            ProgressView()
                        }
                    }
                }
                .disabled(isTidyingTracks || store.chunks.isEmpty)

                NavigationLink {
                    FailedTaggedStaysView()
                } label: {
                    HStack {
                        SettingsRowLabel(title: "识别失败 / 未命名地点", symbol: "exclamationmark.triangle.fill", color: .orange)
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
                    HStack(spacing: 12) {
                        if tagger.isTagging {
                            ProgressView()
                                .frame(width: 28, height: 28)
                        } else {
                            SettingsIconBadge(
                                symbol: (retagged && tagger.pendingCount == 0) ? "checkmark" : "arrow.clockwise",
                                color: (retagged && tagger.pendingCount == 0) ? .green : .blue
                            )
                        }
                        if tagger.isTagging {
                            Text(tagger.progressText ?? "正在识别地点（剩余 \(tagger.pendingCount) 条）…")
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        } else if retagged && tagger.pendingCount == 0 {
                            Text("地点识别已完成")
                                .foregroundColor(.green)
                        } else {
                            Text("重新识别未命名的地点")
                                .foregroundColor(.accentColor)
                        }
                        Spacer()
                        if tagger.isTagging && tagger.pendingCount > 0 {
                            Text("剩 \(tagger.pendingCount) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .fixedSize()
                        }
                    }
                }
                .disabled(tagger.isTagging)

                NavigationLink {
                    AmapPOISettingsView()
                } label: {
                    HStack(spacing: 12) {
                        SettingsRowLabel(title: "高德精准商户识别", symbol: "building.2.fill", color: .blue)
                        Spacer()
                        Text(AmapPOIService.isConfigured ? "已开启" : "未配置")
                            .font(.subheadline)
                            .foregroundColor(AmapPOIService.isConfigured ? .green : .secondary)
                    }
                }
            } footer: {
                Text("识别区域进度按 10km 网格合并计数；配置个人免费高德 Web 服务 Key 后，可精准识别国内底商与门店。")
            }
        }
        .navigationTitle("轨迹维护与地点识别")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 6. 通用与隐私（4 行）

    private var generalAndPrivacySection: some View {
        Section {
            NavigationLink {
                appearancePage
            } label: {
                SettingsRowLabel(title: "外观与交互", symbol: "paintbrush.fill", color: .pink)
            }

            NavigationLink {
                notificationsPage
            } label: {
                SettingsRowLabel(title: "通知提醒", symbol: "bell.badge.fill", color: .red)
            }

            NavigationLink {
                privacyZonesPage
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(title: "隐私区域", symbol: "eye.slash.fill", color: .indigo)
                    Spacer(minLength: 8)
                    if !store.privacyZones.isEmpty {
                        Text("\(store.privacyZones.count) 个")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }

            NavigationLink {
                permissionsPage
            } label: {
                SettingsRowLabel(title: "系统权限", symbol: "hand.raised.fill", color: .blue)
            }
        }
    }

    private var appearancePage: some View {
        Form {
            Section {
                Toggle(isOn: $hapticsEnabled) {
                    SettingsRowLabel(title: "触感反馈", symbol: "iphone.radiowaves.left.and.right", color: .pink)
                }
                .onChange(of: hapticsEnabled) { enabled in
                    if enabled { Haptics.selection() }
                }

                Toggle(isOn: $showOnThisDay) {
                    SettingsRowLabel(title: "显示「那年今日」", symbol: "clock.arrow.circlepath", color: .orange)
                }
                .onChange(of: showOnThisDay) { enabled in
                    if enabled { Haptics.selection() }
                }
            } footer: {
                Text("关闭触感反馈后，全应用按钮与交互震动都会停止；开启「那年今日」会在今天页顶部展示往年今日足迹回忆。")
            }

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
        .navigationTitle("外观与交互")
        .navigationBarTitleDisplayMode(.inline)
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

    private var notificationsPage: some View {
        Form {
            Section {
                Toggle(isOn: $notifyArrivals) {
                    SettingsRowLabel(title: "第一次到达新地方", symbol: "mappin.and.ellipse", color: .red)
                }
                Toggle(isOn: $notifyMilestones) {
                    SettingsRowLabel(title: "达成里程碑", symbol: "flag.checkered", color: .orange)
                }
                Toggle(isOn: $notifyWeekly) {
                    SettingsRowLabel(title: "每周一回顾上周", symbol: "calendar", color: .red)
                }
                Toggle(isOn: $notifyInterruptions) {
                    SettingsRowLabel(title: "记录中断或暂停太久", symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                .onChange(of: notifyInterruptions) { _ in
                    Haptics.selection()
                    engine.refreshWatch()
                }
            } footer: {
                Text("第一次到达新的国家、省份或城市，达成里程碑，以及每周一早上回顾上周。通知在手机上生成，不经过任何服务器。\n\n「记录中断」：在路上连续记录时漫迹16 被系统关掉或被划掉后台，约 15 分钟内提醒你打开；无限期暂停超过两小时也会提醒一次（需定位权限为「始终允许」）。")
            }
        }
        .navigationTitle("通知提醒")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var privacyZonesPage: some View {
        Form {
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
            } footer: {
                Text("在地点详情里打开“分享和导出时隐藏这里”即可添加，左滑可以删除。隐私区域内的轨迹不会出现在分享图片和 GPX 文件里。")
            }
        }
        .navigationTitle("隐私区域")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var permissionsPage: some View {
        Form {
            Section {
                permissionRow(
                    title: "位置",
                    symbol: "location.fill",
                    tint: .blue,
                    value: locationText,
                    needsAction: !engine.hasAnyPermission || (engine.isEnabled && !engine.hasAlwaysPermission) || !engine.isPreciseLocation
                ) {
                    switch engine.authorization {
                    case .notDetermined: engine.requestWhenInUse()
                    case .authorizedWhenInUse: engine.requestAlways()
                    default: openSystemSettings(permissionName: "定位服务")
                    }
                }

                permissionRow(
                    title: "运动与步数",
                    symbol: "figure.walk",
                    tint: .green,
                    value: motionAuthText,
                    needsAction: motionAuthStatus != .authorized
                ) {
                    requestOrOpenMotion()
                }

                permissionRow(
                    title: "照片（时间线）",
                    symbol: "photo.fill",
                    tint: .orange,
                    value: photosAuthText,
                    needsAction: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .denied
                ) {
                    if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                        Task { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
                    } else {
                        openSystemSettings(permissionName: "照片")
                    }
                }
            }
        }
        .navigationTitle("系统权限")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 7. 关于（1 行）

    private var aboutSection: some View {
        Section {
            LabeledContent {
                Text(appVersionText).foregroundColor(.secondary)
            } label: {
                SettingsRowLabel(title: "版本", symbol: "info", color: .gray)
            }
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
            HStack(spacing: 12) {
                SettingsIconBadge(symbol: symbol, color: tint)
                Text(title)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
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
            openSystemSettings(permissionName: "运动与健身")
        }
    }

    private var precisionFooter: String {
        guard engine.isEnabled else {
            return "仅手动：只在你从“今天”页开始记录时使用位置，结束后完全不定位。不需要“始终允许”位置权限。"
        }
        var text = engine.precision.subtitle
        text += "\n\n到访阈值（\(engine.precision.title)模式）：\(VisitRule.summaryLabel(forModeRaw: engine.precision.rawValue))，导入轨迹：\(VisitRule.summaryLabel(forModeRaw: "imported"))。各模式可在「多久算一次到访」中分别配置；已导入轨迹可在下方点「整理已有轨迹」按新阈值重算并清理重叠/沿途短停留。"
        if engine.precision != .stayOnly && engine.precision != .continuous {
            if engine.shortRangeWakeEnabled {
                text += "\n已开启「近距离地点防漏」：休眠期保持 100m 低功耗巡检，适合相距 100~200 米的近距离通勤。"
            } else {
                text += "\n若两个常用地点相距小于 200 米且后台不唤醒，可开启「近距离地点防漏」。"
            }
        }
        return text
    }

    private func runPhotoTimeCalibration() {
        guard !isCalibratingPhotoTimes else { return }
        let auth = PhotoFootprints.authorization
        guard auth == .authorized || auth == .limited else {
            Haptics.warning()
            alertMessage = "需要先授予漫迹16「照片」读取权限，才能校准照片 EXIF 时间。"
            return
        }
        Haptics.selection()
        isCalibratingPhotoTimes = true
        let snapshot = store.stays
        Task { @MainActor in
            let updated = await PhotoFootprints.calibrateChinaPhotoStayTimes(in: snapshot)
            isCalibratingPhotoTimes = false
            if updated.isEmpty {
                alertMessage = "未发现需要校准时间的西部照片停留记录（均已与原图北京时间一致）。"
            } else {
                store.updateStaysBatch(updated)
                engine.reloadAfterRestore()
                Haptics.success()
                alertMessage = "已校准 \(updated.count) 条照片停留记录的北京时间。"
            }
        }
    }

    private func runPhotoManualLocationFixScan() {
        guard !isScanningPhotoFix else { return }
        let auth = PhotoFootprints.authorization
        guard auth == .authorized || auth == .limited else {
            Haptics.warning()
            alertMessage = "需要先授予漫迹16「照片」读取权限，才能反查手动补定位的照片元数据。"
            return
        }
        Haptics.selection()
        isScanningPhotoFix = true
        photoFixProgressText = "扫描中…"
        Task { @MainActor in
            let candidates = await PhotoFootprints.findManualLocationFixCandidates(in: store) { done, total in
                Task { @MainActor in
                    if total > 0 { photoFixProgressText = "\(done)/\(total)" }
                }
            }
            isScanningPhotoFix = false
            photoFixProgressText = nil
            if candidates.isEmpty {
                alertMessage = "未检测到存在火星坐标偏移的手动补定位相册记录，当前相册坐标均已正常。"
            } else {
                activeSheet = .photoFixPreview(candidates)
            }
        }
    }

    private func presentPhotoManualLocationFixResult(_ res: PhotoFootprints.ManualLocationFixResult) {
        if res.queuedRetagCount > 0 {
            tagger.enqueue()
        }
        Haptics.success()
        var parts: [String] = ["已原地修正 \(res.fixedCount) 条手动补定位相册记录的坐标（其余相册记录未受影响）。"]
        if res.appliedRuleCount > 0 {
            parts.append("其中 \(res.appliedRuleCount) 条已自动匹配本地常用地点规则。")
        }
        if res.queuedRetagCount > 0 {
            parts.append("已将 \(res.queuedRetagCount) 条无自定义名称的记录加入地点重识别队列。")
        }
        alertMessage = parts.joined(separator: "\n")
    }

    private func runTrackTidy() {
        guard !isTidyingTracks else { return }
        Haptics.selection()
        isTidyingTracks = true
        tidyProgressText = "扫描中…"
        Task { @MainActor in
            let plan = await TrackTidy.analyze(in: store) { done, total in
                if total > 0 { tidyProgressText = "\(done)/\(total)" }
            }
            isTidyingTracks = false
            tidyProgressText = nil
            if plan.isEmpty {
                alertMessage = "轨迹已经很干净，没有发现需要清理的漂移点、多余连线或冗余停留。"
            } else {
                activeSheet = .tidyPreview(plan)
            }
        }
    }

    private func commitTrackTidy(plan: TrackTidy.Plan, selection: TrackTidy.Selection) {
        let res = TrackTidy.apply(plan: plan, selection: selection, in: store)
        if res.places > 0 { tagger.enqueue() }
        Haptics.success()
        if res.isEmpty {
            alertMessage = "未执行任何修改。"
        } else {
            var lines: [String] = []
            if res.removedPoints > 0 { lines.append("去掉了 \(res.removedPoints) 个偏移漂移点。") }
            if res.cuts > 0 { lines.append("断开了 \(res.cuts) 处不该连上的直线。") }
            if res.removedPlaces > 0 { lines.append("清理了 \(res.removedPlaces) 条冗余到访记录。") }
            if res.places > 0 { lines.append("从导入轨迹中补充识别了 \(res.places) 个停留地点，正在识别城市。") }
            alertMessage = lines.joined(separator: "\n")
        }
    }

    private func runWorkoutImport() {
        guard !isImportingWorkouts else { return }
        Haptics.selection()
        isImportingWorkouts = true
        workoutProgressText = "读取中…"
        Task { @MainActor in
            let res = await WorkoutImporter.importAll(into: store) { done, total in
                if total > 0 { workoutProgressText = "\(done)/\(total)" }
            }
            isImportingWorkouts = false
            workoutProgressText = nil
            if res.imported > 0 {
                let km = Formatters.distance(res.distance)
                alertMessage = "已从「健康」导入 \(res.imported) 条体能训练路线，共 \(km)（跳过已记录 \(res.alreadyRecorded) 条，无路线 \(res.withoutRoute) 条）。"
            } else if res.total == 0 {
                alertMessage = "未在「健康」中读取到体能训练记录。请确认已授予漫迹16 读取「体能训练」与「体能训练路线」的权限。"
            } else {
                alertMessage = "没有新的体能训练路线可导入（已记录 \(res.alreadyRecorded) 条，无 GPS 路线 \(res.withoutRoute) 条）。"
            }
        }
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
        if engine.isLockedByShortcut && engine.activeTrip == nil { return "已锁定（零耗电）" }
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

    @ViewBuilder
    private func blockingProgressOverlay(title: String, detail: String?, progress: Double?) -> some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)
                if let progress {
                    VStack(spacing: 6) {
                        ProgressView(value: min(1.0, max(0.0, progress)), total: 1.0)
                            .tint(.accentColor)
                        Text("\(Int((min(1.0, max(0.0, progress)) * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                Text("正在处理数据，请勿退出或划掉后台")
                    .font(.caption2)
                    .foregroundColor(Color(.tertiaryLabel))
                    .padding(.top, 2)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 22)
            .frame(maxWidth: 290)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        }
    }

    /// 同步响应 UIDocumentPickerViewController 选完文件回调：
    /// 立即锁定处理状态并启动后台拷贝（避免 picker 销毁后临时 URL 失效），
    /// 同时等待 UIKit 呈现栈彻底空闲后再弹出下一步界面，彻底消除与 .sheet(onDismiss:) 的竞态。
    private func handlePickedDocuments(kind: ImportKind, urls: [URL]) {
        guard !isHandlingDocumentPick else { return }
        guard !urls.isEmpty else {
            activeSheet = nil
            switch kind {
            case .backup: alertMessage = "未选择任何备份文件。"
            case .rond: alertMessage = "未选择任何 Rond 文件。"
            case .gpx: alertMessage = "未选择任何轨迹文件。"
            }
            return
        }

        isHandlingDocumentPick = true
        activeSheet = nil

        let firstName = urls.first?.lastPathComponent ?? ""
        switch kind {
        case .backup:
            blockingTaskTitle = "正在读取备份文件…"
            blockingTaskDetail = firstName
            blockingTaskProgress = nil
        case .rond:
            blockingTaskTitle = "正在读取 Rond 文件…"
            blockingTaskDetail = firstName
            blockingTaskProgress = nil
        case .gpx:
            blockingTaskTitle = "正在读取轨迹文件…"
            blockingTaskDetail = urls.count > 1 ? "共 \(urls.count) 个文件" : firstName
            blockingTaskProgress = nil
        }

        let stagingTask = Task.detached(priority: .userInitiated) { () -> Result<[(url: URL, originalName: String, size: Int64?)], Error> in
            Self.stagePickedFiles(urls, prefix: "wt16-picked-\(kind.id)")
        }

        Task { @MainActor in
            defer { isHandlingDocumentPick = false }
            let stagedResult = await stagingTask.value
            await PresentationScheduler.waitUntilIdle()

            switch stagedResult {
            case .failure(let error):
                blockingTaskTitle = nil
                blockingTaskDetail = nil
                blockingTaskProgress = nil
                Haptics.warning()
                alertMessage = "读取所选文件失败：\(error.localizedDescription)。请重试或确认文件已下载到本机。"
                return

            case .success(let stagedFiles):
                switch kind {
                case .backup:
                    guard let first = stagedFiles.first else {
                        blockingTaskTitle = nil
                        blockingTaskDetail = nil
                        alertMessage = "未选择任何备份文件。"
                        return
                    }
                    blockingTaskTitle = nil
                    blockingTaskDetail = nil
                    blockingTaskProgress = nil
                    if !store.chunks.isEmpty || !store.stays.isEmpty {
                        Haptics.selection()
                        activeSheet = .restoreMode(
                            RestoreModeRequest(
                                fileURL: first.url,
                                originalName: first.originalName,
                                fileSize: first.size
                            )
                        )
                    } else {
                        await runOverwriteRestore(from: first.url, cleanupAfter: true)
                    }

                case .gpx:
                    let stagedURLs = stagedFiles.map(\.url)
                    blockingTaskTitle = nil
                    blockingTaskDetail = nil
                    blockingTaskProgress = nil
                    await runGPXImport(from: stagedURLs)
                    for u in stagedURLs { try? FileManager.default.removeItem(at: u) }

                case .rond:
                    guard let first = stagedFiles.first else {
                        blockingTaskTitle = nil
                        blockingTaskDetail = nil
                        alertMessage = "未选择任何 Rond 文件。"
                        return
                    }
                    blockingTaskTitle = nil
                    blockingTaskDetail = nil
                    blockingTaskProgress = nil
                    await runRondImport(from: first.url)
                    try? FileManager.default.removeItem(at: first.url)
                }
            }
        }
    }

    private nonisolated static func stagePickedFiles(
        _ urls: [URL],
        prefix: String
    ) -> Result<[(url: URL, originalName: String, size: Int64?)], Error> {
        let fm = FileManager.default
        var staged: [(url: URL, originalName: String, size: Int64?)] = []
        staged.reserveCapacity(urls.count)
        do {
            for src in urls {
                let accessed = src.startAccessingSecurityScopedResource()
                defer { if accessed { src.stopAccessingSecurityScopedResource() } }

                let ext = src.pathExtension.isEmpty ? "dat" : src.pathExtension
                let dst = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).\(ext)")
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
                let attrs = try? fm.attributesOfItem(atPath: dst.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value
                staged.append((url: dst, originalName: src.lastPathComponent, size: size))
            }
            return .success(staged)
        } catch {
            for item in staged {
                try? fm.removeItem(at: item.url)
            }
            return .failure(error)
        }
    }



    private func runMergeRestore(from url: URL, scope: DataStore.BackupScope = .all, dateRange: ClosedRange<Date>? = nil, cleanupAfter: Bool = false) async {
        guard blockingTaskTitle == nil else { return }
        defer { if cleanupAfter { try? FileManager.default.removeItem(at: url) } }
        Haptics.selection()
        blockingTaskTitle = "正在合并恢复备份"
        blockingTaskProgress = 0.05
        blockingTaskDetail = "正在准备读取备份文件…"
        let res = await store.mergeBackupAsync(from: url, scope: scope, dateRange: dateRange) { prog, msg in
            blockingTaskProgress = prog
            blockingTaskDetail = msg
        }
        blockingTaskTitle = nil
        blockingTaskDetail = nil
        blockingTaskProgress = nil
        if res.success {
            engine.reloadAfterRestore()
            tagger.enqueue()
            Haptics.success()
        } else {
            Haptics.warning()
        }
        alertMessage = res.summary
    }

    private func runOverwriteRestore(from url: URL, scope: DataStore.BackupScope = .all, dateRange: ClosedRange<Date>? = nil, cleanupAfter: Bool = false) async {
        guard blockingTaskTitle == nil else { return }
        defer { if cleanupAfter { try? FileManager.default.removeItem(at: url) } }
        Haptics.selection()
        blockingTaskTitle = "正在覆盖恢复备份"
        blockingTaskProgress = 0.08
        blockingTaskDetail = "正在校验备份文件…"
        let res = await store.restoreBackupAsync(from: url, scope: scope, dateRange: dateRange) { prog, msg in
            blockingTaskProgress = prog
            blockingTaskDetail = msg
        }
        blockingTaskTitle = nil
        blockingTaskDetail = nil
        blockingTaskProgress = nil
        if res.success {
            engine.reloadAfterRestore()
            tagger.enqueue()
            Haptics.success()
            let base = "数据库已覆盖恢复：共载入 \(store.chunks.count) 段轨迹、\(store.stays.count) 个地点、\(store.trips.count) 段旅程"
            if let extras = res.errorMessage, !extras.isEmpty {
                alertMessage = "\(base)，并同步恢复了 \(extras)。"
            } else {
                alertMessage = "\(base)。"
            }
        } else {
            Haptics.warning()
            alertMessage = res.errorMessage ?? "恢复失败，请确认选择的是有效的 Waytrace16-Backup.sqlite 文件。"
        }
    }

    private func runGPXImport(from urls: [URL]) async {
        guard blockingTaskTitle == nil else { return }
        Haptics.selection()
        isImportingGPX = true
        blockingTaskTitle = "正在预检 GPX / CSV"
        blockingTaskProgress = 0.04
        blockingTaskDetail = "正在读取文件并识别时间范围…"
        let preview = await GPXImporter.preparePreview(at: urls) { prog, msg in
            blockingTaskProgress = prog
            blockingTaskDetail = msg
        }
        isImportingGPX = false
        blockingTaskTitle = nil
        blockingTaskDetail = nil
        blockingTaskProgress = nil
        if let err = preview.errorMessage {
            Haptics.warning()
            alertMessage = "解析文件失败：\(err)"
        } else {
            Haptics.selection()
            await PresentationScheduler.waitUntilIdle()
            activeSheet = .gpxPreview(preview)
        }
    }

    private func commitGPXImport(
        preview: GPXImporter.Preview,
        options: GPXImporter.ImportOptions
    ) async {
        guard blockingTaskTitle == nil else { return }
        Haptics.selection()
        isImportingGPX = true
        blockingTaskTitle = "正在导入 GPX / CSV"
        blockingTaskProgress = 0.05
        blockingTaskDetail = "正在清洗漂移并写入数据…"
        let s = await GPXImporter.commitImport(
            preview: preview,
            options: options,
            into: store,
            onProgress: { prog, msg in
                blockingTaskProgress = prog
                blockingTaskDetail = msg
            }
        )
        isImportingGPX = false
        importProgressText = nil
        blockingTaskTitle = nil
        blockingTaskDetail = nil
        blockingTaskProgress = nil
        if let err = s.errorMessage {
            Haptics.warning()
            alertMessage = "导入未成功：\(err)"
        } else {
            tagger.enqueue()
            Haptics.success()
            var msg = "导入完成：共解析 \(s.totalPoints) 个点，新增 \(s.addedChunks) 段轨迹、\(s.addedStays) 个地点"
            if s.removedDrift > 0 { msg += "，清理 \(s.removedDrift) 个漂移点" }
            if s.skippedDuplicates > 0 { msg += "（跳过重复 \(s.skippedDuplicates) 项）" }
            msg += "。"
            alertMessage = msg
        }
    }

    private func runRondImport(from url: URL) async {
        guard blockingTaskTitle == nil else { return }
        Haptics.selection()
        blockingTaskTitle = "正在预检 Rond 数据"
        blockingTaskProgress = 0.05
        blockingTaskDetail = "正在读取文件并查重…"
        let preview = await RondImporter.preparePreview(at: url, into: store) { prog, msg in
            blockingTaskProgress = prog
            blockingTaskDetail = msg
        }
        blockingTaskTitle = nil
        blockingTaskDetail = nil
        blockingTaskProgress = nil
        if let err = preview.errorMessage {
            Haptics.warning()
            alertMessage = "解析 Rond 数据失败：\(err)"
        } else {
            Haptics.selection()
            await PresentationScheduler.waitUntilIdle()
            activeSheet = .rondPreview(preview)
        }
    }

    private func commitRondImport(
        preview: RondImporter.Preview,
        mappings: [String: RondImporter.CategoryTarget],
        options: RondImporter.ImportOptions
    ) async {
        guard blockingTaskTitle == nil else { return }
        Haptics.selection()
        blockingTaskTitle = "正在导入 Rond 数据"
        blockingTaskProgress = 0.05
        blockingTaskDetail = "正在应用地点类型映射…"
        let res = await RondImporter.commitImport(preview: preview, mappings: mappings, options: options, into: store) { prog, msg in
            blockingTaskProgress = prog
            blockingTaskDetail = msg
        }
        blockingTaskTitle = nil
        blockingTaskDetail = nil
        blockingTaskProgress = nil
        if let err = res.errorMessage {
            Haptics.warning()
            alertMessage = "导入 Rond 数据失败：\(err)"
        } else {
            engine.reloadAfterRestore()
            tagger.enqueue()
            Haptics.success()
            var msg = "Rond 数据导入完成：新增 \(res.addedStays) 条到访记录"
            if res.addedTrips > 0 { msg += "、\(res.addedTrips) 段旅程" }
            if res.createdCategories > 0 { msg += "、自动新建 \(res.createdCategories) 个自定义类型" }
            if res.skippedDuplicates > 0 { msg += "（已自动跳过重复 \(res.skippedDuplicates) 条）" }
            msg += "，省市县足迹正在后台同步点亮。"
            alertMessage = msg
        }
    }

    private func openSystemSettings(permissionName: String) {
        // TrollStore 安装的 App 在系统设置首页无独立入口，直接提示「设置 → 隐私与安全性」路径
        alertMessage = "由于巨魔（TrollStore）安装的应用不会出现在系统设置首页，请打开系统「设置 → 隐私与安全性 → \(permissionName)」，找到「漫迹16」开启或修改权限。"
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

private struct BackupRestoreModeSheet: View {
    let fileURL: URL
    let fileName: String
    let fileSize: Int64?
    let chunkCount: Int
    let stayCount: Int
    let onMerge: (DataStore.BackupScope, ClosedRange<Date>?) -> Void
    let onOverwrite: (DataStore.BackupScope, ClosedRange<Date>?) -> Void
    let onCancel: () -> Void

    @State private var didChoose = false
    @State private var summary: DataStore.BackupSummary?
    @State private var isLoadingSummary = true
    @State private var summaryLoadFailed = false
    @State private var showScopeFilter = false
    @State private var includeTracks = true
    @State private var includeStays = true
    @State private var includeTrips = true
    @State private var includeChinaRegions = true
    @State private var includePlacesAndPrivacy = true
    @State private var includePassportAndExtras = true
    @State private var preset: TransferDatePreset = .all
    @State private var customStart: Date = Date()
    @State private var customEnd: Date = Date()

    private var formattedSize: String? {
        guard let fileSize, fileSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    private var selectedScope: DataStore.BackupScope {
        var scope: DataStore.BackupScope = []
        if includeTracks { scope.insert(.tracks) }
        if includeStays { scope.insert(.stays) }
        if includeTrips { scope.insert(.trips) }
        if includeChinaRegions { scope.insert(.chinaRegions) }
        if includePlacesAndPrivacy { scope.insert(.placesAndPrivacy) }
        if includePassportAndExtras { scope.insert(.passportAndExtras) }
        return scope
    }

    private var activeDateRange: ClosedRange<Date>? {
        preset.resolvedRange(customStart: customStart, customEnd: customEnd)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 8) {
                        Image(systemName: "externaldrive.badge.timemachine")
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundColor(.teal)
                        Text("选择备份恢复方式")
                            .font(.title3.bold())
                        Text(formattedSize.map { "\(fileName)（\($0)）" } ?? fileName)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if isLoadingSummary {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在读取备份摘要…")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else if summaryLoadFailed {
                            Label("备份文件无效或已损坏，无法读取内容，请选择有效备份文件。", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundColor(.red)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let summary {
                            Text("备份包含 \(summary.chunkCount) 段轨迹、\(summary.stayCount) 个地点、\(summary.tripCount) 段旅程（\(TransferDatePreset.formatSpan(summary.earliestDate, summary.latestDate))）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("当前设备已有 \(chunkCount) 段轨迹与 \(stayCount) 条到访记录。推荐使用「合并恢复」，避免覆盖今天刚记录的轨迹。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                    .padding(.top, 8)

                    VStack(spacing: 10) {
                        Button {
                            didChoose = true
                            onMerge(selectedScope, activeDateRange)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "arrow.triangle.merge")
                                    .font(.title3.weight(.semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 34)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("合并恢复（推荐）")
                                        .font(.headline)
                                        .foregroundColor(.white)
                                    Text("保留本机今日与已有记录，增量合并所选备份内容")
                                        .font(.caption)
                                        .foregroundColor(.white.opacity(0.88))
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .background((selectedScope.isEmpty || isLoadingSummary || summaryLoadFailed) ? Color.gray : Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedScope.isEmpty || isLoadingSummary || summaryLoadFailed)

                        Button {
                            didChoose = true
                            onOverwrite(selectedScope, activeDateRange)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "arrow.counterclockwise.circle.fill")
                                    .font(.title3.weight(.semibold))
                                    .foregroundColor(.red)
                                    .frame(width: 34)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(selectedScope == .all && activeDateRange == nil ? "完全覆盖恢复" : "局部覆盖恢复（替换所选范围）")
                                        .font(.headline)
                                        .foregroundColor(.red)
                                    Text(selectedScope == .all && activeDateRange == nil ? "清空本机所有数据并完全替换为备份文件" : "先清理本机所选类别与时间段的数据，再写入备份对应内容")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.red.opacity(0.28), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedScope.isEmpty || isLoadingSummary || summaryLoadFailed)
                        .opacity((selectedScope.isEmpty || isLoadingSummary || summaryLoadFailed) ? 0.45 : 1.0)
                    }

                    VStack(spacing: 0) {
                        Button {
                            Haptics.selection()
                            withAnimation(.easeInOut(duration: 0.2)) { showScopeFilter.toggle() }
                        } label: {
                            HStack {
                                Label("筛选恢复类别与时间", systemImage: "line.3.horizontal.decrease.circle")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(.primary)
                                Spacer()
                                Text(selectedScope == .all && activeDateRange == nil ? "全部" : selectedScope.shortLabel)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.secondary)
                                    .rotationEffect(.degrees(showScopeFilter ? 180 : 0))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if showScopeFilter {
                            Divider().padding(.leading, 14)
                            VStack(spacing: 10) {
                                Toggle("轨迹片段", isOn: $includeTracks)
                                Toggle("停留点位", isOn: $includeStays)
                                Toggle("旅程与记录", isOn: $includeTrips)
                                Toggle("中国省市县点亮", isOn: $includeChinaRegions)
                                Toggle("地点规则与隐私区域", isOn: $includePlacesAndPrivacy)
                                Toggle("护照、签证、此生必去与偏好", isOn: $includePassportAndExtras)

                                if selectedScope.hasTimeFilteredData {
                                    Divider()
                                    TransferDateRangeRows(
                                        preset: $preset,
                                        customStart: $customStart,
                                        customEnd: $customEnd,
                                        defaultStart: summary?.earliestDate ?? Date(),
                                        defaultEnd: summary?.latestDate ?? Date()
                                    )
                                }
                            }
                            .font(.subheadline)
                            .padding(14)
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        didChoose = true
                        onCancel()
                    }
                }
            }
            .task {
                isLoadingSummary = true
                summaryLoadFailed = false
                let url = fileURL
                let loaded = await Task.detached(priority: .userInitiated) {
                    DataStore.inspectBackupSummary(at: url)
                }.value
                summary = loaded
                isLoadingSummary = false
                summaryLoadFailed = (loaded == nil)
                if let lo = loaded?.earliestDate { customStart = lo }
                if let hi = loaded?.latestDate { customEnd = hi }
            }
            .onDisappear {
                if !didChoose {
                    onCancel()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct NativeDocumentPicker: UIViewControllerRepresentable {
    let allowMultiple: Bool
    let onPick: ([URL]) -> Void
    var onCancel: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = allowMultiple
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    static func dismantleUIViewController(_ uiViewController: UIDocumentPickerViewController, coordinator: Coordinator) {
        uiViewController.delegate = nil
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: ([URL]) -> Void
        var onCancel: (() -> Void)?

        init(onPick: @escaping ([URL]) -> Void, onCancel: (() -> Void)?) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel?()
        }
    }
}



// MARK: - Location & Battery Diagnostics Panel

// MARK: - Photo Manual Location GCJ-02 -> WGS-84 Fix Preview Sheet

private struct PhotoManualLocationFixPreviewSheet: View {
    enum ModTimeFilter: String, CaseIterable, Identifiable {
        case recent7Days = "最近7天"
        case recent30Days = "最近30天"
        case all = "全部"
        var id: String { rawValue }
    }

    enum SortOrder: String, CaseIterable, Identifiable {
        case byModificationDate = "按修改时间"
        case byShotDate = "按拍摄时间"
        var id: String { rawValue }
    }

    let candidates: [PhotoFootprints.ManualLocationFixCandidate]
    let onCompleted: (PhotoFootprints.ManualLocationFixResult) -> Void
    @EnvironmentObject private var store: DataStore
    @Environment(\.dismiss) private var dismiss

    @State private var filter: ModTimeFilter
    @State private var sortOrder: SortOrder = .byModificationDate
    @State private var selectedIDs: Set<UUID>
    @State private var retagUnlabeled = true
    @State private var isApplying = false
    @State private var applyProgress: Double = 0
    @State private var applyStatusText: String = ""

    init(
        candidates: [PhotoFootprints.ManualLocationFixCandidate],
        onCompleted: @escaping (PhotoFootprints.ManualLocationFixResult) -> Void
    ) {
        self.candidates = candidates
        self.onCompleted = onCompleted
        let cutoff30 = Date().addingTimeInterval(-30 * 86_400)
        let hasRecent30 = candidates.contains { ($0.latestModificationDate ?? .distantPast) >= cutoff30 }
        let initialFilter: ModTimeFilter = hasRecent30 ? .recent30Days : .all
        _filter = State(initialValue: initialFilter)
        // 默认仅勾选「原图 EXIF 无 GPS」铁证记录，iCloud 未验证记录默认不勾防误伤
        let defaultSelected = Set(candidates.filter { item in
            guard item.evidence == .confirmedNoExifGPS else { return false }
            if initialFilter == .recent30Days {
                return (item.latestModificationDate ?? .distantPast) >= cutoff30
            }
            return true
        }.map(\.id))
        _selectedIDs = State(initialValue: defaultSelected)
    }

    private var filteredCandidates: [PhotoFootprints.ManualLocationFixCandidate] {
        let now = Date()
        let base: [PhotoFootprints.ManualLocationFixCandidate]
        switch filter {
        case .recent7Days:
            let cutoff = now.addingTimeInterval(-7 * 86_400)
            base = candidates.filter { ($0.latestModificationDate ?? .distantPast) >= cutoff }
        case .recent30Days:
            let cutoff = now.addingTimeInterval(-30 * 86_400)
            base = candidates.filter { ($0.latestModificationDate ?? .distantPast) >= cutoff }
        case .all:
            base = candidates
        }
        switch sortOrder {
        case .byModificationDate:
            return base.sorted {
                let m1 = $0.latestModificationDate ?? $0.stay.arrival
                let m2 = $1.latestModificationDate ?? $1.stay.arrival
                if m1 != m2 { return m1 > m2 }
                return $0.stay.arrival > $1.stay.arrival
            }
        case .byShotDate:
            return base.sorted { $0.stay.arrival > $1.stay.arrival }
        }
    }

    private var selectedVisibleCandidates: [PhotoFootprints.ManualLocationFixCandidate] {
        filteredCandidates.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("共扫出 \(candidates.count) 条 · 当前显示 \(filteredCandidates.count) 条（已选 \(selectedVisibleCandidates.count) 条）")
                            .font(.headline)
                        Text("已自动排除原图 EXIF 自带 GPS 的正常相机/老设备照片。默认仅勾选「原图无GPS」铁证记录，修正前会自动保存本地快照。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)

                    Picker("按照片修改时间筛选", selection: $filter) {
                        ForEach(ModTimeFilter.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("排序方式", selection: $sortOrder) {
                        ForEach(SortOrder.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 12) {
                        Button("仅选铁证") {
                            Haptics.selection()
                            selectedIDs = Set(filteredCandidates.filter { $0.evidence == .confirmedNoExifGPS }.map(\.id))
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("全选当前") {
                            Haptics.selection()
                            selectedIDs = Set(filteredCandidates.map(\.id))
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("清空") {
                            Haptics.selection()
                            selectedIDs.removeAll()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Toggle("纠偏后重新识别这些地点的名称", isOn: $retagUnlabeled)
                } footer: {
                    Text("开启后仅重识别本次修正的无自定义名称记录；已手动改名的记录与本地常用地点规则均会保留。")
                }

                Section("待纠偏清单（\(sortOrder.rawValue)倒序 · 点击勾选）") {
                    if filteredCandidates.isEmpty {
                        Text("该修改时间范围内没有匹配记录，可切换上方筛选查看「最近30天」或「全部」。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredCandidates) { item in
                            PhotoFixCandidateRow(
                                item: item,
                                isSelected: selectedIDs.contains(item.id)
                            ) {
                                Haptics.selection()
                                if selectedIDs.contains(item.id) {
                                    selectedIDs.remove(item.id)
                                } else {
                                    selectedIDs.insert(item.id)
                                }
                            }
                        }
                    }
                }
            }
            .disabled(isApplying)
            .overlay {
                if isApplying {
                    ZStack {
                        Color.black.opacity(0.32).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                                .controlSize(.large)
                            Text("正在纠偏相册坐标")
                                .font(.headline)
                            VStack(spacing: 6) {
                                ProgressView(value: min(1.0, max(0.0, applyProgress)), total: 1.0)
                                    .tint(.accentColor)
                                Text("\(Int((min(1.0, max(0.0, applyProgress)) * 100).rounded()))%")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            if !applyStatusText.isEmpty {
                                Text(applyStatusText)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 22)
                        .frame(maxWidth: 280)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
                    }
                }
            }
            .navigationTitle("相册坐标纠偏预览")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isApplying)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isApplying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("纠偏(\(selectedVisibleCandidates.count))") {
                        startApply()
                    }
                    .fontWeight(.semibold)
                    .disabled(isApplying || selectedVisibleCandidates.isEmpty)
                }
            }
        }
    }

    private func startApply() {
        let targets = selectedVisibleCandidates
        guard !isApplying, !targets.isEmpty else { return }
        Haptics.selection()
        isApplying = true
        applyProgress = 0.05
        applyStatusText = "正在准备纠偏 \(targets.count) 条记录…"
        Task { @MainActor in
            let res = await PhotoFootprints.applyManualLocationFixesAsync(
                targets,
                retagUnlabeled: retagUnlabeled,
                in: store
            ) { prog, msg in
                applyProgress = prog
                applyStatusText = msg
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            isApplying = false
            onCompleted(res)
        }
    }
}

private struct PhotoFixCandidateRow: View {
    let item: PhotoFootprints.ManualLocationFixCandidate
    let isSelected: Bool
    let onToggle: () -> Void
    @State private var thumb: UIImage?

    private static let shotFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let modFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isSelected ? .accentColor : Color(.tertiaryLabel))

                ZStack {
                    if let thumb {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color(.tertiarySystemFill)
                        Image(systemName: "photo")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.stay.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("纠偏 \(Int(item.offsetMeters.rounded()))m")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundColor(.orange)
                    }
                    HStack(spacing: 6) {
                        Text("拍 \(Self.shotFormatter.string(from: item.stay.arrival))")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                        if let mod = item.latestModificationDate {
                            Text("改 \(Self.modFormatter.string(from: mod))")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.blue)
                        }
                    }
                    HStack(spacing: 6) {
                        if item.evidence == .confirmedNoExifGPS {
                            Text("原图无GPS · 铁证")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.green)
                        } else {
                            Text("iCloud未下载 · 疑似")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.orange)
                        }
                        Text("· \(item.matchedPhotoCount)张")
                            .font(.caption2)
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: item.sampleAssetIdentifier) {
            guard let assetID = item.sampleAssetIdentifier else { return }
            let loaded = await Self.loadThumbnail(assetID: assetID)
            thumb = loaded
        }
    }

    private static func loadThumbnail(assetID: String) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
            guard let asset = fetched.firstObject else {
                continuation.resume(returning: nil)
                return
            }
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .fastFormat
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = false
            var resumed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 96, height: 96),
                contentMode: .aspectFill,
                options: opts
            ) { image, _ in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: image)
            }
        }
    }
}

// MARK: - Auto Local Snapshot Emergency Restore View

private struct AutoBackupRestoreView: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var engine: LocationEngine
    @EnvironmentObject private var tagger: PlaceTagger

    @State private var snapshots: [DataStore.AutoBackupSnapshot] = []
    @State private var pendingRestore: DataStore.AutoBackupSnapshot?
    @State private var isRestoring = false
    @State private var restoreProgress: Double = 0
    @State private var restoreDetail: String = ""
    @State private var alertMessage: String?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        List {
            if snapshots.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.timemachine")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text("暂无本地自动快照")
                            .font(.headline)
                        Text("在每日首次启动、恢复/合并备份、整理轨迹、批量删除或清空数据前，漫迹16 会自动在本地保存一份快照（滚动保留最近 5 份）。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                Section {
                    ForEach(snapshots) { item in
                        Button {
                            Haptics.selection()
                            pendingRestore = item
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(item.reasonTitle)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.primary)
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                }
                                Text(Self.timeFormatter.string(from: item.createdAt))
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                                Text("\(item.chunkCount) 段轨迹 · \(item.stayCount) 条到访 · \(item.tripCount) 段旅程")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(Color(.tertiaryLabel))
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteAutoBackup(item)
                                reloadSnapshots()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("最近自动快照（\(snapshots.count)/\(DataStore.maxAutoBackupCount)）")
                } footer: {
                    Text("点击任意快照即可应急回滚到当时的数据库状态；回滚前会先校验 SQLite 完整性并自动保留当前快照，确保可逆。")
                }
            }

            Section {
                Button {
                    Haptics.selection()
                    if store.createAutoBackup(reason: .manual, skipIfEmpty: false) != nil {
                        Haptics.success()
                        reloadSnapshots()
                    } else {
                        Haptics.warning()
                        alertMessage = "创建本地快照失败，请检查设备剩余存储空间。"
                    }
                } label: {
                    Label("立即创建一份本地快照", systemImage: "plus.circle.fill")
                }
                .disabled(isRestoring)
            }
        }
        .navigationTitle("从自动快照恢复")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadSnapshots() }
        .confirmationDialog(
            "恢复此本地快照？",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            titleVisibility: .visible,
            presenting: pendingRestore
        ) { snap in
            Button("确认回滚到此快照", role: .destructive) {
                pendingRestore = nil
                Task { @MainActor in
                    await performRestore(snap)
                }
            }
            Button("取消", role: .cancel) { pendingRestore = nil }
        } message: { snap in
            Text("将当前数据库原子替换为 \(Self.timeFormatter.string(from: snap.createdAt)) 的快照（\(snap.reasonTitle)，\(snap.chunkCount) 段轨迹 / \(snap.stayCount) 条到访）。替换前会先为当前状态留存一份快照。")
        }
        .overlay {
            if isRestoring {
                ZStack {
                    Color.black.opacity(0.32).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在从快照恢复")
                            .font(.headline)
                        ProgressView(value: restoreProgress, total: 1.0)
                        if !restoreDetail.isEmpty {
                            Text(restoreDetail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(22)
                    .frame(maxWidth: 270)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func reloadSnapshots() {
        snapshots = store.listAutoBackups()
    }

    private func performRestore(_ snap: DataStore.AutoBackupSnapshot) async {
        guard !isRestoring else { return }
        isRestoring = true
        restoreProgress = 0.1
        restoreDetail = "正在校验快照完整性…"
        let res = await store.restoreBackupAsync(from: snap.url) { prog, msg in
            restoreProgress = prog
            restoreDetail = msg
        }
        isRestoring = false
        reloadSnapshots()
        if res.success {
            engine.reloadAfterRestore()
            tagger.enqueue()
            Haptics.success()
            alertMessage = "已回滚到该快照：共载入 \(store.chunks.count) 段轨迹、\(store.stays.count) 个地点、\(store.trips.count) 段旅程。"
        } else {
            Haptics.warning()
            alertMessage = res.errorMessage ?? "快照恢复失败，原本地数据完好无损。"
        }
    }
}

struct LocationDiagnosticsView: View {
    @EnvironmentObject private var engine: LocationEngine
    @EnvironmentObject private var tagger: PlaceTagger
    @ObservedObject private var blackbox = CrashBlackbox.shared
    @State private var snapshot: LocationDiagnostics = LocationDiagnostics.empty()
    @State private var showResetConfirm = false
    @State private var copiedLogs = false
    @State private var copiedCrashLog = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        Form {
            if blackbox.hasUnacknowledgedCrash {
                crashBannerSection
            }
            liveStatusSection
            #if DEBUG
            debugSimulatorSection
            #endif
            todaySummarySection
            modeBreakdownSection
            eventLogSection
        }
        .navigationTitle("定位与耗电诊断")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    copyDiagnosticLogs()
                } label: {
                    Image(systemName: copiedLogs ? "checkmark" : "doc.on.doc")
                        .foregroundColor(copiedLogs ? .green : .accentColor)
                }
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

    private var crashBannerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.title3)
                        .foregroundColor(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("检测到上次运行发生异常崩溃")
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(.red)
                        if let ts = blackbox.latestCrashTimestamp {
                            Text("记录时间：\(Self.fullDateFormatter.string(from: ts))")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                }
                if let headline = blackbox.latestCrashHeadline {
                    Text(headline)
                        .font(.caption.monospaced())
                        .foregroundColor(.primary.opacity(0.85))
                        .lineLimit(3)
                }
                HStack(spacing: 10) {
                    Button {
                        if let report = blackbox.latestCrashReport() {
                            UIPasteboard.general.string = report
                            Haptics.success()
                            copiedCrashLog = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                copiedCrashLog = false
                            }
                        }
                    } label: {
                        Label(copiedCrashLog ? "已复制崩溃日志" : "复制崩溃现场日志", systemImage: copiedCrashLog ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(copiedCrashLog ? .green : .red)
                    .controlSize(.small)

                    Button("知道了") {
                        Haptics.selection()
                        blackbox.acknowledgeCrash()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("黑匣子告警")
        }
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

    #if DEBUG
    @AppStorage("wt16.debug.perfHUD.enabled") private var debugPerfHUDEnabled: Bool = true
    @AppStorage("wt16.debug.clusterAnimThreshold") private var debugClusterAnimThreshold: Int = 200

    private var debugSimulatorSection: some View {
        Section {
            Toggle(isOn: $debugPerfHUDEnabled) {
                Label("性能监控悬浮窗（FPS / CPU / 内存 / 卡顿日志）", systemImage: "gauge.with.dots.needle.67percent")
            }

            Stepper(value: $debugClusterAnimThreshold, in: 0...1000, step: 20) {
                Label("地图聚合动画阈值：\(debugClusterAnimThreshold) 个", systemImage: "sparkles")
            }

            Button {
                UIPasteboard.general.string = DebugPerfMonitor.shared.exportLogReport()
                Haptics.success()
            } label: {
                Label("复制性能与卡顿诊断日志（\(DebugPerfMonitor.shared.logs.count) 条）", systemImage: "doc.on.doc")
            }

            Button {
                UIPasteboard.general.string = PresentationScheduler.dumpUIHierarchyReport()
                Haptics.success()
            } label: {
                Label("复制当前 UI 窗口与弹窗现场快照", systemImage: "rectangle.stack.badge.magnifyingglass")
            }

            Button {
                Haptics.medium()
                engine.debugStartStopAndGoSimulation()
                refresh()
            } label: {
                Label("模拟「走走停停」行程（停→走360m→停）", systemImage: "figure.walk.motion")
            }

            Button {
                Haptics.light()
                engine.debugInjectGPSDrift(distanceMeters: 220, accuracy: 12)
                refresh()
            } label: {
                Label("注入瞬时 220m 飞点（测 isJump 过滤）", systemImage: "bolt.horizontal.fill")
            }

            Button {
                Haptics.light()
                engine.debugInjectGPSDrift(distanceMeters: 160, accuracy: 160)
                refresh()
            } label: {
                Label("注入室内 160m 基站粗漂移（精度 160m）", systemImage: "antenna.radiowaves.left.and.right")
            }

            Button {
                Haptics.light()
                engine.debugInjectOutOfOrderPoint()
                refresh()
            } label: {
                Label("注入乱序旧时间戳（测防倒挂）", systemImage: "clock.arrow.2.circlepath")
            }

            Button {
                Haptics.light()
                engine.debugSimulateRuleFenceDrift()
                refresh()
            } label: {
                Label("模拟夜间活跃围栏误进/误出", systemImage: "circle.dashed")
            }

            if let status = engine.debugSimStatus {
                HStack(spacing: 8) {
                    Text(status)
                        .font(.caption)
                        .foregroundColor(.orange)
                    Spacer()
                    Button("停止") {
                        engine.debugStopSimulation()
                        refresh()
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        } header: {
            Text("Xcode 调试模拟器（仅 Debug 包可见）")
        } footer: {
            Text("直接向真实定位管线注入坐标、精度与围栏事件，点击后可在下方「最近状态流转」与「今天」页核对过滤与记录效果。")
        }
    }
    #endif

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
            ("stayOnly", "仅停留模式"),
            ("battery", "省电模式"),
            ("balanced", "均衡模式"),
            ("precise", "精细模式"),
            ("continuous", "持续模式"),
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
            Button {
                copyDiagnosticLogs()
            } label: {
                HStack {
                    Label(copiedLogs ? "已复制诊断日志到剪贴板" : "复制诊断日志（含版本与设备信息）", systemImage: copiedLogs ? "checkmark.circle.fill" : "doc.on.doc")
                        .foregroundColor(copiedLogs ? .green : .accentColor)
                    Spacer()
                    Text("\(snapshot.recentEvents.count) 条")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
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
            Text("最近状态流转（\(snapshot.recentEvents.count)/200 条）")
        }
    }

    private func refresh() {
        snapshot = engine.diagnosticsSnapshot()
    }

    private func copyDiagnosticLogs() {
        refresh()
        let bundle = Bundle.main
        let appName = (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle.infoDictionary?["CFBundleName"] as? String) ?? "漫迹16"
        let ver = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let bundleID = bundle.bundleIdentifier ?? "?"
        #if DEBUG
        let buildType = "Debug"
        #else
        let buildType = "Release"
        #endif
        let deviceModel: String = {
            var sys = utsname()
            uname(&sys)
            let mirror = Mirror(reflecting: sys.machine)
            let id = mirror.children.reduce("") { acc, el in
                guard let v = el.value as? Int8, v != 0 else { return acc }
                return acc + String(UnicodeScalar(UInt8(v)))
            }
            return id.isEmpty ? UIDevice.current.model : id
        }()
        let batteryStr: String = {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let level = UIDevice.current.batteryLevel
            return level >= 0 ? "\(Int((level * 100).rounded()))%" : "未知"
        }()

        var lines: [String] = []
        lines.append("=== 漫迹定位诊断日志 ===")
        lines.append("导出时间: \(Self.fullDateFormatter.string(from: Date()))")
        lines.append("应用版本: \(appName) \(ver) (\(build)) [\(buildType)]")
        lines.append("Bundle ID: \(bundleID)")
        lines.append("系统设备: iOS \(UIDevice.current.systemVersion) / \(deviceModel) / 电量 \(batteryStr)")
        lines.append("当前模式: \(engine.precision.title) | 记录: \(engine.isRecording ? "开" : "关") | 锁定: \(engine.isLockedByShortcut ? "快捷指令锁定" : "否") | 活动: \(engine.activity.title)")
        lines.append("防漂移: \(engine.antiDriftConfig.enabledSummary) | 夜间静默: \(engine.antiDriftConfig.enableNightSilence ? engine.antiDriftConfig.nightRangeLabel : "关")")
        lines.append("芯片状态: GPS=\(engine.isUpdatingGPS ? "开" : "关") | 休眠=\(engine.isSettled ? "是" : "否") | 短距巡检=\(engine.isShortRangePatrol ? "开" : "关") | 自动暂停=\(engine.pausesAutomaticallyEnabled ? "开" : "关")")
        lines.append("围栏配置: \(engine.currentActiveFenceRadiusLabel) | 监听围栏=\(engine.activeFenceCount) | 显著位置=\(engine.isMonitoringSignificant ? "开" : "关") | 到访=\(engine.isMonitoringVisits ? "开" : "关")")
        lines.append("当前停留: \(engine.openStay?.displayName ?? "无")")
        lines.append("今日统计 (\(snapshot.dayKey)): GPS \(formatDuration(snapshot.gpsActiveSeconds)) | 休眠 \(formatDuration(snapshot.settledSeconds)) | 回调 \(snapshot.totalLocationCallbacks) | 存点 \(snapshot.totalSavedPoints) | 暂停 \(snapshot.systemPauseCount) | 出围栏 \(snapshot.fenceExitCount) | 到访 \(snapshot.visitCallbackCount)")
        lines.append("--- 最近状态流转 (\(snapshot.recentEvents.count) 条，最新在前) ---")
        if snapshot.recentEvents.isEmpty {
            lines.append("(无记录)")
        } else {
            for event in snapshot.recentEvents {
                let ts = Self.timeFormatter.string(from: event.timestamp)
                let pct = event.batteryPercent.map { "\($0)%" } ?? "--"
                lines.append("[\(ts)] [\(pct)] [\(event.kind)] \(event.detail)")
            }
        }
        lines.append("")
        lines.append(CrashBlackbox.shared.diagnosticSummarySection())
        UIPasteboard.general.string = lines.joined(separator: "\n")
        Haptics.success()
        withAnimation(.easeInOut(duration: 0.2)) { copiedLogs = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation(.easeInOut(duration: 0.2)) { copiedLogs = false }
        }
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

    private enum ActiveSheet: Identifiable {
        case editor(CategoryEditorTarget)
        case reassign(CustomPlaceCategory)
        case groupEditor(CustomCategoryGroup?)
        case pinPicker

        var id: String {
            switch self {
            case .editor(let target): return "editor.\(target.id)"
            case .reassign(let custom): return "reassign.\(custom.id)"
            case .groupEditor(let group): return "group.\(group?.id ?? "new")"
            case .pinPicker: return "pinPicker"
            }
        }
    }

    private enum ActiveDialog: Identifiable {
        case deleteCustom(PendingCustomDelete)
        case resetPinned
        case resetOrder
        case resetStyles

        var id: String {
            switch self {
            case .deleteCustom(let item): return "delete.\(item.id)"
            case .resetPinned: return "resetPinned"
            case .resetOrder: return "resetOrder"
            case .resetStyles: return "resetStyles"
            }
        }

        var title: String {
            switch self {
            case .deleteCustom(let item): return "删除「\(item.category.title)」？"
            case .resetPinned: return "恢复默认主菜单？"
            case .resetOrder: return "恢复内置类型默认排序？"
            case .resetStyles: return "恢复内置类型默认样式？"
            }
        }
    }

    @State private var editMode: EditMode = .inactive
    @State private var activeSheet: ActiveSheet?
    @State private var activeDialog: ActiveDialog?
    @State private var pendingDialog: ActiveDialog?
    @State private var pendingSheet: ActiveSheet?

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
            // 1. 主菜单置顶区（原生左滑取消置顶 / 长按或点「排序」拖动原生三道杠 / 点击改样式）
            Section {
                ForEach(prefs.pinnedEntries) { entry in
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
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if prefs.pinned.count > 1 {
                            Button(role: .destructive) {
                                Haptics.selection()
                                prefs.togglePin(entry.id)
                            } label: {
                                Label("取消置顶", systemImage: "pin.slash")
                            }
                        }
                    }
                }
                .onMove { source, destination in
                    prefs.move(from: source, to: destination)
                }
                .deleteDisabled(true)

                Button {
                    Haptics.selection()
                    activeSheet = .pinPicker
                } label: {
                    Label("从现有类型添加…", systemImage: "checklist")
                        .foregroundColor(.accentColor)
                }
            } header: {
                Text("主菜单常用类型（\(prefs.pinned.count)）")
            } footer: {
                Text("左滑可取消置顶（至少保留 1 项），点击可改名/图标/颜色；长按行或点右上角「排序」可拖动调整顺序。所有配置都会随本地数据库一起备份。")
            }

            // 1.5 我的自定义分组区（可自由创建分组并往里添加任意已有内置/自定义类型）
            Section {
                ForEach(prefs.customGroups) { group in
                    Button {
                        Haptics.selection()
                        activeSheet = .groupEditor(group)
                    } label: {
                        HStack(spacing: 12) {
                            categoryBadge(symbol: group.symbol, tint: .accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.title)
                                    .foregroundColor(.primary)
                                Text("\(group.itemIDs.count) 个类型")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Haptics.selection()
                            prefs.deleteCustomGroup(id: group.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                .onMove { source, destination in
                    prefs.moveCustomGroups(from: source, to: destination)
                }
                .deleteDisabled(true)

                Button {
                    Haptics.selection()
                    activeSheet = .groupEditor(nil)
                } label: {
                    Label("新建自定义分组", systemImage: "folder.badge.plus")
                        .foregroundColor(.accentColor)
                }
            } header: {
                Text("我的自定义分组（\(prefs.customGroups.count)）")
            } footer: {
                Text("可把常用的内置或自定义类型归入自己的分组，选择地点类型时会在「更多类型」最上方显示。")
            }

            // 2. 我的自定义类型区（支持新建、原生左滑安全删除、长按或点「排序」拖动、编辑、置顶）
            Section {
                if prefs.customCategories.isEmpty {
                    Button {
                        Haptics.selection()
                        activeSheet = .editor(.create)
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
                                activeSheet = .editor(.editCustom(custom))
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
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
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
                        activeSheet = .editor(.create)
                    } label: {
                        Label("新建自定义类型", systemImage: "plus")
                    }
                }
            } header: {
                Text("我的自定义类型（\(prefs.customCategories.count)）")
            } footer: {
                Text("左滑可安全删除（若已有地点使用支持批量迁移），点击左侧改样式，点右侧圆圈置顶到主菜单；长按或点右上角「排序」可调整顺序。")
            }

            // 3. 内置类型全列表（支持长按或点「排序」拖动排序 + 点左侧改样式 + 点右侧置顶）
            ForEach(allSections) { section in
                let groupHidden: Bool = {
                    if case .group(let g) = section.kind { return prefs.isGroupHidden(g) }
                    return false
                }()
                Section {
                    if !groupHidden {
                        ForEach(section.entries) { entry in
                            let hidden = prefs.isHidden(entry.id)
                            HStack(spacing: 10) {
                                Button {
                                    Haptics.selection()
                                    activeSheet = .editor(.editBuiltIn(entry.id))
                                } label: {
                                    HStack(spacing: 12) {
                                        categoryBadge(symbol: entry.symbol, tint: entry.tint)
                                        Text(entry.title)
                                            .foregroundColor(hidden ? .secondary : .primary)
                                        if hidden {
                                            tagPill("已隐藏", color: .secondary)
                                        } else if prefs.hasOverride(for: entry.id) {
                                            tagPill("已改", color: .orange)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .opacity(hidden ? 0.55 : 1)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    Haptics.selection()
                                    prefs.toggleHidden(entry.id)
                                } label: {
                                    Image(systemName: hidden ? "eye.slash" : "eye")
                                        .font(.subheadline)
                                        .foregroundColor(hidden ? .orange : Color(.tertiaryLabel))
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(hidden ? "显示类型" : "隐藏类型")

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
                    }
                } header: {
                    HStack {
                        Text(section.title)
                        Spacer()
                        if case .group(let g) = section.kind {
                            Button {
                                Haptics.selection()
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    prefs.toggleGroupHidden(g)
                                }
                            } label: {
                                Text(groupHidden ? "已隐藏·显示" : "隐藏整组")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(groupHidden ? .accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Section {
            } footer: {
                Text("所有内置分组都支持长按拖动或点右上角「排序」调整顺序（选择地点类型时同步生效）；点击左侧改名/图标/配色，点右侧圆圈置顶到主菜单。")
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle("类型管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Haptics.selection()
                    activeSheet = .editor(.create)
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(editMode.isEditing ? "完成" : "排序") {
                    Haptics.selection()
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                }
                .fontWeight(editMode.isEditing ? .semibold : .regular)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("恢复默认主菜单") {
                        Haptics.selection()
                        activeDialog = .resetPinned
                    }
                    Button("恢复内置类型默认排序") {
                        Haptics.selection()
                        activeDialog = .resetOrder
                    }
                    .disabled(prefs.sectionOrders.isEmpty)
                    Button("恢复内置类型默认样式") {
                        Haptics.selection()
                        activeDialog = .resetStyles
                    }
                    .disabled(prefs.overrides.isEmpty)
                    Button("显示全部已隐藏类型") {
                        Haptics.selection()
                        for id in Array(prefs.hiddenIDs) { prefs.toggleHidden(id) }
                    }
                    .disabled(prefs.hiddenIDs.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            activeSheet = nil
            if let next = pendingDialog {
                pendingDialog = nil
                PresentationScheduler.whenReady {
                    if activeDialog == nil {
                        activeDialog = next
                    }
                }
            }
        }) { sheet in
            switch sheet {
            case .editor(let target):
                PlaceCategoryEditorSheet(target: target) { customToDelete in
                    let used = usageCount(for: customToDelete.id)
                    pendingDialog = .deleteCustom(PendingCustomDelete(category: customToDelete, stayCount: used.stays, ruleCount: used.rules))
                    activeSheet = nil
                }
            case .reassign(let custom):
                ReassignCategorySheet(deleting: custom) { targetID in
                    store.reassignCategory(from: custom.id, to: targetID)
                    prefs.deleteCustomCategory(id: custom.id)
                    Haptics.success()
                }
            case .groupEditor(let group):
                CustomGroupEditorSheet(group: group)
            case .pinPicker:
                CategoryPinMultiSelectSheet()
            }
        }
        .confirmationDialog(
            activeDialog?.title ?? "",
            isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
            titleVisibility: .visible,
            presenting: activeDialog
        ) { dialog in
            switch dialog {
            case .deleteCustom(let item):
                if item.isInUse {
                    Button("迁移到其他类型并删除") {
                        pendingSheet = .reassign(item.category)
                        activeDialog = nil
                    }
                    Button("清除这些地点的类型并删除", role: .destructive) {
                        store.reassignCategory(from: item.category.id, to: nil)
                        prefs.deleteCustomCategory(id: item.category.id)
                        activeDialog = nil
                        Haptics.success()
                    }
                } else {
                    Button("删除", role: .destructive) {
                        prefs.deleteCustomCategory(id: item.category.id)
                        activeDialog = nil
                        Haptics.success()
                    }
                }
            case .resetPinned:
                Button("恢复默认", role: .destructive) {
                    prefs.resetToDefault()
                    activeDialog = nil
                    Haptics.success()
                }
            case .resetOrder:
                Button("恢复默认排序", role: .destructive) {
                    prefs.resetSectionOrders()
                    activeDialog = nil
                    Haptics.success()
                }
            case .resetStyles:
                Button("恢复默认样式", role: .destructive) {
                    prefs.clearAllOverrides()
                    activeDialog = nil
                    Haptics.success()
                }
            }
            Button("取消", role: .cancel) { activeDialog = nil }
        } message: { dialog in
            switch dialog {
            case .deleteCustom(let item):
                if item.isInUse {
                    Text("当前有 \(item.stayCount) 条停留记录、\(item.ruleCount) 个地点规则正在使用此类型。你可以把它们批量迁移到另一个类型，或直接清除类型标记。")
                } else {
                    Text("尚无地点使用此自定义类型，删除后不会影响现有记录。")
                }
            case .resetPinned:
                Text("将主菜单恢复为默认 8 项，不会删除你的自定义类型。")
            case .resetOrder:
                Text("将「个人与常用」及各内置分组的类型顺序恢复为默认排列，不影响主菜单置顶和自定义样式。")
            case .resetStyles:
                Text("清除所有内置类型的自定义名称、图标和颜色，自定义类型不受影响。")
            }
        }
        .onChange(of: activeDialog == nil) { isDismissed in
            if isDismissed, let next = pendingSheet {
                pendingSheet = nil
                PresentationScheduler.afterDismiss {
                    if activeSheet == nil {
                        activeSheet = next
                    }
                }
            }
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
            activeSheet = .editor(.editCustom(custom))
        } else {
            activeSheet = .editor(.editBuiltIn(id))
        }
    }

    private func usageCount(for categoryID: String) -> (stays: Int, rules: Int) {
        let stays = store.stays.filter { $0.categoryRaw == categoryID }.count
        let rules = store.placeRules.filter { $0.categoryRaw == categoryID }.count
        return (stays, rules)
    }

    private func requestDelete(_ custom: CustomPlaceCategory) {
        let used = usageCount(for: custom.id)
        activeDialog = .deleteCustom(PendingCustomDelete(category: custom, stayCount: used.stays, ruleCount: used.rules))
    }
}

// MARK: - 多选添加已有类型到主菜单

private struct CategoryPinMultiSelectSheet: View {
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedIDs: Set<String> = Set(PlaceCategoryPreferences.shared.pinned)

    private var candidates: [PlaceTypeEntry] {
        let all = prefs.allSelectableEntries()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(candidates) { entry in
                    let checked = selectedIDs.contains(entry.id)
                    Button {
                        Haptics.selection()
                        if checked {
                            if selectedIDs.count > 1 { selectedIDs.remove(entry.id) }
                        } else {
                            selectedIDs.insert(entry.id)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.symbol)
                                .foregroundColor(entry.tint)
                                .frame(width: 24)
                            Text(entry.title)
                                .foregroundColor(.primary)
                            Spacer()
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(checked ? .accentColor : Color(.tertiaryLabel))
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点类型")
            .navigationTitle("选择常用类型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let orderedExisting = prefs.pinned.filter { selectedIDs.contains($0) }
                        let added = prefs.allSelectableEntries().map(\.id).filter { selectedIDs.contains($0) && !orderedExisting.contains($0) }
                        prefs.setPinned(orderedExisting + added)
                        Haptics.success()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(selectedIDs.isEmpty)
                }
            }
        }
    }
}

// MARK: - 新建 / 编辑自定义分组

private struct CustomGroupEditorSheet: View {
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    let group: CustomCategoryGroup?
    @State private var title: String
    @State private var symbol: String
    @State private var selectedIDs: [String]
    @State private var query = ""

    private let groupSymbols = ["folder.fill", "star.fill", "heart.fill", "sparkles", "fork.knife", "cup.and.saucer.fill", "bag.fill", "car.fill", "airplane", "binoculars.fill", "house.fill", "briefcase.fill"]

    init(group: CustomCategoryGroup?) {
        self.group = group
        _title = State(initialValue: group?.title ?? "")
        _symbol = State(initialValue: group?.symbol ?? "folder.fill")
        _selectedIDs = State(initialValue: group?.itemIDs ?? [])
    }

    private var candidates: [PlaceTypeEntry] {
        let all = prefs.allSelectableEntries()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("分组信息") {
                    TextField("分组名称（如：日常高频、旅行清单）", text: $title)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(groupSymbols, id: \.self) { s in
                                Button {
                                    Haptics.selection()
                                    symbol = s
                                } label: {
                                    Image(systemName: s)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(symbol == s ? .white : .primary)
                                        .frame(width: 34, height: 34)
                                        .background(symbol == s ? Color.accentColor : Color(.tertiarySystemFill), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("包含的类型（已选 \(selectedIDs.count)）") {
                    ForEach(candidates) { entry in
                        let idx = selectedIDs.firstIndex(of: entry.id)
                        Button {
                            Haptics.selection()
                            if let idx {
                                selectedIDs.remove(at: idx)
                            } else {
                                selectedIDs.append(entry.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: entry.symbol)
                                    .foregroundColor(entry.tint)
                                    .frame(width: 24)
                                Text(entry.title)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: idx != nil ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(idx != nil ? .accentColor : Color(.tertiaryLabel))
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索已有类型加入分组")
            .navigationTitle(group == nil ? "新建自定义分组" : "编辑分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let group {
                            prefs.updateCustomGroup(id: group.id, title: title, symbol: symbol, itemIDs: selectedIDs)
                        } else {
                            prefs.addCustomGroup(title: title, symbol: symbol, itemIDs: selectedIDs)
                        }
                        Haptics.success()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - 新建 / 编辑地点类型弹窗

private struct PlaceCategoryEditorSheet: View {
    @ObservedObject private var prefs = PlaceCategoryPreferences.shared
    @Environment(\.dismiss) private var dismiss

    let target: CategoryEditorTarget
    let onRequestDeleteCustom: (CustomPlaceCategory) -> Void

    @State private var title: String
    @State private var symbol: String
    @State private var color: PlaceCategoryColor
    @State private var pinToMainMenu: Bool
    @State private var keywordsText: String
    @State private var expandedSymbolGroups: Set<String>

    init(target: CategoryEditorTarget, onRequestDeleteCustom: @escaping (CustomPlaceCategory) -> Void) {
        self.target = target
        self.onRequestDeleteCustom = onRequestDeleteCustom
        let prefs = PlaceCategoryPreferences.shared
        let initTitle: String
        let initSymbol: String
        let initColor: PlaceCategoryColor
        let initKeywords: String
        switch target {
        case .create:
            initTitle = ""
            initSymbol = "star.fill"
            initColor = .blue
            initKeywords = ""
        case .editCustom(let c):
            initTitle = c.title
            initSymbol = c.symbol
            initColor = c.colorOption
            initKeywords = prefs.keywords(for: c.id).joined(separator: "、")
        case .editBuiltIn(let id):
            let entry = prefs.entry(for: id)
            let def = PlaceCategoryPreferences.defaultStyle(for: id)
            let ov = prefs.overrides[id]
            initTitle = entry.title
            initSymbol = entry.symbol
            initColor = ov?.colorOption ?? def.color
            initKeywords = prefs.keywords(for: id).joined(separator: "、")
        }
        var initExpanded = Set<String>()
        for group in PlaceCategoryPreferences.symbolPalette {
            if let idx = group.symbols.firstIndex(of: initSymbol), idx >= 11 {
                initExpanded.insert(group.group)
            }
        }
        _title = State(initialValue: initTitle)
        _symbol = State(initialValue: initSymbol)
        _color = State(initialValue: initColor)
        _pinToMainMenu = State(initialValue: true)
        _keywordsText = State(initialValue: initKeywords)
        _expandedSymbolGroups = State(initialValue: initExpanded)
    }

    private var navTitle: String {
        switch target {
        case .create: return "新建自定义类型"
        case .editCustom: return "编辑自定义类型"
        case .editBuiltIn: return "编辑地点类型"
        }
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var builtInDefaultKeywords: [String] {
        if case .editBuiltIn(let rawID) = target {
            return PlaceCategoryPreferences.defaultMatchKeywords[rawID] ?? []
        }
        return []
    }

    private enum SymbolGridCell: Identifiable {
        case symbol(String)
        case toggleMore(expanded: Bool)
        case spacer(Int)

        var id: String {
            switch self {
            case .symbol(let s): return "s.\(s)"
            case .toggleMore(let e): return "m.\(e)"
            case .spacer(let i): return "p.\(i)"
            }
        }
    }

    private func symbolGridRows(for symbols: [String], hasMore: Bool, isExpanded: Bool) -> [[SymbolGridCell]] {
        var cells: [SymbolGridCell] = symbols.map { .symbol($0) }
        if hasMore {
            cells.append(.toggleMore(expanded: isExpanded))
        }
        let remainder = cells.count % 6
        if remainder != 0 {
            for i in 0..<(6 - remainder) {
                cells.append(.spacer(i))
            }
        }
        var rows: [[SymbolGridCell]] = []
        var idx = 0
        while idx < cells.count {
            rows.append(Array(cells[idx..<min(idx + 6, cells.count)]))
            idx += 6
        }
        return rows
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // 顶部居中大图标 + 名称输入框（简洁样式）
                    VStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(color.color.gradient)
                                .frame(width: 78, height: 78)
                                .shadow(color: color.color.opacity(0.30), radius: 8, y: 4)
                            Image(systemName: symbol)
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        .padding(.top, 4)

                        TextField("输入类型名称（如：健身房、老家）", text: $title)
                            .multilineTextAlignment(.center)
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        if case .create = target {
                            Divider()
                            Toggle("创建后同时置顶到主菜单", isOn: $pinToMainMenu)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    // 颜色选择
                    groupedCardSection(title: "颜色") {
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
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }

                    // 自动匹配关键词（可查看内置文本并自定义增删）
                    groupedCardSection(
                        title: "自动匹配关键词",
                        footer: "当苹果地图未返回明确类型或仅返回「商店」时，商户名包含以上任意关键词会自动归入此类型。"
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("用顿号、逗号或空格分隔（如：理发、美发、造型）", text: $keywordsText, axis: .vertical)
                                .lineLimit(2...5)
                                .font(.subheadline)
                            if !builtInDefaultKeywords.isEmpty {
                                let currentParsed = PlaceCategoryPreferences.parseKeywords(keywordsText)
                                if currentParsed != builtInDefaultKeywords {
                                    Divider()
                                    Button("恢复内置关键词") {
                                        Haptics.selection()
                                        keywordsText = builtInDefaultKeywords.joined(separator: "、")
                                    }
                                    .font(.subheadline)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }

                    // 每类默认展示两行（11 个图标 + 末尾「更多」）；使用 ScrollView + VStack 分组卡片彻底规避 iOS 16 Form UICollectionView 高度缓存裁切问题，同时保留顺滑展开/收起动画
                    ForEach(PlaceCategoryPreferences.symbolPalette, id: \.group) { group in
                        let isExpanded = expandedSymbolGroups.contains(group.group)
                        let hasMore = group.symbols.count > 12
                        let visibleSymbols = (hasMore && !isExpanded) ? Array(group.symbols.prefix(11)) : group.symbols
                        let rows = symbolGridRows(for: visibleSymbols, hasMore: hasMore, isExpanded: isExpanded)

                        groupedCardSection(title: group.group) {
                            VStack(spacing: 10) {
                                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                    HStack(spacing: 8) {
                                        ForEach(row) { cell in
                                            switch cell {
                                            case .symbol(let sym):
                                                symbolTile(sym)
                                            case .toggleMore(let expanded):
                                                Button {
                                                    Haptics.selection()
                                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                                                        if expanded {
                                                            expandedSymbolGroups.remove(group.group)
                                                        } else {
                                                            expandedSymbolGroups.insert(group.group)
                                                        }
                                                    }
                                                } label: {
                                                    VStack(spacing: 1) {
                                                        Image(systemName: expanded ? "chevron.up" : "ellipsis")
                                                            .font(.system(size: 13, weight: .semibold))
                                                        Text(expanded ? "收起" : "更多")
                                                            .font(.system(size: 9.5, weight: .medium))
                                                    }
                                                    .foregroundColor(.secondary)
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 40)
                                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                }
                                                .buttonStyle(.plain)
                                            case .spacer:
                                                Color.clear
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 40)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }

                    if case .editBuiltIn(let rawID) = target, prefs.hasOverride(for: rawID) {
                        Button("恢复此类型的默认样式与关键词", role: .destructive) {
                            prefs.clearOverride(for: rawID)
                            Haptics.success()
                            dismiss()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if case .editCustom(let custom) = target {
                        Button("删除此自定义类型", role: .destructive) {
                            onRequestDeleteCustom(custom)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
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
        }
    }

    @ViewBuilder
    private func groupedCardSection<Content: View>(title: String, footer: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.footnote)
                .foregroundColor(.secondary)
                .padding(.horizontal, 14)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 14)
            }
        }
    }

    private func symbolTile(_ sym: String) -> some View {
        let selected = sym == symbol
        return Button {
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

    private func save() {
        let parsedKeywords = PlaceCategoryPreferences.parseKeywords(keywordsText)
        let currentTarget = target
        let savedTitle = title
        let savedSymbol = symbol
        let savedColor = color
        let savedPin = pinToMainMenu
        Haptics.success()
        dismiss()
        // 先关闭弹窗，下一帧再提交偏好变更，避免 iOS 16 dismiss 动画与父级 Form 重绘竞争导致假死
        DispatchQueue.main.async {
            switch currentTarget {
            case .create:
                prefs.addCustomCategory(
                    title: savedTitle,
                    symbol: savedSymbol,
                    color: savedColor,
                    pinToMainMenu: savedPin,
                    keywords: parsedKeywords
                )
            case .editCustom(let c):
                prefs.updateCustomCategory(
                    id: c.id,
                    title: savedTitle,
                    symbol: savedSymbol,
                    color: savedColor,
                    keywords: parsedKeywords
                )
            case .editBuiltIn(let id):
                prefs.setOverride(
                    for: id,
                    title: savedTitle,
                    symbol: savedSymbol,
                    color: savedColor,
                    keywords: parsedKeywords
                )
            }
        }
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

// MARK: - 分模式自定义停留时长阈值配置页

private struct VisitDwellThresholdView: View {
    let currentPrecision: LocationEngine.Precision

    @State private var stayOnlyMinutes: Int = VisitRule.minutes(forModeRaw: "stayOnly")
    @State private var batteryMinutes: Int = VisitRule.minutes(forModeRaw: "battery")
    @State private var balancedMinutes: Int = VisitRule.minutes(forModeRaw: "balanced")
    @State private var preciseMinutes: Int = VisitRule.minutes(forModeRaw: "precise")
    @State private var continuousMinutes: Int = VisitRule.minutes(forModeRaw: "continuous")
    @State private var importedMinutes: Int = VisitRule.minutes(forModeRaw: "imported")

    private func binding(for precision: LocationEngine.Precision) -> Binding<Int> {
        switch precision {
        case .stayOnly:
            return Binding(
                get: { stayOnlyMinutes },
                set: { stayOnlyMinutes = $0; VisitRule.setMinutes($0, forModeRaw: "stayOnly"); Haptics.selection() }
            )
        case .battery:
            return Binding(
                get: { batteryMinutes },
                set: { batteryMinutes = $0; VisitRule.setMinutes($0, forModeRaw: "battery"); Haptics.selection() }
            )
        case .balanced:
            return Binding(
                get: { balancedMinutes },
                set: { balancedMinutes = $0; VisitRule.setMinutes($0, forModeRaw: "balanced"); Haptics.selection() }
            )
        case .precise:
            return Binding(
                get: { preciseMinutes },
                set: { preciseMinutes = $0; VisitRule.setMinutes($0, forModeRaw: "precise"); Haptics.selection() }
            )
        case .continuous:
            return Binding(
                get: { continuousMinutes },
                set: { continuousMinutes = $0; VisitRule.setMinutes($0, forModeRaw: "continuous"); Haptics.selection() }
            )
        }
    }

    private func modeTint(for precision: LocationEngine.Precision) -> Color {
        switch precision {
        case .stayOnly: return .indigo
        case .battery: return .green
        case .balanced: return .blue
        case .precise: return .orange
        case .continuous: return .purple
        }
    }

    private func modeSymbol(for precision: LocationEngine.Precision) -> String {
        switch precision {
        case .stayOnly: return "mappin.and.ellipse"
        case .battery: return "leaf.fill"
        case .balanced: return "scope"
        case .precise: return "figure.walk"
        case .continuous: return "bolt.fill"
        }
    }

    var body: some View {
        Form {
            Section {
                ForEach(LocationEngine.Precision.allCases) { mode in
                    let defMins = VisitRule.defaultMinutes(for: mode.rawValue)
                    Picker(selection: binding(for: mode)) {
                        ForEach(VisitRule.choices, id: \.self) { mins in
                            if mins == 0 {
                                Text("自动（\(defMins) 分钟）").tag(mins)
                            } else {
                                Text("\(mins) 分钟").tag(mins)
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            SettingsIconBadge(symbol: modeSymbol(for: mode), color: modeTint(for: mode))
                            HStack(spacing: 6) {
                                Text("\(mode.title)模式")
                                if mode == currentPrecision {
                                    Text("当前")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("实时记录模式")
            } footer: {
                Text("不同记录精度可分别设置停留多久才计为一次到访；若某个地点单独配置了「常用地点规则」中的最短停留时长，仍以该地点规则优先。")
            }

            Section {
                Picker(selection: Binding(
                    get: { importedMinutes },
                    set: { importedMinutes = $0; VisitRule.setMinutes($0, forModeRaw: "imported"); Haptics.selection() }
                )) {
                    ForEach(VisitRule.choices, id: \.self) { mins in
                        if mins == 0 {
                            Text("自动（\(VisitRule.defaultMinutes(for: "imported")) 分钟）").tag(mins)
                        } else {
                            Text("\(mins) 分钟").tag(mins)
                        }
                    }
                } label: {
                    SettingsRowLabel(title: "导入轨迹（GPX / CSV）", symbol: "square.and.arrow.down", color: .teal)
                }
            } header: {
                Text("导入轨迹")
            } footer: {
                Text("修改导入轨迹阈值后，可返回设置页点击「整理已有轨迹」按新阈值重算历史导入的停留点。")
            }

            Section {
                Button("全部恢复默认", role: .destructive) {
                    VisitRule.resetAllToAuto()
                    stayOnlyMinutes = 0
                    batteryMinutes = 0
                    balancedMinutes = 0
                    preciseMinutes = 0
                    continuousMinutes = 0
                    importedMinutes = 0
                    Haptics.success()
                }
            }
        }
        .navigationTitle("多久算一次到访")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 高德 Web 服务精准商户识别配置页（自带个人免费 Key，纯 URLSession 零 SDK）

private struct AmapPOISettingsView: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger

    @AppStorage(AmapPOIService.apiKeyDefaultsKey) private var apiKey: String = ""
    @AppStorage(AmapPOIService.enabledDefaultsKey) private var isEnabled: Bool = true
    @State private var isTesting = false
    @State private var testResult: (ok: Bool, message: String)?

    @State private var includePhotoStays = false
    @State private var onlyMissingPlaceName = false
    @State private var onlySystemFailed = false
    @State private var showBatchConfirm = false
    @State private var batchResult: PlaceTagger.AmapBatchRefreshResult?

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var amapReady: Bool {
        isEnabled && !trimmedKey.isEmpty
    }

    private var candidateCount: Int {
        tagger.amapRefreshCandidates(
            includePhotoStays: includePhotoStays,
            onlyMissingPlaceName: onlyMissingPlaceName,
            onlySystemFailed: onlySystemFailed
        ).count
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $isEnabled) {
                    SettingsRowLabel(title: "启用高德精准商户识别", symbol: "building.2.fill", color: .blue)
                }
                .onChange(of: isEnabled) { _ in Haptics.selection() }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("高德 Web 服务 Key")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button("粘贴") {
                            if let str = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                                apiKey = str
                                isEnabled = true
                                testResult = nil
                                Haptics.selection()
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)

                        if !trimmedKey.isEmpty {
                            Button("清空", role: .destructive) {
                                apiKey = ""
                                testResult = nil
                                Haptics.light()
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                    }

                    TextField("粘贴 32 位高德「Web服务」Key", text: $apiKey)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onChange(of: apiKey) { newVal in
                            let cleaned = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                            if cleaned != newVal {
                                apiKey = cleaned
                            }
                            testResult = nil
                        }
                }
                .padding(.vertical, 4)

                Button {
                    guard !isTesting else { return }
                    Haptics.selection()
                    isTesting = true
                    testResult = nil
                    let keyToTest = trimmedKey
                    Task {
                        let res = await AmapPOIService.testKey(keyToTest)
                        await MainActor.run {
                            isTesting = false
                            testResult = res
                            if res.ok { Haptics.success() } else { Haptics.warning() }
                        }
                    }
                } label: {
                    HStack {
                        Label(isTesting ? "正在测试连通性…" : "测试 Key 是否可用", systemImage: "checkmark.shield")
                        Spacer()
                        if isTesting {
                            ProgressView()
                        }
                    }
                }
                .disabled(trimmedKey.isEmpty || isTesting)

                if let res = testResult {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: res.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(res.ok ? .green : .orange)
                            .padding(.top, 2)
                        Text(res.message)
                            .font(.caption)
                            .foregroundColor(res.ok ? .primary : .orange)
                    }
                }
            } header: {
                Text("高德 Web 服务 API")
            } footer: {
                Text("Key 仅保存在你的设备本地，不经任何中转服务器。开启后，中国大陆的停留点会优先调用高德逆地理编码接口获取 120m 内的精准门店名与商户分类；若未填或请求失败，会自动回退使用苹果原生识别。")
            }

            Section {
                Toggle(isOn: $includePhotoStays) {
                    SettingsRowLabel(title: "包含相册导入的地点", symbol: "photo.on.rectangle", color: .orange)
                }
                .disabled(tagger.isAmapBatchRefreshing)
                .onChange(of: includePhotoStays) { _ in Haptics.selection() }

                Toggle(isOn: $onlyMissingPlaceName) {
                    SettingsRowLabel(title: "仅重刷缺少商户名的地点", symbol: "text.magnifyingglass", color: .teal)
                }
                .disabled(tagger.isAmapBatchRefreshing)
                .onChange(of: onlyMissingPlaceName) { _ in Haptics.selection() }

                Toggle(isOn: $onlySystemFailed) {
                    SettingsRowLabel(title: "仅识别系统识别失败的地点", symbol: "exclamationmark.triangle.fill", color: .red)
                }
                .disabled(tagger.isAmapBatchRefreshing)
                .onChange(of: onlySystemFailed) { _ in Haptics.selection() }

                if tagger.isAmapBatchRefreshing {
                    VStack(alignment: .leading, spacing: 8) {
                        if let prog = tagger.amapBatchProgress, prog.total > 0 {
                            ProgressView(value: Double(prog.done), total: Double(prog.total))
                                .tint(.blue)
                        } else {
                            ProgressView()
                        }
                        Text(tagger.progressText ?? "正在使用高德批量重刷…")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)

                    Button(role: .destructive) {
                        Haptics.warning()
                        tagger.cancelAmapBatchRefresh()
                    } label: {
                        Label("停止重刷", systemImage: "stop.circle.fill")
                    }
                } else {
                    Button {
                        Haptics.selection()
                        showBatchConfirm = true
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(symbol: "arrow.triangle.2.circlepath", color: amapReady && candidateCount > 0 ? .blue : .gray)
                            Text("使用高德批量重刷（\(candidateCount) 条）")
                                .foregroundColor(amapReady && candidateCount > 0 && !tagger.isTagging ? .accentColor : .secondary)
                            Spacer()
                            if tagger.isTagging {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!amapReady || candidateCount == 0 || tagger.isTagging)
                }

                if !tagger.isAmapBatchRefreshing, let res = batchResult {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: res.stoppedReason == nil ? "checkmark.circle.fill" : "info.circle.fill")
                                .foregroundColor(res.stoppedReason == nil ? .green : .orange)
                            Text(res.stoppedReason == nil ? "高德批量重刷完成" : "重刷已中止")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text("共处理 \(res.processed)/\(res.total) 条：更新 \(res.updated) 条，消耗高德请求 \(res.apiCalls) 次（同位置复用省 \(res.reusedFromCache) 次）\(res.skippedNoMatch > 0 ? "，无变化 \(res.skippedNoMatch) 条" : "")。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let reason = res.stoppedReason {
                            Text(reason)
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("批量重刷历史国内地点")
            } footer: {
                Text("仅调用高德接口（不触发苹果 50 次/分限速），按时间从近到远刷新。已自动跳过手动改名、手动添加与海外/港澳台记录，个人与自定义地点类型也会保留；35 米内重复到访同一地点只消耗 1 次高德额度，随时可点击停止。")
            }

            Section("如何免费申请个人 Key（约 2 分钟）") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. 打开高德开放平台（lbs.amap.com），登录并完成「个人开发者认证」（免费享 15 万次/月逆地理编码额度）。")
                    Text("2. 进入「控制台 → 应用管理 → 我的应用」，点击「创建新应用」。")
                    Text("3. 点击「添加 Key」，服务平台务必选择「Web服务」（不要选 iOS 平台），保存后复制生成的 32 位 Key 粘贴到上方即可。")
                    Text("4. 填好后，可直接使用上方「批量重刷历史国内地点」，或打开任意停留点详情点右上角「⋯ → 重新识别此地点（查商户）」。")
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("高德精准商户识别")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "使用高德批量重刷 \(candidateCount) 条历史国内地点？",
            isPresented: $showBatchConfirm,
            titleVisibility: .visible
        ) {
            Button("开始批量重刷") {
                batchResult = nil
                let includePhotos = includePhotoStays
                let onlyMissing = onlyMissingPlaceName
                let onlyFailed = onlySystemFailed
                Task {
                    let res = await tagger.batchRefreshChinaStaysWithAmap(
                        includePhotoStays: includePhotos,
                        onlyMissingPlaceName: onlyMissing,
                        onlySystemFailed: onlyFailed
                    )
                    await MainActor.run {
                        batchResult = res
                        if res.stoppedReason == nil {
                            Haptics.success()
                        } else {
                            Haptics.warning()
                        }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将按时间从近到远调用高德接口刷新商户名与分类。你手动改过的名称与个人类型不会被覆盖；35 米内同位置自动复用以节省高德配额，重刷期间请保持 App 在前台。")
        }
    }
}
