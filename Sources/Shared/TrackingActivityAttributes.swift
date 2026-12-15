import Foundation
import SwiftUI

#if canImport(ActivityKit)
import ActivityKit

@available(iOS 16.1, *)
struct TrackingActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var categoryTitle: String
        var statusTitle: String
        var subtitle: String
        var modeLabel: String
        var symbolName: String
        var accentKey: String
        var isSleeping: Bool
        var isStay: Bool
        var isLocked: Bool = false
        var sinceDate: Date
        var updatedAt: Date
        /// 充电锁定保护中（可从锁屏/灵动岛一键「本次充电不再锁定」）。可选值：旧卡片状态没有这个键时解码为 nil
        var isChargingLocked: Bool? = nil
    }

    /// 区分正式版 (waytrace16) 与并存测试版 (waytrace16test) 的 URL Scheme
    var urlScheme: String
}

@available(iOS 16.1, *)
extension TrackingActivityAttributes.ContentState {
    var accentColor: Color {
        switch accentKey {
        case "blue": return .blue
        case "indigo": return .indigo
        case "purple": return .purple
        case "pink": return .pink
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "mint": return .mint
        case "teal": return .teal
        case "cyan": return .cyan
        case "brown": return .brown
        default: return .blue
        }
    }

    private static let arrivalHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    var arrivalHMText: String {
        Self.arrivalHMFormatter.string(from: sinceDate)
    }
}
#endif
