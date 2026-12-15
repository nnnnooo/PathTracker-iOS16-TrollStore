import SwiftUI
import WidgetKit

#if canImport(ActivityKit)
import ActivityKit
#endif

@main
struct WaytraceWidgetBundle: WidgetBundle {
    var body: some Widget {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            WaytraceLiveActivityWidget()
        }
        #endif
    }
}

#if canImport(ActivityKit)
@available(iOS 16.1, *)
struct WaytraceLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TrackingActivityAttributes.self) { context in
            LockScreenActivityView(context: context)
                .widgetURL(URL(string: "\(context.attributes.urlScheme)://open"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    categoryPill(state: context.state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.isLocked, let url = URL(string: "\(context.attributes.urlScheme)://resume") {
                        Link(destination: url) {
                            Label("恢复", systemImage: "lock.open.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.indigo.opacity(0.85), in: Capsule())
                        }
                    } else if context.state.isChargingLocked == true,
                              let url = URL(string: "\(context.attributes.urlScheme)://charging-unlock") {
                        Link(destination: url) {
                            Label("解锁", systemImage: "battery.100.bolt")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.orange.opacity(0.85), in: Capsule())
                        }
                    } else if let url = URL(string: "\(context.attributes.urlScheme)://locate") {
                        Link(destination: url) {
                            Label("检测", systemImage: "location.magnifyingglass")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.18), in: Capsule())
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .lastTextBaseline) {
                        Text(context.state.sinceDate, style: .relative)
                            .font(.title3.weight(.bold).monospacedDigit())
                            .lineLimit(1)
                        Spacer()
                        HStack(spacing: 4) {
                            Image(systemName: context.state.isLocked ? "lock.fill" : "location.fill")
                                .font(.caption2)
                            Text(context.state.statusTitle)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundColor(.secondary)
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: context.state.symbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(context.state.isLocked ? .indigo : .primary)
            } compactTrailing: {
                Text(context.state.categoryTitle)
                    .font(.caption2.weight(.semibold))
            } minimal: {
                Image(systemName: context.state.symbolName)
                    .font(.caption2.weight(.semibold))
            }
            .widgetURL(URL(string: "\(context.attributes.urlScheme)://open"))
        }
    }

    private func categoryPill(state: TrackingActivityAttributes.ContentState) -> some View {
        HStack(spacing: 5) {
            Image(systemName: state.symbolName)
                .font(.caption.weight(.semibold))
            Text(state.categoryTitle)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundColor(state.isLocked ? .white : .primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(state.isLocked ? Color.indigo.opacity(0.85) : Color.white.opacity(0.16), in: Capsule())
    }
}

@available(iOS 16.1, *)
private struct LockScreenActivityView: View {
    let context: ActivityViewContext<TrackingActivityAttributes>
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let state = context.state
        let pillBgOpacity: Double = colorScheme == .dark ? 0.16 : 0.08

        VStack(alignment: .leading, spacing: 12) {
            // 第一行：左侧圆角分类胶囊（如「家」或「已锁定」），右侧「➤ 地点名」+ 紧凑一键检测/恢复按钮
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: state.symbolName)
                        .font(.system(size: 13, weight: .semibold))
                    Text(state.categoryTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundColor(state.isLocked ? .white : .primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(state.isLocked ? Color.indigo : Color.primary.opacity(pillBgOpacity), in: Capsule())
                .layoutPriority(1)

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    Image(systemName: state.isLocked ? "lock.fill" : "location.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(state.statusTitle)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundColor(.secondary)

                if state.isLocked, let url = URL(string: "\(context.attributes.urlScheme)://resume") {
                    Link(destination: url) {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.open.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("恢复")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color.indigo, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                } else if state.isChargingLocked == true,
                          let url = URL(string: "\(context.attributes.urlScheme)://charging-unlock") {
                    // 充电锁定保护中：一键「本次充电不再锁定」，拔线后自动复位
                    Link(destination: url) {
                        HStack(spacing: 4) {
                            Image(systemName: "battery.100.bolt")
                                .font(.system(size: 11, weight: .semibold))
                            Text("解锁")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                } else if let url = URL(string: "\(context.attributes.urlScheme)://locate") {
                    Link(destination: url) {
                        Image(systemName: "location.magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(pillBgOpacity), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }

            // 第二行：左侧大号加粗停留时长，右侧到达时间 + 状态（原生锁屏毛玻璃自动适配浅色/深色壁纸）
            HStack(alignment: .bottom, spacing: 10) {
                Text(state.sinceDate, style: .relative)
                    .font(.system(size: 26, weight: .bold))
                    .monospacedDigit()
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(state.arrivalHMText)
                        .font(.system(size: 14, weight: .medium).monospacedDigit())
                        .foregroundColor(.secondary)
                    Text(state.isLocked ? state.subtitle : (state.isStay ? "到达 · \(state.modeLabel)" : state.subtitle))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundColor(state.isLocked ? .indigo : .secondary)
                        .lineLimit(1)
                }
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
#endif
