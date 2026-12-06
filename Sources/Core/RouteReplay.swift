import Foundation

/// Plays a day's route back in the exact order it was travelled, skipping stationary pauses
/// so the clock glides smoothly over moving stretches. (iOS 16 ObservableObject version)
@MainActor
final class RouteReplay: ObservableObject {
    static let speedChoices: [Double] = [1.0, 2.0, 4.0, 0.5]

    @Published private(set) var progress: Double = 0.0
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isActive: Bool = false
    @Published private(set) var hasRoute: Bool = false
    @Published private(set) var speed: Double = 1.0

    private var spans: [DateInterval] = []
    private var moving: TimeInterval = 0
    private var task: Task<Void, Never>?

    /// Current replay timestamp while active.
    var clock: Date? { isActive ? date(at: progress) : nil }

    /// Adaptive base replay duration at 1x: 7–24 seconds depending on how many moving stretches exist.
    var duration: TimeInterval { min(24, max(7, 6 + Double(spans.count) * 0.3)) }

    var speedLabel: String {
        speed == 0.5 ? "0.5x" : "\(Int(speed))x"
    }

    func load(_ chunks: [TrackChunk]) {
        spans = Self.spans(chunks.map { DateInterval(start: $0.startDate, end: max($0.endDate, $0.startDate)) })
        moving = spans.reduce(0) { $0 + $1.duration }
        hasRoute = moving > 0
        if !hasRoute { stop() }
    }

    func toggle() {
        guard hasRoute else { return }
        if isPlaying {
            pause()
            return
        }
        if progress >= 1 { progress = 0 }
        isActive = true
        startLoop()
    }

    func cycleSpeed() {
        if let idx = Self.speedChoices.firstIndex(of: speed) {
            speed = Self.speedChoices[(idx + 1) % Self.speedChoices.count]
        } else {
            speed = 1.0
        }
        if isPlaying {
            startLoop()
        }
    }

    private func startLoop() {
        task?.cancel()
        isPlaying = true
        let from = progress
        let started = Date()
        let length = max(0.5, duration / max(0.25, speed))
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                guard let self, !Task.isCancelled else { return }
                let reached = min(1, from + Date().timeIntervalSince(started) / length)
                self.progress = reached
                if reached >= 1 {
                    self.isPlaying = false
                    return
                }
            }
        }
    }

    func pause() {
        task?.cancel()
        task = nil
        isPlaying = false
    }

    func seek(to value: Double) {
        pause()
        isActive = true
        progress = min(1, max(0, value))
    }

    func stop() {
        pause()
        isActive = false
        progress = 0
    }

    func date(at progress: Double) -> Date {
        var left = min(1, max(0, progress)) * moving
        for span in spans {
            if left <= span.duration { return span.start.addingTimeInterval(left) }
            left -= span.duration
        }
        return spans.last?.end ?? Date()
    }

    nonisolated static func spans(_ intervals: [DateInterval]) -> [DateInterval] {
        var joined: [DateInterval] = []
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if let last = joined.last, interval.start <= last.end {
                joined[joined.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                joined.append(interval)
            }
        }
        return joined
    }
}
