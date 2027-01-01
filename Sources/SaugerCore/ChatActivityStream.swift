import Foundation
import Observation

/// Only views that read a changing field are invalidated. Session still owns all
/// draft writes and persistence, and the final entries remain in the journal.
@available(macOS 14, *)
@Observable
final class ChatPresentation {
    var draft = ""
    var reply = ""
    var summary = ""
}

/// One stream per turn. Batch adjacent text before crossing to MainActor, but
/// preserve the order of every tool, reasoning boundary, checkpoint and reply.
final class ChatActivityStream {
    private let channel = AsyncStream<Activity>.makeStream()
    var stream: AsyncStream<Activity> { channel.stream }

    private let lock = NSLock()
    private var pending = ""
    private var scheduled = false
    private var finished = false
    private let schedule: (@escaping @Sendable () -> Void) -> Void

    init(schedule: @escaping (@escaping @Sendable () -> Void) -> Void = { flush in
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(60), execute: flush)
    }) {
        self.schedule = schedule
    }

    func yield(_ event: Activity) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        if case .delta(let text) = event {
            guard !text.isEmpty else { return }
            if scheduled {
                pending += text
            } else {
                channel.continuation.yield(event)
                scheduleFlush()
            }
        } else {
            drain()
            channel.continuation.yield(event)
        }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        drain()
        channel.continuation.finish()
    }

    // The scheduler enqueues work asynchronously. While a stream is active
    // there is at most one pending timer, even across event boundaries.
    private func scheduleFlush() {
        scheduled = true
        schedule { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.scheduled = false
            if !self.pending.isEmpty {
                self.drain()
                self.scheduleFlush()
            }
        }
    }

    private func drain() {
        guard !pending.isEmpty else { return }
        channel.continuation.yield(.delta(pending))
        pending = ""
    }
}
