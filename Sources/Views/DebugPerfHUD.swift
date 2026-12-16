#if DEBUG
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import QuartzCore
import Darwin

// MARK: - 被动全局点击监听器（零拦截，仅记录无响应连点与过渡层挡触摸）

private final class DebugPassiveTapRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onTap: ((CGPoint, UIView?) -> Void)?
    private var beganPoint: CGPoint = .zero
    private var beganTime: CFAbsoluteTime = 0

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var cur: UIView? = touch.view
        while let v = cur {
            if v.accessibilityIdentifier == "waytrace.debug.perfHUD" {
                return false
            }
            cur = v.superview
        }
        return true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard touches.count == 1, let t = touches.first else {
            state = .failed
            return
        }
        beganPoint = t.location(in: view)
        beganTime = CFAbsoluteTimeGetCurrent()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if let t = touches.first, let win = view {
            let endPt = t.location(in: win)
            let dt = CFAbsoluteTimeGetCurrent() - beganTime
            let dist = hypot(endPt.x - beganPoint.x, endPt.y - beganPoint.y)
            if dt < 0.48 && dist < 20 {
                onTap?(endPt, t.view)
            }
        }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = .failed
    }
}

// MARK: - Debug 性能监控引擎（仅 #if DEBUG 编译，正式版零开销）

struct DebugPerfLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let kind: String      // 主线程卡顿 / 高内存 / 内存骤增 / 退页内存 / 疑似无响应点击 / 过渡层拦截点击 / 用户标记 / 温控 / 过渡视图
    let detail: String
}

struct DebugPerfSnapshot: Equatable {
    var fps: Int = 60
    var maxFrameMs: Double = 16.7
    var droppedFrames5s: Int = 0
    var cpuPercent: Double = 0
    var memoryMB: Double = 0
    var threadCount: Int = 0
    var modalCount: Int = 0
    var transitionViewCount: Int = 0
    var thermalText: String = "正常"
    var currentPage: String = "今天"
    var engineState: String = "—"
}

// MARK: - 局域网日志直传（仅 DEBUG）

/// 把性能日志直接 POST 给 Mac 上的 `scripts/perf_log_server.py`，省掉
/// 「手动导出 → 复制 → 粘贴」这一整圈手工操作。
///
/// 打包时由 `build_local_ipa.sh` 把本机局域网 IP 写进 Info.plist 的 `WTPerfLogEndpoint`
/// （形如 `http://192.168.1.108:8787/wtperf`）。**没配这个键时完全静默**，不发任何请求。
/// 发送失败（Mac 上服务没起 / 不在同一 Wi-Fi）就丢弃，绝不重试堆积，也不影响任何功能。
final class DebugPerfLogUploader {
    static let shared = DebugPerfLogUploader()

    private let queue = DispatchQueue(label: "waytrace16.debug.perf.upload", qos: .utility)
    private let session: URLSession
    private let endpoint: URL?
    private var pending: [String] = []
    private var flushScheduled = false

    private init() {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "WTPerfLogEndpoint") as? String) ?? ""
        endpoint = raw.isEmpty ? nil : URL(string: raw)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2
        cfg.timeoutIntervalForResource = 2
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    var isEnabled: Bool { endpoint != nil }

    func send(_ line: String) {
        guard endpoint != nil else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.append(line)
            guard !self.flushScheduled else { return }
            self.flushScheduled = true
            // 0.4s 攒批：同一屏触发的十几条事件合成一个请求，避免自己成为性能负担
            self.queue.asyncAfter(deadline: .now() + 0.4) { self.flush() }
        }
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty, let endpoint else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        guard let data = batch.joined(separator: "\n").data(using: .utf8) else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        session.dataTask(with: req).resume()
    }
}

@MainActor
final class DebugPerfMonitor: ObservableObject {
    static let shared = DebugPerfMonitor()

    /// 单一合并快照，每 1 秒最多触发一次 SwiftUI 刷新（避免多个 @Published 高频轰炸主线程）
    @Published private(set) var snapshot = DebugPerfSnapshot()
    @Published private(set) var hitchCount: Int = 0
    @Published private(set) var unresponsiveTapCount: Int = 0
    @Published private(set) var recentHitchAlert: Bool = false
    @Published private(set) var logs: [DebugPerfLogEntry] = []

    /// 由 App 启动时注入，用于实时读取定位引擎状态（不强引用）
    var engineStateProvider: (() -> String)?

    /// 轨迹页每次重绘后回写的渲染规模探针，用于定位「数据量 vs 渲染方式」到底谁是瓶颈。
    /// 只存字符串，不参与 SwiftUI 刷新。
    private(set) var traceProbe: String = "(轨迹页尚未重绘)"

    func setTraceProbe(_ text: String) {
        traceProbe = text
    }

    private var currentTabName: String = "今天"
    private var pageStack: [String] = []
    private var pagePeakMemoryMB: [String: Double] = [:]
    private var pageEnterSeq: [String: Int] = [:]

    var currentPageLabel: String {
        if pageStack.isEmpty { return currentTabName }
        return ([currentTabName] + pageStack).joined(separator: ">")
    }

    private var isRunning = false
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var frameCountInWindow: Int = 0
    private var windowStartTimestamp: CFTimeInterval = 0
    private var recentMaxFrameMs: Double = 16.7
    private var fiveSecMaxFrameMs: Double = 16.7
    private var fiveSecDroppedFrames: Int = 0
    private var fiveSecResetAt: CFTimeInterval = 0
    private var latestFPS: Int = 60
    private var latestMaxFrameMs: Double = 16.7
    private var latestDroppedFrames5s: Int = 0
    /// 各 kind 上一次耗时打点的时间，用于限流（高频回调不刷屏）
    private var lastTimingLogAt: [String: CFAbsoluteTime] = [:]
    /// 最近一次 Tab 切换 / 子页进入的起点，等下一帧 DisplayLink 回调结算「切到首帧」的耗时
    private var pendingSwitch: (kind: String, label: String, startedAt: CFAbsoluteTime)?

    private var sampleTimer: Timer?
    private var pushTimer: Timer?
    private let metricsQueue = DispatchQueue(label: "waytrace16.debug.perf.metrics", qos: .utility)
    private var watchdogRunning = false
    private var lastLoggedMemoryMB: Double = 0
    private var recentMemHistory: [(ts: CFAbsoluteTime, mb: Double)] = []
    private var lastMemSurgeLogAt: CFAbsoluteTime = 0
    private var lastHighCPULogAt: CFAbsoluteTime = 0
    private var lastLowFPSLogAt: CFAbsoluteTime = 0
    private var lastHitchTimestamp: CFAbsoluteTime = 0
    private var lastThermalState: ProcessInfo.ThermalState = .nominal
    private var lastTransitionCount: Int = 0

    // 点击无响应追踪状态
    private weak var observedWindow: UIWindow?
    private var passiveTapRecognizer: DebugPassiveTapRecognizer?
    private var lastHandledActionTime: CFAbsoluteTime = 0
    private var lastTapCluster: (firstTime: CFAbsoluteTime, lastTime: CFAbsoluteTime, point: CGPoint, page: String, modals: Int, transitions: Int, count: Int, lastLoggedCount: Int)?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {}

    /// 任意按钮/控件已正常执行交互时调用，避免像「前一天/筛选」这类页内原地刷新按钮被误判为「疑似无响应点击」
    func markActionHandled() {
        lastHandledActionTime = CFAbsoluteTimeGetCurrent()
        lastTapCluster = nil
    }

    /// 供业务代码（照片/地图加载等）打点记录耗时。只追加一条日志，不触发 UI 刷新。
    /// 可由任意线程/actor 调用（内部 hop 到 MainActor）。
    func logTiming(_ kind: String, _ detail: String) {
        appendLog(kind: kind, detail: detail)
    }

    /// 限流耗时打点：同一 kind 在 minInterval 秒内最多记一条，避免后台定位/相册扫描这类高频回调刷屏。
    @discardableResult
    func logTimingThrottled(_ kind: String, _ detail: String, minInterval: TimeInterval = 3.0) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if let last = lastTimingLogAt[kind], now - last < minInterval { return false }
        lastTimingLogAt[kind] = now
        appendLog(kind: kind, detail: detail)
        return true
    }

    func setTab(_ name: String) {
        currentTabName = name
        pendingSwitch = (kind: "切换耗时", label: "切到「\(name)」", startedAt: CFAbsoluteTimeGetCurrent())
        lastTapCluster = nil
        if snapshot.currentPage != currentPageLabel {
            snapshot.currentPage = currentPageLabel
        }
    }

    func enterPage(_ name: String) {
        pageEnterSeq[name] = (pageEnterSeq[name] ?? 0) + 1
        if pageStack.last != name {
            pageStack.append(name)
            if pageStack.count > 4 { pageStack.removeFirst() }
        }
        pagePeakMemoryMB[name] = max(pagePeakMemoryMB[name] ?? 0, snapshot.memoryMB)
        pendingSwitch = (kind: "进页耗时", label: "进入「\(name)」", startedAt: CFAbsoluteTimeGetCurrent())
        lastTapCluster = nil
        snapshot.currentPage = currentPageLabel
    }

    func leavePage(_ name: String) {
        let seqAtLeave = pageEnterSeq[name] ?? 0
        let depthBeforeLeave = pageStack.count
        let peakOnPage = max(pagePeakMemoryMB.removeValue(forKey: name) ?? 0, snapshot.memoryMB)
        if let idx = pageStack.lastIndex(of: name) {
            pageStack.remove(at: idx)
        }
        lastTapCluster = nil
        snapshot.currentPage = currentPageLabel

        // 离开子页面 3 秒后检查内存是否回落，专门抓退出后未释放的地图/图片泄漏；
        // 若期间仍在原页面（如弹 Sheet / 取消侧滑返回）或向更深子页推进（父页仍合法驻留导航栈），则跳过不误报
        guard isRunning, peakOnPage >= 280 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.isRunning else { return }
            guard (self.pageEnterSeq[name] ?? 0) == seqAtLeave else { return }
            guard !self.pageStack.contains(name) else { return }
            guard self.pageStack.count < depthBeforeLeave else { return }
            self.metricsQueue.async { [weak self] in
                let afterMB = Self.readPhysFootprintMB()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    guard (self.pageEnterSeq[name] ?? 0) == seqAtLeave,
                          !self.pageStack.contains(name),
                          self.pageStack.count < depthBeforeLeave else { return }
                    if afterMB >= 320 && afterMB >= peakOnPage - 25 {
                        self.appendLog(
                            kind: "退页内存",
                            detail: String(
                                format: "离开「%@」3s后仍占 %.1f MB (在页峰值 %.1f MB) · 当前页:%@",
                                name, afterMB, peakOnPage, self.currentPageLabel
                            )
                        )
                    }
                }
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        lastFrameTimestamp = 0
        windowStartTimestamp = 0
        frameCountInWindow = 0
        recentMaxFrameMs = 16.7
        fiveSecMaxFrameMs = 16.7
        fiveSecDroppedFrames = 0
        fiveSecResetAt = CACurrentMediaTime()

        let link = CADisplayLink(target: self, selector: #selector(onDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link

        // 1.0s 采样周期：Mach CPU/内存读取放在后台线程，主线程仅单次合并刷新
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleMetrics()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sampleTimer = timer

        attachTapObserverIfNeeded()
        startWatchdog()
        sampleMetrics()
        startLogPushIfNeeded()
    }

    /// 局域网直传：每 10 秒推一次快照（FPS/内存/页面），让我不用等你手动导出也能看到设备状态。
    private func startLogPushIfNeeded() {
        guard DebugPerfLogUploader.shared.isEnabled, pushTimer == nil else { return }
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        DebugPerfLogUploader.shared.send(
            "=== 漫迹16 \(ver)(\(build)) 已连接日志直传 · \(UIDevice.current.model) / iOS \(UIDevice.current.systemVersion) ==="
        )
        let timer = Timer(timeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pushSnapshot() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pushTimer = timer
    }

    private func pushSnapshot() {
        guard isRunning else { return }
        let s = snapshot
        DebugPerfLogUploader.shared.send(String(
            format: "[%@] [快照] 页:%@ · FPS=%d · 5s最大帧=%.1fms · 掉帧=%d · CPU=%.1f%% · 内存=%.1fMB · 线程=%d · 卡顿累计=%d",
            Self.timeFormatter.string(from: Date()), currentPageLabel,
            s.fps, s.maxFrameMs, s.droppedFrames5s, s.cpuPercent, s.memoryMB, s.threadCount, hitchCount
        ))
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        displayLink?.invalidate()
        displayLink = nil
        sampleTimer?.invalidate()
        sampleTimer = nil
        pushTimer?.invalidate()
        pushTimer = nil
        watchdogRunning = false
        detachTapObserver()
    }

    private func attachTapObserverIfNeeded() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first else {
            return
        }
        if observedWindow === window, passiveTapRecognizer != nil { return }
        detachTapObserver()
        let rec = DebugPassiveTapRecognizer()
        rec.onTap = { [weak self] pt, hitView in
            let tapAt = CFAbsoluteTimeGetCurrent()
            // 延迟 70ms 结算，让按钮自身的 SwiftUI Action（含 Haptics / 切天等）先标记 markActionHandled()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) { [weak self] in
                self?.handleObservedTap(at: pt, hitView: hitView, tapTime: tapAt)
            }
        }
        window.addGestureRecognizer(rec)
        observedWindow = window
        passiveTapRecognizer = rec
    }

    private func detachTapObserver() {
        if let rec = passiveTapRecognizer, let win = observedWindow {
            win.removeGestureRecognizer(rec)
        }
        passiveTapRecognizer = nil
        observedWindow = nil
    }

    private func handleObservedTap(at point: CGPoint, hitView: UIView?, tapTime: CFAbsoluteTime) {
        guard isRunning else { return }
        let now = CFAbsoluteTimeGetCurrent()
        // 若本次点击在前后 0.25s 内已触发应用内正常交互响应，直接放行不误报
        if abs(lastHandledActionTime - tapTime) <= 0.25 || (now - lastHandledActionTime) <= 0.15 {
            lastTapCluster = nil
            return
        }
        let uiDiag = Self.inspectUIHierarchy()
        let page = currentPageLabel
        let targetDesc = Self.describeHitView(hitView)
        let hadRecentHitch = (now - lastHitchTimestamp) <= 2.5

        // 1. 优先捕获 iOS 16 幽灵 UITransitionView 拦截触摸
        if uiDiag.transitions > uiDiag.modals + 1 {
            unresponsiveTapCount += 1
            appendLog(
                kind: "过渡层拦截点击",
                detail: String(
                    format: "坐标(%.0f,%.0f) · 目标:%@ · 页:%@ · M%d/TV%d · 顶层:%@",
                    point.x, point.y, targetDesc, page, uiDiag.modals, uiDiag.transitions, uiDiag.topVC
                )
            )
            return
        }

        // 2. 捕获同一位置 1.8s 内连续点击 ≥ 3 次且无任何页面/弹窗/按钮动作响应
        if var cluster = lastTapCluster,
           now - cluster.lastTime <= 1.8,
           hypot(point.x - cluster.point.x, point.y - cluster.point.y) <= 44,
           cluster.page == page,
           cluster.modals == uiDiag.modals,
           cluster.transitions == uiDiag.transitions {
            cluster.count += 1
            cluster.lastTime = now
            if cluster.count >= 3 {
                let hitchTag = hadRecentHitch ? "近2s有卡顿" : "无明显卡顿"
                let detail = String(
                    format: "连点%d次无变化 · 坐标(%.0f,%.0f) · 目标:%@ · 页:%@ · M%d/TV%d · %@ · FPS %d",
                    cluster.count, point.x, point.y, targetDesc, page, uiDiag.modals, uiDiag.transitions, hitchTag, latestFPS
                )
                // 同一连点串只更新最新一条，不再刷屏挤掉其他性能日志
                if cluster.lastLoggedCount > 0, let first = logs.first, first.kind == "疑似无响应点击" {
                    logs[0] = DebugPerfLogEntry(timestamp: Date(), kind: "疑似无响应点击", detail: detail)
                } else {
                    unresponsiveTapCount += 1
                    appendLog(kind: "疑似无响应点击", detail: detail)
                }
                cluster.lastLoggedCount = cluster.count
            }
            lastTapCluster = cluster
        } else {
            lastTapCluster = (
                firstTime: now,
                lastTime: now,
                point: point,
                page: page,
                modals: uiDiag.modals,
                transitions: uiDiag.transitions,
                count: 1,
                lastLoggedCount: 0
            )
        }
    }

    private static func describeHitView(_ view: UIView?) -> String {
        guard let view else { return "未知" }
        // 命中视图在窗口里的位置：只记类名定位不了「到底点到了谁」
        let rect = view.convert(view.bounds, to: nil)
        let position = String(format: "(%.0f,%.0f %.0fx%.0f)", rect.minX, rect.minY, rect.width, rect.height)
        // 先尝试从自身、子视图或父视图提取可读文字或无障碍标签
        if let label = extractReadableLabel(from: view, maxDepth: 2) {
            return "\(label)\(position)"
        }
        var parent = view.superview
        for _ in 0..<3 {
            guard let p = parent else { break }
            if let acc = p.accessibilityLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !acc.isEmpty {
                return "\(shortText(acc))\(position)"
            }
            if let lbl = p as? UILabel, let t = lbl.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return "\(shortText(t))\(position)"
            }
            parent = p.superview
        }
        let cls = String(describing: type(of: view))
        let name = cls.count > 22 ? String(cls.prefix(22)) : cls
        // 补上父视图链：渲染层（_UIGraphicsView 之类）本身没有文字，必须靠它上面几层判断是谁的
        var chain: [String] = []
        var ancestor = view.superview
        for _ in 0..<4 {
            guard let current = ancestor else { break }
            chain.append(String(describing: type(of: current)))
            ancestor = current.superview
        }
        return "\(name)\(position) <\(chain.joined(separator: "<"))>"
    }

    private static func extractReadableLabel(from view: UIView, maxDepth: Int) -> String? {
        if let acc = view.accessibilityLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !acc.isEmpty {
            return shortText(acc)
        }
        if let lbl = view as? UILabel, let t = lbl.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return shortText(t)
        }
        if let btn = view as? UIButton, let t = btn.currentTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return shortText(t)
        }
        guard maxDepth > 0 else { return nil }
        for sub in view.subviews.prefix(6) {
            if let found = extractReadableLabel(from: sub, maxDepth: maxDepth - 1) {
                return found
            }
        }
        return nil
    }

    private static func shortText(_ raw: String) -> String {
        let singleLine = raw.replacingOccurrences(of: "\n", with: " ")
        return singleLine.count > 16 ? String(singleLine.prefix(16)) + "…" : singleLine
    }

    @objc private func onDisplayLink(_ link: CADisplayLink) {
        let ts = link.timestamp
        // 结算最近一次 Tab 切换 / 子页进入到「下一帧」的耗时：主线程被切换同步工作阻塞时这里会明显变长
        if let pending = pendingSwitch {
            pendingSwitch = nil
            let switchMs = (CFAbsoluteTimeGetCurrent() - pending.startedAt) * 1000.0
            if switchMs >= 120 {
                logTimingThrottled(
                    pending.kind,
                    String(format: "%.0fms · %@ · FPS %d", switchMs, pending.label, latestFPS),
                    minInterval: 0.5
                )
            }
        }
        if lastFrameTimestamp > 0 {
            let dtMs = (ts - lastFrameTimestamp) * 1000.0
            if dtMs > recentMaxFrameMs { recentMaxFrameMs = dtMs }
            if dtMs > fiveSecMaxFrameMs { fiveSecMaxFrameMs = dtMs }
            if dtMs > 33.4 { fiveSecDroppedFrames += 1 }
        }
        lastFrameTimestamp = ts
        if windowStartTimestamp == 0 {
            windowStartTimestamp = ts
            return
        }
        frameCountInWindow += 1
        let elapsed = ts - windowStartTimestamp
        if elapsed >= 0.5 {
            let computedFPS = Int((Double(frameCountInWindow) / elapsed).rounded())
            latestFPS = min(120, max(0, computedFPS))
            frameCountInWindow = 0
            windowStartTimestamp = ts
            if ts - fiveSecResetAt >= 5.0 {
                latestMaxFrameMs = recentMaxFrameMs
                latestDroppedFrames5s = fiveSecDroppedFrames
                fiveSecMaxFrameMs = recentMaxFrameMs
                fiveSecDroppedFrames = 0
                fiveSecResetAt = ts
            } else {
                latestMaxFrameMs = max(fiveSecMaxFrameMs, recentMaxFrameMs)
                latestDroppedFrames5s = fiveSecDroppedFrames
            }
            recentMaxFrameMs = 16.7
        }
    }

    private func sampleMetrics() {
        attachTapObserverIfNeeded()
        metricsQueue.async { [weak self] in
            let cpuInfo = Self.readCPUAndThreads()
            let mem = Self.readPhysFootprintMB()
            let thermal = ProcessInfo.processInfo.thermalState
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                let page = self.currentPageLabel
                let eng = self.engineStateProvider?() ?? "—"
                let now = CFAbsoluteTimeGetCurrent()

                let next = DebugPerfSnapshot(
                    fps: self.latestFPS,
                    maxFrameMs: self.latestMaxFrameMs,
                    droppedFrames5s: self.latestDroppedFrames5s,
                    cpuPercent: cpuInfo.cpu,
                    memoryMB: mem,
                    threadCount: cpuInfo.threads,
                    modalCount: self.snapshot.modalCount,
                    transitionViewCount: self.snapshot.transitionViewCount,
                    thermalText: Self.thermalLabel(thermal),
                    currentPage: page,
                    engineState: eng
                )
                self.snapshot = next

                // 记录当前子页峰值内存，供退页残留检测使用
                if let topPage = self.pageStack.last {
                    self.pagePeakMemoryMB[topPage] = max(self.pagePeakMemoryMB[topPage] ?? 0, mem)
                }

                // 2 秒内内存骤增 >= 80MB 告警
                self.recentMemHistory.append((ts: now, mb: mem))
                self.recentMemHistory.removeAll { now - $0.ts > 2.6 }
                if let baseline = self.recentMemHistory.first,
                   mem - baseline.mb >= 80.0,
                   now - self.lastMemSurgeLogAt >= 3.0 {
                    self.lastMemSurgeLogAt = now
                    let uiDiag = Self.inspectUIHierarchy()
                    self.appendLog(
                        kind: "内存骤增",
                        detail: String(
                            format: "2s内暴增 +%.0f MB (%.0f → %.0f MB) · 页:%@ · M%d/TV%d",
                            mem - baseline.mb, baseline.mb, mem, page, uiDiag.modals, uiDiag.transitions
                        )
                    )
                }

                if mem >= 320 && (mem - self.lastLoggedMemoryMB >= 40 || self.lastLoggedMemoryMB == 0) {
                    self.lastLoggedMemoryMB = mem
                    self.appendLog(
                        kind: "高内存",
                        detail: String(format: "物理内存 %.1f MB · 线程 %d · 页:%@ · 引擎:%@", mem, cpuInfo.threads, page, eng)
                    )
                } else if mem < 260 {
                    self.lastLoggedMemoryMB = 0
                }

                // 高 CPU 告警（>= 95%，5 秒冷却）
                if cpuInfo.cpu >= 95.0 && now - self.lastHighCPULogAt >= 5.0 {
                    self.lastHighCPULogAt = now
                    self.appendLog(
                        kind: "高CPU",
                        detail: String(
                            format: "CPU %.0f%% · FPS %d (5s峰值 %.0fms) · 内存 %.0fMB · 线程 %d · 页:%@",
                            cpuInfo.cpu, self.latestFPS, self.latestMaxFrameMs, mem, cpuInfo.threads, page
                        )
                    )
                }

                // 持续掉帧告警（FPS <= 45 且 5s 掉帧 >= 8，5 秒冷却）
                if self.latestFPS <= 45 && self.latestDroppedFrames5s >= 8 && now - self.lastLowFPSLogAt >= 5.0 {
                    self.lastLowFPSLogAt = now
                    self.appendLog(
                        kind: "持续掉帧",
                        detail: String(
                            format: "FPS %d (5s峰值 %.0fms / 掉帧%d) · CPU %.0f%% · 内存 %.0fMB · 页:%@",
                            self.latestFPS, self.latestMaxFrameMs, self.latestDroppedFrames5s, cpuInfo.cpu, mem, page
                        )
                    )
                }

                if thermal != self.lastThermalState {
                    self.lastThermalState = thermal
                    if thermal != .nominal {
                        self.appendLog(kind: "温控", detail: "发热等级 → \(Self.thermalLabel(thermal))（CPU \(Int(cpuInfo.cpu.rounded()))% · 页:\(page)）")
                    }
                }
            }
        }
    }

    private func startWatchdog() {
        guard !watchdogRunning else { return }
        watchdogRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let thresholdSec: Double = 0.085 // >85ms 记为主线程卡顿
            let pollInterval: TimeInterval = 0.12
            var lastHitchAt: CFAbsoluteTime = 0
            while true {
                guard let self else { return }
                let sem = DispatchSemaphore(value: 0)
                let pingStart = CFAbsoluteTimeGetCurrent()
                var stillRunning = true
                DispatchQueue.main.async {
                    stillRunning = self.watchdogRunning
                    sem.signal()
                }
                let result = sem.wait(timeout: .now() + thresholdSec)
                if result == .timedOut {
                    let recover = sem.wait(timeout: .now() + 8.0)
                    let now = CFAbsoluteTimeGetCurrent()
                    let stallMs = Int(((now - pingStart) * 1000.0).rounded())
                    let gapStr: String = lastHitchAt > 0 ? String(format: " (距上次 %.1fs)", now - lastHitchAt) : ""
                    if recover == .success && stallMs >= 85 && stallMs < 7500 {
                        lastHitchAt = now
                        let cpuInfo = Self.readCPUAndThreads()
                        let mem = Self.readPhysFootprintMB()
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.watchdogRunning else { return }
                            guard UIApplication.shared.applicationState == .active else { return }
                            let uiDiag = Self.inspectUIHierarchy()
                            let page = self.currentPageLabel
                            let eng = self.engineStateProvider?() ?? "—"
                            self.hitchCount += 1
                            self.lastHitchTimestamp = now
                            self.recentHitchAlert = true
                            self.appendLog(
                                kind: "主线程卡顿",
                                detail: String(
                                    format: "阻塞 %dms%@ · FPS %d · CPU %.0f%% · 内存 %.0fMB · 页:%@ · 引擎:%@ · M%d/TV%d",
                                    stallMs, gapStr, self.latestFPS, cpuInfo.cpu, mem, page, eng, uiDiag.modals, uiDiag.transitions
                                )
                            )
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                                self?.recentHitchAlert = false
                            }
                        }
                    }
                } else {
                    if !stillRunning { return }
                }
                Thread.sleep(forTimeInterval: pollInterval)
            }
        }
    }

    func addManualBookmark() {
        let uiDiag = Self.inspectUIHierarchy()
        let s = snapshot
        appendLog(
            kind: "用户标记",
            detail: String(
                format: "FPS %d (5s峰值 %.0fms / 掉帧%d) · CPU %.0f%% · 内存 %.1fMB · 页:%@ · 引擎:%@ · M%d/TV%d",
                s.fps, s.maxFrameMs, s.droppedFrames5s, s.cpuPercent, s.memoryMB, currentPageLabel, engineStateProvider?() ?? s.engineState, uiDiag.modals, uiDiag.transitions
            )
        )
        Haptics.medium()
    }

    func clearLogs() {
        logs.removeAll()
        hitchCount = 0
        unresponsiveTapCount = 0
        Haptics.light()
    }

    func exportLogReport() -> String {
        let bundle = Bundle.main
        let ver = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let bundleID = bundle.bundleIdentifier ?? "?"
        var sys = utsname()
        uname(&sys)
        let model = Mirror(reflecting: sys.machine).children.reduce("") { acc, el in
            guard let v = el.value as? Int8, v != 0 else { return acc }
            return acc + String(UnicodeScalar(UInt8(v)))
        }
        let uiDiag = Self.inspectUIHierarchy()
        let s = snapshot

        var lines: [String] = []
        lines.append("=== 漫迹16 DEBUG 性能与卡顿诊断日志 ===")
        lines.append("导出时间: \(Self.timeFormatter.string(from: Date()))")
        lines.append("版本: \(ver) (\(build)) [\(bundleID)]")
        lines.append("设备: \(model.isEmpty ? UIDevice.current.model : model) / iOS \(UIDevice.current.systemVersion)")
        lines.append("当前页面: \(currentPageLabel) | 定位引擎: \(engineStateProvider?() ?? s.engineState)")
        lines.append(String(
            format: "当前快照: FPS=%d | 5s最大帧=%.1fms | 5s掉帧(>33ms)=%d | CPU=%.1f%% | 内存=%.1fMB | 线程=%d | 温控=%@ | Modal=%d | TV=%d",
            s.fps, s.maxFrameMs, s.droppedFrames5s, s.cpuPercent, s.memoryMB, s.threadCount, s.thermalText, uiDiag.modals, uiDiag.transitions
        ))
        lines.append("累计主线程卡顿(>85ms): \(hitchCount) 次 | 疑似无响应点击: \(unresponsiveTapCount) 次")
        lines.append("轨迹渲染探针: \(traceProbe)")
        lines.append("--- 事件记录（最新在前，共 \(logs.count) 条）---")
        if logs.isEmpty {
            lines.append("(暂无卡顿或标记记录)")
        } else {
            for item in logs {
                lines.append("[\(Self.timeFormatter.string(from: item.timestamp))] [\(item.kind)] \(item.detail)")
            }
        }
        lines.append("")
        lines.append(PresentationScheduler.dumpUIHierarchyReport())
        return lines.joined(separator: "\n")
    }

    private func appendLog(kind: String, detail: String) {
        logs.insert(DebugPerfLogEntry(timestamp: Date(), kind: kind, detail: detail), at: 0)
        if logs.count > 400 {
            logs.removeLast(logs.count - 400)
        }
        DebugPerfLogUploader.shared.send(
            "[\(Self.timeFormatter.string(from: Date()))] [\(kind)] \(detail) · 页:\(currentPageLabel)"
        )
    }

    // MARK: - Low-Level Mach & UIKit Probes

    nonisolated static func readPhysFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576.0
    }

    private nonisolated static func readCPUAndThreads() -> (cpu: Double, threads: Int) {
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let kr = task_threads(mach_task_self_, &threadList, &threadCount)
        guard kr == KERN_SUCCESS, let list = threadList else { return (0, 0) }
        defer {
            let size = vm_size_t(MemoryLayout<thread_t>.stride * Int(threadCount))
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), size)
        }
        var totalCPU: Double = 0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info_data_t()
            var infoCount = mach_msg_type_number_t(THREAD_INFO_MAX)
            let ret = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                    thread_info(list[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                }
            }
            if ret == KERN_SUCCESS && (info.flags & TH_FLAGS_IDLE) == 0 {
                totalCPU += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100.0
            }
        }
        return (totalCPU, Int(threadCount))
    }

    private nonisolated static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常"
        case .fair: return "微热"
        case .serious: return "较热"
        case .critical: return "过热"
        @unknown default: return "未知"
        }
    }

    private static func inspectUIHierarchy() -> (modals: Int, transitions: Int, topVC: String) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first else {
            return (0, 0, "None")
        }
        var modals = 0
        var top: UIViewController? = window.rootViewController
        while let presented = top?.presentedViewController {
            modals += 1
            top = presented
        }
        let transitions = window.subviews.filter { String(describing: type(of: $0)).contains("UITransitionView") }.count
        let topName: String
        if let tab = top as? UITabBarController {
            topName = "Tab[\(tab.selectedIndex)]"
        } else if let top {
            let raw = String(describing: type(of: top))
            topName = raw.count > 26 ? String(raw.prefix(26)) : raw
        } else {
            topName = "Root"
        }
        return (modals, transitions, topName)
    }
}

extension View {
    func debugPerfTrackPage(_ name: String) -> some View {
        self
            .onAppear {
                DebugPerfMonitor.shared.enterPage(name)
                // 崩溃黑匣子原先只记 Tab 名，崩溃报告里永远只看到「统计」，
                // 定位不到具体是哪个子页 —— 一并把子页面喂给它（Release 包也生效）。
                CrashBlackbox.shared.setCurrentSubpage(name)
            }
            .onDisappear {
                DebugPerfMonitor.shared.leavePage(name)
                CrashBlackbox.shared.setCurrentSubpage(nil)
            }
    }
}

// MARK: - 可拖动、贴边吸附、可展开/收起的性能悬浮窗

struct DebugPerfHUDOverlay: View {
    @AppStorage("wt16.debug.perfHUD.enabled") private var hudEnabled: Bool = true
    @ObservedObject private var monitor = DebugPerfMonitor.shared

    @State private var isExpanded = false
    @State private var position: CGPoint = CGPoint(x: 94, y: 108)
    @State private var didInitializePosition = false
    @State private var dragStartPosition: CGPoint?
    @State private var copiedToast = false
    @State private var copiedFreezeToast = false

    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        GeometryReader { geo in
            if hudEnabled {
                Group {
                    if isExpanded {
                        expandedPanel
                    } else {
                        collapsedPill
                    }
                }
                .accessibilityIdentifier("waytrace.debug.perfHUD")
                .position(clampedPosition(position, in: geo.size))
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if dragStartPosition == nil {
                                dragStartPosition = position
                            }
                            let base = dragStartPosition ?? position
                            position = clampedPosition(
                                CGPoint(x: base.x + value.translation.width, y: base.y + value.translation.height),
                                in: geo.size
                            )
                        }
                        .onEnded { value in
                            let base = dragStartPosition ?? position
                            let raw = CGPoint(x: base.x + value.translation.width, y: base.y + value.translation.height)
                            dragStartPosition = nil
                            let snapped = snappedPosition(raw, in: geo.size)
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                position = snapped
                            }
                        }
                )
                .onAppear {
                    if !didInitializePosition {
                        didInitializePosition = true
                        position = CGPoint(x: geo.size.width - 96, y: max(92, geo.safeAreaInsets.top + 64))
                    }
                    monitor.start()
                }
                .onDisappear {
                    monitor.stop()
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: hudEnabled) { enabled in
            if enabled {
                monitor.start()
            } else {
                monitor.stop()
            }
        }
    }

    private var s: DebugPerfSnapshot { monitor.snapshot }

    private var fpsColor: Color {
        if monitor.recentHitchAlert || s.fps < 35 { return .red }
        if s.fps < 52 || s.maxFrameMs > 34 { return .orange }
        return .green
    }

    private var collapsedPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(fpsColor)
                .frame(width: 7, height: 7)
            Text("\(s.fps)fps")
                .foregroundColor(fpsColor)
            Text("·")
                .foregroundColor(.white.opacity(0.45))
            Text("\(Int(s.cpuPercent.rounded()))%")
                .foregroundColor(s.cpuPercent >= 80 ? .orange : .white)
            Text("·")
                .foregroundColor(.white.opacity(0.45))
            Text("\(Int(s.memoryMB.rounded()))M")
                .foregroundColor(s.memoryMB >= 320 ? .orange : .white)
        }
        .font(.system(size: 11, weight: .bold, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.76), in: Capsule())
        .overlay(
            Capsule()
                .stroke(monitor.recentHitchAlert ? Color.red.opacity(0.9) : Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
        .onTapGesture {
            Haptics.light()
            withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                isExpanded = true
            }
        }
    }

    private var expandedPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle()
                    .fill(fpsColor)
                    .frame(width: 7, height: 7)
                Text("DEBUG 性能监控")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button {
                    Haptics.light()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                        isExpanded = false
                    }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.75))
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.light()
                    isExpanded = false
                    hudEnabled = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
            }

            // 当前页面与引擎状态行
            HStack(spacing: 6) {
                Text("页: \(s.currentPage)")
                    .foregroundColor(.cyan)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(s.engineState)
                    .foregroundColor(.white.opacity(0.82))
                    .lineLimit(1)
            }
            .font(.system(size: 10, weight: .semibold, design: .monospaced))

            // 指标网格
            HStack(spacing: 0) {
                metricCell(label: "FPS", value: "\(s.fps)", color: fpsColor)
                metricCell(label: "5s峰值", value: String(format: "%.0fms", s.maxFrameMs), color: s.maxFrameMs > 34 ? .orange : .white)
                metricCell(label: "CPU", value: String(format: "%.0f%%", s.cpuPercent), color: s.cpuPercent >= 80 ? .orange : .cyan)
                metricCell(label: "内存", value: String(format: "%.0fM", s.memoryMB), color: s.memoryMB >= 320 ? .orange : .mint)
            }

            HStack(spacing: 5) {
                Text("卡顿 \(monitor.hitchCount)")
                    .foregroundColor(monitor.hitchCount > 0 ? .orange : .white.opacity(0.75))
                Text("·")
                    .foregroundColor(.white.opacity(0.35))
                Text("无响应 \(monitor.unresponsiveTapCount)")
                    .foregroundColor(monitor.unresponsiveTapCount > 0 ? .red : .white.opacity(0.75))
                Text("·")
                    .foregroundColor(.white.opacity(0.35))
                Text("\(s.thermalText)")
                    .foregroundColor(s.thermalText == "正常" ? .white.opacity(0.75) : .orange)
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .lineLimit(1)

            // 最近 3 条日志预览
            if !monitor.logs.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(monitor.logs.prefix(3)) { entry in
                        Text("[\(Self.shortTimeFormatter.string(from: entry.timestamp)) \(entry.kind)] \(entry.detail)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(logColor(for: entry.kind))
                            .lineLimit(2)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            // 快捷操作栏
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    hudActionButton(title: "📌 标记", tint: .orange) {
                        monitor.addManualBookmark()
                    }
                    hudActionButton(title: copiedToast ? "已复制 ✓" : "复制日志", tint: copiedToast ? .green : .blue) {
                        UIPasteboard.general.string = monitor.exportLogReport()
                        Haptics.success()
                        copiedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedToast = false
                        }
                    }
                    hudActionButton(title: "清空", tint: .gray) {
                        monitor.clearLogs()
                    }
                }
                hudActionButton(title: copiedFreezeToast ? "已复制卡死现场快照 ✓" : "🧊 抓取卡死现场快照（Window / Modal 链）", tint: copiedFreezeToast ? .green : .purple) {
                    UIPasteboard.general.string = PresentationScheduler.dumpUIHierarchyReport()
                    Haptics.success()
                    copiedFreezeToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        copiedFreezeToast = false
                    }
                }
            }
        }
        .padding(10)
        .frame(width: 262)
        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(monitor.recentHitchAlert ? Color.red.opacity(0.85) : Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.36), radius: 10, y: 4)
    }

    private func logColor(for kind: String) -> Color {
        switch kind {
        case "主线程卡顿", "内存骤增", "退页内存", "高CPU", "持续掉帧":
            return .orange
        case "疑似无响应点击", "过渡层拦截点击":
            return .red
        default:
            return .white.opacity(0.85)
        }
    }

    private func metricCell(label: String, value: String, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity)
    }

    private func hudActionButton(title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(tint.opacity(0.82), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func clampedPosition(_ pt: CGPoint, in size: CGSize) -> CGPoint {
        let halfW: CGFloat = isExpanded ? 135 : 84
        let halfH: CGFloat = isExpanded ? 96 : 20
        let x = min(max(halfW + 6, pt.x), max(halfW + 6, size.width - halfW - 6))
        let y = min(max(halfH + 46, pt.y), max(halfH + 46, size.height - halfH - 36))
        return CGPoint(x: x, y: y)
    }

    private func snappedPosition(_ pt: CGPoint, in size: CGSize) -> CGPoint {
        let clamped = clampedPosition(pt, in: size)
        guard !isExpanded else { return clamped }
        let halfW: CGFloat = 84
        let snapX: CGFloat = clamped.x < size.width / 2 ? (halfW + 8) : (size.width - halfW - 8)
        return CGPoint(x: snapX, y: clamped.y)
    }
}
#endif
