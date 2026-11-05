//
//  VirtualClock.swift
//  SplitTests
//

import Foundation
@testable import Split

/// Clock for tests: timers only fire when the test calls `advance(by:)`.
/// Handlers run on the thread calling `advance(by:)`, in deadline order.
/// The exception is a zero deadline, which fires on trigger like the real timer does.
final class VirtualClock: SdkClock, @unchecked Sendable {

    fileprivate let condition = NSCondition()
    fileprivate private(set) var nowInSecs = 0
    private var timers = [VirtualPeriodicTimer]()

    func makePeriodicTimer(deadline deadlineInSecs: Int, interval intervalInSecs: Int) -> PeriodicTimer {
        let timer = VirtualPeriodicTimer(clock: self, deadline: deadlineInSecs, interval: intervalInSecs)
        condition.lock()
        timers.append(timer)
        condition.unlock()
        return timer
    }

    func advance(by seconds: Int) {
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

    private func nextTimer(dueAt target: Int) -> VirtualPeriodicTimer? {
        return timers
            .filter { ($0.nextFireInSecs ?? Int.max) <= target }
            .min { ($0.nextFireInSecs ?? Int.max) < ($1.nextFireInSecs ?? Int.max) }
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
    private let clock: VirtualClock
    private let deadlineInSecs: Int
    private var timerHandler: (() -> Void)?
    private var isDestroyed = false

    // Protected by clock.condition
    private(set) var nextFireInSecs: Int?

    init(clock: VirtualClock, deadline deadlineInSecs: Int, interval intervalInSecs: Int) {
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
        nextFireInSecs = clock.nowInSecs + (firesNow ? intervalInSecs : deadlineInSecs)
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
            nextFireInSecs = next + intervalInSecs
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
