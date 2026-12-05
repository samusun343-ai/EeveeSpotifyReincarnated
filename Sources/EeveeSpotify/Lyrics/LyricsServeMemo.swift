import Foundation

/// Session-scoped memory of finished lyrics serves, keyed by an
/// opaque serve key (the adapter builds one per route and track —
/// see lyricsServeKey in CustomLyrics.x.swift) and stamped with
/// the settings fingerprint that produced the payload.
///
/// Two producers write here:
/// - a fetch that outlived its request's bounded wait: its payload
///   used to be handed over through the single prefetch slot, where
///   another track's waiting answer evicted it — a late result for
///   one track was simply dropped whenever a different track's
///   prefetch landed first. Keyed by track, a late result now
///   waits for its own track's next request, undisturbed by other
///   tracks' traffic.
/// - a completed serve itself: reopening the same track under the
///   same settings replays the recorded payload instead of running
///   the whole provider chain (and, in a cascade, every donor
///   fetch) again.
///
/// An entry is served only while the caller's fingerprint still
/// matches the one recorded with it: any settings change that
/// alters what a serve may contain (source, cascade arrangement,
/// lyrics and karaoke options, colors, the track's timing offset)
/// changes the fingerprint and retires every entry it touches,
/// whether or not the change also passed through an explicit
/// invalidation point (discardPrefetchedLyrics clears the memo as
/// well). Nothing here survives a relaunch, and failures are never
/// recorded — a serve that threw is retried by the next request,
/// exactly as before.
final class LyricsServeMemo {
    static let shared = LyricsServeMemo()

    private let lock = NSLock()
    private var entries: [String: (fingerprint: String, data: Data)] = [:]
    /// Insertion order of the live keys, oldest first — the
    /// eviction order once the memo is full.
    private var order: [String] = []
    private let capacity = 8

    /// The recorded payload for `key`, when it was produced under
    /// exactly `fingerprint`. A fingerprint mismatch is a miss, and
    /// the stale entry goes: the settings that produced it are no
    /// longer in force.
    func data(forKey key: String, fingerprint: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        guard entry.fingerprint == fingerprint else {
            removeLocked(key)
            return nil
        }
        return entry.data
    }

    /// Removes and returns the recorded payload for `key` when it
    /// matches `fingerprint` — the one-shot handoff a late result
    /// makes to the next request for its track. A stale entry is
    /// removed and hands over nothing.
    func take(forKey key: String, fingerprint: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        removeLocked(key)
        return entry.fingerprint == fingerprint ? entry.data : nil
    }

    /// Records a finished payload, replacing any entry for `key`.
    /// Beyond capacity the oldest entries go first.
    func store(_ data: Data, forKey key: String, fingerprint: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] == nil {
            order.append(key)
        }
        entries[key] = (fingerprint: fingerprint, data: data)
        while order.count > capacity {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    /// Drops everything (a settings change the invalidation points
    /// already announce — see discardPrefetchedLyrics).
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        order.removeAll()
    }

    /// The number of live entries (tests).
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func removeLocked(_ key: String) {
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }
}
