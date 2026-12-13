import Foundation
import Synchronization

/// Multicasts values to any number of `AsyncStream` subscribers and replays the latest value to new ones.
public final class Broadcaster<Value: Sendable>: Sendable {
    private struct State {
        var latest: Value?
        var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    }

    private let state: Mutex<State>

    public init(initial: Value? = nil) {
        state = Mutex(State(latest: initial))
    }

    public var latest: Value? { state.withLock { $0.latest } }

    public func send(_ value: Value) {
        let continuations = state.withLock { state in
            state.latest = value
            return Array(state.continuations.values)
        }
        for continuation in continuations { continuation.yield(value) }
    }

    public func stream() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let latest = state.withLock { state in
            state.continuations[id] = continuation
            return state.latest
        }
        if let latest { continuation.yield(latest) }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.continuations.removeValue(forKey: id) }
        }
        return stream
    }

    public func finish() {
        let continuations = state.withLock { state in
            defer { state.continuations.removeAll() }
            return Array(state.continuations.values)
        }
        for continuation in continuations { continuation.finish() }
    }
}
