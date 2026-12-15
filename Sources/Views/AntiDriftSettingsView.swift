import SwiftUI
import CoreMotion

/// 「防漂移与静默保护」独立设置页（传感器防漂移 / 夜间静默时段 / 充电锁定停留 + 快捷指令零耗电自动化指引）
struct AntiDriftSettingsView: View {
    @EnvironmentObject private var engine: LocationEngine
    @State private var copiedSchemeHint: String?

    private var currentURLScheme: String {
        if let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]],
           let schemes = types.first?["CFBundleURLSchemes"] as? [String],
           let first = schemes.first, !first.isEmpty {
            return first
        }
        return "waytrace16"
    }

    private var nightStartDateBinding: Binding<Date> {
        Binding(
            get: { Self.date(fromMinutes: engine.antiDriftConfig.nightStartMinutes) },
            set: { newDate in
                engine.antiDriftConfig.nightStartMinutes = Self.minutes(from: newDate)
                Haptics.selection()
            }
        )
    }

    private var nightEndDateBinding: Binding<Date> {
        Binding(
            get: { Self.date(fromMinutes: engine.antiDriftConfig.nightEndMinutes) },
            set: { newDate in
                engine.antiDriftConfig.nightEndMinutes = Self.minutes(from: newDate)
                Haptics.selection()
            }
        )
    }

    private var lockReminderDateBinding: Binding<Date> {
        Binding(
            get: { Self.date(fromMinutes: engine.antiDriftConfig.lockReminderMinutes) },
            set: { newDate in
                engine.antiDriftConfig.lockReminderMinutes = Self.minutes(from: newDate)
                Haptics.selection()
            }
        )
    }

    private static func date(fromMinutes minutes: Int) -> Date {
        let clamped = ((minutes % 1440) + 1440) % 1440
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = clamped / 60
        comps.minute = clamped % 60
        return Calendar.current.date(from: comps) ?? Date()
    }

    private static func minutes(from date: Date) -> Int {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    var body: some View {
        Form {
            // 1. 传感器防漂移
            Section {
                Toggle(isOn: $engine.antiDriftConfig.enableSensorGuard) {
                    SettingsRowLabel(title: "传感器防漂移", symbol: "figure.walk.motion", color: .green)
                }
                .onChange(of: engine.antiDriftConfig.enableSensorGuard) { enabled in
                    if enabled { Haptics.selection() }
                }
            } header: {
                Text("1. 传感器交叉校验（推荐开启）")
            } footer: {
                let authNote = CMPedometer.authorizationStatus() == .authorized
                    ? "已获得「运动与健身」权限，白天室内与夜间断网均可生效。"
                    : "需开启系统「运动与健身」权限后生效；未授权时不会拦截正常出行。"
                Text("收到 CLVisit 到访或离开围栏回调时，自动反查过去 15 分钟步数与运动状态，并校验精度（>200m）与误差圆重叠。若步数 < 15 步且未乘车/骑行，直接判定为基站漂移并丢弃。\n\(authNote)")
            }

            // 2. 夜间静默时段
            Section {
                Toggle(isOn: $engine.antiDriftConfig.enableNightSilence) {
                    SettingsRowLabel(title: "夜间静默时段", symbol: "moon.stars.fill", color: .indigo)
                }
                .onChange(of: engine.antiDriftConfig.enableNightSilence) { enabled in
                    if enabled { Haptics.selection() }
                }

                if engine.antiDriftConfig.enableNightSilence {
                    DatePicker(
                        "开始时间",
                        selection: nightStartDateBinding,
                        displayedComponents: .hourAndMinute
                    )
                    DatePicker(
                        "结束时间",
                        selection: nightEndDateBinding,
                        displayedComponents: .hourAndMinute
                    )
                    Toggle(isOn: $engine.antiDriftConfig.enableNightMotionWake) {
                        SettingsRowLabel(title: "夜间出门自动唤醒", symbol: "figure.walk", color: .teal)
                    }
                    .onChange(of: engine.antiDriftConfig.enableNightMotionWake) { enabled in
                        if enabled { Haptics.selection() }
                    }
                }
            } header: {
                Text("2. 智能夜间静默")
            } footer: {
                Text("在设定时段（当前 \(engine.antiDriftConfig.nightRangeLabel)）内，若已处于某个停留点，将屏蔽基站/室内漂移回调；开启「夜间出门自动唤醒」后，若半夜检测到连续步行或乘车 ≥ 2 分钟会自动打破静默恢复记录。")
            }

            // 3. 充电锁定停留
            Section {
                Toggle(isOn: $engine.antiDriftConfig.enableChargingLock) {
                    SettingsRowLabel(title: "充电时锁定当前停留点", symbol: "battery.100.bolt", color: .orange)
                }
                .onChange(of: engine.antiDriftConfig.enableChargingLock) { enabled in
                    if enabled { Haptics.selection() }
                }

                if engine.antiDriftConfig.enableChargingLock {
                    if engine.isCharging {
                        Toggle(isOn: Binding(
                            get: { engine.chargingLockSuppressed },
                            set: { newValue in
                                engine.setChargingLockSuppressed(newValue)
                                Haptics.selection()
                            }
                        )) {
                            SettingsRowLabel(title: "本次充电不再锁定", symbol: "lock.open.fill", color: .green)
                        }
                    } else {
                        HStack(spacing: 12) {
                            SettingsRowLabel(title: "本次充电不再锁定", symbol: "lock.open.fill", color: .gray)
                            Spacer(minLength: 8)
                            Text("插上充电线后可用")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } header: {
                Text("3. 充电强锁定")
            } footer: {
                Text("习惯睡前插电时推荐开启。设备充电且静止时冻结当前停留点，拔掉充电线后自动解除；若检测到持续乘车（如车载充电 / CarPlay）会自动破锁，避免漏记开车行程。\n正在充电时打开「本次充电不再锁定」可临时放行本次充电（不改动上面的总开关），拔掉充电线后自动复位。")
            }

            // 4. 当前锁定状态与一键测试
            Section {
                if engine.isLockedByShortcut {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.fill")
                            .foregroundColor(.indigo)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前已锁定停留点（零耗电）")
                                .font(.subheadline.weight(.semibold))
                            Text("全部后台定位监听已关闭，当前停留持续计时。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Button {
                        Haptics.medium()
                        engine.resumeFromShortcutLock()
                    } label: {
                        SettingsRowLabel(title: "立即恢复定位记录", symbol: "lock.open.fill", color: .green, titleColor: .accentColor)
                    }
                } else {
                    Button {
                        Haptics.medium()
                        engine.lockCurrentStayByShortcut()
                    } label: {
                        SettingsRowLabel(title: "立即锁定当前停留点（零耗电）", symbol: "lock.fill", color: .indigo, titleColor: .accentColor)
                    }
                    .disabled(!engine.isEnabled)
                }

                Toggle(isOn: $engine.antiDriftConfig.enableLockReminder) {
                    SettingsRowLabel(title: "未解锁超时提醒", symbol: "bell.badge.fill", color: .pink)
                }
                .onChange(of: engine.antiDriftConfig.enableLockReminder) { enabled in
                    if enabled { Haptics.selection() }
                }

                if engine.antiDriftConfig.enableLockReminder {
                    DatePicker(
                        "最晚提醒时间",
                        selection: lockReminderDateBinding,
                        displayedComponents: .hourAndMinute
                    )
                }
            } header: {
                Text("快捷指令锁定状态")
            } footer: {
                Text("锁定期间锁屏实时活动卡片与灵动岛将显示「恢复」按钮，点按即可一键恢复；若到了设定时间（当前 \(engine.antiDriftConfig.lockReminderTimeLabel)）仍未解锁，将发送本地提醒，点击通知直接恢复记录。")
            }

            // 5. 快捷指令自动化指引卡片（真正 0 耗电）
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .font(.title3)
                            .foregroundColor(.blue)
                        Text("配合「快捷指令」实现真正 0 耗电")
                            .font(.subheadline.weight(.semibold))
                    }

                    Text("漫迹16 已向系统「快捷指令」暴露两个专属动作，可直接接入你现有的夜间断网/早起联网自动化：")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    VStack(alignment: .leading, spacing: 6) {
                        Label("夜间自动化（如关闭 Wi-Fi/蜂窝时）：添加「漫迹16 → 锁定当前停留点」", systemImage: "moon.fill")
                        Label("早间自动化（如恢复网络时）：添加「漫迹16 → 恢复定位记录」", systemImage: "sun.max.fill")
                    }
                    .font(.caption)
                    .foregroundColor(.primary.opacity(0.88))

                    Text("与「停止记录」不同：「锁定当前停留点」会彻底关闭全部底层定位服务实现严格 0 耗电，同时保持当前停留不断开，早上恢复后自动无缝合并整晚停留时长。")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("备选 URL Scheme（也可在快捷指令「打开 URL」中调用）")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                        HStack(spacing: 8) {
                            Button {
                                UIPasteboard.general.string = "\(currentURLScheme)://lock"
                                copiedSchemeHint = "已复制锁定链接"
                                Haptics.success()
                            } label: {
                                Label("复制锁定 URL", systemImage: "doc.on.doc")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                UIPasteboard.general.string = "\(currentURLScheme)://resume"
                                copiedSchemeHint = "已复制恢复链接"
                                Haptics.success()
                            } label: {
                                Label("复制恢复 URL", systemImage: "doc.on.doc")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let hint = copiedSchemeHint {
                            Text(hint)
                                .font(.caption2)
                                .foregroundColor(.green)
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("4. 快捷指令自动化（进阶零耗电）")
            }
        }
        .navigationTitle("防漂移与静默保护")
        .navigationBarTitleDisplayMode(.inline)
    }
}
