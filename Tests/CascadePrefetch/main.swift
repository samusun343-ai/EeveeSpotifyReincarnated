import Foundation

// Host test suite for F3.5 stage-A cascade prefetch (design §4.14,
// decisions U9/U10): the prefetch planner (window slide and
// per-distance tiers, skip mode and staged refill, queue-change
// cancellation, 429 doubling backoff, OFF inertness, concurrency cap
// and memoization), the job core's prefetch extensions (job kind,
// extendJob promotion, removeJob, prefetch/playback rate-limit
// separation), and the settings model's prefetch preset (default,
// legacy decoding, fingerprint).
//
// Host substitutes follow the CascadeJob suite's pattern: `LyricsDto`
// and the protobuf types are stand-ins with the real shapes, and
// `UserDefaults.lyricsSource` / `.lyricsOptions` are pinned values.
// The glue (CascadePrefetchCenter, the delivery routing) is not host
// compilable — it sits behind UIKit and the session hooks — so it is
// verified by static cross-checking, as in F3.

struct LyricsDto {
    var lines: [LyricsLineDto]
    var timeSynced: Bool
    var romanization: LyricsRomanizationStatus
    var translation: LyricsTranslationDto? = nil
    var providerCredit: String? = nil
}

enum LyricsRestriction {
    case unrestricted
    case showLyrics
    case showLyricsMonthlyLimit
    case monthlyLimitReached
}

struct LyricsLine {
    var offsetMs: Int32 = 0
    var content: String = ""
}

struct LyricsData {
    var timeSynchronized: Bool = false
    var lines: [LyricsLine] = []
    var providedBy: String = ""
    var restriction: LyricsRestriction = .unrestricted
}

struct Lyrics {
    var data: LyricsData = LyricsData()
}

enum LyricsRomanization {
    static func prefersJapaneseReadings<S: Sequence>(_ lines: S) -> Bool where S.Element == String { false }
    static func romanizeLine(_ line: String, japanese: Bool) -> String { line }
}

func writeDebugLog(_ value: String) {}

private var lyricsSourceStorage: LyricsSource = .spicylyrics

extension UserDefaults {
    static var lyricsSource: LyricsSource {
        get { lyricsSourceStorage }
        set { lyricsSourceStorage = newValue }
    }

    static let lyricsOptions = LyricsOptions(
        romanization: false,
        lrclibUrl: "https://127.0.0.1/api",
        geniusFallback: false,
        showFallbackReasons: false,
        hideOnError: false
    )
}

var failures = 0
func check(_ value: Bool, _ message: String) {
    if !value {
        failures += 1
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

func section(_ name: String) {
    print("-- \(name)")
}

// MARK: - Planner fixtures

let t0 = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

let allSources: [LyricsSource] = [.spicylyrics, .lrcRed, .liriQo, .lrclib, .petit, .genius]
let top3 = Array(allSources.prefix(3))
let top1 = Array(allSources.prefix(1))

func makePlanner(preset: CascadePrefetchPreset = .standard, enabled: Bool = true) -> CascadePrefetchPlanner {
    var planner = CascadePrefetchPlanner(jitterProvider: { _ in 0.5 })
    planner.configure(enabled: enabled, preset: preset, orderedSources: allSources)
    return planner
}

func startsMap(_ plan: CascadePrefetchPlan) -> [String: CascadePrefetchTier] {
    Dictionary(uniqueKeysWithValues: plan.starts.map { ($0.trackId, $0.tier) })
}

// MARK: - Settings: preset default, legacy decode, fingerprint

section("settings preset")
check(LyricsCascadeOptions.defaultValue.prefetchPreset == .standard,
      "prefetch preset defaults to Plan A (.standard), U9")
do {
    let legacy = #"{"enabled":true,"orderedSources":[1,7]}"#
    let decoded = try JSONDecoder().decode(LyricsCascadeOptions.self, from: Data(legacy.utf8))
    check(decoded.enabled && decoded.orderedSources == [1, 7] && decoded.prefetchPreset == .standard,
          "pre-F3.5 stored settings decode with the preset defaulted, order preserved")
    var aggressive = LyricsCascadeOptions.defaultValue
    aggressive.prefetchPreset = .aggressive
    let roundTripped = try JSONDecoder().decode(
        LyricsCascadeOptions.self, from: JSONEncoder().encode(aggressive)
    )
    check(roundTripped == aggressive, "preset survives a Codable round trip")
    // Audit S2: an unknown preset raw value (written by a newer
    // build, read after a downgrade) falls back to the default
    // preset alone — enabled and the source order survive.
    let future = #"{"enabled":true,"orderedSources":[1,7],"prefetchPreset":"futurePreset"}"#
    let downgraded = try JSONDecoder().decode(LyricsCascadeOptions.self, from: Data(future.utf8))
    check(downgraded.enabled && downgraded.orderedSources == [1, 7]
          && downgraded.prefetchPreset == .standard,
          "unknown preset falls back to .standard without resetting the whole value (audit S2)")
    check(aggressive.fingerprint != LyricsCascadeOptions.defaultValue.fingerprint,
          "the preset is part of the configuration fingerprint")
} catch {
    check(false, "settings decode threw: \(error)")
}

// MARK: - (a) Window slide and per-distance tiers (Plan A)

section("window and tiers")
do {
    var planner = makePlanner()
    planner.notePlayingTrack("T0", at: at(0))
    planner.noteSignal("T1", at: at(0.1))
    planner.noteSignal("T1", at: at(0.1)) // duplicate signal: memoized
    for i in 2...10 {
        planner.noteSignal("T\(i)", at: at(0.1))
    }
    check(planner.upcoming == (1...10).map { "T\($0)" },
          "window holds the signalled tracks once each, in signal order")

    let early = planner.plan(at: at(1.0), activeTrackIds: [])
    check(early.starts.isEmpty, "debounce: nothing starts 1.0s after the signals")
    check(early.nextWakeAt == at(2.1), "wake-up is debounce 1.5s + jitter 0.5s after the last event")

    var started: [String: CascadePrefetchTier] = [:]
    var now = 2.1
    for _ in 0..<10 {
        let plan = planner.plan(at: at(now), activeTrackIds: [])
        check(plan.starts.count <= 2, "concurrency cap: at most 2 new prefetch tracks per plan")
        for start in plan.starts { started[start.trackId] = start.tier }
        if plan.starts.isEmpty { break }
        now += 0.1
    }
    check(started["T1"] == CascadePrefetchTier(sources: allSources, depth: .full),
          "distance 1: full cascade, word sync included")
    check(started["T2"] == CascadePrefetchTier(sources: top3, depth: .textAndLine),
          "distance 2: top 3 sources, no word sync")
    check(started["T3"] == CascadePrefetchTier(sources: top3, depth: .textAndLine),
          "distance 3: top 3 sources, no word sync")
    for i in 4...9 {
        check(started["T\(i)"] == CascadePrefetchTier(sources: top1, depth: .textAndLine),
              "distance \(i): top 1 source only")
    }
    check(started["T10"] == nil, "distance 10 is inside the window but never fetched (Plan A table)")
    check(planner.upcoming.count == 10, "distance-10 track is retained for the slide")

    let again = planner.plan(at: at(3.0), activeTrackIds: [])
    check(again.starts.isEmpty && again.cancels.isEmpty,
          "memoization: re-planning starts and cancels nothing")

    // Slide: T1 becomes the playing track; T2 is now distance 1 and
    // must be upgraded to the full tier — but only after the debounce.
    planner.notePlayingTrack("T1", at: at(30))
    let tooEarly = planner.plan(at: at(31.0), activeTrackIds: [])
    check(tooEarly.starts.isEmpty, "the slide also honours the debounce")
    let slid = planner.plan(at: at(32.0), activeTrackIds: [])
    check(startsMap(slid)["T2"] == CascadePrefetchTier(sources: allSources, depth: .full),
          "promotion on slide: T2 upgraded to the full tier (missing sources only, core-side)")
    check(slid.cancels.isEmpty, "nothing was signalled before T1, so nothing is cancelled")

    // Skip ahead to T4: T2 and T3 were passed and drop out.
    planner.notePlayingTrack("T4", at: at(40))
    let passed = planner.plan(at: at(40.1), activeTrackIds: [])
    check(Set(passed.cancels) == ["T2", "T3"], "passed tracks are cancelled on the slide")
    check(planner.upcoming.first == "T5", "the window re-bases at the new playing track")

    // A jump to a track that was never signalled: the old signals
    // are stale, the whole window is rebuilt from fresh signals.
    planner.notePlayingTrack("Z", at: at(50))
    let jumped = planner.plan(at: at(50.1), activeTrackIds: [])
    check(Set(jumped.cancels) == ["T5", "T6", "T7", "T8", "T9"],
          "queue jump cancels the stale window's started jobs")
    check(planner.upcoming.isEmpty, "window is empty after a jump, awaiting fresh signals")
}

// MARK: - (b) Skip mode and staged refill

section("skip mode")
do {
    var planner = makePlanner()
    planner.notePlayingTrack("A", at: at(0))
    planner.noteSignal("S1", at: at(0.1))
    planner.noteSignal("S2", at: at(0.1))
    planner.noteSignal("S3", at: at(0.1))
    planner.notePlayingTrack("B", at: at(3))
    _ = planner.plan(at: at(3.1), activeTrackIds: [])
    planner.noteSignal("S1", at: at(3.1))
    planner.noteSignal("S2", at: at(3.1))
    planner.noteSignal("S3", at: at(3.1))
    planner.notePlayingTrack("C", at: at(6))
    planner.noteSignal("S1", at: at(6.1))
    planner.noteSignal("S2", at: at(6.1))
    planner.noteSignal("S3", at: at(6.1))
    check(planner.skipMode, "3 track changes within 10s enter skip mode (U9)")

    let during = planner.plan(at: at(8.1), activeTrackIds: [])
    check(startsMap(during).keys.sorted() == ["S1"],
          "skip mode: only distance 1 starts; far prefetch is held")
    check(startsMap(during)["S1"]?.depth == .full, "the settled track gets the full tier")

    let exiting = planner.plan(at: at(11.0), activeTrackIds: ["S1"])
    check(!planner.skipMode, "skip mode ends after 5 quiet seconds")
    check(exiting.starts.isEmpty, "refill stage 0: still distance 1 only")
    check(exiting.nextWakeAt == at(14.0), "refill widens on a 3s stage timer")

    let stage1 = planner.plan(at: at(14.0), activeTrackIds: ["S1"])
    check(startsMap(stage1).keys.sorted() == ["S2"], "refill stage 1: distance 2-3 band opens")
    let stage2 = planner.plan(at: at(17.1), activeTrackIds: ["S1"])
    check(startsMap(stage2).keys.sorted() == ["S3"],
          "refill stage 2: the rest of the window opens (S3 was slot-blocked, now starts)")
}

section("skip mode cancels far prefetch")
do {
    var planner = makePlanner()
    planner.notePlayingTrack("A", at: at(0))
    for id in ["S1", "S2", "S3", "S4"] { planner.noteSignal(id, at: at(0.1)) }
    _ = planner.plan(at: at(2.1), activeTrackIds: [])
    _ = planner.plan(at: at(2.2), activeTrackIds: [])
    planner.notePlayingTrack("S1", at: at(3))
    planner.notePlayingTrack("S2", at: at(5))
    check(planner.skipMode, "skip mode entered on the third rapid change")
    let plan = planner.plan(at: at(5.1), activeTrackIds: ["S3", "S4"])
    check(plan.cancels == ["S4"], "entering skip mode cancels started prefetch at distance >= 2")
    let upgrade = planner.plan(at: at(7.1), activeTrackIds: ["S3"])
    check(startsMap(upgrade)["S3"] == CascadePrefetchTier(sources: allSources, depth: .full),
          "distance 1 is upgraded to full even in skip mode")
    let refillStage0 = planner.plan(at: at(10.0), activeTrackIds: ["S3"])
    check(refillStage0.starts.isEmpty && !planner.skipMode,
          "skip mode exits after the quiet period; refill stage 0 is distance 1 only")
    let refill = planner.plan(at: at(13.1), activeTrackIds: ["S3"])
    check(startsMap(refill)["S4"] == CascadePrefetchTier(sources: top3, depth: .textAndLine),
          "the cancelled track restarts after the refill widens, at its new distance's tier")
}

// MARK: - (c) Window shrink cancels what fell out

section("preset shrink")
do {
    var planner = makePlanner()
    planner.notePlayingTrack("A", at: at(0))
    for i in 1...7 { planner.noteSignal("T\(i)", at: at(0.1)) }
    var now = 2.1
    for _ in 0..<6 {
        _ = planner.plan(at: at(now), activeTrackIds: [])
        now += 0.1
    }
    planner.configure(enabled: true, preset: .modest, orderedSources: allSources)
    let shrunk = planner.plan(at: at(3.0), activeTrackIds: [])
    check(Set(shrunk.cancels) == ["T6", "T7"],
          "switching to the modest preset cancels started jobs beyond its window")
    check(planner.upcoming == ["T1", "T2", "T3", "T4", "T5"], "window is trimmed to the preset")
}

// MARK: - (d) 429 backoff: doubling, cap, prefetch-only

section("429 backoff")
do {
    var planner = makePlanner()
    planner.noteRateLimit(source: .lrcRed, at: at(100))
    check(planner.prefetchCooldownUntil(for: .lrcRed) == at(400), "first 429: 5 minute cooldown")
    planner.noteRateLimit(source: .lrcRed, at: at(200))
    check(planner.prefetchCooldownUntil(for: .lrcRed) == at(800), "second 429: doubled to 10 minutes")
    planner.noteRateLimit(source: .lrcRed, at: at(300))
    check(planner.prefetchCooldownUntil(for: .lrcRed) == at(1500), "third 429: 20 minutes")
    planner.noteRateLimit(source: .lrcRed, at: at(400))
    check(planner.prefetchCooldownUntil(for: .lrcRed) == at(2200), "fourth 429: capped at 30 minutes")
    planner.noteRateLimit(source: .lrcRed, at: at(500))
    check(planner.prefetchCooldownUntil(for: .lrcRed) == at(2300), "fifth 429: still 30 minutes")

    planner.notePlayingTrack("A", at: at(90))
    planner.noteSignal("S1", at: at(90.1))
    planner.noteSignal("S2", at: at(90.1))
    let cooled = planner.plan(at: at(92.1), activeTrackIds: [])
    check(startsMap(cooled)["S1"]?.sources == allSources.filter { $0 != .lrcRed },
          "a cooled source is left out of the full tier")
    check(startsMap(cooled)["S2"]?.sources == [.spicylyrics, .liriQo, .lrclib],
          "the top-3 band backfills past the cooled source")

    var expired = makePlanner()
    expired.noteRateLimit(source: .lrcRed, at: at(0))
    expired.notePlayingTrack("A", at: at(0))
    expired.noteSignal("S1", at: at(0.1))
    let after = expired.plan(at: at(301), activeTrackIds: [])
    check(startsMap(after)["S1"]?.sources == allSources,
          "after the cooldown the source rejoins prefetch tiers")
}

// MARK: - (e) OFF: nothing ever fires

section("off states")
do {
    var planner = makePlanner(enabled: false)
    planner.notePlayingTrack("A", at: at(0))
    planner.noteSignal("S1", at: at(0.1))
    let plan = planner.plan(at: at(5), activeTrackIds: [])
    check(plan.starts.isEmpty && plan.cancels.isEmpty, "cascade OFF: prefetch is fully inert")

    var presetOff = makePlanner(preset: .off)
    presetOff.notePlayingTrack("A", at: at(0))
    presetOff.noteSignal("S1", at: at(0.1))
    let plan2 = presetOff.plan(at: at(5), activeTrackIds: [])
    check(plan2.starts.isEmpty, "preset .off: no prefetch starts")
    check(presetOff.upcoming.isEmpty, "preset .off: signals are not even recorded")
}

// MARK: - Job core: prefetch extensions

enum TestError: Error {
    case failed
    case rateLimited
}

final class FakeFetcher {
    var behaviors: [LyricsSource: Result<CascadeCandidate, Error>] = [:]
    var sequences: [LyricsSource: [Result<CascadeCandidate, Error>]] = [:]
    private let lock = NSLock()
    private(set) var calls: [LyricsSource] = []

    func fetch(source: LyricsSource, query: LyricsSearchQuery) throws -> CascadeCandidate {
        lock.lock()
        calls.append(source)
        var result = behaviors[source]
        if var sequence = sequences[source], !sequence.isEmpty {
            result = sequence.removeFirst()
            sequences[source] = sequence
        }
        lock.unlock()
        guard let result else { throw TestError.failed }
        return try result.get()
    }

    func callCount(_ source: LyricsSource) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0 == source }.count
    }
}

func candidate(source: LyricsSource) -> CascadeCandidate {
    CascadeCandidate(
        source: LyricsSourceID(source), fetchedAt: Date(),
        dto: LyricsDto(lines: [], timeSynced: true, romanization: .original),
        karaoke: nil
    )
}

func coreConfig(memoCapacity: Int = 8) -> CascadeJobCore.Configuration {
    CascadeJobCore.Configuration(
        sourceDeadlines: [.genius: 10, .lrclib: 10, .lrcRed: 10],
        channelADeadline: 3,
        wordSyncDeadline: 5,
        rateLimitCooldown: 60,
        memoCapacity: memoCapacity
    )
}

let query = LyricsSearchQuery(title: "Song", primaryArtist: "Artist", spotifyTrackId: "track")

func waitSettled(_ core: CascadeJobCore, _ trackId: String) -> Bool {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if core.isSettled(trackId: trackId) { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return core.isSettled(trackId: trackId)
}

section("core extendJob promotion")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .success(candidate(source: .lrclib))
    fetcher.behaviors[.lrcRed] = .success(candidate(source: .lrcRed))
    let core = CascadeJobCore(configuration: coreConfig(), fetch: fetcher.fetch)
    check(core.startJob(trackId: "P", query: query, sources: [.lrclib],
                        fingerprint: "f", kind: .prefetch), "prefetch job starts")
    check(waitSettled(core, "P"), "prefetch job settles")
    check(core.jobKind(trackId: "P") == .prefetch, "job kind is prefetch")
    check(core.extendJob(trackId: "P", query: query, sources: [.lrclib, .lrcRed],
                         fingerprint: "f", kind: .playback),
          "promotion starts the missing source")
    check(waitSettled(core, "P"), "promoted job settles")
    check(fetcher.callCount(.lrclib) == 1, "the arrived source is reused, not refetched")
    check(fetcher.callCount(.lrcRed) == 1, "the missing source was fetched once")
    check(core.jobKind(trackId: "P") == .playback, "promotion upgrades the job kind")
    check(core.candidates(trackId: "P", timelyOnly: false).count == 2, "both results are in the memo")
    check(!core.extendJob(trackId: "P", query: query, sources: [.lrclib, .lrcRed],
                          fingerprint: "f", kind: .playback),
          "a second promotion with nothing missing starts nothing")
}

section("core removeJob")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .success(candidate(source: .lrclib))
    let core = CascadeJobCore(configuration: coreConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "R", query: query, sources: [.lrclib], fingerprint: "f", kind: .prefetch)
    core.removeJob(trackId: "R")
    Thread.sleep(forTimeInterval: 0.3)
    check(core.candidates(trackId: "R", timelyOnly: false).isEmpty,
          "a removed job's late arrival is discarded")
    check(core.jobKind(trackId: "R") == nil, "the job is gone")
}

section("core rate-limit separation")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.genius] = .failure(TestError.rateLimited)
    fetcher.behaviors[.lrclib] = .success(candidate(source: .lrclib))
    var rateLimitEvents: [(LyricsSource, CascadeJobKind)] = []
    let core = CascadeJobCore(
        configuration: coreConfig(),
        isRateLimitError: { ($0 as? TestError) == .rateLimited },
        fetch: fetcher.fetch
    )
    core.onRateLimit = { source, kind in rateLimitEvents.append((source, kind)) }

    core.startJob(trackId: "P", query: query, sources: [.genius], fingerprint: "f", kind: .prefetch)
    check(waitSettled(core, "P"), "prefetch job settles after its 429")
    check(rateLimitEvents.count == 1 && rateLimitEvents.first?.1 == .prefetch,
          "the prefetch 429 is reported with the prefetch kind")
    core.startJob(trackId: "Q", query: query, sources: [.genius], fingerprint: "f", kind: .playback)
    check(waitSettled(core, "Q"), "playback job settles")
    check(fetcher.callCount(.genius) == 2,
          "a prefetch 429 does not gate the playing track's job (§4.14 rule 5)")
    core.startJob(trackId: "R", query: query, sources: [.genius], fingerprint: "f", kind: .playback)
    check(waitSettled(core, "R"), "second playback job settles")
    check(fetcher.callCount(.genius) == 2,
          "a playback 429 does gate later playback jobs (the shared §4.7 cooldown)")
    check(core.failures(trackId: "R").contains { $0.source == .genius && $0.isRateLimit },
          "the gated job records the cooldown as its failure")
}

section("core extendJob retries prefetch rate limits, and a transient failure once (audit A-4)")
do {
    let fetcher = FakeFetcher()
    fetcher.sequences[.genius] = [.failure(TestError.rateLimited), .success(candidate(source: .genius))]
    fetcher.behaviors[.lrclib] = .failure(TestError.failed)
    let core = CascadeJobCore(
        configuration: coreConfig(),
        isRateLimitError: { ($0 as? TestError) == .rateLimited },
        fetch: fetcher.fetch
    )
    core.startJob(trackId: "P", query: query, sources: [.genius, .lrclib],
                  fingerprint: "f", kind: .prefetch)
    check(waitSettled(core, "P"), "prefetch job settles with two failures")
    check(core.extendJob(trackId: "P", query: query, sources: [.genius, .lrclib],
                         fingerprint: "f", kind: .playback),
          "promotion retries the source a prefetch 429 blocked")
    check(waitSettled(core, "P"), "promoted job settles")
    check(fetcher.callCount(.genius) == 2, "the rate-limited source was retried once")
    // INTENTIONAL BEHAVIOUR CHANGE (audit A-4, 2026-12-08): this
    // section used to pin "an ordinary failure is not retried on
    // promotion". A prefetch-era transient failure otherwise sticks
    // for the job's whole life and the source never serves the
    // playing track, so promotion now retries it — exactly once.
    check(fetcher.callCount(.lrclib) == 2, "A-4: an ordinary failure is retried once on promotion")
    check(core.candidates(trackId: "P", timelyOnly: false).count == 1,
          "the retried source's result lands in the memo")
    check(!core.extendJob(trackId: "P", query: query, sources: [.genius, .lrclib],
                          fingerprint: "f", kind: .playback),
          "A-4: a second promotion starts nothing — the transient retry is once-only")
    check(fetcher.callCount(.lrclib) == 2, "A-4: the transient failure is not retried twice")
}

section("core extendJob does not retry failures while still prefetching (audit A-4)")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .failure(TestError.failed)
    let core = CascadeJobCore(configuration: coreConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "P", query: query, sources: [.lrclib],
                  fingerprint: "f", kind: .prefetch)
    check(waitSettled(core, "P"), "prefetch job settles with a failure")
    check(!core.extendJob(trackId: "P", query: query, sources: [.lrclib],
                          fingerprint: "f", kind: .prefetch),
          "A-4: a prefetch-kind extension does not retry the failure")
    check(fetcher.callCount(.lrclib) == 1, "A-4: no retry before promotion to playback")
}

section("core memo capacity follows prefetch")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .success(candidate(source: .lrclib))
    let core = CascadeJobCore(configuration: coreConfig(memoCapacity: 2), fetch: fetcher.fetch)
    core.startJob(trackId: "A", query: query, sources: [.lrclib], fingerprint: "f")
    core.startJob(trackId: "B", query: query, sources: [.lrclib], fingerprint: "f")
    core.updateMemoCapacity(3)
    core.startJob(trackId: "C", query: query, sources: [.lrclib], fingerprint: "f")
    _ = waitSettled(core, "A"); _ = waitSettled(core, "B"); _ = waitSettled(core, "C")
    check(core.candidates(trackId: "A", timelyOnly: false).count == 1,
          "raised capacity keeps the whole window (§4.11)")
    core.updateMemoCapacity(1)
    check(core.candidates(trackId: "A", timelyOnly: false).isEmpty,
          "lowering the capacity evicts the oldest jobs first")
    check(core.candidates(trackId: "C", timelyOnly: false).count == 1,
          "the newest job survives eviction")
}

// MARK: - Audit D2/D3/D5 regressions (2026-12-08)

/// A fetcher whose `.genius` lookups block until released, so tests
/// can hold a job in flight while they manipulate the memo.
final class BlockingFetcher {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var settledEvents: [String] = []

    func fetch(source: LyricsSource, query: LyricsSearchQuery) throws -> CascadeCandidate {
        if source == .genius {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        return candidate(source: source)
    }

    func recordSettled(_ trackId: String) {
        lock.lock()
        settledEvents.append(trackId)
        lock.unlock()
    }

    func settledCount(_ trackId: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return settledEvents.filter { $0 == trackId }.count
    }
}

section("core in-flight eviction still settles (audit D2)")
do {
    let fetcher = BlockingFetcher()
    let core = CascadeJobCore(configuration: coreConfig(memoCapacity: 4), fetch: fetcher.fetch)
    core.onJobSettled = { fetcher.recordSettled($0) }
    check(core.startJob(trackId: "P", query: query, sources: [.genius],
                        fingerprint: "f", kind: .prefetch), "prefetch job starts")
    check(fetcher.entered.wait(timeout: .now() + 3) == .success, "the fetch is in flight")
    // Evict the in-flight job by shrinking the memo to zero: the
    // prefetch glue counts its concurrency slot by the settle
    // notification, so the drop must still report it — exactly once.
    core.updateMemoCapacity(0)
    check(core.jobKind(trackId: "P") == nil, "the in-flight job was evicted")
    check(fetcher.settledCount("P") == 1,
          "evicting an in-flight job fires its settle notification (no slot leak)")
    fetcher.release.signal()
    Thread.sleep(forTimeInterval: 0.3)
    check(fetcher.settledCount("P") == 1,
          "the evicted job's late arrival does not settle twice")
}

section("core in-flight replacement still settles (audit D2)")
do {
    let fetcher = BlockingFetcher()
    let core = CascadeJobCore(configuration: coreConfig(), fetch: fetcher.fetch)
    core.onJobSettled = { fetcher.recordSettled($0) }
    check(core.startJob(trackId: "P", query: query, sources: [.genius],
                        fingerprint: "f", kind: .prefetch), "prefetch job starts")
    check(fetcher.entered.wait(timeout: .now() + 3) == .success, "the fetch is in flight")
    check(core.startJob(trackId: "P", query: query, sources: [.lrclib],
                        fingerprint: "g", kind: .prefetch),
          "a fingerprint change replaces the in-flight job")
    check(fetcher.settledCount("P") == 1,
          "the replaced in-flight job reported its settle at replacement")
    check(waitSettled(core, "P"), "the replacement job settles")
    check(fetcher.settledCount("P") == 2,
          "the replacement job settles normally (one settle per job)")
    fetcher.release.signal()
}

section("core eviction prefers settled prefetch over playback (audit D3)")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .success(candidate(source: .lrclib))
    let core = CascadeJobCore(configuration: coreConfig(memoCapacity: 2), fetch: fetcher.fetch)
    core.startJob(trackId: "A", query: query, sources: [.lrclib], fingerprint: "f", kind: .prefetch)
    core.startJob(trackId: "B", query: query, sources: [.lrclib], fingerprint: "f", kind: .prefetch)
    _ = waitSettled(core, "A"); _ = waitSettled(core, "B")
    core.startJob(trackId: "C", query: query, sources: [.lrclib], fingerprint: "f", kind: .playback)
    _ = waitSettled(core, "C")
    check(core.jobKind(trackId: "A") == nil, "the oldest settled prefetch job is evicted first")
    check(core.jobKind(trackId: "B") != nil && core.jobKind(trackId: "C") != nil,
          "the newer prefetch job and the playback job survive")
    core.startJob(trackId: "D", query: query, sources: [.lrclib], fingerprint: "f", kind: .prefetch)
    _ = waitSettled(core, "D")
    check(core.jobKind(trackId: "B") == nil, "the remaining settled prefetch job is evicted next")
    check(core.jobKind(trackId: "C") != nil,
          "a settled playback job outlives settled prefetch jobs in eviction")
}

section("core eviction spares in-flight playback (audit D3)")
do {
    let fetcher = BlockingFetcher()
    let core = CascadeJobCore(configuration: coreConfig(memoCapacity: 2), fetch: fetcher.fetch)
    core.startJob(trackId: "S", query: query, sources: [.lrclib], fingerprint: "f", kind: .prefetch)
    check(waitSettled(core, "S"), "settled prefetch job in the memo")
    core.startJob(trackId: "P", query: query, sources: [.genius], fingerprint: "f", kind: .playback)
    check(fetcher.entered.wait(timeout: .now() + 3) == .success, "playback fetch is in flight")
    core.startJob(trackId: "R", query: query, sources: [.lrclib], fingerprint: "f", kind: .prefetch)
    check(core.jobKind(trackId: "S") == nil, "the settled prefetch job was evicted")
    check(core.jobKind(trackId: "P") != nil,
          "the in-flight playback job was NOT evicted by a prefetch start")
    fetcher.release.signal()
    check(waitSettled(core, "P"), "the spared playback job settles")
}

section("core cancelInFlightPlaybackJobs (audit D5)")
do {
    let fetcher = BlockingFetcher()
    let core = CascadeJobCore(configuration: coreConfig(), fetch: fetcher.fetch)
    core.onJobSettled = { fetcher.recordSettled($0) }
    core.startJob(trackId: "old", query: query, sources: [.genius], fingerprint: "f", kind: .playback)
    check(fetcher.entered.wait(timeout: .now() + 3) == .success, "old track's fetch is in flight")
    core.startJob(trackId: "next", query: query, sources: [.genius], fingerprint: "f", kind: .prefetch)
    check(fetcher.entered.wait(timeout: .now() + 3) == .success, "prefetch fetch is in flight")
    core.startJob(trackId: "now", query: query, sources: [.lrclib], fingerprint: "f", kind: .playback)
    check(waitSettled(core, "now"), "the new track's job settles")
    core.cancelInFlightPlaybackJobs(exceptTrackId: "now")
    check(core.jobKind(trackId: "old") == nil, "the previous track's in-flight playback job is cancelled")
    check(fetcher.settledCount("old") == 1, "the cancelled job reported its settle")
    check(core.jobKind(trackId: "next") != nil, "an in-flight prefetch job is not a playback job: kept")
    check(core.jobKind(trackId: "now") != nil, "the current track's job is kept")
    fetcher.release.signal()
    fetcher.release.signal()
}

if failures > 0 {
    FileHandle.standardError.write(Data("\(failures) CascadePrefetch check(s) failed\n".utf8))
    exit(1)
}
print("CascadePrefetch: all checks passed")
