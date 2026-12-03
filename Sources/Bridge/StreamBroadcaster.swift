import Foundation

/// Thread-safe multi-subscriber `AsyncStream` broadcaster that retains the latest snapshot,
/// buffers up to 64 newest values per subscriber, and yields outside locks to prevent reentrant deadlocks.
internal final class StreamBroadcaster<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var currentValue: Element
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]

    init(initialValue: Element) {
        self.currentValue = initialValue
    }

    deinit {
        finishAll()
    }

    var latestValue: Element {
        lock.lock()
        defer { lock.unlock() }
        return currentValue
    }

    func stream() -> AsyncStream<Element> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            lock.lock()
            continuations[id] = continuation
            let snapshot = currentValue
            lock.unlock()

            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                self?.removeContinuation(id: id)
            }
        }
    }

    func send(_ value: Element) {
        lock.lock()
        currentValue = value
        let targets = Array(continuations.values)
        lock.unlock()

        for continuation in targets {
            continuation.yield(value)
        }
    }

    func finishAll() {
        lock.lock()
        let active = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()

        for continuation in active {
            continuation.finish()
        }
    }

    private func removeContinuation(id: UUID) {
        lock.lock()
        continuations.removeValue(forKey: id)
        lock.unlock()
    }
}

extension StreamBroadcaster where Element: Equatable {
    func sendIfChanged(_ value: Element) {
        lock.lock()
        guard currentValue != value else {
            lock.unlock()
            return
        }
        currentValue = value
        let targets = Array(continuations.values)
        lock.unlock()

        for continuation in targets {
            continuation.yield(value)
        }
    }
}
