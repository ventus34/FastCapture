import Foundation
import os

/// Strictly bounded FIFO queue with non-blocking O(1) enqueue and explicit drop counter.
public final class BoundedFrameQueue<Element: Sendable>: @unchecked Sendable {
    public let capacity: Int
    private let lock: OSAllocatedUnfairLock<State>

    private struct State {
        var buffer: [Element?]
        var head: Int = 0
        var count: Int = 0
        var droppedCount: UInt64 = 0
    }

    public init(capacity: Int) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.lock = OSAllocatedUnfairLock(initialState: State(buffer: Array(repeating: nil, count: cap)))
    }

    /// Returns true if enqueued, false if dropped because the queue is full.
    @discardableResult
    public func enqueue(_ item: Element) -> Bool {
        lock.withLock { s in
            if s.count >= capacity {
                s.droppedCount &+= 1
                return false
            }
            let tail = (s.head + s.count) % capacity
            s.buffer[tail] = item
            s.count += 1
            return true
        }
    }

    public func dequeue() -> Element? {
        lock.withLock { s in
            guard s.count > 0 else { return nil }
            let item = s.buffer[s.head]
            s.buffer[s.head] = nil
            s.head = (s.head + 1) % capacity
            s.count -= 1
            return item
        }
    }

    public func clear(resetDropped: Bool = true) {
        lock.withLock { s in
            for i in 0..<capacity { s.buffer[i] = nil }
            s.head = 0
            s.count = 0
            if resetDropped {
                s.droppedCount = 0
            }
        }
    }

    public var depth: Int {
        lock.withLock { $0.count }
    }

    public var droppedCount: UInt64 {
        lock.withLock { $0.droppedCount }
    }

    public var stats: (depth: Int, capacity: Int, dropped: UInt64) {
        lock.withLock { ($0.count, capacity, $0.droppedCount) }
    }
}
