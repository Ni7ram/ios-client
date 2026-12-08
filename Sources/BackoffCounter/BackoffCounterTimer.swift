//  BackoffCounterTimer
//  Created by Javier L. Avrudsky on 20/10/2020.
//  Copyright © 2020 Split. All rights reserved.

import Foundation
#if SWIFT_PACKAGE || SPLIT_MODULAR
import SplitLogging
#endif

public protocol BackoffCounterTimer {
    func schedule(handler: @escaping @Sendable () -> Void)
    func cancel()
}

/// Where the retry wait is scheduled. Injectable so tests don't have to wait in real time.
public protocol BackoffScheduler {
    func scheduleBackoff(after seconds: Double, work: DispatchWorkItem)
}

public struct SystemBackoffScheduler: BackoffScheduler {
    public init() {}

    public func scheduleBackoff(after seconds: Double, work: DispatchWorkItem) {
        DispatchQueue.global(qos: .default).asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

public class DefaultBackoffCounterTimer: BackoffCounterTimer, @unchecked Sendable {
    private let backoffCounter: BackoffCounter
    private let queue = DispatchQueue(label: "split-backoff-timer")
    private let scheduler: BackoffScheduler
    private var workItem: DispatchWorkItem?
    private var isScheduled: Bool = false
    private let scheduleLock = NSLock()

    public init(backoffCounter: BackoffCounter,
                scheduler: BackoffScheduler = SystemBackoffScheduler()) {
        self.scheduler = scheduler
        self.backoffCounter = backoffCounter
    }

    public func schedule(handler: @escaping @Sendable () -> Void) {
        queue.async {
            self.schedule(handler)
        }
    }

    public func cancel() {
        queue.async {
            self.workItem?.cancel()
            self.workItem = nil
            self.backoffCounter.resetCounter()
        }
    }

    private func schedule(_ handler: @escaping () -> Void) {
        scheduleLock.lock()
        if workItem != nil, isScheduled { scheduleLock.unlock(); return }
        isScheduled = true
        scheduleLock.unlock()

        let workItem = DispatchWorkItem(block: {
            self.scheduleLock.lock(); self.isScheduled = false; self.scheduleLock.unlock()
            handler()
        })
        let delayInSeconds = backoffCounter.getNextRetryTime()
        Logger.d("Retrying reconnection in \(delayInSeconds) seconds")
        scheduler.scheduleBackoff(after: Double(delayInSeconds), work: workItem)
        self.workItem = workItem
    }
}
