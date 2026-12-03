import Foundation

/// Runs a cascade serve's deferred online completion: the donor
/// consultations a cascade serve used to perform inline, holding
/// the response — and with it the lyrics' appearance — until the
/// slowest donor answered or the chain's budget ran out.
///
/// A cascade serve now answers with its base as soon as the base
/// is determined, completed by whatever the stored donor answers
/// fill on the spot (local reads only). When an online donor
/// could still fill something, the serve schedules the rest of
/// the walk here: one serial, low-priority queue walks the
/// remaining donors in the user's order, and the finished result
/// replaces the serve's provisional payload in the session memo
/// (and is filed as the composite, on the v2 route) — so the
/// track's next request serves the completed form without
/// re-running anything. Nothing here touches the response the
/// serve already returned, and no completion work runs on the
/// main queue: the finished payload waits in the memo for the
/// client's next request, which is the only channel a completed
/// response can be reached through anyway (see
/// cascade-live-update-feasibility.md).
///
/// One completion per key at a time: a serve that finds its key
/// already in flight leaves the running walk to finish the job —
/// its own provisional payload is already the best answer
/// available, and the running walk's result replaces it.
final class CascadeBackgroundCompletion {
    static let shared = CascadeBackgroundCompletion()

    private let queue = DispatchQueue(
        label: "eevee.cascade.background-completion", qos: .utility
    )
    private let lock = NSLock()
    private var inFlight: Set<String> = []

    /// Schedules `work` behind any completion already queued,
    /// unless a completion for `key` is in flight (queued or
    /// running), in which case nothing is scheduled. Returns
    /// whether the work was scheduled.
    @discardableResult
    func begin(key: String, work: @escaping () -> Void) -> Bool {
        lock.lock()
        guard inFlight.insert(key).inserted else {
            lock.unlock()
            return false
        }
        lock.unlock()
        queue.async { [self] in
            defer {
                lock.lock()
                inFlight.remove(key)
                lock.unlock()
            }
            work()
        }
        return true
    }

    /// Whether a completion for `key` is queued or running.
    func isInFlight(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight.contains(key)
    }

    /// Blocks until every completion scheduled so far has run to
    /// its end (the queue is serial, so a sync hop lands behind
    /// them all). Tests only — the serve path never waits.
    func waitForIdle() {
        queue.sync {}
    }
}
