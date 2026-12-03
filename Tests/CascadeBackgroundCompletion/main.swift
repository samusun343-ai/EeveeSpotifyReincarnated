import Foundation

func check(_ value: @autoclosure () -> Bool, _ message: String) { if !value() { fatalError(message) } }

let provisional = Data("base + saved fills".utf8)
let completed = Data("base + saved + online fills".utf8)

// The serve pattern the cascade now uses, over the real memo and
// the real coordinator: the serve records its provisional payload
// and answers with it; the online completion runs behind it and
// replaces the memo entry when it finishes.

// 1. The serve answers before the online completion finishes:
//    while the (fake) online donor is still blocked, the memo
//    holds the provisional payload — that is what the response
//    carried — and the completion is merely in flight.
do {
    let memo = LyricsServeMemo()
    let coordinator = CascadeBackgroundCompletion()
    let key = "v1:trackA|fp1"
    memo.store(provisional, forKey: "v1:trackA", fingerprint: "fp1")

    let donorGate = DispatchSemaphore(value: 0)
    let scheduled = coordinator.begin(key: key) {
        // The online donor's bounded wait, in miniature: the
        // walk cannot finish until this opens.
        donorGate.wait()
        memo.store(completed, forKey: "v1:trackA", fingerprint: "fp1")
    }
    check(scheduled, "first completion was not scheduled")
    check(coordinator.isInFlight(key: key), "completion not in flight while the donor is blocked")
    check(memo.data(forKey: "v1:trackA", fingerprint: "fp1") == provisional,
          "the provisional payload was displaced before the completion finished")

    // 2. A second serve for the same track while the walk runs
    //    does not schedule a duplicate: the running walk finishes
    //    the job, and the repeat request is answered from the
    //    memo (the provisional above) without waiting.
    check(!coordinator.begin(key: key) { fatalError("duplicate completion ran") },
          "a duplicate completion was scheduled for an in-flight key")

    donorGate.signal()
    coordinator.waitForIdle()
    check(!coordinator.isInFlight(key: key), "completion still in flight after the queue drained")

    // 3. After the completion, the memo holds the completed form:
    //    the track's next request serves it without re-running
    //    anything, and the provisional is nowhere left pinned as
    //    the final result.
    check(memo.data(forKey: "v1:trackA", fingerprint: "fp1") == completed,
          "the memo was not updated to the completed payload")

    // 4. The key is free again once its completion has run.
    check(coordinator.begin(key: key) {}, "a finished key could not be scheduled again")
    coordinator.waitForIdle()
}

// 5. A different track's completion is independent: it is
//    accepted while another is in flight and runs after it on
//    the serial queue.
do {
    let coordinator = CascadeBackgroundCompletion()
    let gate = DispatchSemaphore(value: 0)
    var order: [String] = []
    let lock = NSLock()
    check(coordinator.begin(key: "v1:trackA|fp") {
        gate.wait()
        lock.lock(); order.append("A"); lock.unlock()
    }, "first of two keys was not scheduled")
    check(coordinator.begin(key: "v1:trackB|fp") {
        lock.lock(); order.append("B"); lock.unlock()
    }, "a different key was refused while another was in flight")
    gate.signal()
    coordinator.waitForIdle()
    check(order == ["A", "B"], "completions did not run in schedule order")
}

// 6. The settings guard the production closures apply: the
//    completion re-reads the fingerprint at its end and drops
//    its result when the settings moved on while it walked —
//    the provisional stays, stamped with a fingerprint the new
//    settings will refuse anyway.
do {
    let memo = LyricsServeMemo()
    let coordinator = CascadeBackgroundCompletion()
    var currentFingerprint = "fp1"
    memo.store(provisional, forKey: "v1:trackA", fingerprint: "fp1")
    let gate = DispatchSemaphore(value: 0)
    check(coordinator.begin(key: "v1:trackA|fp1") {
        gate.wait()
        guard currentFingerprint == "fp1" else { return }
        memo.store(completed, forKey: "v1:trackA", fingerprint: "fp1")
    }, "guarded completion was not scheduled")
    currentFingerprint = "fp2"
    gate.signal()
    coordinator.waitForIdle()
    check(memo.data(forKey: "v1:trackA", fingerprint: "fp1") == provisional,
          "a completion under superseded settings overwrote the memo")
}

print("CascadeBackgroundCompletion: all checks passed")
