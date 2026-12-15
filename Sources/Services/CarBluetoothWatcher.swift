import AVFoundation
import Foundation

/// 车机蓝牙连接监听。
///
/// 车机走的是经典蓝牙（音频），CoreBluetooth 看不到，所以用**音频输出路由**的变化来判断：
/// 当前输出里出现指定名字的蓝牙设备 → 车已连上；路由里没有它 → 已断开。
/// 只需要系统音频会话，不需要蓝牙权限，也不需要扫描。
final class CarBluetoothWatcher: @unchecked Sendable {
    static let shared = CarBluetoothWatcher()

    static let enabledKey = "wt16.carBluetooth.enabled"
    static let deviceNameKey = "wt16.carBluetooth.deviceName"

    /// 连接状态变化回调（主线程）。true = 连上了要暂停记录的那台设备
    var onChange: ((Bool) -> Void)?

    private var isObserving = false
    /// 当前连着的蓝牙输出设备名缓存。
    /// ⚠️ 不能每次用都去读 `AVAudioSession.sharedInstance().currentRoute`：那是系统音频会话，
    /// 页面每敲一个字都读一次会把输入框卡住。缓存只在路由变化/启动/重新判断时刷新。
    private var cachedBluetoothNames: [String] = []

    private init() {}

    /// 当前连着的蓝牙输出设备名（设置页「使用当前设备」用，读缓存，不触碰音频会话）
    static var connectedBluetoothNames: [String] { shared.cachedBluetoothNames }

    /// 当前是否连着目标设备。设备名留空 = 任意蓝牙输出都算
    static func isTargetConnected(deviceName: String) -> Bool {
        let target = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return connectedBluetoothNames.contains { name in
            target.isEmpty || name.localizedCaseInsensitiveContains(target)
        }
    }

    func start() {
        guard !isObserving else { return }
        isObserving = true
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.evaluate()
        }
        evaluate()
    }

    /// 重新判断一次并通知（设置里改了开关或设备名、App 启动、路由变化时都会走这里）
    func evaluate() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        cachedBluetoothNames = outputs
            .filter { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE }
            .map(\.portName)
        let enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        let name = UserDefaults.standard.string(forKey: Self.deviceNameKey) ?? ""
        onChange?(enabled && Self.isTargetConnected(deviceName: name))
    }
}
