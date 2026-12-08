// Adapted from Stats Kit/plugins/Repeater.swift (MIT) — Copyright (c) 2022 Serhiy Mytrovtsiy.
// Queue label uses com.macdefier (not eu.exelban).

import Foundation

public final class Repeater {
    private enum State {
        case paused
        case running
    }

    /// Shared lightweight timer wheel queue and phase anchor so samplers with matching or
    /// harmonic intervals coalesce onto the same CPU wakeups instead of waking 12 queues randomly.
    private static let sharedTimerQueue = DispatchQueue(
        label: "com.macdefier.MonitorKit.TimerWheel",
        qos: .utility
    )
    private static let phaseAnchorNanos: UInt64 = DispatchTime.now().uptimeNanoseconds

    private var callback: () -> Void
    private var state: State = .paused
    private var timer: DispatchSourceTimer
    /// start/pause 并发时保护 state，防 dispatch_resume/suspend 失衡 abort
    private let stateLock = NSLock()

    public init(seconds: Int, queueLabel: String = "com.macdefier.MonitorKit.Repeater", callback: @escaping () -> Void) {
        self.callback = callback
        self.timer = DispatchSource.makeTimerSource(queue: Self.sharedTimerQueue)
        setupTimer(seconds)
    }

    deinit {
        timer.setEventHandler {}
        timer.cancel()
        stateLock.lock()
        let wasPaused = state == .paused
        stateLock.unlock()
        if wasPaused {
            timer.resume()
        }
    }

    private func alignedDeadline(for seconds: Int) -> DispatchTime {
        let now = DispatchTime.now().uptimeNanoseconds
        let periodNanos = UInt64(max(1, seconds)) * 1_000_000_000
        let elapsed = now >= Self.phaseAnchorNanos ? (now - Self.phaseAnchorNanos) : 0
        let remainder = elapsed % periodNanos
        var delay = periodNanos - remainder
        // Avoid an immediate double-fire right after start()'s initial requestRead().
        let minDelay = min(periodNanos, 350_000_000)
        if delay < minDelay {
            delay += periodNanos
        }
        return DispatchTime(uptimeNanoseconds: now &+ delay)
    }

    private func setupTimer(_ interval: Int) {
        let seconds = max(1, interval)
        let leeway: DispatchTimeInterval = seconds >= 5 ? .milliseconds(500) : .milliseconds(200)
        timer.schedule(
            deadline: alignedDeadline(for: seconds),
            repeating: .seconds(seconds),
            leeway: leeway
        )
        timer.setEventHandler { [weak self] in
            self?.callback()
        }
    }

    /// Reschedules the existing DispatchSourceTimer in place without allocating a new timer or queue.
    public func reschedule(seconds: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let clamped = max(1, seconds)
        let leeway: DispatchTimeInterval = clamped >= 5 ? .milliseconds(500) : .milliseconds(200)
        timer.schedule(
            deadline: alignedDeadline(for: clamped),
            repeating: .seconds(clamped),
            leeway: leeway
        )
    }

    public func start() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard state == .paused else { return }
        state = .running
        timer.resume()
    }

    public func pause() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard state == .running else { return }
        state = .paused
        timer.suspend()
    }
}
