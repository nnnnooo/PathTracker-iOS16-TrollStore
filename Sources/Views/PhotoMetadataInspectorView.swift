import SwiftUI
import Photos

/// 把「系统相册在不下载原图的前提下到底给了哪些数据」摊开给人看。
///
/// 存在的理由：导入阶段只可能用相册元数据，而元数据里**只有一个时间**（`creationDate`，
/// 且已经是 iOS 推算过拍摄地时区之后的绝对瞬间）。EXIF 原始时间串、时区标签、拍摄地时区
/// 都不在元数据里 —— 想看到它们只能读原图。这个页面让这件事变成可见事实，而不是靠猜。
struct PhotoMetadataInspectorView: View {
    private enum Range: String, CaseIterable, Identifiable {
        case last30Days
        case lastYear
        case all
        case custom

        var id: String { rawValue }
        var title: String {
            switch self {
            case .last30Days: return "近 30 天"
            case .lastYear: return "近 1 年"
            case .all: return "全部"
            case .custom: return "自定义"
            }
        }
        /// 自定义范围由两个 DatePicker 给出，不在这里算。
        var dateRange: ClosedRange<Date>? {
            let now = Date()
            switch self {
            case .last30Days: return now.addingTimeInterval(-30 * 86_400)...now
            case .lastYear: return now.addingTimeInterval(-365 * 86_400)...now
            case .all, .custom: return nil
            }
        }
    }

    private let limitOptions = [300, 1000, 3000]

    @State private var range: Range = .lastYear
    @State private var customStart: Date = Calendar.current.startOfDay(
        for: Date().addingTimeInterval(-30 * 86_400)
    )
    @State private var customEnd: Date = Date()
    @State private var limit = 300
    @State private var items: [PhotoFootprints.AssetMetadata] = []
    @State private var total = 0
    @State private var isLoading = false
    @State private var progressText: String?
    @State private var didCopy = false
    @State private var errorText: String?
    /// 最近一次读取实际使用的范围，导出文本用它而不是当前 UI 状态。
    @State private var loadedRangeText: String?

    var body: some View {
        Form {
            Section {
                Text("这个页面只查相册数据库，**不下载原图、不解码像素、不联网**。读取的是系统相册在「秒导入」时能给出的全部字段。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } header: {
                Text("说明")
            }

            Section {
                ForEach(providedFields, id: \.self) { line in
                    Text(line)
                        .font(.caption2.monospaced())
                }
            } header: {
                Text("相册直接给出的字段")
            } footer: {
                Text("时间只有 creationDate 这一个值。它是绝对瞬间，按设备时区（北京时间）渲染就是时间线上显示的时间。")
            }

            Section {
                ForEach(missingFields, id: \.self) { line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .foregroundColor(.orange)
                }
            } header: {
                Text("相册没有给出的字段")
            } footer: {
                Text("这些只能从原图文件的 EXIF 里读，也就是必须先把原图从 iCloud 下载下来。导入阶段拿不到，所以导入阶段无法判断「这张照片原本的墙上时间是几点」。")
            }

            Section {
                Picker("范围", selection: $range) {
                    ForEach(Range.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                if range == .custom {
                    DatePicker("起始日期", selection: $customStart, displayedComponents: .date)
                    DatePicker("结束日期", selection: $customEnd, in: customStart..., displayedComponents: .date)
                    if !customRangeIsValid {
                        Text("结束日期不能早于起始日期。")
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }

                Picker("最多读取", selection: $limit) {
                    ForEach(limitOptions, id: \.self) { value in
                        Text("\(value) 张").tag(value)
                    }
                }

                Button {
                    load()
                } label: {
                    HStack(spacing: 8) {
                        Text(isLoading ? "读取中…" : "读取相册元数据（最多 \(limit) 张）")
                        Spacer(minLength: 6)
                        if isLoading {
                            if let progressText {
                                Text(progressText)
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            ProgressView()
                        }
                    }
                }
                .disabled(isLoading || (range == .custom && !customRangeIsValid))

                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            } header: {
                Text("读取")
            } footer: {
                Text(total > 0 ? "范围内共 \(total) 项，已取最新的 \(items.count) 项。" : "按拍摄时间从新到旧取前 \(limit) 项。自定义范围按整日计算：起始日 00:00 到结束日 23:59:59。")
            }

            if !items.isEmpty {
                Section {
                    Button {
                        UIPasteboard.general.string = exportText()
                        Haptics.success()
                        didCopy = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { didCopy = false }
                    } label: {
                        HStack(spacing: 8) {
                            Text("复制全部（\(items.count) 项）")
                            Spacer(minLength: 6)
                            if didCopy {
                                Text("已复制")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(index + 1)] \(item.originalFilename ?? "（无文件名）")")
                                .font(.caption.weight(.semibold))
                            ForEach(PhotoFootprints.dumpLines(item), id: \.self) { line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("逐项明细")
                } footer: {
                    Text("含精确坐标和时间，只有你主动点复制才会离开 App。")
                }
            }
        }
        .navigationTitle("相册提供的数据")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var providedFields: [String] {
        [
            "localIdentifier",
            "mediaType / mediaSubtypes",
            "pixelWidth / pixelHeight / duration",
            "creationDate  ← 唯一的时间",
            "modificationDate",
            "location（经纬度 / 海拔 / 精度 / speed / course / timestamp）",
            "isFavorite / isHidden",
            "burstIdentifier / representsBurst",
            "originalFilename / uniformTypeIdentifier / resources"
        ]
    }

    private var missingFields: [String] {
        [
            "EXIF DateTimeOriginal（原始墙上时间）",
            "EXIF OffsetTimeOriginal（时区标签）",
            "拍摄地时区 / 时区偏移",
            "相机型号与拍摄参数",
            "原图 GPS（区别于相册里的 location）"
        ]
    }

    private var customRangeIsValid: Bool {
        customEnd >= customStart
    }

    /// 自定义范围按整日展开：起始日 00:00:00 到结束日 23:59:59（本地时区）。
    private var customDateRange: ClosedRange<Date>? {
        guard customRangeIsValid else { return nil }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: customStart)
        guard let endOfDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: customEnd)) else {
            return start...customEnd
        }
        return start...endOfDay.addingTimeInterval(-1)
    }

    private func load() {
        guard !isLoading else { return }
        let selected = range
        let dateRange = selected == .custom ? customDateRange : selected.dateRange
        guard selected != .custom || dateRange != nil else {
            errorText = "结束日期不能早于起始日期。"
            return
        }
        let cap = limit
        let rangeText = Self.describe(selected: selected, dateRange: dateRange)
        isLoading = true
        errorText = nil
        progressText = nil
        Task {
            let result = await PhotoFootprints.fetchAssetMetadata(
                dateRange: dateRange,
                limit: cap
            ) { done, total in
                Task { @MainActor in
                    if total > 0 { progressText = "\(done)/\(total)" }
                }
            }
            items = result.items
            total = result.total
            loadedRangeText = rangeText
            isLoading = false
            progressText = nil
            if result.items.isEmpty {
                errorText = "没有读到任何资产。请确认已授予相册访问权限，且所选范围内有照片或视频。"
            }
        }
    }

    private static func describe(selected: Range, dateRange: ClosedRange<Date>?) -> String {
        guard selected == .custom, let dateRange else { return selected.title }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return "自定义 \(formatter.string(from: dateRange.lowerBound)) 至 \(formatter.string(from: dateRange.upperBound))"
    }

    private func exportText() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        var lines: [String] = [
            "=== 漫迹 · 系统相册元数据转储 ===",
            "App：\(version) (\(build))",
            "导出时间：\(Date())",
            "范围：\(loadedRangeText ?? range.title)；范围内共 \(total) 项，已取 \(items.count) 项",
            "原图访问：否（只查相册数据库，不下载、不解码、不联网）",
            ""
        ]
        for (index, item) in items.enumerated() {
            lines.append("[\(index + 1)]")
            lines.append(contentsOf: PhotoFootprints.dumpLines(item))
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}
