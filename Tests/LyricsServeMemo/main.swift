import Foundation

func check(_ value: @autoclosure () -> Bool, _ message: String) { if !value() { fatalError(message) } }

let memo = LyricsServeMemo()
let payloadA = Data("lyrics-a".utf8)
let payloadB = Data("lyrics-b".utf8)

// A stored payload is served back under the fingerprint that produced it.
memo.store(payloadA, forKey: "v1:trackA", fingerprint: "fp1")
check(memo.data(forKey: "v1:trackA", fingerprint: "fp1") == payloadA, "stored payload not served")
check(memo.count == 1, "count after one store")

// A different fingerprint refuses the payload — and retires the entry:
// the settings that produced it are no longer in force.
check(memo.data(forKey: "v1:trackA", fingerprint: "fp2") == nil, "stale fingerprint served a payload")
check(memo.count == 0, "stale entry was not retired by the mismatch")

// Keys are per route and track: another track's traffic never
// disturbs this track's waiting payload. (The late-result handoff
// used to share a single slot, where exactly this traffic dropped
// a slow track's finished lyrics.)
memo.store(payloadA, forKey: "v1:trackA", fingerprint: "fp1")
memo.store(payloadB, forKey: "v1:trackB", fingerprint: "fp1")
memo.store(payloadB, forKey: "v3:trackA", fingerprint: "fp1")
check(memo.data(forKey: "v1:trackA", fingerprint: "fp1") == payloadA, "another key's store disturbed this payload")
check(memo.count == 3, "count after three stores")

// The take is one-shot: the payload hands over once.
check(memo.take(forKey: "v1:trackA", fingerprint: "fp1") == payloadA, "take did not hand the payload over")
check(memo.take(forKey: "v1:trackA", fingerprint: "fp1") == nil, "take handed the payload over twice")
check(memo.data(forKey: "v1:trackA", fingerprint: "fp1") == nil, "taken payload still served")

// A take under the wrong fingerprint hands over nothing and drops
// the stale entry.
check(memo.take(forKey: "v1:trackB", fingerprint: "fpX") == nil, "take served a stale payload")
check(memo.count == 1, "stale entry was not dropped by the take")

// Storing under an existing key replaces, never grows.
memo.store(payloadA, forKey: "v3:trackA", fingerprint: "fp2")
check(memo.count == 1, "re-store grew the memo")
check(memo.data(forKey: "v3:trackA", fingerprint: "fp2") == payloadA, "replaced payload not served")

// Beyond capacity the oldest entries go first.
let big = LyricsServeMemo()
for index in 0..<8 {
    big.store(Data("p\(index)".utf8), forKey: "v1:t\(index)", fingerprint: "fp")
}
check(big.count == 8, "memo exceeded its capacity early")
big.store(Data("p8".utf8), forKey: "v1:t8", fingerprint: "fp")
check(big.count == 8, "memo grew past its capacity")
check(big.data(forKey: "v1:t0", fingerprint: "fp") == nil, "oldest entry was not evicted")
check(big.data(forKey: "v1:t8", fingerprint: "fp") == Data("p8".utf8), "newest entry missing after eviction")
// Re-storing an existing key does not evict anything.
big.store(Data("p8b".utf8), forKey: "v1:t8", fingerprint: "fp")
check(big.count == 8 && big.data(forKey: "v1:t1", fingerprint: "fp") != nil, "re-store evicted another entry")

// Clear drops everything (the settings invalidations' announcement).
big.clear()
check(big.count == 0 && big.data(forKey: "v1:t8", fingerprint: "fp") == nil, "clear left entries behind")

print("LyricsServeMemo: all checks passed")
