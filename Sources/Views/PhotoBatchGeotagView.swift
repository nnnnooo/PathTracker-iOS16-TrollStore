import SwiftUI
import UIKit
import Photos
import MapKit
import CoreLocation

/// 无定位照片筛选 + 地图选点批量补定位（支持按 EXIF 相机型号过滤、无损写入文件 EXIF WGS-84、一键撤销复原原片）。
struct PhotoBatchGeotagView: View {
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger
    @EnvironmentObject private var engine: LocationEngine

    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var allItems: [PhotoBatchGeotagger.UnlocatedPhotoItem] = []
    /// 独立保存已扫描出的相机型号，避免扫描过程中反复改写 allItems 触发整个照片网格重绘与 AttributeGraph 崩溃
    @State private var cameraModels: [String: String] = [:]
    @State private var cachedFilterChips: [FilterChipData] = [FilterChipData(filter: .all, count: 0)]
    @State private var filteredIDs: [String] = []
    @State private var displayedDayGroups: [DayGroup] = []
    @State private var displayLimit: Int = 200
    @State private var hasScannedModels = false

    @State private var isLoadingAssets = false
    @State private var isScanningModels = false
    @State private var scanDone = 0
    @State private var scanTotal = 0
    @State private var modelScanGeneration = 0
    @State private var scanTask: Task<Void, Never>?
    @State private var modelScanTask: Task<Void, Never>?
    @State private var rebuildTask: Task<Void, Never>?

    @State private var excludeScreenshots = true
    @State private var selectedFilter: PhotoBatchGeotagger.CameraFilter = .all
    @State private var selectedIDs: Set<String> = []
    @State private var undoHistory: [PhotoBatchGeotagger.GeotagUndoBatch] = []

    @State private var showMapPicker = false
    @State private var showUndoSheet = false
    @State private var showICloudScanConfirm = false
    @State private var pendingUndoBatch: PhotoBatchGeotagger.GeotagUndoBatch?
    @State private var isUndoing = false
    @State private var alertMessage: String?

    private static let autoScanThreshold = 300
    private static let pageStep = 200

    private struct DayGroup: Identifiable, Sendable {
        let id: Date
        let title: String
        let items: [PhotoBatchGeotagger.UnlocatedPhotoItem]
    }

    private struct FilterChipData: Identifiable, Equatable {
        let filter: PhotoBatchGeotagger.CameraFilter
        let count: Int
        var id: String { filter.id }
    }

    private var displayedPhotoCount: Int {
        min(displayLimit, filteredIDs.count)
    }

    private var hasMorePages: Bool {
        filteredIDs.count > displayLimit
    }

    private var selectedVisibleIDs: [String] {
        guard !selectedIDs.isEmpty else { return [] }
        return filteredIDs.filter { selectedIDs.contains($0) }
    }

    private var initialMapCoordinate: CLLocationCoordinate2D {
        if let loc = engine.currentLocation?.coordinate, CLLocationCoordinate2DIsValid(loc) {
            return loc
        }
        if let latest = store.stays.max(by: { $0.arrival < $1.arrival })?.coordinate,
           CLLocationCoordinate2DIsValid(latest) {
            return latest
        }
        // 默认中心（中国区域）
        return CLLocationCoordinate2D(latitude: 30.2741, longitude: 120.1551)
    }

    var body: some View {
        Group {
            if authStatus != .authorized && authStatus != .limited {
                permissionPlaceholder
            } else if isLoadingAssets && allItems.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在筛选无定位照片…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
            } else {
                mainContent
            }
        }
        .navigationTitle("无定位批量补定位")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !undoHistory.isEmpty {
                    Button {
                        Haptics.selection()
                        showUndoSheet = true
                    } label: {
                        Label("撤销记录", systemImage: "arrow.uturn.backward.circle")
                    }
                }
                Menu {
                    Toggle("排除截屏图片", isOn: $excludeScreenshots)
                    Divider()
                    Button {
                        Haptics.selection()
                        selectedIDs.formUnion(filteredIDs)
                    } label: {
                        Label("全选当前筛选（\(filteredIDs.count)）", systemImage: "checkmark.circle")
                    }
                    .disabled(filteredIDs.isEmpty)

                    Button {
                        Haptics.selection()
                        selectedIDs.removeAll()
                    } label: {
                        Label("清空已选", systemImage: "xmark.circle")
                    }
                    .disabled(selectedIDs.isEmpty)

                    Divider()

                    Button {
                        Haptics.selection()
                        reloadAll(forceRescan: true)
                    } label: {
                        Label("重新扫描无定位照片", systemImage: "arrow.clockwise")
                    }

                    if !allItems.isEmpty {
                        Button {
                            Haptics.selection()
                            startCameraModelScan(allowNetwork: false)
                        } label: {
                            Label(isScanningModels ? "重新识别本地机型" : "按 EXIF 识别相机型号", systemImage: "camera.viewfinder")
                        }
                    }

                    let iCloudCount = cachedFilterChips.first(where: { $0.filter == .iCloudOnly })?.count ?? 0
                    if iCloudCount > 0 {
                        Button {
                            Haptics.selection()
                            showICloudScanConfirm = true
                        } label: {
                            Label("读取 iCloud 照片机型（\(iCloudCount)）", systemImage: "icloud.and.arrow.down")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            undoHistory = PhotoBatchGeotagger.loadUndoHistory()
            if (authStatus == .authorized || authStatus == .limited), allItems.isEmpty && !isLoadingAssets {
                loadFromCacheOrScan()
            }
        }
        .onDisappear {
            scanTask?.cancel()
            modelScanTask?.cancel()
            rebuildTask?.cancel()
        }
        .onChange(of: excludeScreenshots) { _ in
            loadFromCacheOrScan()
        }
        .onChange(of: selectedFilter) { _ in
            displayLimit = Self.pageStep
            rebuildDisplayedGroupsAsync()
        }
        .alert("从 iCloud 读取相机型号？", isPresented: $showICloudScanConfirm) {
            Button("取消", role: .cancel) {}
            Button("开始读取") {
                rescanICloudModels()
            }
        } message: {
            let count = cachedFilterChips.first(where: { $0.filter == .iCloudOnly })?.count ?? 0
            Text("这 \(count) 张照片当前仅存放在 iCloud（本地无优化副本）。读取其 EXIF 机型会触发系统相册从 iCloud 拉取照片数据，可能消耗流量和临时存储空间，建议在 Wi-Fi 下操作，或随时点「停止」中断。")
        }
        .sheet(isPresented: $showMapPicker) {
            BatchGeotagMapPickerSheet(
                assetIDs: selectedVisibleIDs,
                initialCoordinate: initialMapCoordinate
            ) { result, autoImportToWaytrace in
                showMapPicker = false
                PresentationScheduler.afterDismiss {
                    handleWriteCompleted(result, autoImportToWaytrace: autoImportToWaytrace)
                }
            }
        }
        .sheet(isPresented: $showUndoSheet) {
            GeotagUndoHistorySheet(
                batches: undoHistory,
                isUndoing: isUndoing,
                onUndo: { batch in
                    showUndoSheet = false
                    PresentationScheduler.afterDismiss {
                        pendingUndoBatch = batch
                    }
                }
            )
        }
        .confirmationDialog(
            "撤销这次批量补定位？",
            isPresented: Binding(get: { pendingUndoBatch != nil }, set: { if !$0 { pendingUndoBatch = nil } }),
            titleVisibility: .visible,
            presenting: pendingUndoBatch
        ) { batch in
            Button("撤销并复原这 \(batch.assetIdentifiers.count) 张照片", role: .destructive) {
                pendingUndoBatch = nil
                Task { @MainActor in
                    await performUndo(batch)
                }
            }
            Button("取消", role: .cancel) { pendingUndoBatch = nil }
        } message: { batch in
            Text("将清除「\(batch.placeName)」批次写入的定位\(batch.wroteEXIF ? "；撤销 EXIF 写入会复原至原片（若此前有调色或裁剪等编辑也会一并复原）" : "")。")
        }
        .overlay {
            if isUndoing {
                ZStack {
                    Color.black.opacity(0.32).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text("正在撤销并复原原片…")
                            .font(.headline)
                    }
                    .padding(24)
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

    private var permissionPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44))
                .foregroundColor(.orange)
            Text("需要访问系统相册")
                .font(.headline)
            Text("用于筛选没有 GPS 定位的照片、读取相机型号 EXIF，并将你选择的标准 WGS-84 坐标无损写回照片。")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("授予相册权限") {
                Task {
                    let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                    await MainActor.run {
                        authStatus = status
                        if status == .authorized || status == .limited {
                            reloadAll()
                        }
                    }
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    private var mainContent: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                filterBar

                if filteredIDs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 40))
                            .foregroundColor(.green)
                        Text(allItems.isEmpty ? "没有缺少定位的照片" : "当前筛选条件下没有照片")
                            .font(.headline)
                        Text(allItems.isEmpty ? "你的相册照片都已经带有位置信息了。" : "可以切换上方相机型号筛选查看其他照片。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
                            ForEach(displayedDayGroups) { group in
                                daySection(group)
                            }

                            if hasMorePages {
                                Button {
                                    Haptics.selection()
                                    displayLimit += Self.pageStep
                                    rebuildDisplayedGroupsAsync()
                                } label: {
                                    HStack(spacing: 6) {
                                        Text("加载更多照片")
                                            .font(.subheadline.weight(.semibold))
                                        Text("（已显示 \(displayedPhotoCount) / 共 \(filteredIDs.count) 张）")
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 4)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, selectedVisibleIDs.isEmpty ? 28 : 96)
                    }
                }
            }
            .background(Color(.systemGroupedBackground))

            if !selectedVisibleIDs.isEmpty {
                bottomActionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(cachedFilterChips) { chip in
                        let isSelected = selectedFilter == chip.filter
                        Button {
                            Haptics.selection()
                            selectedFilter = chip.filter
                        } label: {
                            HStack(spacing: 4) {
                                Text(chip.filter.title)
                                    .lineLimit(1)
                                Text("\(chip.count)")
                                    .font(.caption2.monospacedDigit())
                                    .opacity(0.8)
                            }
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundColor(isSelected ? .white : .primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if !allItems.isEmpty && !hasScannedModels && !isScanningModels {
                        Button {
                            Haptics.selection()
                            startCameraModelScan(allowNetwork: false)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "camera.viewfinder")
                                Text("按相机型号筛选")
                            }
                            .font(.caption.weight(.medium))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }

            if isScanningModels && scanTotal > 0 {
                HStack(spacing: 8) {
                    ProgressView(value: Double(scanDone), total: Double(scanTotal))
                        .tint(.accentColor)
                    Text("识别机型 \(scanDone)/\(scanTotal)")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                        .fixedSize()
                    Button("停止") {
                        Haptics.selection()
                        modelScanGeneration &+= 1
                        modelScanTask?.cancel()
                        isScanningModels = false
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.orange)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.vertical, 8)
        .background(Color(.systemGroupedBackground))
    }

    private func daySection(_ group: DayGroup) -> some View {
        let groupIDs = group.items.map(\.id)
        let allSelected = !groupIDs.isEmpty && groupIDs.allSatisfy { selectedIDs.contains($0) }
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                Text("\(group.items.count) 张")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
                Button(allSelected ? "取消当天" : "全选当天") {
                    Haptics.selection()
                    if allSelected {
                        for id in groupIDs { selectedIDs.remove(id) }
                    } else {
                        selectedIDs.formUnion(groupIDs)
                    }
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 4)

            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(group.items) { item in
                    UnlocatedPhotoGridCell(
                        assetID: item.id,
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

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("已选 \(selectedVisibleIDs.count) 张照片")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                Text("标准 WGS-84 · 支持写入 EXIF 与撤销")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button {
                Haptics.selection()
                showMapPicker = true
            } label: {
                Label("地图选点", systemImage: "map.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // MARK: - Actions & Off-Main-Thread Grouping

    private static func buildFilterChips(totalCount: Int, models: [String: String]) -> [FilterChipData] {
        var modelCounts: [String: Int] = [:]
        var noCameraCount = 0
        var iCloudCount = 0

        for model in models.values {
            if model == PhotoBatchGeotagger.noCameraSentinel {
                noCameraCount += 1
            } else if model == PhotoBatchGeotagger.iCloudSentinel {
                iCloudCount += 1
            } else {
                modelCounts[model, default: 0] += 1
            }
        }

        var chips: [FilterChipData] = [FilterChipData(filter: .all, count: totalCount)]
        let sortedModels = modelCounts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        for (model, count) in sortedModels {
            chips.append(FilterChipData(filter: .model(model), count: count))
        }
        if noCameraCount > 0 {
            chips.append(FilterChipData(filter: .noCameraInfo, count: noCameraCount))
        }
        if iCloudCount > 0 {
            chips.append(FilterChipData(filter: .iCloudOnly, count: iCloudCount))
        }
        return chips
    }

    private func rebuildDisplayedGroupsAsync() {
        rebuildTask?.cancel()
        let itemsSnapshot = allItems
        let modelsSnapshot = cameraModels
        let filterSnapshot = selectedFilter
        let limitSnapshot = displayLimit

        rebuildTask = Task {
            let result = await Task.detached(priority: .userInitiated) { () -> ([String], [DayGroup]) in
                let filtered: [PhotoBatchGeotagger.UnlocatedPhotoItem]
                switch filterSnapshot {
                case .all:
                    filtered = itemsSnapshot
                case .model(let m):
                    filtered = itemsSnapshot.filter { modelsSnapshot[$0.id] == m }
                case .noCameraInfo:
                    filtered = itemsSnapshot.filter { modelsSnapshot[$0.id] == PhotoBatchGeotagger.noCameraSentinel }
                case .iCloudOnly:
                    filtered = itemsSnapshot.filter { modelsSnapshot[$0.id] == PhotoBatchGeotagger.iCloudSentinel }
                }

                let ids = filtered.map(\.id)
                let slice = filtered.prefix(limitSnapshot)

                let cal = Calendar.current
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "zh_CN")
                fmt.dateFormat = "yyyy年M月d日 EEE"
                let distantDay = cal.startOfDay(for: Date.distantPast)

                var order: [Date] = []
                var buckets: [Date: [PhotoBatchGeotagger.UnlocatedPhotoItem]] = [:]
                for item in slice {
                    let day = cal.startOfDay(for: item.creationDate)
                    if buckets[day] == nil {
                        order.append(day)
                        buckets[day] = [item]
                    } else {
                        buckets[day]?.append(item)
                    }
                }

                let groups = order.compactMap { day -> DayGroup? in
                    guard let list = buckets[day], !list.isEmpty else { return nil }
                    let title = (day == distantDay) ? "未知日期" : fmt.string(from: day)
                    return DayGroup(id: day, title: title, items: list)
                }
                return (ids, groups)
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                filteredIDs = result.0
                displayedDayGroups = result.1
            }
        }
    }

    private func loadFromCacheOrScan() {
        let exclude = excludeScreenshots
        if let cached = PhotoBatchGeotagger.loadScanCache(excludeScreenshots: exclude) {
            scanTask?.cancel()
            modelScanTask?.cancel()
            rebuildTask?.cancel()
            isLoadingAssets = false
            isScanningModels = false
            selectedIDs.removeAll()
            selectedFilter = .all
            displayLimit = Self.pageStep
            allItems = cached.items
            cameraModels = cached.cameraModels
            hasScannedModels = !cached.cameraModels.isEmpty
            cachedFilterChips = Self.buildFilterChips(totalCount: cached.items.count, models: cached.cameraModels)
            rebuildDisplayedGroupsAsync()
            return
        }
        reloadAll(forceRescan: false)
    }

    private func reloadAll(forceRescan: Bool = false) {
        scanTask?.cancel()
        modelScanGeneration &+= 1
        modelScanTask?.cancel()
        rebuildTask?.cancel()
        isLoadingAssets = true
        isScanningModels = false
        selectedIDs.removeAll()
        if forceRescan {
            hasScannedModels = false
        }
        let prevModels = cameraModels
        displayLimit = Self.pageStep
        let exclude = excludeScreenshots

        scanTask = Task {
            let fetched = await PhotoBatchGeotagger.fetchUnlocatedPhotos(excludeScreenshots: exclude)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                let validIDs = Set(fetched.map(\.id))
                var retainedModels: [String: String] = [:]
                retainedModels.reserveCapacity(min(prevModels.count, validIDs.count))
                for (id, model) in prevModels where validIDs.contains(id) {
                    retainedModels[id] = model
                }
                allItems = fetched
                cameraModels = retainedModels
                hasScannedModels = !retainedModels.isEmpty
                isLoadingAssets = false
                selectedFilter = .all
                cachedFilterChips = Self.buildFilterChips(totalCount: fetched.count, models: retainedModels)
                PhotoBatchGeotagger.saveScanCache(excludeScreenshots: exclude, items: fetched, cameraModels: retainedModels)
                rebuildDisplayedGroupsAsync()
                // 小规模无定位照片（<= 300 张）自动后台静默识别机型；大相册按需点「按相机型号筛选」避免进页读盘卡顿
                if !fetched.isEmpty && fetched.count <= Self.autoScanThreshold && retainedModels.count < fetched.count {
                    startCameraModelScan(allowNetwork: false)
                }
            }
        }
    }

    private func startCameraModelScan(allowNetwork: Bool) {
        let ids = allItems.map(\.id)
        guard !ids.isEmpty else { return }
        modelScanTask?.cancel()
        modelScanGeneration &+= 1
        let gen = modelScanGeneration
        isScanningModels = true
        hasScannedModels = true
        scanDone = 0
        scanTotal = ids.count
        let exclude = excludeScreenshots

        modelScanTask = Task {
            await PhotoBatchGeotagger.scanCameraModels(assetIDs: ids, allowNetwork: allowNetwork) { done, total, partial in
                await MainActor.run {
                    guard !Task.isCancelled, self.modelScanGeneration == gen else { return }
                    for (id, model) in partial {
                        cameraModels[id] = model
                    }
                    cachedFilterChips = Self.buildFilterChips(totalCount: allItems.count, models: cameraModels)
                    scanDone = max(scanDone, done)
                    scanTotal = total
                    if done >= total {
                        isScanningModels = false
                        PhotoBatchGeotagger.saveScanCache(excludeScreenshots: exclude, items: allItems, cameraModels: cameraModels)
                    }
                    // 仅当用户正在按非「全部」机型筛选时才刷新网格，默认「全部」下零网格重绘
                    if selectedFilter != .all {
                        rebuildDisplayedGroupsAsync()
                    }
                }
            }
        }
    }

    private func rescanICloudModels() {
        let iCloudIDs = allItems.compactMap { item -> String? in
            cameraModels[item.id] == PhotoBatchGeotagger.iCloudSentinel ? item.id : nil
        }
        guard !iCloudIDs.isEmpty else { return }
        modelScanTask?.cancel()
        modelScanGeneration &+= 1
        let gen = modelScanGeneration
        isScanningModels = true
        scanDone = 0
        scanTotal = iCloudIDs.count
        let exclude = excludeScreenshots

        modelScanTask = Task {
            await PhotoBatchGeotagger.scanCameraModels(assetIDs: iCloudIDs, allowNetwork: true) { done, total, partial in
                await MainActor.run {
                    guard !Task.isCancelled, self.modelScanGeneration == gen else { return }
                    for (id, model) in partial {
                        cameraModels[id] = model
                    }
                    cachedFilterChips = Self.buildFilterChips(totalCount: allItems.count, models: cameraModels)
                    scanDone = max(scanDone, done)
                    scanTotal = total
                    if done >= total {
                        isScanningModels = false
                        PhotoBatchGeotagger.saveScanCache(excludeScreenshots: exclude, items: allItems, cameraModels: cameraModels)
                    }
                    if selectedFilter != .all {
                        rebuildDisplayedGroupsAsync()
                    }
                }
            }
        }
    }

    private func handleWriteCompleted(_ result: PhotoBatchGeotagger.WriteResult, autoImportToWaytrace: Bool) {
        undoHistory = PhotoBatchGeotagger.loadUndoHistory()
        if let err = result.errorMessage {
            Haptics.warning()
            alertMessage = err
            return
        }

        Haptics.success()
        if let batch = result.batch {
            let writtenSet = Set(batch.assetIdentifiers)
            allItems.removeAll { writtenSet.contains($0.id) }
            for id in writtenSet {
                cameraModels.removeValue(forKey: id)
            }
            selectedIDs.subtract(writtenSet)
            cachedFilterChips = Self.buildFilterChips(totalCount: allItems.count, models: cameraModels)
            PhotoBatchGeotagger.saveScanCache(excludeScreenshots: excludeScreenshots, items: allItems, cameraModels: cameraModels)
            rebuildDisplayedGroupsAsync()
        }

        if autoImportToWaytrace {
            Task {
                await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger, force: true)
            }
        }

        var lines: [String] = ["已为 \(result.succeeded) 张照片写入标准 WGS-84 定位。"]
        if result.exifWritten > 0 {
            lines.append("其中 \(result.exifWritten) 张已直接写入文件 EXIF，导出到电脑或第三方软件也永久保留定位。")
        }
        if result.metadataOnlyFallback > 0 {
            lines.append("另有 \(result.metadataOnlyFallback) 张不支持 EXIF 重写，已自动改为更新系统相册位置属性。")
        }
        lines.append("如需反悔，可随时点右上角「撤销」按钮一键复原原片。")
        alertMessage = lines.joined(separator: "\n")
    }

    private func performUndo(_ batch: PhotoBatchGeotagger.GeotagUndoBatch) async {
        guard !isUndoing else { return }
        isUndoing = true
        let res = await PhotoBatchGeotagger.undoBatch(batch)
        isUndoing = false
        undoHistory = PhotoBatchGeotagger.loadUndoHistory()

        if let err = res.errorMessage {
            Haptics.warning()
            alertMessage = err
        } else {
            Haptics.success()
            alertMessage = "已成功撤销并复原 \(res.revertedCount) 张照片。"
            reloadAll(forceRescan: false)
        }
    }
}

// MARK: - Thumbnail Grid Cell

private enum UnlocatedThumbCache {
    static let shared: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 240
        return c
    }()
}

private struct UnlocatedPhotoGridCell: View {
    let assetID: String
    let isSelected: Bool
    let onTap: () -> Void

    @State private var thumbnail: UIImage?

    var body: some View {
        Button(action: onTap) {
            Color(.tertiarySystemFill)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "photo")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .clipped()
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        Circle()
                            .fill(isSelected ? Color.accentColor : Color.black.opacity(0.32))
                            .frame(width: 22, height: 22)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                        } else {
                            Circle()
                                .stroke(Color.white, lineWidth: 1.5)
                                .frame(width: 20, height: 20)
                        }
                    }
                    .padding(5)
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(Color.accentColor, lineWidth: 2.5)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .task(id: assetID) {
            if let cached = UnlocatedThumbCache.shared.object(forKey: assetID as NSString) {
                thumbnail = cached
                return
            }
            if let loaded = await Self.loadThumb(assetID: assetID) {
                UnlocatedThumbCache.shared.setObject(loaded, forKey: assetID as NSString)
                thumbnail = loaded
            }
        }
    }

    private final class OnceResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage?, Never>?
        private var requestID: PHImageRequestID = PHInvalidImageRequestID
        private var isFinished = false

        func attach(continuation: CheckedContinuation<UIImage?, Never>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if isFinished { return false }
            self.continuation = continuation
            return true
        }

        func setRequestID(_ id: PHImageRequestID) {
            lock.lock()
            let shouldCancel = isFinished
            requestID = id
            lock.unlock()
            if shouldCancel && id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
            }
        }

        func resumeOnce(_ image: UIImage?) {
            lock.lock()
            guard !isFinished else {
                lock.unlock()
                return
            }
            isFinished = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: image)
        }

        func cancel() {
            lock.lock()
            let id = requestID
            let cont = continuation
            isFinished = true
            continuation = nil
            lock.unlock()
            if id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
            }
            cont?.resume(returning: nil)
        }
    }

    private static func loadThumb(assetID: String) async -> UIImage? {
        let box = OnceResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard box.attach(continuation: continuation) else {
                    continuation.resume(returning: nil)
                    return
                }
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
                guard let asset = fetched.firstObject else {
                    box.resumeOnce(nil)
                    return
                }
                let opts = PHImageRequestOptions()
                opts.deliveryMode = .opportunistic
                opts.resizeMode = .fast
                opts.isNetworkAccessAllowed = true
                let reqID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 180, height: 180),
                    contentMode: .aspectFill,
                    options: opts
                ) { img, info in
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasError = (info?[PHImageErrorKey] != nil)
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    if cancelled || hasError {
                        box.resumeOnce(nil)
                    } else if img != nil || !isDegraded {
                        box.resumeOnce(img)
                    }
                }
                box.setRequestID(reqID)
            }
        } onCancel: {
            box.cancel()
        }
    }
}

// MARK: - Interactive Map Picker Sheet (Drag Crosshair / Tap POI / Search + Write EXIF)

private struct BatchGeotagMapPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let assetIDs: [String]
    let initialCoordinate: CLLocationCoordinate2D
    let onFinished: (PhotoBatchGeotagger.WriteResult, Bool) -> Void

    @State private var searchText = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?

    @State private var focusMapCoordinate: CLLocationCoordinate2D?
    @State private var pickedGPSCoordinate: CLLocationCoordinate2D
    @State private var resolvedPlaceName: String = "拖动地图选择位置"
    @State private var resolvedAddress: String = ""
    @State private var isGeocoding = false
    @State private var geocoder = CLGeocoder()
    @State private var geocodeSeq: Int = 0

    @State private var writeToEXIF = false
    @State private var showEXIFWarning = false
    @State private var autoImportToWaytrace = true

    @State private var isWriting = false
    @State private var writeProgress: Double = 0
    @State private var writeDetail: String = ""

    init(
        assetIDs: [String],
        initialCoordinate: CLLocationCoordinate2D,
        onFinished: @escaping (PhotoBatchGeotagger.WriteResult, Bool) -> Void
    ) {
        self.assetIDs = assetIDs
        self.initialCoordinate = initialCoordinate
        self.onFinished = onFinished
        _pickedGPSCoordinate = State(initialValue: initialCoordinate)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                VStack(spacing: 0) {
                    searchBar

                    ZStack {
                        CrosshairMapPickerView(
                            initialGPSCoordinate: initialCoordinate,
                            focusMapCoordinate: $focusMapCoordinate,
                            onRegionChanged: { mapCoord in
                                pickedGPSCoordinate = mapCoord.asGPS
                                lookupAddress(forMapCoordinate: mapCoord)
                            },
                            onSelectPOI: { name, mapCoord in
                                pickedGPSCoordinate = mapCoord.asGPS
                                resolvedPlaceName = name
                                resolvedAddress = ChinaCoordinates.isInMainland(pickedGPSCoordinate)
                                    ? "已自动转换为标准 WGS-84"
                                    : "标准 WGS-84"
                                focusMapCoordinate = mapCoord
                            }
                        )
                        .ignoresSafeArea(edges: [])

                        // 固定在地图正中央的十字选点准星
                        VStack(spacing: 0) {
                            Image(systemName: "mappin.circle.fill")
                                .font(.system(size: 32))
                                .foregroundColor(.red)
                                .background(Circle().fill(.white).frame(width: 24, height: 24))
                                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                            Rectangle()
                                .fill(Color.red)
                                .frame(width: 2, height: 10)
                            Circle()
                                .fill(Color.black.opacity(0.25))
                                .frame(width: 6, height: 3)
                        }
                        .offset(y: -20)
                        .allowsHitTesting(false)

                        if !searchResults.isEmpty {
                            searchResultsOverlay
                        }
                    }

                    bottomConfirmCard
                }
                .disabled(isWriting)

                if isWriting {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large)
                        Text("正在写入照片定位")
                            .font(.headline)
                        ProgressView(value: min(1.0, max(0.0, writeProgress)), total: 1.0)
                            .tint(.accentColor)
                        Text(writeDetail)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: 280)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
                }
            }
            .navigationTitle("地图选点（\(assetIDs.count) 张）")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isWriting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isWriting)
                }
            }
            .onChange(of: searchText) { newValue in
                let q = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                searchTask?.cancel()
                guard !q.isEmpty else {
                    searchResults = []
                    isSearching = false
                    return
                }
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                    await performSearch(query: q)
                }
            }
            .onDisappear {
                searchTask?.cancel()
                geocoder.cancelGeocode()
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("搜索地点、景点或地址（也可直接拖动地图）", text: $searchText)
                    .submitLabel(.search)
                    .onSubmit {
                        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !q.isEmpty {
                            searchTask?.cancel()
                            searchTask = Task { await performSearch(query: q) }
                        }
                    }
                if isSearching {
                    ProgressView().scaleEffect(0.75)
                } else if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(.systemGroupedBackground))
    }

    private var searchResultsOverlay: some View {
        VStack {
            List(Array(searchResults.enumerated()), id: \.offset) { _, item in
                Button {
                    Haptics.selection()
                    let mapCoord = item.placemark.coordinate
                    focusMapCoordinate = mapCoord
                    pickedGPSCoordinate = mapCoord.asGPS
                    resolvedPlaceName = item.name ?? item.placemark.title ?? "所选地点"
                    resolvedAddress = item.placemark.title ?? ""
                    searchResults = []
                    searchText = ""
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name ?? "未知地点")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                        if let title = item.placemark.title, !title.isEmpty {
                            Text(title)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .frame(maxHeight: 240)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            Spacer()
        }
    }

    private var bottomConfirmCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.title3)
                    .foregroundColor(.red)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(resolvedPlaceName)
                            .font(.headline)
                            .lineLimit(1)
                        if isGeocoding {
                            ProgressView().scaleEffect(0.7)
                        }
                    }
                    if !resolvedAddress.isEmpty {
                        Text(resolvedAddress)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Text(String(format: "写入坐标 (WGS-84): %.6f, %.6f", pickedGPSCoordinate.latitude, pickedGPSCoordinate.longitude))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }

            Divider()

            Toggle(isOn: Binding(
                get: { writeToEXIF },
                set: { wantOn in
                    Haptics.selection()
                    if wantOn {
                        showEXIFWarning = true
                    } else {
                        writeToEXIF = false
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("直接写入照片 EXIF")
                        .font(.subheadline.weight(.medium))
                    Text("默认关闭以保留 HEIC 原片零重编码；开启后 HEIC 编辑版本将转为 JPEG 保存（原片保留可撤销）")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .alert("开启「直接写入照片 EXIF」？", isPresented: $showEXIFWarning) {
                Button("保持关闭", role: .cancel) {
                    writeToEXIF = false
                }
                Button("确认开启") {
                    writeToEXIF = true
                }
            } message: {
                Text("受 iOS 16 系统限制，直接写入文件 EXIF 时，HEIC 原图的编辑后版本会转为高质量 JPEG（可能增加体积；原片 HEIC 仍保留在相册底层，撤销或系统相册复原可找回）。实况照片会自动降级仅写相册位置。")
            }

            Toggle(isOn: $autoImportToWaytrace) {
                Text("写入后同步导入漫迹足迹")
                    .font(.subheadline)
            }
            .onChange(of: autoImportToWaytrace) { _ in Haptics.selection() }

            Button {
                startBatchWrite()
            } label: {
                Text("确认写入到 \(assetIDs.count) 张照片")
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isWriting || assetIDs.isEmpty)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
    }

    @MainActor
    private func performSearch(query: String) async {
        isSearching = true
        defer { isSearching = false }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        req.region = MKCoordinateRegion(
            center: pickedGPSCoordinate.onMap,
            latitudinalMeters: 50_000,
            longitudinalMeters: 50_000
        )
        if let res = try? await MKLocalSearch(request: req).start() {
            searchResults = Array(res.mapItems.prefix(10))
        } else {
            searchResults = []
        }
    }

    private func lookupAddress(forMapCoordinate mapCoord: CLLocationCoordinate2D) {
        let wgs = mapCoord.asGPS
        guard CLLocationCoordinate2DIsValid(wgs), wgs.latitude.isFinite, wgs.longitude.isFinite else {
            return
        }
        geocodeSeq += 1
        let requestSeq = geocodeSeq
        isGeocoding = true
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(
            CLLocation(latitude: wgs.latitude, longitude: wgs.longitude),
            preferredLocale: Locale(identifier: "zh_CN")
        ) { placemarks, _ in
            Task { @MainActor in
                guard requestSeq == geocodeSeq else { return }
                isGeocoding = false
                if let p = placemarks?.first {
                    let name = p.name?.nilIfEmpty ?? p.thoroughfare?.nilIfEmpty ?? p.locality?.nilIfEmpty ?? "所选位置"
                    let detail = [p.administrativeArea, p.locality, p.subLocality, p.thoroughfare]
                        .compactMap { $0?.nilIfEmpty }
                        .removingDuplicates()
                        .joined(separator: " ")
                    resolvedPlaceName = name
                    resolvedAddress = detail
                } else {
                    resolvedPlaceName = "所选位置"
                    resolvedAddress = ""
                }
            }
        }
    }

    private func startBatchWrite() {
        guard !isWriting else { return }
        Haptics.selection()
        isWriting = true
        writeProgress = 0.05
        writeDetail = "正在准备 \(assetIDs.count) 张照片…"

        let ids = assetIDs
        let coord = pickedGPSCoordinate
        let name = resolvedPlaceName
        let exif = writeToEXIF
        let syncWaytrace = autoImportToWaytrace

        Task {
            let result = await PhotoBatchGeotagger.applyLocation(
                assetIDs: ids,
                wgs84Coordinate: coord,
                placeName: name,
                writeToEXIF: exif
            ) { progress, detail in
                Task { @MainActor in
                    writeProgress = progress
                    writeDetail = detail
                }
            }
            await MainActor.run {
                isWriting = false
                onFinished(result, syncWaytrace)
            }
        }
    }
}

// MARK: - MKMapView Crosshair Picker (iOS 16 Safe with dismantleUIView)

private struct CrosshairMapPickerView: UIViewRepresentable {
    let initialGPSCoordinate: CLLocationCoordinate2D
    @Binding var focusMapCoordinate: CLLocationCoordinate2D?
    let onRegionChanged: (CLLocationCoordinate2D) -> Void
    let onSelectPOI: (String, CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onRegionChanged: onRegionChanged, onSelectPOI: onSelectPOI)
    }

    private static func isValidCoord(_ c: CLLocationCoordinate2D) -> Bool {
        CLLocationCoordinate2DIsValid(c) && c.latitude.isFinite && c.longitude.isFinite
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .flat)
        config.pointOfInterestFilter = .includingAll
        map.preferredConfiguration = config
        map.selectableMapFeatures = [.pointsOfInterest]
        map.showsCompass = true
        map.showsScale = true
        map.delegate = context.coordinator

        let center = initialGPSCoordinate.onMap
        if Self.isValidCoord(center) {
            let region = MKCoordinateRegion(center: center, latitudinalMeters: 1_200, longitudinalMeters: 1_200)
            map.setRegion(region, animated: false)
        }
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        if let target = focusMapCoordinate {
            if Self.isValidCoord(target) {
                let cur = map.centerCoordinate
                if abs(cur.latitude - target.latitude) > 0.00002 || abs(cur.longitude - target.longitude) > 0.00002 {
                    let span = MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004)
                    map.setRegion(MKCoordinateRegion(center: target, span: span), animated: true)
                }
            }
            DispatchQueue.main.async {
                focusMapCoordinate = nil
            }
        }
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        coordinator.cancelPendingDebounce()
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        map.delegate = nil
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        let onRegionChanged: (CLLocationCoordinate2D) -> Void
        let onSelectPOI: (String, CLLocationCoordinate2D) -> Void
        private var debounceWork: DispatchWorkItem?

        init(
            onRegionChanged: @escaping (CLLocationCoordinate2D) -> Void,
            onSelectPOI: @escaping (String, CLLocationCoordinate2D) -> Void
        ) {
            self.onRegionChanged = onRegionChanged
            self.onSelectPOI = onSelectPOI
        }

        func cancelPendingDebounce() {
            debounceWork?.cancel()
            debounceWork = nil
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let center = mapView.centerCoordinate
            guard CrosshairMapPickerView.isValidCoord(center) else { return }
            debounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.onRegionChanged(center)
            }
            debounceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: MKAnnotation) {
            guard let feature = annotation as? MKMapFeatureAnnotation else { return }
            Haptics.selection()
            let name = feature.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "所选地点"
            onSelectPOI(name, feature.coordinate)
        }
    }
}

// MARK: - Undo History Sheet

private struct GeotagUndoHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let batches: [PhotoBatchGeotagger.GeotagUndoBatch]
    let isUndoing: Bool
    let onUndo: (PhotoBatchGeotagger.GeotagUndoBatch) -> Void

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        NavigationStack {
            List {
                if batches.isEmpty {
                    Text("暂无可撤销的补定位记录")
                        .foregroundColor(.secondary)
                } else {
                    Section {
                        ForEach(batches) { batch in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(batch.placeName)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(batch.assetIdentifiers.count) 张 · \(batch.wroteEXIF ? "已写 EXIF" : "仅相册属性") · \(Self.formatter.string(from: batch.createdAt))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                    Text(String(format: "WGS-84: %.5f, %.5f", batch.latitude, batch.longitude))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(Color(.tertiaryLabel))
                                }
                                Spacer()
                                Button("撤销") {
                                    Haptics.selection()
                                    onUndo(batch)
                                }
                                .buttonStyle(.bordered)
                                .tint(.orange)
                                .controlSize(.small)
                                .disabled(isUndoing)
                            }
                            .padding(.vertical, 2)
                        }
                    } footer: {
                        Text("撤销会清除所选批次的照片位置；撤销 EXIF 写入会复原至原片（若此前有调色或裁剪等编辑也会一并复原）。")
                    }
                }
            }
            .navigationTitle("批量补定位撤销记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
