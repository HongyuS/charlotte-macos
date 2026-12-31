// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Errors thrown by ``BoundedAsyncChannel`` when sending into a finished channel.
public enum BoundedChannelError: Error, Sendable, Equatable, LocalizedError {
    case closed

    public var errorDescription: String? {
        switch self {
        case .closed:
            "BoundedAsyncChannel is already finished and cannot accept more elements."
        }
    }
}

/// Thread-safe, Swift 6 `Sendable` bounded FIFO channel bridging async Swift Concurrency tasks
/// and dedicated blocking I/O or GPU worker threads without ever blocking the cooperative thread pool.
///
/// Guarantees:
/// - Strict FIFO ordering across all buffered and waiting elements.
/// - Bounded memory: at most `capacity` elements buffered in the ring queue at any time.
/// - `finish()` drains all buffered elements in FIFO order before yielding `nil`.
/// - `fail(_:)` and `cancel()` immediately discard buffered elements to reclaim memory and wake
///   every waiting producer and consumer without deadlock.
/// - All `CheckedContinuation` resumes happen strictly outside the internal lock.
public final class BoundedAsyncChannel<Element: Sendable>: @unchecked Sendable {
    private enum TerminalState {
        case open
        case finished
        case failed(any Error)
        case cancelled
    }

    private final class SendWaiter: @unchecked Sendable {
        var element: Element?
        var continuation: CheckedContinuation<Void, any Error>?
        var cancelled = false
        var resolved = false

        init(element: Element) {
            self.element = element
        }
    }

    private final class ReceiveWaiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Element?, any Error>?
        var cancelled = false
        var resolved = false
    }

    private enum SendFastResult {
        case done
        case handoff(CheckedContinuation<Element?, any Error>, Element)
        case failed(any Error)
        case needSuspend
    }

    private enum SendParkAction {
        case resumeOK
        case resumeError(any Error)
        case handoff(CheckedContinuation<Element?, any Error>, Element)
        case parked
    }

    private enum ReceiveFastResult {
        case value(Element?, CheckedContinuation<Void, any Error>?)
        case failed(any Error)
        case needSuspend
    }

    private enum ReceiveParkAction {
        case resumeValue(Element?, CheckedContinuation<Void, any Error>?)
        case resumeError(any Error)
        case parked
    }

    public let capacity: Int

    private let cond = NSCondition()
    private var ring: [Element?]
    private var head: Int = 0
    private var count: Int = 0
    private var terminalState: TerminalState = .open
    private var sendWaiters: [SendWaiter] = []
    private var receiveWaiters: [ReceiveWaiter] = []
    private var blockingSendWaiters: Int = 0
    private var blockingReceiveWaiters: Int = 0

    public init(capacity: Int) {
        precondition(capacity >= 1, "BoundedAsyncChannel capacity must be >= 1")
        self.capacity = capacity
        self.ring = Array(repeating: nil, count: capacity)
    }

    /// Number of elements currently buffered in the channel ring buffer.
    public var bufferedCount: Int {
        cond.lock()
        defer { cond.unlock() }
        return count
    }

    // MARK: - Async Producer / Consumer (Never blocks Swift's cooperative thread pool)

    /// Enqueues `element`, suspending asynchronously if the channel is at capacity.
    public func send(_ element: Element) async throws {
        try Task.checkCancellation()

        // Fast path: try immediate handoff or enqueue without allocating a waiter.
        let fast: SendFastResult = {
            cond.lock()
            defer { cond.unlock() }
            switch terminalState {
            case .open:
                if !receiveWaiters.isEmpty {
                    let receiver = receiveWaiters.removeFirst()
                    let cont = receiver.continuation!
                    receiver.continuation = nil
                    receiver.resolved = true
                    return .handoff(cont, element)
                }
                if count < capacity {
                    enqueueUnlocked(element)
                    if blockingReceiveWaiters > 0 {
                        cond.broadcast()
                    }
                    return .done
                }
                return .needSuspend
            case .finished:
                return .failed(BoundedChannelError.closed)
            case .failed(let error):
                return .failed(error)
            case .cancelled:
                return .failed(CancellationError())
            }
        }()

        switch fast {
        case .done:
            return
        case .handoff(let receiverCont, let item):
            receiverCont.resume(returning: item)
            return
        case .failed(let error):
            throw error
        case .needSuspend:
            break
        }

        let waiter = SendWaiter(element: element)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let action: SendParkAction = {
                    cond.lock()
                    defer { cond.unlock() }

                    if waiter.cancelled || Task.isCancelled {
                        waiter.resolved = true
                        waiter.element = nil
                        return .resumeError(CancellationError())
                    }

                    switch terminalState {
                    case .open:
                        if !receiveWaiters.isEmpty {
                            let receiver = receiveWaiters.removeFirst()
                            let recvCont = receiver.continuation!
                            receiver.continuation = nil
                            receiver.resolved = true
                            let item = waiter.element!
                            waiter.element = nil
                            waiter.resolved = true
                            return .handoff(recvCont, item)
                        }
                        if count < capacity {
                            let item = waiter.element!
                            waiter.element = nil
                            waiter.resolved = true
                            enqueueUnlocked(item)
                            if blockingReceiveWaiters > 0 {
                                cond.broadcast()
                            }
                            return .resumeOK
                        }
                        waiter.continuation = continuation
                        sendWaiters.append(waiter)
                        return .parked
                    case .finished:
                        waiter.resolved = true
                        waiter.element = nil
                        return .resumeError(BoundedChannelError.closed)
                    case .failed(let error):
                        waiter.resolved = true
                        waiter.element = nil
                        return .resumeError(error)
                    case .cancelled:
                        waiter.resolved = true
                        waiter.element = nil
                        return .resumeError(CancellationError())
                    }
                }()

                switch action {
                case .resumeOK:
                    continuation.resume(returning: ())
                case .resumeError(let error):
                    continuation.resume(throwing: error)
                case .handoff(let recvCont, let item):
                    recvCont.resume(returning: item)
                    continuation.resume(returning: ())
                case .parked:
                    break
                }
            }
        } onCancel: {
            let cancelledCont: CheckedContinuation<Void, any Error>? = {
                cond.lock()
                defer { cond.unlock() }
                waiter.cancelled = true
                if waiter.resolved {
                    return nil
                }
                if let cont = waiter.continuation {
                    waiter.continuation = nil
                    waiter.element = nil
                    waiter.resolved = true
                    if let idx = sendWaiters.firstIndex(where: { $0 === waiter }) {
                        sendWaiters.remove(at: idx)
                    }
                    return cont
                }
                return nil
            }()
            cancelledCont?.resume(throwing: CancellationError())
        }
    }

    /// Dequeues the next element in FIFO order, suspending asynchronously when empty.
    /// Returns `nil` once `finish()` has been called and all buffered elements have been drained.
    public func receive() async throws -> Element? {
        try Task.checkCancellation()

        let fast: ReceiveFastResult = {
            cond.lock()
            defer { cond.unlock() }
            if count > 0 {
                let item = dequeueUnlocked()
                let resumedSender = refillFromSendWaitersUnlocked()
                return .value(item, resumedSender)
            }
            switch terminalState {
            case .open:
                return .needSuspend
            case .finished:
                return .value(nil, nil)
            case .failed(let error):
                return .failed(error)
            case .cancelled:
                return .failed(CancellationError())
            }
        }()

        switch fast {
        case .value(let item, let senderCont):
            senderCont?.resume(returning: ())
            return item
        case .failed(let error):
            throw error
        case .needSuspend:
            break
        }

        let waiter = ReceiveWaiter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Element?, any Error>) in
                let action: ReceiveParkAction = {
                    cond.lock()
                    defer { cond.unlock() }

                    if waiter.cancelled || Task.isCancelled {
                        waiter.resolved = true
                        return .resumeError(CancellationError())
                    }

                    if count > 0 {
                        waiter.resolved = true
                        let item = dequeueUnlocked()
                        let resumedSender = refillFromSendWaitersUnlocked()
                        return .resumeValue(item, resumedSender)
                    }

                    switch terminalState {
                    case .open:
                        waiter.continuation = continuation
                        receiveWaiters.append(waiter)
                        return .parked
                    case .finished:
                        waiter.resolved = true
                        return .resumeValue(nil, nil)
                    case .failed(let error):
                        waiter.resolved = true
                        return .resumeError(error)
                    case .cancelled:
                        waiter.resolved = true
                        return .resumeError(CancellationError())
                    }
                }()

                switch action {
                case .resumeValue(let item, let senderCont):
                    senderCont?.resume(returning: ())
                    continuation.resume(returning: item)
                case .resumeError(let error):
                    continuation.resume(throwing: error)
                case .parked:
                    break
                }
            }
        } onCancel: {
            let cancelledCont: CheckedContinuation<Element?, any Error>? = {
                cond.lock()
                defer { cond.unlock() }
                waiter.cancelled = true
                if waiter.resolved {
                    return nil
                }
                if let cont = waiter.continuation {
                    waiter.continuation = nil
                    waiter.resolved = true
                    if let idx = receiveWaiters.firstIndex(where: { $0 === waiter }) {
                        receiveWaiters.remove(at: idx)
                    }
                    return cont
                }
                return nil
            }()
            cancelledCont?.resume(throwing: CancellationError())
        }
    }

    // MARK: - Blocking Producer / Consumer (For dedicated GCD / OS worker threads only)

    /// Enqueues `element`, blocking the calling OS thread if the channel is at capacity.
    ///
    /// Must only be called from dedicated worker threads (e.g., GCD queues), NEVER from Swift's
    /// cooperative concurrency thread pool.
    public func sendBlocking(_ element: Element) throws {
        var handoffCont: CheckedContinuation<Element?, any Error>?
        var thrownError: (any Error)?

        cond.lock()
        blockingSendWaiters += 1
        while case .open = terminalState, count == capacity, receiveWaiters.isEmpty {
            cond.wait()
        }
        blockingSendWaiters -= 1

        switch terminalState {
        case .open:
            if !receiveWaiters.isEmpty {
                let receiver = receiveWaiters.removeFirst()
                handoffCont = receiver.continuation
                receiver.continuation = nil
                receiver.resolved = true
            } else {
                enqueueUnlocked(element)
                if blockingReceiveWaiters > 0 {
                    cond.broadcast()
                }
            }
        case .finished:
            thrownError = BoundedChannelError.closed
        case .failed(let error):
            thrownError = error
        case .cancelled:
            thrownError = CancellationError()
        }
        cond.unlock()

        if let handoffCont {
            handoffCont.resume(returning: element)
        }
        if let thrownError {
            throw thrownError
        }
    }

    /// Dequeues the next element in FIFO order, blocking the calling OS thread when empty.
    /// Returns `nil` once `finish()` has been called and all buffered elements have been drained.
    ///
    /// Must only be called from dedicated worker threads (e.g., GCD queues), NEVER from Swift's
    /// cooperative concurrency thread pool.
    public func receiveBlocking() throws -> Element? {
        var result: Element?
        var resumedSender: CheckedContinuation<Void, any Error>?
        var thrownError: (any Error)?

        cond.lock()
        blockingReceiveWaiters += 1
        while count == 0, case .open = terminalState {
            cond.wait()
        }
        blockingReceiveWaiters -= 1

        if count > 0 {
            result = dequeueUnlocked()
            resumedSender = refillFromSendWaitersUnlocked()
        } else {
            switch terminalState {
            case .open, .finished:
                result = nil
            case .failed(let error):
                thrownError = error
            case .cancelled:
                thrownError = CancellationError()
            }
        }
        cond.unlock()

        resumedSender?.resume(returning: ())
        if let thrownError {
            throw thrownError
        }
        return result
    }

    // MARK: - Lifecycle Transitions

    /// Marks the channel gracefully finished: no further sends are accepted, while consumers
    /// drain every buffered element in FIFO order before receiving `nil`.
    public func finish() {
        var sendersToFail: [CheckedContinuation<Void, any Error>] = []
        var receiversToEOF: [CheckedContinuation<Element?, any Error>] = []

        cond.lock()
        if case .open = terminalState {
            terminalState = .finished
            for waiter in sendWaiters {
                if let cont = waiter.continuation {
                    sendersToFail.append(cont)
                }
                waiter.continuation = nil
                waiter.element = nil
                waiter.resolved = true
            }
            sendWaiters.removeAll()

            // Invariant: receiveWaiters is only non-empty when count == 0.
            for waiter in receiveWaiters {
                if let cont = waiter.continuation {
                    receiversToEOF.append(cont)
                }
                waiter.continuation = nil
                waiter.resolved = true
            }
            receiveWaiters.removeAll()

            cond.broadcast()
        }
        cond.unlock()

        for cont in sendersToFail {
            cont.resume(throwing: BoundedChannelError.closed)
        }
        for cont in receiversToEOF {
            cont.resume(returning: nil)
        }
    }

    /// Fails the channel with `error`, immediately discarding all buffered elements and waking
    /// every blocked or suspended producer and consumer.
    public func fail(_ error: any Error) {
        var sendersToFail: [CheckedContinuation<Void, any Error>] = []
        var receiversToFail: [CheckedContinuation<Element?, any Error>] = []

        cond.lock()
        switch terminalState {
        case .open, .finished:
            terminalState = .failed(error)
            clearBufferUnlocked()
            for waiter in sendWaiters {
                if let cont = waiter.continuation {
                    sendersToFail.append(cont)
                }
                waiter.continuation = nil
                waiter.element = nil
                waiter.resolved = true
            }
            sendWaiters.removeAll()

            for waiter in receiveWaiters {
                if let cont = waiter.continuation {
                    receiversToFail.append(cont)
                }
                waiter.continuation = nil
                waiter.resolved = true
            }
            receiveWaiters.removeAll()

            cond.broadcast()
        case .failed, .cancelled:
            break
        }
        cond.unlock()

        for cont in sendersToFail {
            cont.resume(throwing: error)
        }
        for cont in receiversToFail {
            cont.resume(throwing: error)
        }
    }

    /// Cancels the channel immediately, discarding all buffered elements and waking every
    /// blocked or suspended producer and consumer with `CancellationError`.
    public func cancel() {
        var sendersToCancel: [CheckedContinuation<Void, any Error>] = []
        var receiversToCancel: [CheckedContinuation<Element?, any Error>] = []

        cond.lock()
        switch terminalState {
        case .open, .finished:
            terminalState = .cancelled
            clearBufferUnlocked()
            for waiter in sendWaiters {
                if let cont = waiter.continuation {
                    sendersToCancel.append(cont)
                }
                waiter.continuation = nil
                waiter.element = nil
                waiter.resolved = true
            }
            sendWaiters.removeAll()

            for waiter in receiveWaiters {
                if let cont = waiter.continuation {
                    receiversToCancel.append(cont)
                }
                waiter.continuation = nil
                waiter.resolved = true
            }
            receiveWaiters.removeAll()

            cond.broadcast()
        case .failed, .cancelled:
            break
        }
        cond.unlock()

        for cont in sendersToCancel {
            cont.resume(throwing: CancellationError())
        }
        for cont in receiversToCancel {
            cont.resume(throwing: CancellationError())
        }
    }

    // MARK: - Private Unlocked Ring Buffer Helpers (Caller holds `cond.lock()`)

    private func enqueueUnlocked(_ element: Element) {
        let tail = (head + count) % capacity
        ring[tail] = element
        count += 1
    }

    private func dequeueUnlocked() -> Element {
        let item = ring[head]!
        ring[head] = nil
        head = (head + 1) % capacity
        count -= 1
        return item
    }

    private func clearBufferUnlocked() {
        while count > 0 {
            ring[head] = nil
            head = (head + 1) % capacity
            count -= 1
        }
        head = 0
    }

    /// Maintains Invariant A: whenever a consumer frees a ring slot, promote the oldest waiting
    /// async sender into the ring buffer immediately (or broadcast to blocking senders).
    private func refillFromSendWaitersUnlocked() -> CheckedContinuation<Void, any Error>? {
        if !sendWaiters.isEmpty {
            let sender = sendWaiters.removeFirst()
            let cont = sender.continuation
            let item = sender.element!
            sender.continuation = nil
            sender.element = nil
            sender.resolved = true
            enqueueUnlocked(item)
            return cont
        }
        if blockingSendWaiters > 0 {
            cond.broadcast()
        }
        return nil
    }
}
