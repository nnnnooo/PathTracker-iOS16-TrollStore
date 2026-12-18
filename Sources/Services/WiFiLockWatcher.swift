import Foundation
import Network
import NetworkExtension
import CoreLocation

/// 连接指定 Wi-Fi 时锁定位置（后台不耗电），断开后自动恢复。
///
/// ⚠️ iOS 没有「Wi-Fi 连上 / 断开」的系统通知，判断当前 Wi-Fi 只有两条路：
/// 1. `Network` 框架的 `NWPathMonitor`：`path.usesInterfaceType(.wifi)` 能判断「当前是否走 Wi-Fi」。
///    **不需要任何权限**，是判断断开的主力信号。
/// 2. `NEHotspotNetwork.fetchCurrent(completionHandler:)`（iOS 14+，ObjC 名 `fetchCurrentWithCompletionHandler:`）：读当前 SSID，用来匹配用户指定的名字。
///    **需要**精确定位权限 + `com.apple.developer.networking.wifi-info` entitlement，缺任一项一律返回 nil。
///    本工程是 Ad-Hoc 自签名 + TrollStore 安装，entitlement 只能写进 plist，能不能真正读到 SSID 取决于
///    系统是否接受这个签名；读不到时一律按 `unknown` 处理（保持现状），不会误解除锁定。
///
/// 所以状态是三态而不是布尔：走 Wi-Fi 且 SSID 匹配 = 已连接；明确不走 Wi-Fi = 已断开；
/// 其余（走 Wi-Fi 但 SSID 读不到 / 还没读完）= unknown，绝不能当成「已断开」。
///
/// ⚠️ 「后台不耗电」与「能检测到断开」不能同时成立：App 被系统彻底挂起后任何回调都收不到，
/// 所以锁定后引擎必须保留一个低功耗唤醒源（基站级显著位置变化），见 `LocationEngine.lockCurrentStayForWiFi()`。
/// 代价是走出几百米才会被唤醒，**不是断开的那一瞬间**。
final class WiFiLockWatcher: @unchecked Sendable {
    static let shared = WiFiLockWatcher()

    static let enabledKey = "wt16.wifiLock.enabled"
    static let networkNameKey = "wt16.wifiLock.networkName"

    /// 三态连接结果。`unknown` 只用于「走 Wi-Fi 但读不到 SSID」，**不能**当作已断开。
    enum LinkState {
        case connected
        case disconnected
        case unknown
    }

    /// 连接状态变化回调（主线程）。true = 连上了要锁定位置的那张 Wi-Fi。
    /// ⚠️ 只在「确定已连上 / 确定已断开」时回调；`unknown`（读不到 SSID）时不回调，引擎保持现状。
    var onChange: ((Bool) -> Void)?

    private var monitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "com.waytrace.ios16.wifilock")
    private var isObserving = false
    /// 最近一次 NWPathMonitor 的结果：当前是否走 Wi-Fi。
    /// ⚠️ 三个来源都会写它（monitor 回调 / 回到前台 / 显著位置变化唤醒），一律要求在主线程写。
    private var isOnWiFiInterface = false
    /// NWPathMonitor 是否已经给出过第一次结果。首次结果到达前 `isOnWiFiInterface` 的初值 false 不能当真。
    private var hasPathResult = false
    /// 最近一次读到的 SSID（缓存，供设置页「使用当前 Wi-Fi」用，避免每次都弹系统查询）
    private var cachedSSID: String?
    /// 一次异步 SSID 查询尚未返回。查询期间不能下「已断开」结论（否则会误解除锁定）。
    private var isFetchingSSID = false
    /// 每次判断都会递增，让之前在途的 SSID 查询作废。
    /// ⚠️ 没有它的话：查询未返回时 Wi-Fi 已断开，较新的 `evaluate` 已经回调过「已断开」，
    /// 旧查询随后才回来，又会把 `cachedSSID` 写回并回调「已连上」——断开后重新锁定，
    /// 甚至用户已经关掉功能还会被锁。
    private var queryGeneration: Int = 0
    /// 在途的临时 `NWPathMonitor`（按 token 持有强引用）。
    /// ⚠️ `NWPathMonitor` 不会因为 `start(queue:)` 就常驻：包装对象一旦释放，监控随之结束。
    /// 只用局部变量 + 闭包里的 `weak monitor` 等于立刻释放，路径结果永远收不到，
    /// 后台被显著位置变化唤醒时因此永远发现不了「已断开」。
    private var pendingMonitors: [Int: NWPathMonitor] = [:]
    private var nextMonitorToken: Int = 0
    /// 用户刚手动解除过 Wi-Fi 锁定。设为 true 后，直到确认离开目标 Wi-Fi（或功能关闭）之前，
    /// `evaluate` 一律不再下「已连上」结论。
    ///
    /// ⚠️ 没有它的话：设置页里点「解除」后，只要人还站在那张 Wi-Fi 上，
    /// `onDisappear` / 回到前台 / 路径变化 / 显著位置变化唤醒，任何一次重新判断都会立刻把锁定加回来，
    /// 用户看到的就是「刚解除又被锁」。手动解除的语义是「这一次别锁」，不是「永远别锁」，
    /// 所以必须在真正离开之后才恢复自动锁定。
    private var manualUnlockSuppressesUntilLeave = false

    private init() {}

    /// 当前缓存的 SSID（设置页显示用，读缓存，不触发系统查询）
    static var currentSSID: String? {
        guard let ssid = shared.cachedSSID?.trimmingCharacters(in: .whitespacesAndNewlines), !ssid.isEmpty else { return nil }
        return ssid
    }

    /// 目标 Wi-Fi 是否已连上。名字留空 = 任意 Wi-Fi 都算。
    /// `disconnected` / `unknown` 一律不算已连上（`unknown` 由调用方决定是否要动，不在这里展开）。
    static func isTargetConnected(networkName: String, state: LinkState) -> Bool {
        guard state == .connected else { return false }
        let target = networkName.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty { return true }
        // 与车机蓝牙一致：包含匹配（大小写不敏感），用户不用一字不差地输入
        return (currentSSID ?? "").localizedCaseInsensitiveContains(target)
    }

    func start() {
        guard !isObserving else { return }
        isObserving = true
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let onWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isOnWiFiInterface = onWiFi
                self.hasPathResult = true
                self.evaluate()
            }
        }
        monitor.start(queue: monitorQueue)
    }

    /// 重新判断一次并通知。
    /// 时机：NWPathMonitor 路径变化 / 设置里改了开关或名字 / App 回到前台 / 收到显著位置变化唤醒。
    /// 必须在主线程调用。
    /// - Parameter onResolved: 可选回调（主线程，**保证恰好回调一次**）。
    ///   `true` = 已确认断开；`nil` = 仍连着 / 读不到 SSID / 路径暂无结果（unknown，引擎必须保持现状）。
    /// - Parameter notifies: 是否通过 `onChange` 通知引擎。`false` 表示这次判断只把结论交给
    ///   `onResolved`，由调用方自己处理（后台唤醒时用它避免先走一遍默认解锁流程）。
    func evaluate(onResolved: ((Bool?) -> Void)? = nil, notifies: Bool = true) {
        // 统一包成「只回调一次」：任何分支都只能有一条出口，否则调用方会重复解除锁定或永远等不到结论。
        var settled = false
        let resolve: (Bool?) -> Void = { value in
            guard !settled else { return }
            settled = true
            onResolved?(value)
        }
        // 这次判断开始：之前在途的 SSID 查询全部作废。
        queryGeneration &+= 1
        let generation = queryGeneration
        let enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        guard enabled else {
            isFetchingSSID = false
            cachedSSID = nil
            manualUnlockSuppressesUntilLeave = false
            if notifies { onChange?(false) }
            resolve(true)
            return
        }
        guard hasPathResult else {
            resolve(nil)   // 路径还没结果：不猜，保持现状
            return
        }
        guard isOnWiFiInterface else {
            // 明确不走 Wi-Fi（蜂窝 / 无网络 / 飞行模式）：判断断开最可靠的信号，且不需要任何权限
            isFetchingSSID = false
            cachedSSID = nil
            // 确实离开了 Wi-Fi：手动解除留下的抑制到此为止，下次连上照常自动锁定。
            manualUnlockSuppressesUntilLeave = false
            if notifies { onChange?(false) }
            resolve(true)
            return
        }
        guard !isFetchingSSID else {
            resolve(nil)   // 上一次查询还没回来，别叠加
            return
        }
        isFetchingSSID = true
        fetchCurrentSSID { [weak self, resolve, generation] ssid in
            guard let self else { resolve(nil); return }
            // 迟到的结果：路径或开关在这期间已经变过，不能再写缓存、更不能再回调。
            guard generation == self.queryGeneration else { resolve(nil); return }
            self.isFetchingSSID = false
            self.cachedSSID = ssid
            let name = UserDefaults.standard.string(forKey: Self.networkNameKey) ?? ""
            guard let ssid, !ssid.isEmpty else {
                // 读不到 SSID（缺精确定位 / 缺 entitlement / 系统不给）= unknown：
                // 不回调，引擎保持现状，绝不能当成已断开把锁定解除掉。
                resolve(nil)
                return
            }
            let connected = Self.isTargetConnected(networkName: name, state: .connected)
            if connected, self.manualUnlockSuppressesUntilLeave {
                // 用户手动解除过、且人还没离开这张 Wi-Fi：保持解除状态，不回调「已连上」。
                resolve(false)
                return
            }
            if !connected { self.manualUnlockSuppressesUntilLeave = false }
            if notifies { self.onChange?(connected) }
            resolve(!connected)
        }
        // 系统迟迟不回调 `fetchCurrent` 时按 unknown 收尾，绝不能当成「已断开」。
        // ⚠️ 必须同时复位 `isFetchingSSID`：否则它会永久卡在 true，此后所有走 Wi-Fi 的判断
        // 都在上面那个 guard 直接返回 nil，再也查不到 SSID，锁定会永久保持。
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, generation == self.queryGeneration else { resolve(nil); return }
            self.isFetchingSSID = false
            resolve(nil)
        }
    }

    /// 用一个全新的 `NWPathMonitor` 重新读一次网络路径再判断（必要时可重试）。
    ///
    /// 用途：App 被系统挂起期间错过的路径变化不会补发，`currentPath` 可能还是挂起前的旧值。
    /// 收到显著位置变化唤醒（`LocationEngine.handleLocations`）/ 回到前台时调用它，强制拿一次当前路径，
    /// 否则「已断开」永远不会被发现。每次调用只创建一个临时 monitor，读到结果后立刻 cancel。
    /// - Parameter onResolved: 可选回调（主线程，**保证恰好回调一次**）。`true` = 已确认断开；`nil` = 仍连着 / unknown。
    /// - Parameter notifies: 是否让 `evaluate` 通过 `onChange` 通知引擎。`false` 时只把结论交给 `onResolved`。
    func refreshPathThenEvaluate(retriesLeft: Int = 1, notifies: Bool = true, onResolved: ((Bool?) -> Void)? = nil) {
        nextMonitorToken &+= 1
        let tokenID = nextMonitorToken
        let token = PathRefreshToken()
        let monitor = NWPathMonitor()
        // 必须有强引用保活：只有局部变量 + 闭包里的 weak 引用，包装对象会立刻释放，
        // 路径结果永远收不到，这次唤醒就白费了。
        pendingMonitors[tokenID] = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let onWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            DispatchQueue.main.async {
                guard token.claim() else { return }   // 已被重试或超时接管
                monitor?.cancel()
                self?.pendingMonitors[tokenID] = nil
                guard let self else { onResolved?(nil); return }
                self.isOnWiFiInterface = onWiFi
                self.hasPathResult = true
                self.evaluate(onResolved: onResolved, notifies: notifies)
            }
        }
        monitor.start(queue: monitorQueue)
        // 兜底：系统迟迟不给路径结果时再试一次，避免这次唤醒白费
        if retriesLeft > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak monitor, onResolved, notifies] in
                guard token.claim() else { return }
                monitor?.cancel()
                self?.pendingMonitors[tokenID] = nil
                guard let self else { onResolved?(nil); return }
                self.refreshPathThenEvaluate(retriesLeft: retriesLeft - 1, notifies: notifies, onResolved: onResolved)
            }
        } else {
            // 最后一次尝试也拿不到路径：按 unknown 处理，绝不能当成「已断开」
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak monitor, onResolved] in
                guard token.claim() else { return }
                monitor?.cancel()
                self?.pendingMonitors[tokenID] = nil
                onResolved?(nil)
            }
        }
    }

    /// 一次 `refreshPathThenEvaluate` 的「谁先到谁生效」标记（主线程访问）。
    private final class PathRefreshToken {
        private var claimed = false
        func claim() -> Bool {
            if claimed { return false }
            claimed = true
            return true
        }
    }

    /// 立即读一次当前 SSID（设置页「使用当前 Wi-Fi」按钮用），回调在主线程。
    func readCurrentSSID(_ completion: @escaping (String?) -> Void) {
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            let ssid = network?.ssid
            if let self, let ssid, !ssid.isEmpty { self.cachedSSID = ssid }
            completion(ssid)
        }
    }

    /// 记录「用户手动解除了 Wi-Fi 锁定」，并让在途的判断全部作废。
    ///
    /// 抑制会一直保持到确认离开目标 Wi-Fi（`evaluate` 里 `isOnWiFiInterface == false`）或功能被关闭，
    /// 之后重新连上照常自动锁定。必须在主线程调用。
    func noteManualUnlock() {
        manualUnlockSuppressesUntilLeave = true
        // 在途查询回来时不能覆盖「刚解除」的状态，也不能补发 onChange 又把锁定加回去。
        // ⚠️ 不能靠递增 `queryGeneration` 作废：那会让在途查询的两个出口（正常回调 + 5 秒兜底）
        // 一起因代次不符而退出，`isFetchingSSID` 没人复位，永久卡在 true —— 正是缺陷 1 的现象。
        // 所以这里只清掉「查询在途」这个状态本身，让下一次判断重新查一次。
        queryGeneration &+= 1
        isFetchingSSID = false
    }

    /// 读当前 Wi-Fi 的 SSID（iOS 14+）。
    /// ⚠️ Swift 导入名是 `fetchCurrent(completionHandler:)`（Objective-C 侧叫
    /// `fetchCurrentWithCompletionHandler:`，在 Swift 里已 obsoleted，直接写会编译失败）。
    /// 回调在主队列；权限/entitlement 不满足时 `network` 为 nil。
    private func fetchCurrentSSID(_ completion: @escaping (String?) -> Void) {
        NEHotspotNetwork.fetchCurrent { network in
            completion(network?.ssid)
        }
    }
}
