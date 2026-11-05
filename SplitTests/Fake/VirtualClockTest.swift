//
//  VirtualClockTest.swift
//  SplitTests
//

import XCTest
@testable import Split

class VirtualClockTest: XCTestCase {

    private var clock: VirtualClock!
    private var fireCount = 0

    override func setUp() {
        clock = VirtualClock()
        fireCount = 0
    }

    func testTimerDoesNotFireWithoutAdvance() {
        let timer = makeTimer(deadline: 1, interval: 2)

        timer.trigger()

        XCTAssertEqual(0, fireCount)
    }

    func testTimerFiresAtDeadlineAndOnEachInterval() {
        let timer = makeTimer(deadline: 2, interval: 2)
        timer.trigger()

        clock.advance(by: 1)
        XCTAssertEqual(0, fireCount)

        clock.advance(by: 1)
        XCTAssertEqual(1, fireCount)

        clock.advance(by: 1)
        XCTAssertEqual(1, fireCount)

        clock.advance(by: 1)
        XCTAssertEqual(2, fireCount)

        clock.advance(by: 4)
        XCTAssertEqual(4, fireCount)
    }

    func testZeroDeadlineFiresOnTriggerAndNotAgainUntilInterval() {
        let fired = XCTestExpectation(description: "fired on trigger")
        var count = 0
        let timer = clock.makePeriodicTimer(deadline: 0, interval: 2)
        timer.handler {
            count += 1
            fired.fulfill()
        }

        timer.trigger()
        wait(for: [fired], timeout: 5)

        clock.advance(by: 1)
        XCTAssertEqual(1, count)

        clock.advance(by: 1)
        XCTAssertEqual(2, count)
    }

    func testTimersFireInDeadlineOrder() {
        var order = [String]()
        let slow = clock.makePeriodicTimer(deadline: 3, interval: 100)
        slow.handler { order.append("slow") }
        let fast = clock.makePeriodicTimer(deadline: 1, interval: 100)
        fast.handler { order.append("fast") }
        slow.trigger()
        fast.trigger()

        clock.advance(by: 5)

        XCTAssertEqual(["fast", "slow"], order)
    }

    func testDeadlineIsRelativeToTriggerTime() {
        let timer = makeTimer(deadline: 5, interval: 10)
        clock.advance(by: 100)

        timer.trigger()
        clock.advance(by: 4)
        XCTAssertEqual(0, fireCount)

        clock.advance(by: 1)
        XCTAssertEqual(1, fireCount)
    }

    func testTimerNotTriggeredDoesNotFire() {
        _ = makeTimer(deadline: 1, interval: 1)

        clock.advance(by: 10)

        XCTAssertEqual(0, fireCount)
    }

    func testStoppedTimerDoesNotFire() {
        let timer = makeTimer(deadline: 1, interval: 1)
        timer.trigger()

        timer.stop()
        clock.advance(by: 10)

        XCTAssertEqual(0, fireCount)
    }

    func testStoppedTimerCanBeTriggeredAgain() {
        let timer = makeTimer(deadline: 1, interval: 1)
        timer.trigger()
        timer.stop()

        timer.trigger()
        clock.advance(by: 1)

        XCTAssertEqual(1, fireCount)
    }

    func testDestroyedTimerDoesNotFire() {
        let timer = makeTimer(deadline: 1, interval: 1)
        timer.trigger()

        timer.destroy()
        clock.advance(by: 10)

        XCTAssertEqual(0, fireCount)
    }

    func testWaitForArmedTimersReturnsWhenTimersAreArmed() {
        let timer1 = makeTimer(deadline: 1, interval: 7)
        let timer2 = makeTimer(deadline: 1, interval: 7)
        DispatchQueue.global().async {
            timer1.trigger()
            timer2.trigger()
        }

        XCTAssertTrue(clock.waitForArmedTimers(intervals: [7, 7], timeout: 5))
    }

    func testWaitForArmedTimersTimesOutWhenNotEnoughAreArmed() {
        let timer = makeTimer(deadline: 1, interval: 7)
        timer.trigger()

        XCTAssertFalse(clock.waitForArmedTimers(intervals: [7, 7], timeout: 0.01))
    }

    func testWaitForArmedTimersIgnoresOtherIntervals() {
        let timer = makeTimer(deadline: 1, interval: 9)
        timer.trigger()

        XCTAssertFalse(clock.waitForArmedTimers(intervals: [7], timeout: 0.01))
    }

    func testSystemClockBuildsRealTimer() {
        let timer = SystemClock().makePeriodicTimer(deadline: 0, interval: 1)

        XCTAssertTrue(timer is DefaultPeriodicTimer)
        timer.destroy()
    }

    func testBackoffSleepReturnsWithoutWaitingAndIsRecorded() {
        let start = Date()

        clock.backoffSleep(seconds: 100)
        clock.backoffSleep(seconds: 200)

        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual([100, 200], clock.backoffs)
    }

    func testScheduledBackoffRunsWithoutAdvanceAndIsRecorded() {
        let ran = XCTestExpectation(description: "backoff work ran")

        clock.scheduleBackoff(after: 100, work: DispatchWorkItem {
            ran.fulfill()
        })

        wait(for: [ran], timeout: 5)
        XCTAssertEqual([100], clock.backoffs)
    }

    func testCancelledScheduledBackoffDoesNotRun() {
        let ran = XCTestExpectation(description: "backoff work ran")
        ran.isInverted = true
        let work = DispatchWorkItem {
            ran.fulfill()
        }
        work.cancel()

        clock.scheduleBackoff(after: 100, work: work)

        wait(for: [ran], timeout: 0.05)
    }

    func testScheduledWorkRunsOnlyWhenTimeIsReached() {
        let count = AtomicInt(0)
        clock.schedule(after: 0.5) {
            _ = count.getAndAdd(1)
        }

        clock.advance(by: 0.4)
        XCTAssertEqual(0, count.value)

        clock.advance(by: 0.1)
        XCTAssertEqual(1, count.value)
    }

    func testScheduledWorkRunsOnce() {
        let count = AtomicInt(0)
        clock.schedule(after: 1) {
            _ = count.getAndAdd(1)
        }

        clock.advance(by: 100)

        XCTAssertEqual(1, count.value)
    }

    func testSystemClockSleepsForTheRequestedTime() {
        let start = Date()

        SystemClock().backoffSleep(seconds: 0.05)

        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.05)
    }

    func testSystemClockRunsScheduledWork() {
        let scheduled = XCTestExpectation(description: "scheduled")
        let backoff = XCTestExpectation(description: "backoff")

        SystemClock().schedule(after: 0.01) {
            scheduled.fulfill()
        }
        SystemClock().scheduleBackoff(after: 0.01, work: DispatchWorkItem {
            backoff.fulfill()
        })

        wait(for: [scheduled, backoff], timeout: 5)
    }

    func testWaitForScheduledWorkReturnsWhenWorkIsScheduled() {
        let clock = self.clock!
        DispatchQueue.global().async {
            clock.schedule(after: 4) {}
        }

        XCTAssertTrue(clock.waitForScheduledWork(after: 4, timeout: 5))
    }

    func testWaitForScheduledWorkIgnoresOtherDelays() {
        clock.schedule(after: 3) {}

        XCTAssertFalse(clock.waitForScheduledWork(after: 4, timeout: 0.01))
    }

    func testTimersManagerRunsTaskOnlyWhenTimeIsReached() {
        let manager = DefaultTimersManager(clock: clock)
        let ran = XCTestExpectation(description: "task ran")
        let notBefore = XCTestExpectation(description: "task ran early")
        notBefore.isInverted = true

        manager.add(timer: .streamingDelay, task: DefaultTask(delay: 4) {
            notBefore.fulfill()
            ran.fulfill()
        })

        clock.advance(by: 3)
        wait(for: [notBefore], timeout: 0.05)

        clock.advance(by: 1)
        wait(for: [ran], timeout: 5)
    }

    func testTimersManagerDoesNotRunCancelledTask() {
        let manager = DefaultTimersManager(clock: clock)
        let ran = XCTestExpectation(description: "task ran")
        ran.isInverted = true

        manager.add(timer: .streamingDelay, task: DefaultTask(delay: 4) {
            ran.fulfill()
        })
        manager.cancel(timer: .streamingDelay)
        clock.advance(by: 4)

        wait(for: [ran], timeout: 0.05)
    }

    func testFastForwardFiresTimersWithoutManualAdvance() {
        let fired = XCTestExpectation(description: "timer fired twice")
        fired.expectedFulfillmentCount = 2
        fired.assertForOverFulfill = false
        let timer = clock.makePeriodicTimer(deadline: 1, interval: 1)
        timer.handler {
            fired.fulfill()
        }
        timer.trigger()
        let start = Date()

        clock.startFastForward(speed: 20)

        wait(for: [fired], timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testFastForwardKeepsScheduledWorkInOrder() {
        let firstRan = AtomicInt(0)
        let firstRanBeforeSecond = AtomicInt(0)
        let done = XCTestExpectation(description: "last work ran")
        clock.schedule(after: 2) {
            _ = firstRanBeforeSecond.getAndAdd(firstRan.value)
            done.fulfill()
        }
        clock.schedule(after: 1) {
            _ = firstRan.getAndAdd(1)
        }

        clock.startFastForward(speed: 20)

        wait(for: [done], timeout: 1)
        XCTAssertEqual(1, firstRanBeforeSecond.value)
    }

    private func makeTimer(deadline: Int, interval: Int) -> PeriodicTimer {
        let timer = clock.makePeriodicTimer(deadline: deadline, interval: interval)
        timer.handler { [weak self] in
            self?.fireCount += 1
        }
        return timer
    }
}
