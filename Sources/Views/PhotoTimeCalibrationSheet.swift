import SwiftUI
import Photos
import UIKit

/// 按 `localIdentifier` 拉一张小缩略图。
/// 允许联网取 iCloud 原图（用户的照片大量只在云端，禁网等于缩略图永远空白），
/// 只请求 168px 小图，不会把整份原图拽进内存。
private struct AssetThumbnail: View {
    let assetID: String

    @State private var image: UIImage?
    @State private var loadedForAssetID: String?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.15))
                    .overlay {
                        Image(systemName: "photo")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: assetID) { await load() }
    }

    private func load() async {
        // 按 assetID 判重，而不是「image == nil」：同一视图实例被复用给另一张 asset 时，
        // 后者必须重新加载，否则会一直显示上一张的图。
        guard loadedForAssetID != assetID else { return }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else {
            loadedForAssetID = assetID
            return
        }

        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast

        let loaded: UIImage? = await withCheckedContinuation { continuation in
            let flag = ThumbnailResumeFlag()
            let requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 168, height: 168),
                contentMode: .aspectFill,
                options: options
            ) { img, info in
                // PhotoKit 可能多次回调（降级图 → 高清图），也可能因取消 / iCloud 下载失败回调一次。
                // 只在「非降级 或 明确取消/报错」时收口，并且靠 flag 保证 continuation 只 resume 一次，
                // 否则重复 resume 会直接触发运行时陷阱，或永不 resume 让任务永久挂起。
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                let hasError = info?[PHImageErrorKey] != nil
                if (!isDegraded || isCancelled || hasError), flag.claim() {
                    continuation.resume(returning: img)
                }
            }
            // 兜底：回调始终不来时 6 秒后放弃这一张，绝不让整行卡片被拖死。
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.0) {
                if flag.claim() {
                    PHImageManager.default().cancelImageRequest(requestID)
                    continuation.resume(returning: nil)
                }
            }
        }
        guard !Task.isCancelled else { return }
        image = loaded
        loadedForAssetID = assetID
    }
}

/// 保证 continuation 只被 resume 一次的闸门（PhotoKit 回调与超时兜底会竞争）。
private final class ThumbnailResumeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// 「校准新疆/西藏等照片时间」的扫描结果详情页。
///
/// 扫描阶段**只读不写**：这里列出每条候选及其 EXIF 证据，
/// 用户勾选确认后才由 `onConfirm` 回调真正平移时间。
struct PhotoTimeCalibrationSheet: View {
    let candidates: [PhotoFootprints.PhotoTimeCalibrationCandidate]
    var summary: String?
    let onConfirm: ([PhotoFootprints.PhotoTimeCalibrationCandidate]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs: Set<UUID> = []
    @State private var expandedIDs: Set<UUID> = []

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private var selectedCandidates: [PhotoFootprints.PhotoTimeCalibrationCandidate] {
        candidates.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("照片缺少时区标签时，系统相册会按拍摄地时区解释 EXIF 时间。新疆一带会被解释成东六区（UTC+6），于是同一时刻在时间线上会晚 2 小时。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("iPhone 自己拍的照片通常自带时区标签，时间线是对的 —— 相册里显示成 17:00 只是「按拍摄地当地时间显示」，不是错。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("只有**导入时没被修正过**的停留才会出现在这里。已经显示成正确北京时间的记录不会被再次平移。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text("为什么会有时间偏差")
                }

                if let summary, !summary.isEmpty {
                    Section {
                        Text(summary)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    } header: {
                        Text("本次扫描统计")
                    }
                }

                ForEach(candidates) { candidate in
                    Section {
                        Button {
                            toggle(candidate.id)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: selectedIDs.contains(candidate.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundColor(selectedIDs.contains(candidate.id) ? .accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(candidate.stay.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.primary)
                                    if let subtitle = candidate.stay.subtitle {
                                        Text(subtitle)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    timeComparison(candidate)
                                    evidenceLine(candidate)
                                    if candidate.isMixed {
                                        Label("混有已是北京时间或自带时区标签的照片，整体平移会把对的那批改错，默认不勾选", systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                    }
                                    if candidate.isSpanMismatch {
                                        Label("有 \(candidate.unmatchedCount) 张证据照片的时间对不上这条停留，可能不是同一批照片，默认不勾选", systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)

                        if !candidate.samples.isEmpty {
                            Button {
                                toggleExpanded(candidate.id)
                            } label: {
                                HStack {
                                    Text(expandedIDs.contains(candidate.id) ? "收起原图 EXIF" : "查看原图 EXIF（\(candidate.samples.count) 条样例）")
                                        .font(.caption)
                                    Spacer()
                                    Image(systemName: expandedIDs.contains(candidate.id) ? "chevron.up" : "chevron.down")
                                        .font(.caption2)
                                }
                                .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)

                            if expandedIDs.contains(candidate.id) {
                                ForEach(candidate.samples) { sample in
                                    sampleRow(sample)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("校准照片时间")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认校准 \(selectedCandidates.count) 条") {
                        onConfirm(selectedCandidates)
                        dismiss()
                    }
                    .disabled(selectedCandidates.isEmpty)
                }
            }
            .onAppear {
                // 默认只勾选「证据一致、无歧义」的记录；混疑的一律留给用户自己判断。
                selectedIDs = Set(candidates.filter(\.shouldDefaultSelect).map(\.id))
            }
        }
    }

    private func toggle(_ id: UUID) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    private func toggleExpanded(_ id: UUID) {
        if expandedIDs.contains(id) { expandedIDs.remove(id) } else { expandedIDs.insert(id) }
    }

    @ViewBuilder
    private func timeComparison(_ candidate: PhotoFootprints.PhotoTimeCalibrationCandidate) -> some View {
        let current = candidate.stay.arrival
        let proposed = current.addingTimeInterval(candidate.proposedDelta)
        VStack(alignment: .leading, spacing: 2) {
            Text("当前　\(Self.stamp.string(from: current))")
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
            Text("建议　\(Self.stamp.string(from: proposed))（\(deltaText(candidate.proposedDelta))）")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundColor(.primary)
        }
    }

    private func evidenceLine(_ candidate: PhotoFootprints.PhotoTimeCalibrationCandidate) -> some View {
        var parts: [String] = ["\(candidate.shiftCount) 张需修正"]
        if candidate.alreadyCorrectCount > 0 { parts.append("\(candidate.alreadyCorrectCount) 张已是北京时间") }
        if candidate.matchCount > 0 { parts.append("\(candidate.matchCount) 张已一致") }
        if candidate.offsetConflictCount > 0 { parts.append("\(candidate.offsetConflictCount) 张自带时区标签仍不符") }
        if candidate.isSpanMismatch { parts.append("\(candidate.unmatchedCount) 张证据对不上") }
        return Text(parts.joined(separator: " · "))
            .font(.caption2)
            .foregroundColor(.secondary)
    }

    @ViewBuilder
    private func sampleRow(_ sample: PhotoFootprints.PhotoTimeCalibrationCandidate.Sample) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AssetThumbnail(assetID: sample.id)
            VStack(alignment: .leading, spacing: 3) {
                if let name = sample.fileName {
                    Text(name)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text("原图 EXIF 时间：\(sample.exifRaw ?? "（无）")")
                    .font(.caption2.monospacedDigit())
                Text("时区标签：\(sample.exifOffset ?? "无")")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(sample.exifOffset == nil ? .secondary : .orange)
                Text("相册记录的瞬间：\(Self.stamp.string(from: sample.assetDate))（比 EXIF 北京时间晚 \(deltaText(-sample.delta))）")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private func deltaText(_ delta: TimeInterval) -> String {
        let hours = delta / 3600
        if abs(hours - hours.rounded()) < 0.01 {
            return String(format: "%+.0f 小时", hours)
        }
        return String(format: "%+.1f 小时", hours)
    }
}
