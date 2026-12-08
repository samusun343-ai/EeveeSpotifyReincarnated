import Foundation

// Host test suite for the F3 cascade job: the settings model
// (LyricsCascadeOptions + its UserDefaults/mode-fingerprint wiring),
// the job core (parallel fetch, per-source deadlines, channel-A
// determination, memo/generation discipline, rate-limit cooldown),
// and the core+merger integration the delivery path performs.
//
// Host substitutes, following the CascadeMerge suite's pattern:
// - `LyricsDto` and the protobuf message types are stand-ins with the
//   real types' field shapes, so the F2 adapters/merger compile and
//   run against their real interfaces.
// - `UserDefaults.lyricsSource` is backed by a plain variable (the
//   real accessor is a defaults read; only its value matters here).
// - `UserDefaults.lyricsOptions` is pinned to the same values the
//   CascadeMerge suite uses.
// The delivery routing itself (lyricsResponseData) is not host
// compilable — it sits behind the session hooks and the real protobuf
// runtime — so scenario (a) (cascade OFF = F1 behavior) is covered by
// the defaults/fingerprint checks here plus the single `if enabled`
// gate in the routing, and is stated as such in the F3 report.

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

// MARK: - Fixtures

let lineTexts = ["first line here", "second line now", "third line end"]
let lineOffsets = [1_000, 5_000, 9_000]
let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)

/// The official response as a stub protobuf value: text present,
/// not time-synchronized (the F0-measured common incomplete case).
func officialBase(trackId: String, synced: Bool) -> CascadeLyrics {
    var data = LyricsData()
    data.timeSynchronized = synced
    data.providedBy = "Spotify"
    data.lines = lineTexts.map { LyricsLine(offsetMs: 0, content: $0) }
    return CascadeLyrics.official(trackId: trackId, lyrics: Lyrics(data: data), fetchedAt: fetchedAt)
}

func syncedDto(source: LyricsSource) -> LyricsDto {
    LyricsDto(
        lines: zip(lineTexts, lineOffsets).map { LyricsLineDto(content: $0.0, offsetMs: $0.1) },
        timeSynced: true,
        romanization: .original,
        providerCredit: source.description
    )
}

/// Real word sync aligned with the base lines (syllables start 50ms
/// into each line, so re-anchoring shifts are a uniform -50ms).
func alignedKaraoke() -> KaraokeLyricsDto {
    let lines = zip(lineTexts, lineOffsets).map { text, start -> KaraokeLineDto in
        let words = text.split(separator: " ").map(String.init)
        let syllables = words.enumerated().map { index, word in
            KaraokeSyllableDto(
                text: word,
                startMs: start + 50 + index * 100,
                endMs: start + 50 + (index + 1) * 100,
                isPartOfWord: false
            )
        }
        return KaraokeLineDto(syllables: syllables, startMs: start + 50, endMs: start + 350)
    }
    return KaraokeLyricsDto(lines: lines, songWriters: [], providerCode: nil, providerName: "lrc.red")
}

enum TestError: Error {
    case failed
    case rateLimited
}

final class FakeFetcher {
    struct Behavior {
        var delay: TimeInterval = 0
        var result: Result<CascadeCandidate, Error>
    }

    var behaviors: [LyricsSource: Behavior] = [:]
    private let lock = NSLock()
    private(set) var calls: [LyricsSource] = []

    func fetch(source: LyricsSource, query: LyricsSearchQuery) throws -> CascadeCandidate {
        lock.lock()
        calls.append(source)
        let behavior = behaviors[source]
        lock.unlock()
        guard let behavior else { throw TestError.failed }
        if behavior.delay > 0 { Thread.sleep(forTimeInterval: behavior.delay) }
        return try behavior.result.get()
    }

    func callCount(_ source: LyricsSource) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0 == source }.count
    }
}

func candidate(source: LyricsSource, dto: LyricsDto?, karaoke: KaraokeLyricsDto?) -> CascadeCandidate {
    CascadeCandidate(source: LyricsSourceID(source), fetchedAt: Date(), dto: dto, karaoke: karaoke)
}

func testConfig(sourceDeadlines: [LyricsSource: TimeInterval] = [:]) -> CascadeJobCore.Configuration {
    CascadeJobCore.Configuration(
        sourceDeadlines: sourceDeadlines,
        channelADeadline: 3,
        wordSyncDeadline: 5,
        rateLimitCooldown: 60,
        memoCapacity: 8
    )
}

let query = LyricsSearchQuery(title: "Song", primaryArtist: "Artist", spotifyTrackId: "track")

// MARK: - Settings model: defaults (U3) and identity

section("settings defaults and fingerprint")
check(LyricsCascadeOptions.defaultValue.enabled == false, "cascade defaults to OFF (U3)")
check(
    LyricsCascadeOptions.defaultValue.sources == [.spicylyrics, .lrcRed, .liriQo, .lrclib, .petit, .genius],
    "default source order is the design's capability order"
)
check(
    LyricsCascadeOptions(enabled: true, orderedSources: [4, 1, 1, 99, 7]).sources == [.lrclib, .lrcRed],
    "stored raw values resolve with notReplaced/invalid/duplicates dropped"
)

// UserDefaults round trip through the real @UserDefault wiring.
UserDefaults.lyricsCascade = LyricsCascadeOptions(enabled: true, orderedSources: [1, 7])
check(UserDefaults.lyricsCascade == LyricsCascadeOptions(enabled: true, orderedSources: [1, 7]),
      "lyricsCascade survives a UserDefaults round trip")
UserDefaults.standard.removeObject(forKey: "lyricsCascade")
check(UserDefaults.lyricsCascade == LyricsCascadeOptions.defaultValue,
      "lyricsCascade falls back to the default when unset")

// MARK: - Scenario (d): U2 separation and the mode fingerprint

section("U2 separation")
lyricsSourceStorage = .genius
UserDefaults.lyricsCascade = LyricsCascadeOptions(enabled: true, orderedSources: [LyricsSource.lrclib.rawValue])
let fingerprintOn = UserDefaults.lyricsModeFingerprint
lyricsSourceStorage = .petit
check(UserDefaults.lyricsModeFingerprint == fingerprintOn,
      "cascade ON: mode fingerprint ignores the single-source selection")
UserDefaults.lyricsCascade = LyricsCascadeOptions(enabled: true, orderedSources: [LyricsSource.lrcRed.rawValue])
check(UserDefaults.lyricsModeFingerprint != fingerprintOn,
      "cascade ON: mode fingerprint follows the cascade configuration")
UserDefaults.lyricsCascade = LyricsCascadeOptions(enabled: false, orderedSources: [LyricsSource.lrclib.rawValue])
let fingerprintOff = UserDefaults.lyricsModeFingerprint
lyricsSourceStorage = .genius
check(UserDefaults.lyricsModeFingerprint != fingerprintOff,
      "cascade OFF: mode fingerprint tracks the single-source selection")
check(fingerprintOff.hasPrefix("single/"), "cascade OFF: single-source identity")
UserDefaults.standard.removeObject(forKey: "lyricsCascade")
lyricsSourceStorage = .spicylyrics

// The job fetches only the cascade list, never the selected source.
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .init(result: .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)))
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    let options = LyricsCascadeOptions(enabled: true, orderedSources: [LyricsSource.lrclib.rawValue])
    lyricsSourceStorage = .genius
    core.startJob(trackId: "u2", query: query, sources: options.sources, fingerprint: options.fingerprint)
    _ = core.waitForChannelA(trackId: "u2", base: officialBase(trackId: "u2", synced: false), holdUntil: Date().addingTimeInterval(2))
    check(fetcher.calls == [.lrclib], "cascade ON: only cascade-list sources are fetched (selected source ignored)")
    lyricsSourceStorage = .spicylyrics
}

// MARK: - Settings UI editing semantics

section("settings editing")
do {
    var options = LyricsCascadeOptions(enabled: true, orderedSources: [
        LyricsSource.lrclib.rawValue, LyricsSource.genius.rawValue
    ])
    check(options.displayRows == [.lrclib, .genius, .spicylyrics, .lrcRed, .liriQo, .petit],
          "display rows: participants in order, then the rest in picker order")
    options.setSource(.petit, included: true)
    check(options.sources == [.lrclib, .genius, .petit], "toggling a source on appends it")
    options.setSource(.lrclib, included: false)
    check(options.sources == [.genius, .petit], "toggling a source off removes it")
    options.moveDisplayRows(fromOffsets: IndexSet(integer: 0), toOffset: 2)
    check(options.sources == [.petit, .genius], "dragging reorders the participants")
    let rowsBefore = options.displayRows
    options.moveDisplayRows(fromOffsets: IndexSet(integer: rowsBefore.count - 1), toOffset: 0)
    check(options.sources == [.petit, .genius],
          "dragging a non-participant does not include it or reorder participants")
}

// MARK: - Scenario (b): only the missing components are filled

section("fill only what is missing")
do {
    let fetcher = FakeFetcher()
    // Rank 1 lands after rank 2, so the channel-A determination (which
    // only waits on rank 1 here) returns with both results in hand.
    fetcher.behaviors[.lrclib] = .init(delay: 0.15, result: .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)))
    fetcher.behaviors[.lrcRed] = .init(result: .success(candidate(source: .lrcRed, dto: nil, karaoke: alignedKaraoke())))
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    let base = officialBase(trackId: "b", synced: false)
    check(base.hasText && !base.hasLineSync, "fixture: official base has text only")
    core.startJob(trackId: "b", query: query, sources: [.lrclib, .lrcRed], fingerprint: "b")
    let arrived = core.waitForChannelA(trackId: "b", base: base, holdUntil: Date().addingTimeInterval(2))
    let merged = CascadeMerger.merge(base: base, candidates: arrived)
    check(merged.provenance[.text]?.source == .spotifyOfficial, "text stays the official one")
    check(merged.provenance[.lineSync]?.source == .lrclib, "line sync filled from rank 1")
    check(merged.provenance[.wordSync]?.source == .lrcRed, "word sync filled from rank 2")
    check(merged.lines.map(\.offsetMs) == lineOffsets.map { Optional($0) }, "merged lines carry the filled offsets")
    check(merged.credits.first == "Spotify", "official credit leads (§4.13)")
}

// MARK: - Scenario (c): every source fails — the official part stands

section("all sources fail")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .init(result: .failure(TestError.failed))
    fetcher.behaviors[.lrcRed] = .init(result: .failure(TestError.failed))
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    let base = officialBase(trackId: "c", synced: false)
    core.startJob(trackId: "c", query: query, sources: [.lrclib, .lrcRed], fingerprint: "c")
    let arrived = core.waitForChannelA(trackId: "c", base: base, holdUntil: Date().addingTimeInterval(2))
    check(arrived.isEmpty, "no candidates when every source fails")
    let merged = CascadeMerger.merge(base: base, candidates: arrived)
    check(merged.hasText && merged.provenance[.text]?.source == .spotifyOfficial,
          "official text still delivered when every source fails")
    check(core.failures(trackId: "c").count == 2, "both failures recorded per source")

    let emptyBase = CascadeLyrics(trackId: "c2")
    core.startJob(trackId: "c2", query: query, sources: [.lrclib], fingerprint: "c")
    let arrived2 = core.waitForChannelA(trackId: "c2", base: emptyBase, holdUntil: Date().addingTimeInterval(2))
    let merged2 = CascadeMerger.merge(base: emptyBase, candidates: arrived2)
    check(!merged2.hasText, "no official + all sources failed = no text (caller falls back)")
}

// MARK: - Parallel fetch and per-source deadlines

section("parallel fetch")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .init(delay: 0.4, result: .success(candidate(source: .lrclib, dto: nil, karaoke: nil)))
    fetcher.behaviors[.lrcRed] = .init(delay: 0.4, result: .success(candidate(source: .lrcRed, dto: syncedDto(source: .lrcRed), karaoke: nil)))
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    let base = officialBase(trackId: "p", synced: false)
    let started = Date()
    core.startJob(trackId: "p", query: query, sources: [.lrclib, .lrcRed], fingerprint: "p")
    let arrived = core.waitForChannelA(trackId: "p", base: base, holdUntil: Date().addingTimeInterval(2))
    let elapsed = Date().timeIntervalSince(started)
    check(arrived.count == 2, "both sources arrived")
    check(elapsed < 0.75, "fetches ran in parallel (elapsed \(String(format: "%.2f", elapsed))s for two 0.4s fetches)")
}

section("per-source deadline")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrcRed] = .init(delay: 1.2, result: .success(candidate(source: .lrcRed, dto: syncedDto(source: .lrcRed), karaoke: nil)))
    fetcher.behaviors[.lrclib] = .init(delay: 0.05, result: .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)))
    let config = testConfig(sourceDeadlines: [.lrcRed: 0.3, .lrclib: 1.0])
    let core = CascadeJobCore(configuration: config, fetch: fetcher.fetch)
    let base = officialBase(trackId: "d", synced: false)
    let started = Date()
    core.startJob(trackId: "d", query: query, sources: [.lrcRed, .lrclib], fingerprint: "d")
    let arrived = core.waitForChannelA(trackId: "d", base: base, holdUntil: Date().addingTimeInterval(2.5))
    let elapsed = Date().timeIntervalSince(started)
    check(arrived.count == 1 && arrived.first?.source == .lrclib,
          "determination did not wait for the slow rank-1 source past its deadline")
    check(elapsed < 1.0, "delivery hold ended at the deadline, not the arrival (elapsed \(String(format: "%.2f", elapsed))s)")
    Thread.sleep(forTimeInterval: 1.2)
    check(core.candidates(trackId: "d", timelyOnly: false).count == 2,
          "late arrival is kept in the memo for channel B")
    check(core.candidates(trackId: "d", timelyOnly: true).count == 1,
          "late arrival never enters a channel-A candidate set")
}

// MARK: - Dedupe, generation and fingerprint discipline (§4.12)

section("job discipline")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.lrclib] = .init(delay: 0.3, result: .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)))
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    check(core.startJob(trackId: "A", query: query, sources: [.lrclib], fingerprint: "f"),
          "first job starts")
    check(!core.startJob(trackId: "A", query: query, sources: [.lrclib], fingerprint: "f"),
          "same track + fingerprint does not refetch (memo)")
    check(core.startJob(trackId: "A", query: query, sources: [.lrclib], fingerprint: "g"),
          "a fingerprint change replaces the job")
    core.advanceGeneration()
    check(core.startJob(trackId: "B", query: query, sources: [.lrclib], fingerprint: "g"),
          "next track starts its own job")
    Thread.sleep(forTimeInterval: 0.6)
    check(core.candidates(trackId: "A", timelyOnly: false).count == 1,
          "the replaced job's late arrival was dropped; the current job's landed")
    check(fetcher.callCount(.lrclib) == 3, "fetches: A(f), A(g), B — the deduped start fetched nothing")
    check(core.candidates(trackId: "B", timelyOnly: false).count == 1,
          "track B holds only its own result (no cross-track contamination)")
}

// MARK: - Rate-limit cooldown (§4.7)

section("rate-limit cooldown")
do {
    let fetcher = FakeFetcher()
    fetcher.behaviors[.genius] = .init(result: .failure(TestError.rateLimited))
    fetcher.behaviors[.lrclib] = .init(result: .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)))
    let core = CascadeJobCore(
        configuration: testConfig(),
        isRateLimitError: { ($0 as? TestError) == .rateLimited },
        fetch: fetcher.fetch
    )
    core.startJob(trackId: "r1", query: query, sources: [.genius, .lrclib], fingerprint: "r")
    _ = core.waitForChannelA(trackId: "r1", base: officialBase(trackId: "r1", synced: false), holdUntil: Date().addingTimeInterval(2))
    core.startJob(trackId: "r2", query: query, sources: [.genius, .lrclib], fingerprint: "r")
    _ = core.waitForChannelA(trackId: "r2", base: officialBase(trackId: "r2", synced: false), holdUntil: Date().addingTimeInterval(2))
    check(fetcher.callCount(.genius) == 1, "rate-limited source is not started again during its cooldown")
    check(core.failures(trackId: "r2").contains { $0.source == .genius && $0.isRateLimit },
          "the cooldown is recorded as the source's failure for the new job")
    check(core.candidates(trackId: "r2", timelyOnly: false).count == 1,
          "other sources are unaffected by one source's cooldown")
}

// MARK: - Word-sync re-harvest on promotion (audit B-1)

/// A fetcher whose per-source result can change between calls — the
/// shallow prefetch returns no karaoke, the re-harvest returns it.
final class ScriptedFetcher {
    var scripts: [LyricsSource: [Result<CascadeCandidate, Error>]] = [:]
    private let lock = NSLock()
    private(set) var calls: [LyricsSource] = []

    func fetch(source: LyricsSource, query: LyricsSearchQuery) throws -> CascadeCandidate {
        lock.lock()
        calls.append(source)
        let index = calls.filter { $0 == source }.count - 1
        let script = scripts[source] ?? []
        lock.unlock()
        guard index < script.count else { throw TestError.failed }
        return try script[index].get()
    }

    func callCount(_ source: LyricsSource) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0 == source }.count
    }
}

func waitSettled(_ core: CascadeJobCore, _ trackId: String, timeout: TimeInterval = 3) {
    let deadline = Date().addingTimeInterval(timeout)
    while !core.isSettled(trackId: trackId) && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
}

section("re-harvest on promotion (B-1)")
do {
    let fetcher = ScriptedFetcher()
    // lrcRed was harvested shallow (no karaoke); the re-harvest at
    // promotion brings its word sync. LRCLIB carried karaoke from
    // the start and must not be refetched.
    fetcher.scripts[.lrcRed] = [
        .success(candidate(source: .lrcRed, dto: syncedDto(source: .lrcRed), karaoke: nil)),
        .success(candidate(source: .lrcRed, dto: syncedDto(source: .lrcRed), karaoke: alignedKaraoke()))
    ]
    fetcher.scripts[.lrclib] = [
        .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: alignedKaraoke()))
    ]
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "h1", query: query, sources: [.lrcRed, .lrclib], fingerprint: "h", kind: .prefetch)
    waitSettled(core, "h1")
    check(core.isSettled(trackId: "h1"), "B-1: shallow job settled")
    check(core.refetchMissingKaraoke(trackId: "h1", query: query, fingerprint: "h"),
          "B-1: promotion restarts the karaoke-less source")
    waitSettled(core, "h1")
    check(fetcher.callCount(.lrcRed) == 2, "B-1: only the karaoke-less source was refetched")
    check(fetcher.callCount(.lrclib) == 1, "B-1: a source already holding karaoke is not refetched")
    let lrcRed = core.candidates(trackId: "h1", timelyOnly: false).first { $0.source == .lrcRed }
    check(lrcRed?.karaoke != nil, "B-1: the re-harvested candidate now carries word sync")
    check(!core.refetchMissingKaraoke(trackId: "h1", query: query, fingerprint: "h"),
          "B-1: nothing missing — a second re-harvest starts nothing")
    check(fetcher.callCount(.lrcRed) == 2, "B-1: no extra fetch once karaoke is in")
}

section("re-harvest failure keeps the earlier result (B-1)")
do {
    let fetcher = ScriptedFetcher()
    fetcher.scripts[.lrcRed] = [
        .success(candidate(source: .lrcRed, dto: syncedDto(source: .lrcRed), karaoke: nil)),
        .failure(TestError.failed)
    ]
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "h2", query: query, sources: [.lrcRed], fingerprint: "h", kind: .prefetch)
    waitSettled(core, "h2")
    check(core.refetchMissingKaraoke(trackId: "h2", query: query, fingerprint: "h"),
          "B-1: re-harvest starts for the karaoke-less source")
    waitSettled(core, "h2")
    let kept = core.candidates(trackId: "h2", timelyOnly: false)
    check(kept.count == 1 && kept.first?.dto != nil,
          "B-1: a failed re-harvest keeps the source's earlier result")
    check(core.failures(trackId: "h2").isEmpty,
          "B-1: a failed re-harvest is not recorded as a fetch failure")
}

section("re-harvest latches after one full-depth round (device log 2026-12-08-1034)")
do {
    let fetcher = ScriptedFetcher()
    // The source's full-depth fetch still has no karaoke (the
    // abridged-base shape: line sync only, nothing to harvest).
    // The device log showed the promotion path restarting the
    // same refetch on every playback state change — three
    // identical rounds inside 2.5s for one track. One full-depth
    // round per job is definitive and must latch.
    fetcher.scripts[.lrclib] = [
        .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)),
        .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)),
        .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil))
    ]
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "h3", query: query, sources: [.lrclib], fingerprint: "h", kind: .playback)
    waitSettled(core, "h3")
    check(core.refetchMissingKaraoke(trackId: "h3", query: query, fingerprint: "h"),
          "latch: the first promotion re-harvests the karaoke-less source")
    waitSettled(core, "h3")
    check(fetcher.callCount(.lrclib) == 2, "latch: the re-harvest ran exactly one extra fetch")
    check(!core.refetchMissingKaraoke(trackId: "h3", query: query, fingerprint: "h"),
          "latch: a second promotion starts nothing — the source's karaoke state is settled for this job")
    check(fetcher.callCount(.lrclib) == 2, "latch: no third fetch")
}

section("re-harvest latch also holds when the refetch fails (device log 2026-12-08-1034)")
do {
    let fetcher = ScriptedFetcher()
    fetcher.scripts[.lrclib] = [
        .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)),
        .failure(TestError.failed)
    ]
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "h4", query: query, sources: [.lrclib], fingerprint: "h", kind: .playback)
    waitSettled(core, "h4")
    check(core.refetchMissingKaraoke(trackId: "h4", query: query, fingerprint: "h"),
          "latch: re-harvest starts for the karaoke-less source")
    waitSettled(core, "h4")
    check(!core.refetchMissingKaraoke(trackId: "h4", query: query, fingerprint: "h"),
          "latch: a failed re-harvest is not retried by the next promotion")
    check(fetcher.callCount(.lrclib) == 2, "latch: the failed re-harvest is not repeated")
}

// MARK: - Promotion merge adopts lineSync under the revised gate (device log 2026-12-08-2146)

section("promotion merge adopts lineSync on an abridged base (2146)")
do {
    // The Our Memories shape, synthetic: the rank-1 text record is
    // the ABRIDGED edition (the two sung refrains are missing), the
    // donor carries the full edition. The word-stream metrics land
    // in the measured region — recall 1.000, precision 0.800,
    // coverage 1.000 — where the pre-revision gate refused the
    // donor's line sync on precision alone. The 2026-12-08-2146
    // device log showed the delivery merge AND the post-promotion
    // re-merge both printing that refusal; S21 pins the merger
    // alone, this section pins the same pair through the job core's
    // promotion path (start as prefetch, promote, re-harvest,
    // re-merge over the full candidate set — the sequence whose
    // decisions the log recorded twice).
    let donorLines: [(Int, String)] = [
        (1_000, "alpha bravo charlie delta echo"),
        (6_000, "foxtrot golf hotel india juliet"),
        (11_000, "kilo lima mike november oscar"),
        (16_000, "papa quebec romeo sierra tango"),
        (21_000, "uniform victor whiskey xray yankee"),
        (26_000, "zulu apple banana cherry dragon"),
        (31_000, "eagle falcon gorilla hamster iguana"),
        (36_000, "jaguar koala lemur monkey narwhal"),
        (41_000, "kilo lima mike november oscar"),
        (46_000, "papa quebec romeo sierra tango")
    ]
    let baseTexts = donorLines.prefix(8).map { $0.1 }
    let textDto = LyricsDto(
        lines: baseTexts.map { LyricsLineDto(content: $0, offsetMs: nil) },
        timeSynced: false,
        romanization: .original,
        providerCredit: "lrc.red"
    )
    let syncedDto = LyricsDto(
        lines: donorLines.map { LyricsLineDto(content: $0.1, offsetMs: $0.0) },
        timeSynced: true,
        romanization: .original,
        providerCredit: "LRCLIB"
    )
    // The fixture really is the abridged-base shape: full recall and
    // coverage, precision below the wordSync threshold.
    let assessment = CascadeMerger.assessIdentity(
        base: baseTexts.map { CascadeLine(content: $0, offsetMs: nil) },
        donorLines: syncedDto.lines.map {
            CascadeMerger.DonorLine(text: $0.content, startMs: $0.offsetMs, words: nil)
        }
    )
    check(assessment.recall >= 0.95 && assessment.coverage >= 0.90 && assessment.precision < 0.95,
          "2146: fixture metrics are the abridged-base region (recall \(assessment.recall), precision \(assessment.precision), coverage \(assessment.coverage))")
    check(CascadeMerger.identityRejection(assessment, requireResidual: true)?.contains("precision") == true,
          "2146: the wordSync flavour of the gate still refuses this pair on precision — unchanged by design")

    let fetcher = ScriptedFetcher()
    fetcher.scripts[.lrcRed] = [
        .success(candidate(source: .lrcRed, dto: textDto, karaoke: nil)),
        .success(candidate(source: .lrcRed, dto: textDto, karaoke: nil))
    ]
    fetcher.scripts[.lrclib] = [
        .success(candidate(source: .lrclib, dto: syncedDto, karaoke: nil)),
        .success(candidate(source: .lrclib, dto: syncedDto, karaoke: nil))
    ]
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "om1", query: query, sources: [.lrcRed, .lrclib], fingerprint: "om", kind: .prefetch)
    waitSettled(core, "om1")

    func orderedCandidates() -> [CascadeCandidate] {
        let all = core.candidates(trackId: "om1", timelyOnly: false)
        return [.lrcRed, .lrclib].compactMap { source in all.first { $0.source == LyricsSourceID(source) } }
    }
    func checkMerge(_ report: CascadeMergeReport, _ label: String) {
        check(report.lyrics.provenance[.text]?.source == .lrcRed,
              "\(label): the abridged text record is the base")
        check(report.lyrics.hasLineSync && report.lyrics.provenance[.lineSync]?.source == .lrclib,
              "\(label): lineSync is adopted from the full-edition donor under the revised gate")
        check(report.lyrics.lines.map { $0.offsetMs } == donorLines.prefix(8).map { Optional($0.0) },
              "\(label): every base line takes the matching donor line's start")
        let lineSyncRejection = report.decisions.first {
            $0.component == .lineSync && $0.source == .lrclib && $0.outcome != .adopted
        }
        check(lineSyncRejection == nil,
              "\(label): no lineSync rejection is recorded for the donor (got \(String(describing: lineSyncRejection)))")
        check(!report.decisions.contains {
            if case .rejected(let reason) = $0.outcome {
                return reason.contains("precision") && $0.component == .lineSync
                    || reason == "base has no line sync to re-anchor to"
            }
            return false
        }, "\(label): neither the precision refusal nor the old chain rejection appears in the decisions")
    }

    let delivered = CascadeMerger.mergeWithReport(base: CascadeLyrics(trackId: "om1"),
                                                  candidates: orderedCandidates())
    checkMerge(delivered, "2146 delivery merge")

    check(core.refetchMissingKaraoke(trackId: "om1", query: query, fingerprint: "om"),
          "2146: promotion re-harvests (no source carries karaoke)")
    waitSettled(core, "om1")
    let republished = CascadeMerger.mergeWithReport(base: CascadeLyrics(trackId: "om1"),
                                                    candidates: orderedCandidates())
    checkMerge(republished, "2146 post-promotion merge")
}

// MARK: - Late word sync from a lower source still lands (user rule R3, 2026-12-08)

section("late word sync from a lower source (R3)")
do {
    let fetcher = FakeFetcher()
    // Rank 1 answers at once with line sync only; rank 2's word sync
    // lands after the channel-A determination — the delivery for the
    // stock view is already decided by then, but the job keeps the
    // late candidate and the channel-B supply merge (the glue's
    // `supplyChannelB`, which merges the full, non-timely candidate
    // set over the remembered base) adopts it.
    fetcher.behaviors[.lrclib] = .init(result: .success(candidate(source: .lrclib, dto: syncedDto(source: .lrclib), karaoke: nil)))
    fetcher.behaviors[.lrcRed] = .init(delay: 0.8, result: .success(candidate(source: .lrcRed, dto: nil, karaoke: alignedKaraoke())))
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    let base = officialBase(trackId: "r3", synced: false)
    check(base.hasText && !base.hasLineSync, "fixture: official base has text only")
    core.startJob(trackId: "r3", query: query, sources: [.lrclib, .lrcRed], fingerprint: "r3")
    let timely = core.waitForChannelA(trackId: "r3", base: base, holdUntil: Date().addingTimeInterval(2))
    let delivered = CascadeMerger.merge(base: base, candidates: timely)
    check(delivered.hasLineSync && delivered.provenance[.lineSync]?.source == .lrclib,
          "R3: the timely delivery carries rank 1's line sync")
    check(!delivered.hasWordSync, "R3: the timely delivery has no word sync yet (rank 2 still in flight)")
    waitSettled(core, "r3")
    check(core.isSettled(trackId: "r3"), "R3: the job settled after the late arrival")
    check(core.wordSyncWindowIsOpen(trackId: "r3"), "R3: the word-sync window is still open for the late supply")
    let supplied = CascadeMerger.merge(base: base, candidates: core.candidates(trackId: "r3", timelyOnly: false))
    check(supplied.hasWordSync && supplied.provenance[.wordSync]?.source == .lrcRed,
          "R3: the late word sync is adopted from the lower source for channel B")
    check(supplied.karaokeForChannelB().map { !CascadeLyrics.isPseudoWordSync($0) } == true,
          "R3: channel B receives the real word sync, not the line-timing fill")
}

// MARK: - Harvest arrival merges karaoke only (audit A-6)

section("harvest arrival keeps the first fetch's dto (A-6)")
do {
    let fetcher = ScriptedFetcher()
    // The harvest refetch answers with a DIFFERENT dto — a provider
    // may select another record when re-asked — but it carries the
    // karaoke the harvest exists for. Only the karaoke may land;
    // the first fetch's dto, which already delivered, must stand.
    let worseDto = LyricsDto(
        lines: ["wrong one", "wrong two", "wrong three"].map { LyricsLineDto(content: $0, offsetMs: 0) },
        timeSynced: true, romanization: .original, providerCredit: "lrc.red")
    fetcher.scripts[.lrcRed] = [
        .success(candidate(source: .lrcRed, dto: syncedDto(source: .lrcRed), karaoke: nil)),
        .success(candidate(source: .lrcRed, dto: worseDto, karaoke: alignedKaraoke()))
    ]
    let core = CascadeJobCore(configuration: testConfig(), fetch: fetcher.fetch)
    core.startJob(trackId: "a6", query: query, sources: [.lrcRed], fingerprint: "a6", kind: .prefetch)
    waitSettled(core, "a6")
    check(core.refetchMissingKaraoke(trackId: "a6", query: query, fingerprint: "a6"),
          "A-6: harvest starts for the karaoke-less source")
    waitSettled(core, "a6")
    let kept = core.candidates(trackId: "a6", timelyOnly: false).first { $0.source == .lrcRed }
    check(kept?.karaoke != nil, "A-6: the harvested karaoke lands")
    check(kept?.dto?.lines.map(\.content) == lineTexts,
          "A-6: the first fetch's dto stands — the refetch's different dto does not replace it")
    check(kept?.dto?.lines.map(\.offsetMs) == lineOffsets.map { Optional($0) },
          "A-6: the first fetch's line timing stands too")
}

if failures > 0 {
    FileHandle.standardError.write(Data("\(failures) CascadeJob check(s) failed\n".utf8))
    exit(1)
}
print("CascadeJob: all checks passed")
