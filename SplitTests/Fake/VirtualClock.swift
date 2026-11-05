//
//  VirtualClock.swift
//  SplitTests
//

import Foundation
@testable import Split

/// Clock for tests.
/// - Timers and scheduled work only fire when the test calls `advance(by:)`, on the
///   calling thread and in deadline order. The exception is a timer with a zero
///   deadline, which fires on trigger like the real timer does.
/// - Backoffs don't wait: no test needs to drive them, and a blocked thread could
///   never be released by a test that is waiting for its result. They don't move the
///   clock, and are recorded in `backoffs`.
final class VirtualClock: SdkClock, @unchecked Sendable {

    // Keeps retry loops from spinning while a mock keeps returning errors
    private static let backoffYieldInSecs = 0.001

    fileprivate let condition = NSCondition()
    fileprivate private(set) var nowInSecs = 0.0
    private var timers = [VirtualPeriodicTimer]()
    private var recordedBackoffs = [Double]()
    private var fastForwardTimer: DispatchSourceTimer?

    deinit {
        fastForwardTimer?.cancel()
    }

    var backoffs: [Double] {
        condition.lock()
        defer { condition.unlock() }
        return recordedBackoffs
    }

    func makePeriodicTimer(deadline deadlineInSecs: Int, interval intervalInSecs: Int) -> PeriodicTimer {
        return addTimer(deadline: Double(deadlineInSecs), interval: intervalInSecs)
    }

    func backoffSleep(seconds: Double) {
        record(backoff: seconds)
        Thread.sleep(forTimeInterval: Self.backoffYieldInSecs)
    }

    func scheduleBackoff(after seconds: Double, work: DispatchWorkItem) {
        record(backoff: seconds)
        DispatchQueue.general.asyncAfter(deadline: .now() + Self.backoffYieldInSecs, execute: work)
    }

    func schedule(after seconds: Double, work: @escaping @Sendable () -> Void) {
        let timer = addTimer(deadline: seconds, interval: 0)
        timer.handler(work)
        timer.trigger()
    }

    /// Time passes by itself, faster than real time. For tests that wait for
    /// the effects of timers, and don't need to control when they fire.
    /// The default speed is low enough for a ready timeout of 60 seconds not
    /// to fire during a normal SDK start, which takes less than 3 seconds.
    func startFastForward(speed: Double = 20) {
        let tickInSecs = 0.01
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "virtual-clock-fast-forward"))
        timer.schedule(deadline: .now(), repeating: tickInSecs)
        timer.setEventHandler { [weak self] in
            self?.advance(by: speed * tickInSecs)
        }
        fastForwardTimer = timer
        timer.resume()
    }

    func advance(by seconds: Int) {
        advance(by: Double(seconds))
    }

    func advance(by seconds: Double) {
        condition.lock()
        let target = nowInSecs + seconds
        while let timer = nextTimer(dueAt: target) {
            nowInSecs = max(nowInSecs, timer.nextFireInSecs ?? nowInSecs)
            let handler = timer.fired()
            // Handlers can call back into the clock
            condition.unlock()
            handler?()
            condition.lock()
        }
        nowInSecs = target
        condition.unlock()
    }

    /// Timers armed after time has advanced miss those ticks, so tests have to
    /// wait for the SDK to arm its timers before advancing. An interval listed
    /// twice needs two armed timers with that interval.
    func waitForArmedTimers(intervals: [Int], timeout: TimeInterval) -> Bool {
        let limit = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while !areArmed(intervals: intervals) {
            if !condition.wait(until: limit) {
                return areArmed(intervals: intervals)
            }
        }
        return true
    }

    /// Work is scheduled asynchronously by the SDK, so tests have to wait for it before advancing
    func waitForScheduledWork(after seconds: Double, timeout: TimeInterval) -> Bool {
        let limit = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while !isScheduled(after: seconds) {
            if !condition.wait(until: limit) {
                return isScheduled(after: seconds)
            }
        }
        return true
    }

    private func isScheduled(after seconds: Double) -> Bool {
        return timers.contains { $0.intervalInSecs == 0 && $0.deadlineInSecs == seconds && $0.nextFireInSecs != nil }
    }

    private func addTimer(deadline: Double, interval: Int) -> VirtualPeriodicTimer {
        let timer = VirtualPeriodicTimer(clock: self, deadline: deadline, interval: interval)
        condition.lock()
        timers.append(timer)
        condition.unlock()
        return timer
    }

    private func record(backoff seconds: Double) {
        condition.lock()
        recordedBackoffs.append(seconds)
        condition.unlock()
    }

    private func nextTimer(dueAt target: Double) -> VirtualPeriodicTimer? {
        return timers
            .filter { ($0.nextFireInSecs ?? Double.infinity) <= target }
            .min { ($0.nextFireInSecs ?? Double.infinity) < ($1.nextFireInSecs ?? Double.infinity) }
    }

    private func areArmed(intervals: [Int]) -> Bool {
        return Set(intervals).allSatisfy { interval in
            let needed = intervals.filter { $0 == interval }.count
            let armed = timers.filter { $0.intervalInSecs == interval && $0.nextFireInSecs != nil }.count
            return armed >= needed
        }
    }
}

private final class VirtualPeriodicTimer: PeriodicTimer, @unchecked Sendable {

    let intervalInSecs: Int
    let deadlineInSecs: Double
    private let clock: VirtualClock
    private var timerHandler: (() -> Void)?
    private var isDestroyed = false

    // Protected by clock.condition
    private(set) var nextFireInSecs: Double?

    init(clock: VirtualClock, deadline deadlineInSecs: Double, interval intervalInSecs: Int) {
        self.clock = clock
        self.deadlineInSecs = deadlineInSecs
        self.intervalInSecs = intervalInSecs
    }

    func trigger() {
        clock.condition.lock()
        guard !isDestroyed, nextFireInSecs == nil else {
            clock.condition.unlock()
            return
        }
        let firesNow = deadlineInSecs == 0
        nextFireInSecs = clock.nowInSecs + (firesNow ? Double(intervalInSecs) : deadlineInSecs)
        let handler = timerHandler
        clock.condition.broadcast()
        clock.condition.unlock()

        if firesNow, let handler = handler {
            let box = HandlerBox(handler)
            DispatchQueue.general.async {
                box.handler()
            }
        }
    }

    func stop() {
        clock.condition.lock()
        nextFireInSecs = nil
        clock.condition.unlock()
    }

    func destroy() {
        clock.condition.lock()
        isDestroyed = true
        nextFireInSecs = nil
        clock.condition.unlock()
    }

    func handler(_ handler: @escaping () -> Void) {
        clock.condition.lock()
        timerHandler = handler
        clock.condition.unlock()
    }

    // Called by the clock while holding the lock. Schedules the next tick and returns what to run.
    func fired() -> (() -> Void)? {
        if let next = nextFireInSecs, intervalInSecs > 0 {
            nextFireInSecs = next + Double(intervalInSecs)
        } else {
            nextFireInSecs = nil
        }
        return timerHandler
    }
}

private final class HandlerBox: @unchecked Sendable {
    let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }
}
