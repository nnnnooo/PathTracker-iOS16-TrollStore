#if DEBUG
import SwiftUI

/// 游戏式虚拟 GPS 摇杆悬浮控制器（仅 Debug / 测试包可见）
struct DebugJoystickOverlay: View {
    @EnvironmentObject private var engine: LocationEngine
    @Binding var isFollowingUser: Bool
    var onCenterWalker: () -> Void

    @GestureState private var knobOffset: CGSize = .zero
    private let padRadius: CGFloat = 52
    private let knobRadius: CGFloat = 22

    private var signalTint: Color {
        switch engine.debugJoystickSignalLevel {
        case .excellent: return .green
        case .good: return .teal
        case .fair: return .yellow
        case .weak: return .orange
        case .drift: return .red
        }
    }

    private var modeSymbol: String {
        let s = engine.debugJoystickSpeedKmh
        if !engine.debugJoystickMoving { return "figure.stand" }
        if s >= 30 { return "car.fill" }
        if s >= 12 { return "bicycle" }
        return "figure.walk"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            // 左侧：360° 模拟摇杆
            joystickPad

            // 右侧：速度加减 + GPS 信号强度 + 跟随/关闭
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: modeSymbol)
                        .font(.caption.weight(.bold))
                        .foregroundColor(.orange)
                    Text("虚拟 GPS 摇杆")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.primary)
                    Spacer(minLength: 4)
                    Button {
                        Haptics.light()
                        engine.debugStopJoystick()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: 24, height: 24)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                // 速度控制：− [速度 / 档位] +
                HStack(spacing: 6) {
                    Button {
                        Haptics.selection()
                        let step = engine.debugJoystickSpeedKmh > 20 ? -10.0 : -2.0
                        engine.debugAdjustJoystickSpeed(delta: step)
                    } label: {
                        Image(systemName: "minus")
                            .font(.caption.weight(.bold))
                            .frame(width: 30, height: 30)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.selection()
                        engine.debugCycleJoystickSpeedPreset()
                    } label: {
                        VStack(spacing: 0) {
                            Text("\(Int(engine.debugJoystickSpeedKmh)) km/h")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundColor(.primary)
                            Text("点切档位")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.selection()
                        let step = engine.debugJoystickSpeedKmh >= 20 ? 10.0 : 2.0
                        engine.debugAdjustJoystickSpeed(delta: step)
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .frame(width: 30, height: 30)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                // GPS 信号强度切换 + 点图移动开关 + 跟随小人
                HStack(spacing: 6) {
                    Button {
                        Haptics.selection()
                        engine.debugCycleJoystickSignal()
                    } label: {
                        HStack(spacing: 4) {
                            signalBars
                            Text("\(engine.debugJoystickSignalLevel.title) ±\(Int(engine.debugJoystickSignalLevel.accuracyMeters))m")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundColor(signalTint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(signalTint.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.selection()
                        engine.debugJoystickTapToMoveEnabled.toggle()
                        if !engine.debugJoystickTapToMoveEnabled {
                            engine.debugCancelJoystickTarget()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: engine.debugJoystickTapToMoveEnabled ? "hand.tap.fill" : "hand.tap")
                                .font(.caption2.weight(.bold))
                            Text(engine.debugJoystickTapToMoveEnabled ? "点图开" : "点图")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundColor(engine.debugJoystickTapToMoveEnabled ? .white : .orange)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            engine.debugJoystickTapToMoveEnabled ? AnyShapeStyle(Color.orange) : AnyShapeStyle(Color.orange.opacity(0.14)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.selection()
                        isFollowingUser.toggle()
                        if isFollowingUser { onCenterWalker() }
                    } label: {
                        Image(systemName: isFollowingUser ? "location.fill" : "location")
                            .font(.caption.weight(.bold))
                            .foregroundColor(isFollowingUser ? .white : .accentColor)
                            .frame(width: 30, height: 30)
                            .background(
                                isFollowingUser ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(.tertiarySystemFill)),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                }

                if engine.debugJoystickTapToMoveEnabled {
                    HStack(spacing: 6) {
                        Image(systemName: engine.debugJoystickTarget != nil ? "figure.walk.motion" : "scope")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.orange)
                        Text(engine.debugJoystickTarget != nil ? "正在移向地图目标点…" : "轻点地图任意位置即可移动过去")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if engine.debugJoystickTarget != nil {
                            Button("取消") {
                                Haptics.light()
                                engine.debugCancelJoystickTarget()
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.red)
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    private var joystickPad: some View {
        ZStack {
            Circle()
                .fill(Color(.tertiarySystemFill))
                .frame(width: padRadius * 2, height: padRadius * 2)
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )

            // 东南西北方向指示
            Text("N").font(.system(size: 8.5, weight: .bold)).foregroundColor(.secondary.opacity(0.75)).offset(y: -(padRadius - 10))
            Text("S").font(.system(size: 8.5, weight: .bold)).foregroundColor(.secondary.opacity(0.75)).offset(y: padRadius - 10)
            Text("W").font(.system(size: 8.5, weight: .bold)).foregroundColor(.secondary.opacity(0.75)).offset(x: -(padRadius - 10))
            Text("E").font(.system(size: 8.5, weight: .bold)).foregroundColor(.secondary.opacity(0.75)).offset(x: padRadius - 10)

            // 可拖动的摇杆圆头
            Circle()
                .fill(engine.debugJoystickMoving ? Color.orange.gradient : Color.accentColor.gradient)
                .frame(width: knobRadius * 2, height: knobRadius * 2)
                .overlay(
                    Image(systemName: modeSymbol)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                )
                .shadow(color: .black.opacity(0.24), radius: 4, y: 2)
                .offset(knobOffset)
        }
        .frame(width: padRadius * 2, height: padRadius * 2)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($knobOffset) { value, state, _ in
                    let maxTravel = padRadius - knobRadius + 4
                    let dx = value.translation.width
                    let dy = value.translation.height
                    let dist = hypot(dx, dy)
                    let clamped = min(dist, maxTravel)
                    let angle = atan2(dy, dx)
                    state = CGSize(width: cos(angle) * clamped, height: sin(angle) * clamped)
                }
                .onChanged { value in
                    let maxTravel = padRadius - knobRadius + 4
                    let dx = value.translation.width
                    let dy = value.translation.height
                    let dist = hypot(dx, dy)
                    let clamped = min(dist, maxTravel)
                    let angle = atan2(dy, dx)
                    let ox = cos(angle) * clamped
                    let oy = sin(angle) * clamped
                    // 屏幕 y 轴向下为正，地理北向向上为正，需取反
                    let normX = maxTravel > 0 ? ox / maxTravel : 0
                    let normY = maxTravel > 0 ? -oy / maxTravel : 0
                    engine.debugSetJoystickVector(dx: normX, dy: normY)
                }
                .onEnded { _ in
                    engine.debugSetJoystickVector(dx: 0, dy: 0)
                }
        )
        .onDisappear {
            engine.debugSetJoystickVector(dx: 0, dy: 0)
        }
    }

    private var signalBars: some View {
        let bars = engine.debugJoystickSignalLevel.bars
        return HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<4, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 1)
                    .fill(idx < bars ? signalTint : signalTint.opacity(0.22))
                    .frame(width: 2.5, height: CGFloat(4.0 + Double(idx) * 2.5))
            }
        }
    }
}
#endif
