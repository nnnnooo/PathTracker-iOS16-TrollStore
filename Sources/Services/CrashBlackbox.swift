import Foundation
import UIKit
import Darwin

// MARK: - Signal-Safe Static Storage (Swift 5 C-Callback Compatible)

private let blackboxMaxLogBytes: UInt64 = 200 * 1024 // ~200 KB rolling cap
private var blackboxCrashPathCString: UnsafeMutablePointer<CChar>?
private var blackboxVersionCString: UnsafeMutablePointer<CChar>?
private var blackboxPreviousExceptionHandler: (@convention(c) (NSException) -> Void)?
private let blackboxStateBufferSize = 256
private let blackboxPageBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: blackboxStateBufferSize)
private let blackboxModalBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: blackboxStateBufferSize)
private var blackboxWindowCount: Int32 = 0
private var blackboxDidInitBuffers = false

private func blackboxInitStaticBuffersIfNeeded() {
    guard !blackboxDidInitBuffers else { return }
    blackboxDidInitBuffers = true
    blackboxPageBuffer.initialize(repeating: 0, count: blackboxStateBufferSize)
    blackboxModalBuffer.initialize(repeating: 0, count: blackboxStateBufferSize)
    "未知".withCString { src in
        strncpy(blackboxPageBuffer, src, blackboxStateBufferSize - 1)
    }
    "无弹窗".withCString { src in
        strncpy(blackboxModalBuffer, src, blackboxStateBufferSize - 1)
    }
}

private func blackboxCopyCString(_ text: String, into buffer: UnsafeMutablePointer<CChar>) {
    text.withCString { src in
        strncpy(buffer, src, blackboxStateBufferSize - 1)
        buffer[blackboxStateBufferSize - 1] = 0
    }
}

/// Async-signal-safe write helper for raw C strings.
private func blackboxWriteCString(_ fd: Int32, _ ptr: UnsafePointer<CChar>?) {
    guard let ptr else { return }
    let len = strlen(ptr)
    if len > 0 {
        _ = Darwin.write(fd, ptr, len)
    }
}

/// Async-signal-safe write helper for static ASCII literals.
private func blackboxWriteLiteral(_ fd: Int32, _ literal: StaticString) {
    literal.withUTF8Buffer { buf in
        if let base = buf.baseAddress, buf.count > 0 {
            _ = Darwin.write(fd, base, buf.count)
        }
    }
}

/// Async-signal-safe unsigned integer formatting (decimal).
private func blackboxWriteInt(_ fd: Int32, _ value: Int64) {
    var buf = [CChar](repeating: 0, count: 32)
    var v = value
    var idx = 31
    let negative = v < 0
    if negative { v = -v }
    if v == 0 {
        idx -= 1
        buf[idx] = 48 // '0'
    } else {
        while v > 0 && idx > 1 {
            idx -= 1
            buf[idx] = CChar(48 + (v % 10))
            v /= 10
        }
    }
    if negative && idx > 0 {
        idx -= 1
        buf[idx] = 45 // '-'
    }
    let count = 31 - idx
    buf.withUnsafeBufferPointer { ptr in
        if let base = ptr.baseAddress {
            _ = Darwin.write(fd, base.advanced(by: idx), count)
        }
    }
}

private func blackboxSignalName(_ sig: Int32) -> StaticString {
    switch sig {
    case SIGABRT: return "SIGABRT"
    case SIGSEGV: return "SIGSEGV"
    case SIGBUS:  return "SIGBUS"
    case SIGILL:  return "SIGILL"
    case SIGTRAP: return "SIGTRAP"
    default:      return "SIGNAL"
    }
}

/// Async-signal-safe POSIX signal handler (uses only open/write/backtrace/backtrace_symbols_fd/fsync/close/raise).
private let blackboxSignalHandler: @convention(c) (Int32) -> Void = { sig in
    if let path = blackboxCrashPathCString {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            var tv = timeval()
            gettimeofday(&tv, nil)

            blackboxWriteLiteral(fd, "\n=== CRASH [SIGNAL] ===\n")
            blackboxWriteLiteral(fd, "unix_ts: ")
            blackboxWriteInt(fd, Int64(tv.tv_sec))
            blackboxWriteLiteral(fd, "\nsignal: ")
            blackboxWriteLiteral(fd, blackboxSignalName(sig))
            blackboxWriteLiteral(fd, " (")
            blackboxWriteInt(fd, Int64(sig))
            blackboxWriteLiteral(fd, ")\nversion: ")
            blackboxWriteCString(fd, blackboxVersionCString)
            blackboxWriteLiteral(fd, "\npage: ")
            blackboxWriteCString(fd, blackboxPageBuffer)
            blackboxWriteLiteral(fd, "\nmodal: ")
            blackboxWriteCString(fd, blackboxModalBuffer)
            blackboxWriteLiteral(fd, "\nwindows: ")
            blackboxWriteInt(fd, Int64(blackboxWindowCount))
            blackboxWriteLiteral(fd, "\n--- backtrace ---\n")

            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
            let frameCount = frames.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return backtrace(base, Int32(buf.count))
            }
            if frameCount > 0 {
                frames.withUnsafeMutableBufferPointer { buf in
                    if let base = buf.baseAddress {
                        backtrace_symbols_fd(base, frameCount, fd)
                    }
                }
            }
            blackboxWriteLiteral(fd, "=== END CRASH ===\n")
            _ = Darwin.fsync(fd)
            _ = Darwin.close(fd)
        }
    }
    // SA_RESETHAND already restored default handler; re-raise so iOS records native crash report as well.
    Darwin.raise(sig)
}

/// NSException handler (chains previous handler after flushing full stack to blackbox_crash.log).
private let blackboxExceptionHandler: @convention(c) (NSException) -> Void = { exception in
    if let path = blackboxCrashPathCString {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            let now = ISO8601DateFormatter().string(from: Date())
            let version = blackboxVersionCString.map { String(cString: $0) } ?? "?"
            let page = String(cString: blackboxPageBuffer)
            let modal = String(cString: blackboxModalBuffer)
            let stack = exception.callStackSymbols.prefix(40).joined(separator: "\n")
            let entry = """

            === CRASH [NSException] ===
            time: \(now)
            name: \(exception.name.rawValue)
            reason: \(exception.reason ?? "(none)")
            version: \(version)
            page: \(page)
            modal: \(modal)
            windows: \(blackboxWindowCount)
            --- callStackSymbols ---
            \(stack)
            === END CRASH ===

            """
            entry.withCString { cstr in
                _ = Darwin.write(fd, cstr, strlen(cstr))
            }
            _ = Darwin.fsync(fd)
            _ = Darwin.close(fd)
        }
    }
    blackboxPreviousExceptionHandler?(exception)
}

// MARK: - Crash & Hang Blackbox Manager

/// 应用内「崩溃与卡顿黑匣子」：
/// 1. 捕获未处理 NSException 与 POSIX 致命信号（SIGABRT / SIGSEGV / SIGBUS / SIGILL / SIGTRAP），异步信号安全落盘；
/// 2. 前台低开销主线程卡死 Watchdog（>2.5s 无响应自动记录页面、弹窗栈、UIWindow 数量与堆栈摘要，后台自动暂停防误报）；
/// 3. 自动滚动裁剪日志（约 200KB 上限），提供上次崩溃提醒横幅与一键并入诊断日志。
final class CrashBlackbox: ObservableObject {
    static let shared = CrashBlackbox()

    @Published private(set) var hasUnacknowledgedCrash: Bool = false
    @Published private(set) var latestCrashHeadline: String?
    @Published private(set) var latestCrashTimestamp: Date?
    @Published private(set) var hangRecordCount: Int = 0

    let crashLogURL: URL
    let hangLogURL: URL

    private let lastAckCrashSigKey = "wt16.blackbox.lastAckCrashSig"
    private let watchdogQueue = DispatchQueue(label: "com.waytrace.ios16.blackbox.watchdog", qos: .utility)
    private let stateLock = NSLock()

    private var isInstalled = false
    private var watchdogTimer: DispatchSourceTimer?
    private var isForegroundActive = false
    private var lastMainHeartbeatUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var heartbeatInFlight = false
    private var lastHangLoggedUptime: TimeInterval = 0

    // Lock-protected UI snapshot updated by main-thread heartbeat
    private var currentPageName: String = "今天"
    private var cachedModalSummary: String = "无弹窗"
    private var cachedWindowCount: Int = 1

    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.crashLogURL = caches.appendingPathComponent("blackbox_crash.log")
        self.hangLogURL = caches.appendingPathComponent("blackbox_hang.log")
        blackboxInitStaticBuffersIfNeeded()
    }

    // MARK: - Lifecycle & Registration

    /// 在 App 启动最早阶段调用（`didFinishLaunchingWithOptions`）。
    func install() {
        stateLock.lock()
        guard !isInstalled else {
            stateLock.unlock()
            return
        }
        isInstalled = true
        stateLock.unlock()

        // 1. 裁剪超长旧日志（200KB 上限）
        trimLogIfNeeded(at: crashLogURL)
        trimLogIfNeeded(at: hangLogURL)

        // 2. 准备信号安全静态缓冲区
        let pathStr = crashLogURL.path
        if let old = blackboxCrashPathCString { free(old) }
        blackboxCrashPathCString = strdup(pathStr)

        let bundle = Bundle.main
        let ver = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let verText = "\(ver) (\(build))"
        if let old = blackboxVersionCString { free(old) }
        blackboxVersionCString = strdup(verText)

        // 3. 检测上次运行是否遗留了未确认崩溃记录
        inspectPreviousCrashLog()
        refreshHangCount()

        // 4. 安装 NSException 处理器
        blackboxPreviousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(blackboxExceptionHandler)

        // 5. 安装 POSIX 致命信号处理器（SA_RESETHAND 防止递归死循环）
        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP]
        for sig in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = blackboxSignalHandler
            action.sa_flags = SA_RESETHAND
            sigemptyset(&action.sa_mask)
            sigaction(sig, &action, nil)
        }
    }

    /// 跟随 `scenePhase` 启停前台主线程卡死监控（进入后台/非活跃立即暂停，彻底避免系统挂起误报）。
    func setAppForegroundActive(_ active: Bool) {
        watchdogQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let changed = (self.isForegroundActive != active)
            self.isForegroundActive = active
            self.lastMainHeartbeatUptime = ProcessInfo.processInfo.systemUptime
            self.heartbeatInFlight = false
            self.stateLock.unlock()

            guard changed else { return }
            if active {
                self.startWatchdogLockedOnQueue()
            } else {
                self.stopWatchdogOnQueue()
            }
        }
    }

    /// 更新当前所在页面 / Tab 名称（供崩溃与卡顿现场记录使用）。
    func setCurrentPage(_ page: String) {
        stateLock.lock()
        currentPageName = page
        blackboxCopyCString(page, into: blackboxPageBuffer)
        stateLock.unlock()
    }

    // MARK: - Main-Thread Hang Watchdog (> 2.5s)

    private func startWatchdogLockedOnQueue() {
        if watchdogTimer != nil { return }
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.watchdogTick()
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func stopWatchdogOnQueue() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func watchdogTick() {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let active = isForegroundActive
        let lastBeat = lastMainHeartbeatUptime
        let inFlight = heartbeatInFlight
        let lastLogged = lastHangLoggedUptime
        stateLock.unlock()

        guard active else { return }

        // 若上次心跳尚未返回，且主线程持续无响应 >= 2.5 秒，则判定为主线程卡顿/假死
        let elapsed = now - lastBeat
        if inFlight && elapsed >= 2.5 && (now - lastLogged) >= 15.0 {
            stateLock.lock()
            lastHangLoggedUptime = now
            let page = currentPageName
            let modal = cachedModalSummary
            let winCount = cachedWindowCount
            stateLock.unlock()

            recordHangEvent(duration: elapsed, page: page, modalSummary: modal, windowCount: winCount)
        }

        // 派发下一次轻量主线程心跳（仅在无未完成心跳时派发，避免队列堆积）
        if !inFlight {
            stateLock.lock()
            heartbeatInFlight = true
            stateLock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let (winCount, modalText) = Self.captureMainThreadUIState()
                let beatTime = ProcessInfo.processInfo.systemUptime

                self.stateLock.lock()
                self.lastMainHeartbeatUptime = beatTime
                self.heartbeatInFlight = false
                self.cachedWindowCount = winCount
                self.cachedModalSummary = modalText
                blackboxWindowCount = Int32(winCount)
                blackboxCopyCString(modalText, into: blackboxModalBuffer)
                self.stateLock.unlock()
            }
        }
    }

    /// 轻量级主线程 UI 状态快照（在 Debug 与 Release 包中均可用）。
    @MainActor
    private static func captureMainThreadUIState() -> (windowCount: Int, modalSummary: String) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindows = scenes.flatMap(\.windows).filter { !$0.isHidden && $0.alpha > 0.01 }
        let keyWin = activeWindows.first(where: \.isKeyWindow) ?? activeWindows.first

        var modalChain: [String] = []
        var vc = keyWin?.rootViewController?.presentedViewController
        var depth = 0
        while let current = vc, depth < 6 {
            depth += 1
            let name = String(describing: type(of: current))
            var flags: [String] = []
            if current.isBeingDismissed { flags.append("dismissing") }
            if current.isBeingPresented { flags.append("presenting") }
            if current.transitionCoordinator != nil { flags.append("transitioning") }
            if flags.isEmpty {
                modalChain.append(name)
            } else {
                modalChain.append("\(name)[\(flags.joined(separator: ","))]")
            }
            vc = current.presentedViewController
        }

        let summary = modalChain.isEmpty ? "无弹窗" : modalChain.joined(separator: " -> ")
        return (activeWindows.count, summary)
    }

    private func recordHangEvent(duration: TimeInterval, page: String, modalSummary: String, windowCount: Int) {
        let timestamp = Self.displayFormatter.string(from: Date())
        let version = blackboxVersionCString.map { String(cString: $0) } ?? "?"

        // 捕获当前线程栈摘要（纯 Swift/Darwin，无私有 API）
        let watchdogStack = Thread.callStackSymbols.prefix(12).joined(separator: "\n")
        let entry = """

        === MAIN THREAD HANG ===
        time: \(timestamp)
        duration: \(String(format: "%.2fs", duration))
        version: \(version)
        page: \(page)
        modal: \(modalSummary)
        windows: \(windowCount)
        note: 主线程超过 2.5s 未响应心跳（UI 状态取自卡顿前最近一次主线程快照）
        --- watchdog stack ---
        \(watchdogStack)
        === END HANG ===

        """
        appendLog(entry, to: hangLogURL)
        refreshHangCount()
    }

    // MARK: - Log Storage & Rolling Cap

    private func appendLog(_ text: String, to url: URL) {
        guard let data = text.data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data, attributes: nil)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
        trimLogIfNeeded(at: url)
    }

    private func trimLogIfNeeded(at url: URL) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size > blackboxMaxLogBytes else { return }
        guard let data = try? Data(contentsOf: url) else { return }
        // 保留尾部最新约 150KB
        let keepBytes = Int(blackboxMaxLogBytes * 3 / 4)
        let tail = data.suffix(keepBytes)
        try? tail.write(to: url, options: .atomic)
    }

    // MARK: - Previous Crash Detection & User Actions

    private func currentCrashSignature() -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: crashLogURL.path),
              let attrs = try? fm.attributesOfItem(atPath: crashLogURL.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size > 0 else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(Int64(mtime))"
    }

    private func inspectPreviousCrashLog() {
        guard let sig = currentCrashSignature() else {
            DispatchQueue.main.async {
                self.hasUnacknowledgedCrash = false
                self.latestCrashHeadline = nil
                self.latestCrashTimestamp = nil
            }
            return
        }
        let lastAck = UserDefaults.standard.string(forKey: lastAckCrashSigKey)
        let isNew = (lastAck != sig)
        let modDate = (try? FileManager.default.attributesOfItem(atPath: crashLogURL.path))?[.modificationDate] as? Date
        let headline = extractLatestCrashHeadline()

        DispatchQueue.main.async {
            self.hasUnacknowledgedCrash = isNew
            self.latestCrashHeadline = headline
            self.latestCrashTimestamp = modDate
        }
    }

    private func extractLatestCrashHeadline() -> String? {
        guard let content = try? String(contentsOf: crashLogURL, encoding: .utf8),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let blocks = content.components(separatedBy: "=== CRASH ").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let last = blocks.last else { return nil }
        let lines = last.components(separatedBy: .newlines)
        let kind = lines.first?.replacingOccurrences(of: "===", with: "").trimmingCharacters(in: .whitespaces) ?? "异常退出"
        let signalLine = lines.first { $0.hasPrefix("signal:") || $0.hasPrefix("name:") }
        let pageLine = lines.first { $0.hasPrefix("page:") }
        var parts: [String] = [kind]
        if let signalLine { parts.append(signalLine) }
        if let pageLine { parts.append(pageLine) }
        return parts.joined(separator: " · ")
    }

    private func refreshHangCount() {
        let count: Int
        if let content = try? String(contentsOf: hangLogURL, encoding: .utf8) {
            count = content.components(separatedBy: "=== MAIN THREAD HANG ===").count - 1
        } else {
            count = 0
        }
        DispatchQueue.main.async {
            self.hangRecordCount = max(0, count)
        }
    }

    /// 用户点击「知道了」后标记本次崩溃提醒已确认（不删除原始日志，仍可随时在诊断日志中复制）。
    func acknowledgeCrash() {
        if let sig = currentCrashSignature() {
            UserDefaults.standard.set(sig, forKey: lastAckCrashSigKey)
        }
        DispatchQueue.main.async {
            self.hasUnacknowledgedCrash = false
        }
    }

    /// 清空黑匣子全部崩溃与卡顿日志。
    func clearAllLogs() {
        let fm = FileManager.default
        try? fm.removeItem(at: crashLogURL)
        try? fm.removeItem(at: hangLogURL)
        UserDefaults.standard.removeObject(forKey: lastAckCrashSigKey)
        DispatchQueue.main.async {
            self.hasUnacknowledgedCrash = false
            self.latestCrashHeadline = nil
            self.latestCrashTimestamp = nil
            self.hangRecordCount = 0
        }
    }

    // MARK: - Diagnostics Export

    /// 返回最近一次崩溃的完整现场文本（用于横幅一键复制）。
    func latestCrashReport() -> String? {
        guard let content = try? String(contentsOf: crashLogURL, encoding: .utf8) else { return nil }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let blocks = trimmed.components(separatedBy: "=== CRASH ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let last = blocks.last else { return trimmed }
        return "=== CRASH " + last
    }

    /// 生成可追加到 `LocationDiagnosticsView.copyDiagnosticLogs()` 的黑匣子摘要段。
    func diagnosticSummarySection() -> String {
        let crashText = latestCrashReport()
        let hangText: String? = {
            guard let content = try? String(contentsOf: hangLogURL, encoding: .utf8) else { return nil }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let blocks = trimmed.components(separatedBy: "=== MAIN THREAD HANG ===")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !blocks.isEmpty else { return nil }
            let recent = blocks.suffix(3).map { "=== MAIN THREAD HANG ===\n" + $0 }
            return recent.joined(separator: "\n")
        }()

        var lines: [String] = []
        lines.append("--- 崩溃与卡顿黑匣子 ---")
        if crashText == nil && hangText == nil {
            lines.append("黑匣子无异常记录")
            return lines.joined(separator: "\n")
        }

        if let crashText {
            lines.append("[最近一次崩溃现场]")
            lines.append(String(crashText.prefix(4000)))
        } else {
            lines.append("[崩溃记录] 无")
        }

        if let hangText {
            lines.append("[最近主线程卡顿记录（最多 3 条）]")
            lines.append(String(hangText.prefix(4000)))
        } else {
            lines.append("[主线程卡顿记录] 无")
        }
        return lines.joined(separator: "\n")
    }
}
