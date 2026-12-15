import Foundation

enum GPXExporter {

    // MARK: - 对外接口

    /// 导出轨迹 + 地点（设置页「导出轨迹」与旅程「导出 GPX」共用）
    static func export(
        chunks: [TrackChunk],
        stays: [Stay],
        privacyZones: [PrivacyZone] = [],
        filename: String = "Waytrace-Export.gpx",
        excludeGapAndSubway: Bool = true
    ) -> URL? {
        write(
            chunks: chunks,
            stays: stays,
            privacyZones: privacyZones,
            filename: filename,
            excludeGapAndSubway: excludeGapAndSubway
        )
    }

    /// 通用单日 / 多段轨迹导出。
    /// - Parameter stays: 传入后会作为 `<wpt>` 一起导出（停留点/地点）；不传则只导轨迹点。
    /// - Parameter excludeGapAndSubway: 为 true 时跳过地铁段与地面断档补出来的两点直线段（飞行轨迹保留）。
    static func exportGPX(
        chunks: [TrackChunk],
        stays: [Stay] = [],
        fileName: String,
        excludeGapAndSubway: Bool = true
    ) -> URL? {
        write(
            chunks: chunks,
            stays: stays,
            privacyZones: [],
            filename: fileName,
            excludeGapAndSubway: excludeGapAndSubway
        )
    }

    /// 过滤后真正可以导出的轨迹段，供 UI 判断是否需要提示「当天暂无可导出的地面实测轨迹」
    static func exportableChunks(
        _ chunks: [TrackChunk],
        excludeGapAndSubway: Bool = true
    ) -> [TrackChunk] {
        guard excludeGapAndSubway else { return chunks }
        return chunks.filter(isExportable)
    }

    /// 单日导出文件名，如 Waytrace-2026-11-29.gpx
    static func dayFileName(_ date: Date, prefix: String = "Waytrace") -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "\(prefix)-\(formatter.string(from: date)).gpx"
    }

    // MARK: - 过滤规则

    /// 只剔除两类不会在地面真实贴路的轨迹：
    /// 1) 地铁段（地下无信号，本质是两点虚线）；
    /// 2. 非飞行模式下的断档补线直线（两点、距离 ≥ 800 米或全部点精度 ≥ 500 米）。
    /// 飞行轨迹正常保留，单独输出为独立的 trkseg。
    private static func isExportable(_ chunk: TrackChunk) -> Bool {
        guard chunk.hasTrack else { return false }
        if chunk.mode == .subway { return false }
        if chunk.mode == .flying { return true }
        guard chunk.pointCount <= 2 else { return true }
        if chunk.distance >= 800 { return false }
        let points = chunk.points
        if !points.isEmpty, points.allSatisfy({ $0.accuracy >= 500 }) { return false }
        return true
    }

    // MARK: - 写入

    private static func write(
        chunks: [TrackChunk],
        stays: [Stay],
        privacyZones: [PrivacyZone],
        filename: String,
        excludeGapAndSubway: Bool
    ) -> URL? {
        let iso = ISO8601DateFormatter()
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Waytrace16" xmlns="http://www.topografix.com/GPX/1/1">
        """

        for stay in stays {
            if privacyZones.contains(where: { $0.contains(stay.coordinate) }) { continue }
            let name = escape(stay.displayName)
            let time = iso.string(from: stay.arrival)
            xml += "\n  <wpt lat=\"\(stay.latitude)\" lon=\"\(stay.longitude)\"><time>\(time)</time><name>\(name)</name></wpt>"
        }

        // 每段轨迹单独一个 <trk> + 单一 <trkseg>，绝不让不同段共用 trkseg，
        // 避免外部 App 在断档两端自动拉出直线。
        for chunk in exportableChunks(chunks, excludeGapAndSubway: excludeGapAndSubway).sorted(by: { $0.startDate < $1.startDate }) {
            let segments = splitByPrivacy(points: chunk.points, privacyZones: privacyZones)
            for seg in segments where seg.count >= 2 {
                xml += "\n  <trk><name>\(escape(chunk.mode.title))</name><trkseg>"
                for p in seg {
                    // 库内坐标即原始 WGS-84，直接输出，不做 GCJ-02 纠偏
                    xml += "\n    <trkpt lat=\"\(p.latitude)\" lon=\"\(p.longitude)\"><ele>\(p.altitude)</ele><time>\(iso.string(from: p.timestamp))</time></trkpt>"
                }
                xml += "\n  </trkseg></trk>"
            }
        }

        xml += "\n</gpx>\n"
        let safeName = filename
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
        do {
            try xml.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    private static func splitByPrivacy(points: [TrackPoint], privacyZones: [PrivacyZone]) -> [[TrackPoint]] {
        guard !privacyZones.isEmpty else { return [points] }
        var segments: [[TrackPoint]] = []
        var current: [TrackPoint] = []
        for p in points {
            if privacyZones.contains(where: { $0.contains(p.coordinate) }) {
                if current.count >= 2 { segments.append(current) }
                current = []
            } else {
                current.append(p)
            }
        }
        if current.count >= 2 { segments.append(current) }
        return segments
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
