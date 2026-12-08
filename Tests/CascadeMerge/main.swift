import Foundation

// Host test suite for the F2 cascade component model + merge engine
// (design §4.2/§4.4). Fixtures.json is public-API data fetched during
// F0; UserFixtures.json and C1Fixtures.json are synthetic fixtures
// constructed to reproduce the shapes and gate verdicts of the
// measured sets (the measurements themselves are recorded in the
// project reports, not in this repository).
//
// Host substitutes, following the LyricsProviders suite's pattern:
// - `LyricsDto` is redefined with the real type's exact stored fields,
//   minus `toSpotifyLyricsData` (which needs the protobuf runtime that
//   only exists as an iOS .deb in this repo). The adapters under test
//   touch only these fields.
// - `Lyrics`/`LyricsData`/`LyricsLine`/`LyricsRestriction` are minimal
//   stand-ins with the same property names and types as the generated
//   types in Lyrics.pb.swift, so the official adapter compiles and
//   runs against its real interface.
// - `UserDefaults.lyricsOptions` is pinned to romanization off, which
//   is all `KaraokeLyricsDto.lineSynced(from:)` reads.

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

extension UserDefaults {
    static let lyricsOptions = LyricsOptions(
        romanization: false,
        lrclibUrl: "https://127.0.0.1/api",
        geniusFallback: false,
        showFallbackReasons: false,
        hideOnError: false
    )
}

// The real LyricsRomanization uses CFStringTokenizer, which does not
// exist in Linux Foundation, so it cannot join this suite on a Linux
// host. Romanization is pinned off above and every fixture DTO is
// `.original`, so the inert stand-in below is never exercised either.
enum LyricsRomanization {
    static func prefersJapaneseReadings<S: Sequence>(_ lines: S) -> Bool where S.Element == String { false }
    static func romanizeLine(_ line: String, japanese: Bool) -> String { line }
}

func writeDebugLog(_ value: String) {}

var failures = 0
func check(_ value: Bool, _ message: String) {
    if !value {
        failures += 1
        // stderr: stdout is lost when the final fatalError traps.
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - Fixtures (real F0 data, parsed from Fixtures.json)

struct CascadeFixtureWord { var text: String; var startMs: Int; var endMs: Int }
struct CascadeFixtureLine { var startMs: Int; var text: String; var words: [CascadeFixtureWord] }
struct CascadeFixtureTrack { var name: String; var liriqo: [CascadeFixtureLine]; var lrcRed: [CascadeFixtureLine]; var lrclib: [CascadeFixtureLine] }

let cascadeFixtureTracks: [String: CascadeFixtureTrack] = {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures.json")
    guard let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        fatalError("cannot load Fixtures.json next to main.swift")
    }
    func lines(_ value: Any?) -> [CascadeFixtureLine] {
        (value as? [[String: Any]] ?? []).map { line in
            CascadeFixtureLine(
                startMs: line["start"] as? Int ?? 0,
                text: line["text"] as? String ?? "",
                words: (line["words"] as? [[String: Any]] ?? []).map {
                    CascadeFixtureWord(
                        text: $0["text"] as? String ?? "",
                        startMs: $0["start"] as? Int ?? 0,
                        endMs: $0["end"] as? Int ?? 0
                    )
                }
            )
        }
    }
    return root.mapValues { track in
        let track = track as? [String: Any] ?? [:]
        return CascadeFixtureTrack(
            name: track["name"] as? String ?? "",
            liriqo: lines(track["liriqo"]),
            lrcRed: lines(track["lrcRed"]),
            lrclib: lines(track["lrclib"])
        )
    }
}()

func fixture(_ name: String) -> CascadeFixtureTrack {
    guard let track = cascadeFixtureTracks[name] else {
        fatalError("missing fixture track \(name)")
    }
    return track
}

func syncedDto(_ lines: [CascadeFixtureLine], credit: String) -> LyricsDto {
    LyricsDto(
        lines: lines.map { LyricsLineDto(content: $0.text, offsetMs: $0.startMs) },
        timeSynced: true,
        romanization: .original,
        providerCredit: credit
    )
}

func textOnlyDto(_ lines: [CascadeFixtureLine], credit: String) -> LyricsDto {
    LyricsDto(
        lines: lines.map { LyricsLineDto(content: $0.text, offsetMs: nil) },
        timeSynced: false,
        romanization: .original,
        providerCredit: credit
    )
}

/// Karaoke from fixture word data; nil unless every line has words
/// (a partially word-timed payload is not a wordSync candidate here).
func karaoke(_ lines: [CascadeFixtureLine], credit: String) -> KaraokeLyricsDto? {
    guard lines.allSatisfy({ !$0.words.isEmpty }) else { return nil }
    return KaraokeLyricsDto(
        lines: lines.map { line in
            KaraokeLineDto(
                syllables: line.words.map {
                    KaraokeSyllableDto(text: $0.text, startMs: $0.startMs, endMs: $0.endMs, isPartOfWord: false)
                },
                startMs: line.startMs,
                endMs: line.words.last?.endMs ?? line.startMs
            )
        },
        songWriters: [],
        providerCode: nil,
        providerName: credit
    )
}

func candidate(_ source: LyricsSourceID, dto: LyricsDto?, karaoke: KaraokeLyricsDto?) -> CascadeCandidate {
    CascadeCandidate(source: source, fetchedAt: fetchedAt, dto: dto, karaoke: karaoke)
}

/// A base built through the official adapter from a fixture's line
/// data — the official response itself is not in the fixtures (it
/// needs a Spotify session, F0 report), so a real source's data stands
/// in for its text/lineSync shape, via the real adapter code and the
/// interface-identical protobuf stand-ins above.
func officialBase(_ lines: [CascadeFixtureLine], trackId: String) -> CascadeLyrics {
    var data = LyricsData()
    data.timeSynchronized = true
    data.providedBy = "Spotify"
    data.lines = lines.map { LyricsLine(offsetMs: Int32($0.startMs), content: $0.text) }
    return CascadeLyrics.official(trackId: trackId, lyrics: Lyrics(data: data), fetchedAt: fetchedAt)
}

func decision(_ report: CascadeMergeReport, _ source: LyricsSourceID, _ component: LyricsComponentKind) -> CascadeMergeDecision.Outcome? {
    report.decisions.first { $0.source == source && $0.component == component }?.outcome
}

func rejectionReason(_ report: CascadeMergeReport, _ source: LyricsSourceID, _ component: LyricsComponentKind) -> String? {
    guard case .rejected(let reason)? = decision(report, source, component) else { return nil }
    return reason
}

// MARK: - S1: wordSync adopted onto an official-shaped base; base invariant (§4.4 revised: redistribution)

do {
    let track = fixture("Someone Like You")
    let base = officialBase(track.lrcRed, trackId: "s1")
    check(base.hasText && base.hasLineSync && !base.hasWordSync, "S1: base should start with text+lineSync only")
    let baseOffsets = base.lines.map { $0.offsetMs }

    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"),
                               karaoke: karaoke(track.liriqo, credit: "LiriQo"))]
    )
    let merged = report.lyrics
    check(decision(report, .liriQo, .wordSync) == .adopted, "S1: LiriQo wordSync should be adopted (Someone Like You: C1 recall/precision 1.0, residual p95 5ms)")
    check(merged.hasWordSync && merged.provenance[.wordSync]?.source == .liriQo, "S1: wordSync provenance should be LiriQo")
    check(merged.lines.map { $0.offsetMs } == baseOffsets, "S1: base (official) line offsets must be invariant after wordSync adoption")
    check(merged.lines.map { $0.content } == base.lines.map { $0.content }, "S1: base text must be invariant")
    if let wordSync = merged.wordSync {
        // Redistribution: one output line per base line, syllables are
        // the BASE's words re-timed — texts reconstruct the base lines
        // and starts never run backwards.
        check(wordSync.lines.count == base.lines.count, "S1: redistributed wordSync should have one line per base line")
        var previous = Int.min
        for (index, pair) in zip(wordSync.lines, base.lines).enumerated() {
            let expectedWords = CascadeMerger.lineTokens(pair.1.content).map(CascadeMerger.streamWord).filter { !$0.isEmpty }
            let actualWords = pair.0.syllables.map { CascadeMerger.streamWord($0.text) }
            check(actualWords == expectedWords, "S1: line \(index) syllables should be the base line's own words")
            for syllable in pair.0.syllables {
                check(syllable.startMs >= previous, "S1: syllable starts must be monotonic (line \(index))")
                previous = syllable.startMs
            }
        }
        check(wordSync.lines.first?.syllables.first?.startMs == baseOffsets.first!,
              "S1: the first line's first word should anchor exactly onto the base line start")
    }
    check(merged.provenance[.wordSync]?.note?.contains("redistributed") == true, "S1: provenance note should record the redistribution")
}

// MARK: - S2: wordSync adopted from lrc.red onto an LRCLIB-shaped base (Blinding Lights)

do {
    let track = fixture("Blinding Lights")
    let base = CascadeLyrics.from(
        candidate: candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"), karaoke: nil),
        trackId: "s2"
    )!
    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"),
                               karaoke: karaoke(track.lrcRed, credit: "lrc.red"))]
    )
    check(decision(report, .lrcRed, .wordSync) == .adopted, "S2: lrc.red wordSync should be adopted (Blinding Lights, 37/37 lines, F0 spread 10ms)")
    check(report.lyrics.provenance[.wordSync]?.source == .lrcRed, "S2: wordSync provenance should be lrc.red")
    check(report.lyrics.credits.contains("lrc.red"), "S2: lrc.red credit should be appended (§4.13)")
}

// MARK: - S3: version-mismatched pair — wordSync rejected on word-stream identity (§4.4 revised)

do {
    let track = fixture("Bohemian Rhapsody")
    let base = CascadeLyrics.from(
        candidate: candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"),
                             karaoke: karaoke(track.liriqo, credit: "LiriQo")),
        trackId: "s3"
    )!
    // Base from LiriQo already carries its own wordSync; strip it to
    // model "base with text+lineSync, wordSync missing".
    var stripped = base
    stripped.wordSync = nil
    stripped.provenance[.wordSync] = nil

    let report = CascadeMerger.mergeWithReport(
        base: stripped,
        candidates: [candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"),
                               karaoke: karaoke(track.lrcRed, credit: "lrc.red"))]
    )
    check(!report.lyrics.hasWordSync, "S3: wordSync must NOT be adopted from the version-mismatched lrc.red record (Bohemian Rhapsody, stream identity 0.933 < 0.95)")
    check(rejectionReason(report, .lrcRed, .wordSync)?.contains("word stream") == true,
          "S3: rejection should be the word-stream identity check, got \(String(describing: rejectionReason(report, .lrcRed, .wordSync)))")
}

// MARK: - S4: a one-line wording difference is absorbed by the stream gate — wordSync adopted (§4.4 revised)

do {
    // Under the old positional rule this pair was rejected (Stay, 41
    // vs 41 lines, one line's wording differs). The C1 stream gate
    // measures recall 0.989 / precision 1.0 / residual p95 5ms for
    // it — the same performance with a transcription variant — so
    // the revised §4.4 adopts, and the differing line's words are
    // interpolated by the redistribution like any unanchored words.
    let track = fixture("Stay")
    let base = CascadeLyrics.from(
        candidate: candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"), karaoke: nil),
        trackId: "s4"
    )!
    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"),
                               karaoke: karaoke(track.liriqo, credit: "LiriQo"))]
    )
    check(report.lyrics.hasWordSync, "S4: wordSync should be adopted under C1 despite the one-line wording difference (Stay)")
    check(decision(report, .liriQo, .wordSync) == .adopted, "S4: LiriQo wordSync should be the adopted component")
    check(report.lyrics.wordSync?.lines.count == base.lines.count,
          "S4: redistributed wordSync should cover every base line")
}

// MARK: - S5: lineSync fill skips a count-mismatched candidate and adopts the next (Levitating)

do {
    let track = fixture("Levitating")
    var base = CascadeLyrics(trackId: "s5")
    base.lines = track.liriqo.map { CascadeLine(content: $0.text, offsetMs: nil) }
    base.provenance[.text] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)

    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [
            candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"), karaoke: nil),
            candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"), karaoke: nil),
        ]
    )
    // Levitating × LRCLIB measures precision 0.948 / coverage 0.87:
    // it fails the gate either way, but since the §4.4 revision of
    // 2026-12-08 the lineSync gate no longer reads precision, so
    // the recorded reason is the coverage shortfall. The verdict —
    // rejected, LiriQo adopted next — is unchanged.
    check(rejectionReason(report, .lrclib, .lineSync)?.contains("coverage") == true,
          "S5: LRCLIB should be rejected on base line coverage (Levitating: precision 0.948 no longer gates lineSync, coverage 0.87 < 0.90) (got \(rejectionReason(report, .lrclib, .lineSync) ?? "none"))")
    check(decision(report, .liriQo, .lineSync) == .adopted, "S5: LiriQo lineSync should be adopted after LRCLIB is skipped")
    check(report.lyrics.hasLineSync, "S5: merged result should have lineSync")
    check(report.lyrics.lines.map { $0.offsetMs } == track.liriqo.map { Optional($0.startMs) },
          "S5: adopted offsets should be LiriQo's, line for line")
    check(report.lyrics.provenance[.text]?.source == .spotifyOfficial, "S5: text provenance must stay with the base (never overwritten from below)")
}

// MARK: - S6: lineSync against a text-only base — the residual guard's boundary (Bohemian Rhapsody)

do {
    let track = fixture("Bohemian Rhapsody")
    var base = CascadeLyrics(trackId: "s6")
    base.lines = track.liriqo.map { CascadeLine(content: $0.text, offsetMs: nil) }
    base.provenance[.text] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)

    // lrc.red fails the stream gate outright (identity 0.933), so on
    // its own nothing is adopted.
    let redOnly = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"), karaoke: nil)]
    )
    check(!redOnly.lyrics.hasLineSync, "S6: lrc.red lineSync must be rejected on stream identity (0.933 < 0.95)")

    // LRCLIB is the documented boundary of the revised §4.4: its
    // word stream identifies as the same song (0.963/0.968, coverage
    // 0.964) and only its TIMING is a different edition (residual
    // p95 304s against LiriQo's times) — but a text-only base has no
    // times, so the residual guard cannot apply (the simulation's
    // rule: the guard applies only when both sides are timed), and
    // the lineSync IS adopted with interpolated offsets. The same
    // pair is refused as a wordSync donor in S3/S7, where the base
    // carries times and the guard bites.
    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [
            candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"), karaoke: nil),
            candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"), karaoke: nil),
        ]
    )
    check(report.lyrics.hasLineSync, "S6: LRCLIB lineSync should be adopted onto the untimed base (residual guard inapplicable)")
    check(decision(report, .lrclib, .lineSync) == .adopted, "S6: LRCLIB should be the adopted lineSync source")
    let offsets = report.lyrics.lines.map { $0.offsetMs }
    check(zip(offsets, offsets.dropFirst()).allSatisfy { ($0.0 ?? -1) <= ($0.1 ?? -1) },
          "S6: derived offsets must be non-decreasing")
}

// MARK: - S7: no official response — first candidate becomes the base wholesale

do {
    let track = fixture("Bohemian Rhapsody")
    let report = CascadeMerger.mergeWithReport(
        base: CascadeLyrics(trackId: "s7"),
        candidates: [
            candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"), karaoke: nil),
            candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"),
                      karaoke: karaoke(track.liriqo, credit: "LiriQo")),
            candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"),
                      karaoke: karaoke(track.lrcRed, credit: "lrc.red")),
        ]
    )
    let merged = report.lyrics
    check(merged.hasText && merged.provenance[.text]?.source == .lrclib, "S7: LRCLIB should become the base (text)")
    check(merged.hasLineSync && merged.provenance[.lineSync]?.source == .lrclib, "S7: LRCLIB's lineSync comes with the base adoption")
    check(merged.lines.count == track.lrclib.count, "S7: base lines should be LRCLIB's 56")
    check(!merged.hasWordSync, "S7: wordSync stays missing — both karaoke candidates fail the C1 identity gate against the adopted base (Bohemian Rhapsody edition mix), all-or-nothing")
}

// MARK: - S8: lineSync adopted under C1 despite a one-line wording difference (Stay, §4.4 revised)

do {
    // The lineSync counterpart of S4: the same pair the positional
    // rule rejected now passes the stream gate, and the offsets are
    // derived per base line — text-matched lines take the donor's
    // starts exactly, the one differing line interpolates.
    let track = fixture("Stay")
    var base = CascadeLyrics(trackId: "s8")
    base.lines = track.lrcRed.map { CascadeLine(content: $0.text, offsetMs: nil) }
    base.provenance[.text] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)

    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"), karaoke: nil)]
    )
    check(report.lyrics.hasLineSync, "S8: lineSync should be adopted under C1 (Stay, stream identity 0.989/1.0)")
    check(decision(report, .liriQo, .lineSync) == .adopted, "S8: LiriQo lineSync should be adopted")
    let offsets = report.lyrics.lines.map { $0.offsetMs }
    check(zip(offsets, offsets.dropFirst()).allSatisfy { ($0.0 ?? -1) <= ($0.1 ?? -1) },
          "S8: derived offsets must be non-decreasing")
    let exact = zip(offsets, track.liriqo).filter { $0.0 == $0.1.startMs }.count
    check(exact >= 35, "S8: most lines should take the donor's exact starts (got \(exact) of 41; the wording-different lines interpolate)")
}

// MARK: - S9: the residual guard — inconsistent line timing rejected, uniform shift adopted (synthetic)

do {
    let texts = ["first line here", "second line here", "third line here"]
    var base = CascadeLyrics(trackId: "s9")
    base.lines = zip(texts, [10_000, 20_000, 30_000]).map { CascadeLine(content: $0.0, offsetMs: $0.1) }
    base.lineSynced = true
    base.provenance[.text] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)
    base.provenance[.lineSync] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)

    func syntheticKaraoke(starts: [Int]) -> KaraokeLyricsDto {
        KaraokeLyricsDto(
            lines: zip(texts, starts).map { text, start in
                KaraokeLineDto(
                    syllables: text.split(separator: " ").enumerated().map { index, word in
                        KaraokeSyllableDto(
                            text: String(word),
                            startMs: start + index * 400,
                            endMs: start + index * 400 + 300,
                            isPartOfWord: false
                        )
                    },
                    startMs: start,
                    endMs: start + 1_500
                )
            },
            songWriters: [],
            providerCode: nil,
            providerName: "Synthetic"
        )
    }

    // Progressive drift: line drifts 0 / 0 / +15000 → residual p95
    // 15000 > 1000 (the median drift is removed first, so this is
    // the lines DISAGREEING, not a uniform offset).
    let drift = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: nil, karaoke: syntheticKaraoke(starts: [10_000, 20_000, 45_000]))]
    )
    check(!drift.lyrics.hasWordSync, "S9: wordSync with inconsistent per-line timing must be rejected (different performance)")
    check(rejectionReason(drift, .liriQo, .wordSync)?.contains("residual p95") == true,
          "S9: rejection should name the residual p95, got \(String(describing: rejectionReason(drift, .liriQo, .wordSync)))")

    // Uniform +30s shift: residuals are all 0 once the median is
    // removed → adopted, redistributed onto the base's line starts.
    let uniform = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: nil, karaoke: syntheticKaraoke(starts: [40_000, 50_000, 60_000]))]
    )
    check(uniform.lyrics.hasWordSync, "S9: wordSync with a uniform shift should be adopted (the residual guard removes it)")
    check(uniform.lyrics.wordSync?.lines.map { $0.startMs } == [10_000, 20_000, 30_000],
          "S9: redistributed lines should start at the base offsets")
    check(uniform.lyrics.wordSync?.lines.first?.syllables.first?.startMs == 10_000,
          "S9: first syllable should be re-anchored to the base line start")
}

// MARK: - S10: a base line the donor cannot anchor is interpolated, the rest is real (synthetic)

do {
    // 20 lines × 4 words. The donor sings the same song but its line
    // 9 carries four words that appear nowhere in the base, so that
    // line has no anchor: stream identity is exactly 0.95/0.95 and
    // coverage 19/20 — inside C1 — and the line's words are placed
    // at its line start (the pseudo treatment), recorded in the note.
    let lineCount = 20
    let oddLine = 9
    var base = CascadeLyrics(trackId: "s10")
    base.lines = (0..<lineCount).map { index in
        CascadeLine(content: "line\(index) alpha beta gamma", offsetMs: 10_000 + index * 10_000)
    }
    base.lineSynced = true
    base.provenance[.text] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)
    base.provenance[.lineSync] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)

    let karaokeDto = KaraokeLyricsDto(
        lines: (0..<lineCount).map { index in
            let start = 10_000 + index * 10_000
            let words = index == oddLine
                ? ["zzzz", "yyyy", "xxxx", "wwww"]
                : ["line\(index)", "alpha", "beta", "gamma"]
            return KaraokeLineDto(
                syllables: words.enumerated().map { wordIndex, word in
                    KaraokeSyllableDto(
                        text: word,
                        startMs: start + wordIndex * 400,
                        endMs: start + wordIndex * 400 + 300,
                        isPartOfWord: false
                    )
                },
                startMs: start,
                endMs: start + 1_900
            )
        },
        songWriters: [],
        providerCode: nil,
        providerName: "Synthetic"
    )

    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: nil, karaoke: karaokeDto)]
    )
    check(report.lyrics.hasWordSync, "S10: wordSync should be adopted (identity exactly at the C1 thresholds)")
    let adopted = report.lyrics.wordSync
    check(adopted?.lines.count == lineCount, "S10: redistributed wordSync should cover every base line")
    let pseudoLine = adopted?.lines[oddLine]
    let oddStarts = pseudoLine?.syllables.map { $0.startMs } ?? []
    check(oddStarts.count == 4 && zip(oddStarts, oddStarts.dropFirst()).allSatisfy { $0.0 < $0.1 }
          && oddStarts.allSatisfy { $0 > 91_200 && $0 < 110_000 },
          "S10: the unanchored line's words should be interpolated between the neighbouring lines' timing (got \(oddStarts))")
    check(pseudoLine?.plainText == "line\(oddLine) alpha beta gamma",
          "S10: the unanchored line should carry the BASE line's text, not the donor's")
    check(adopted?.lines[0].syllables.map { $0.startMs } == [10_000, 10_400, 10_800, 11_200],
          "S10: anchored lines keep the donor's real word timing, re-anchored")
    check(report.lyrics.provenance[.wordSync]?.note?.contains("unanchored lines: \(oddLine)") == true,
          "S10: provenance note should record the unanchored line, got \(String(describing: report.lyrics.provenance[.wordSync]?.note))")
}

// MARK: - S11: official adapter judgments (text / lineSync / restriction)

do {
    let track = fixture("Someone Like You")

    let complete = officialBase(track.lrcRed, trackId: "s11")
    check(complete.hasText && complete.hasLineSync, "S11: synced official-shaped data should yield text+lineSync")
    check(complete.provenance[.text]?.source == .spotifyOfficial, "S11: text provenance should be the official source")
    check(complete.credits == ["Spotify"], "S11: official providedBy should lead the credits")

    var unsyncedData = LyricsData()
    unsyncedData.timeSynchronized = false
    unsyncedData.providedBy = "Spotify"
    unsyncedData.lines = track.lrcRed.map { LyricsLine(offsetMs: 0, content: $0.text) }
    let unsynced = CascadeLyrics.official(trackId: "s11", lyrics: Lyrics(data: unsyncedData), fetchedAt: fetchedAt)
    check(unsynced.hasText && !unsynced.hasLineSync, "S11: unsynced official data should yield text only")
    check(unsynced.lines.allSatisfy { $0.offsetMs == nil }, "S11: offsets should be cleared when line sync is invalid")

    var restrictedData = unsyncedData
    restrictedData.restriction = .showLyricsMonthlyLimit
    let restricted = CascadeLyrics.official(trackId: "s11", lyrics: Lyrics(data: restrictedData), fetchedAt: fetchedAt)
    check(!restricted.hasText && restricted.lines.isEmpty, "S11: a non-unrestricted official response counts as unusable (F1 rule)")
}

// MARK: - S12: channel conversions

do {
    let track = fixture("Someone Like You")
    let base = officialBase(track.lrcRed, trackId: "s12")
    let merged = CascadeMerger.merge(
        base: base,
        candidates: [candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"),
                               karaoke: karaoke(track.liriqo, credit: "LiriQo"))]
    )
    let dto = merged.toLyricsDto()
    check(dto.timeSynced && dto.lines.count == track.lrcRed.count, "S12: channel A dto should carry the merged lines with sync")
    check(dto.providerCredit?.contains("Spotify") == true && dto.providerCredit?.contains("LiriQo") == true,
          "S12: channel A credit should name the official source and the completion (§4.13), got \(String(describing: dto.providerCredit))")
    check(merged.karaokeForChannelB()?.lines.count == track.lrcRed.count,
          "S12: channel B should receive the adopted real wordSync")

    // Without wordSync, channel B falls back to the line-synced pseudo
    // fill, which must NOT register as a wordSync component.
    var lineOnly = merged
    lineOnly.wordSync = nil
    lineOnly.provenance[.wordSync] = nil
    check(!lineOnly.hasWordSync, "S12: pseudo fill must not count as wordSync")
    check(lineOnly.karaokeForChannelB() != nil, "S12: channel B should still get the pseudo fill from line sync")
}

// MARK: - Synthetic official-shaped payloads (UserFixtures.json)
//
// Constructed payloads in the shapes measured on device: 17 official
// color-lyrics v2 responses (16 lineSynced, 1 unsynced) and a
// syllableSynced composite in the old fork cascade's entry shape
// (46 lines, 233 syllables, 38 syllable-bearing lines, one
// word-bearing line left unfilled). The officials follow the V2
// schema ({startTimeMs, words} lines); the values are fed to the
// official adapter through the same interface stand-ins as S11,
// mapped startTimeMs→offsetMs, words→content — what is under test
// is the adapter's judgements and the merger's behaviour on these
// shapes, not protobuf parsing.

struct UserOfficialLine { var startMs: Int?; var text: String }
struct UserOfficial {
    var entry: String
    var syncType: Int?
    var lines: [UserOfficialLine]
    var f17Count: Int
    var hasColorsF2: Bool
    var hasColorsF4: Bool
}
struct UserCompositeLine {
    var startMs: Int
    var text: String
    var syllables: [CascadeFixtureWord]
    var syllableFlags: [Bool]
}
struct UserComposite {
    var syncType: Int?
    var lines: [UserCompositeLine]
    var syllableCount: Int
    var linesWithSyllables: Int
    var tilingExact: Bool
}

let userFixtures: (officials: [UserOfficial], composite: UserComposite) = {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("UserFixtures.json")
    guard let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        fatalError("cannot load UserFixtures.json next to main.swift")
    }
    let officials = (root["officials"] as? [[String: Any]] ?? []).map { entry in
        UserOfficial(
            entry: entry["entry"] as? String ?? "",
            syncType: entry["syncType"] as? Int,
            lines: (entry["lines"] as? [[String: Any]] ?? []).map {
                UserOfficialLine(startMs: $0["startMs"] as? Int, text: $0["text"] as? String ?? "")
            },
            f17Count: entry["f17Count"] as? Int ?? 0,
            hasColorsF2: entry["colorsF2"] != nil && !(entry["colorsF2"] is NSNull),
            hasColorsF4: entry["colorsF4"] != nil && !(entry["colorsF4"] is NSNull)
        )
    }
    let comp = root["composite"] as? [String: Any] ?? [:]
    let composite = UserComposite(
        syncType: comp["syncType"] as? Int,
        lines: (comp["lines"] as? [[String: Any]] ?? []).map { line in
            UserCompositeLine(
                startMs: line["startMs"] as? Int ?? 0,
                text: line["text"] as? String ?? "",
                syllables: (line["syllables"] as? [[String: Any]] ?? []).map {
                    CascadeFixtureWord(
                        text: $0["text"] as? String ?? "",
                        startMs: $0["startMs"] as? Int ?? 0,
                        endMs: $0["endMs"] as? Int ?? 0
                    )
                },
                syllableFlags: (line["syllables"] as? [[String: Any]] ?? []).map { $0["isPartOfWord"] as? Bool ?? false }
            )
        },
        syllableCount: comp["syllableCount"] as? Int ?? 0,
        linesWithSyllables: comp["linesWithSyllables"] as? Int ?? 0,
        tilingExact: comp["tilingExact"] as? Bool ?? false
    )
    return (officials, composite)
}()

/// An official base from a fixture payload, through the real adapter.
func realOfficialBase(_ official: UserOfficial, trackId: String) -> CascadeLyrics {
    var data = LyricsData()
    data.timeSynchronized = official.syncType == 1
    data.providedBy = "Spotify"
    data.lines = official.lines.map { LyricsLine(offsetMs: Int32($0.startMs ?? 0), content: $0.text) }
    return CascadeLyrics.official(trackId: trackId, lyrics: Lyrics(data: data), fetchedAt: fetchedAt)
}

/// Karaoke candidate from the composite's real syllables.
func compositeKaraoke(_ lines: [UserCompositeLine], credit: String) -> KaraokeLyricsDto {
    KaraokeLyricsDto(
        lines: lines.map { line in
            KaraokeLineDto(
                syllables: zip(line.syllables, line.syllableFlags).map { word, isPart in
                    KaraokeSyllableDto(text: word.text, startMs: word.startMs, endMs: word.endMs, isPartOfWord: isPart)
                },
                startMs: line.startMs,
                endMs: line.syllables.last?.endMs ?? line.startMs
            )
        },
        songWriters: [],
        providerCode: nil,
        providerName: credit
    )
}

// MARK: - S13: official adapter on a lineSynced payload (lyrics-219, 125 lines)

do {
    let officials = userFixtures.officials
    check(officials.count == 17, "S13: expected 17 official payloads, got \(officials.count)")
    check(officials.filter { $0.syncType == 1 }.count == 16, "S13: expected 16 lineSynced payloads")
    check(officials.filter { $0.syncType == nil }.count == 1, "S13: expected 1 unsynced payload")
    check(officials.allSatisfy { $0.f17Count > 0 && $0.hasColorsF2 },
          "S13: every payload should carry the out-of-schema f17 entries and f2 colors (the F1 preservation evidence)")

    let payload = officials.first { $0.entry == "lyrics-219" }!
    check(payload.lines.count == 125, "S13: lyrics-219 should have 125 lines")
    let base = realOfficialBase(payload, trackId: "s13")
    check(base.hasText && base.hasLineSync, "S13: a lineSynced official payload should yield text+lineSync")
    check(base.provenance[.text]?.source == .spotifyOfficial, "S13: text provenance should be the official source")
    check(base.lines.map { $0.offsetMs } == payload.lines.map { $0.startMs },
          "S13: base offsets should be the payload's startTimeMs values, line for line")
    check(base.lines.map { $0.content } == payload.lines.map { $0.text },
          "S13: base texts should be the payload's line texts")
    check(!base.hasWordSync, "S13: no official payload in this set carries syllables, and the adapter must not claim wordSync (0 syllableSynced in the sample)")
}

// MARK: - S14: official adapter on the unsynced payload (lyrics-295, 157 lines)

do {
    let payload = userFixtures.officials.first { $0.entry == "lyrics-295" }!
    check(payload.syncType == nil && payload.lines.count == 157, "S14: lyrics-295 should be the unsynced 157-line payload")
    check(payload.lines.allSatisfy { $0.startMs == nil }, "S14: unsynced lines carry no startTimeMs")
    let base = realOfficialBase(payload, trackId: "s14")
    check(base.hasText && !base.hasLineSync, "S14: the unsynced payload should yield text only")
    // The payload has 157 lines of which 1 is blank; the adapters'
    // shared normalization drops blank lines (see S13/S14 header).
    let nonBlank = payload.lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    check(nonBlank == 156 && base.lines.count == nonBlank,
          "S14: the base should hold the payload's 156 non-blank lines (got \(base.lines.count))")
}

// MARK: - S15: a composite in the old cascade's shape as a wordSync candidate (§4.4 revised)

do {
    let composite = userFixtures.composite
    check(composite.syncType == 2, "S15: composite should be syllableSynced (syncType 2)")
    check(composite.lines.count == 46 && composite.syllableCount == 233,
          "S15: composite should have 46 lines / 233 syllables (got \(composite.lines.count)/\(composite.syllableCount))")
    check(composite.tilingExact, "S15: syllable numChars should exactly tile every syllable-bearing line's text")
    check(composite.linesWithSyllables == 38, "S15: 38 of 46 lines carry syllables; the rest are ♪ markers and one unfilled line")

    // S15a: against its own full 46-line set, the composite's word
    // timing IS adoptable under the revised §4.4 — the verdict the
    // old positional rule could not reach. The stream gate measures
    // recall 0.963 / precision 1.0 / residual p95 0ms / coverage
    // 0.974 for this pair (the 8 syllable-less lines are ♪ markers,
    // which carry no stream words, plus one real line left
    // unanchored and interpolated, recorded in the note).
    let fullDto = LyricsDto(
        lines: composite.lines.map { LyricsLineDto(content: $0.text, offsetMs: $0.startMs) },
        timeSynced: true,
        romanization: .original,
        providerCredit: "lrc.red"
    )
    let fullBase = CascadeLyrics.from(
        candidate: candidate(.lrcRed, dto: fullDto, karaoke: nil), trackId: "s15a"
    )!
    let fullReport = CascadeMerger.mergeWithReport(
        base: fullBase,
        candidates: [candidate(.liriQo, dto: nil, karaoke: compositeKaraoke(composite.lines, credit: "LiriQo"))]
    )
    check(fullReport.lyrics.hasWordSync,
          "S15a: the composite's word timing should be adopted over its own 46-line set under C1")
    check(fullReport.lyrics.wordSync?.lines.count == 46,
          "S15a: redistributed wordSync should cover all 46 base lines")
    let expectedWords = fullBase.lines.reduce(0) {
        $0 + CascadeMerger.lineTokens($1.content).map(CascadeMerger.streamWord).filter { !$0.isEmpty }.count
    }
    check(fullReport.lyrics.wordSync?.lines.reduce(0) { $0 + $1.syllables.count } == expectedWords,
          "S15a: redistributed syllables should be exactly the base's words (\(expectedWords))")
    check(fullReport.lyrics.provenance[.wordSync]?.note?.contains("unanchored lines:") == true,
          "S15a: the one unfilled line should be recorded as unanchored, got \(String(describing: fullReport.lyrics.provenance[.wordSync]?.note))")

    // S15b: over the 38 syllable-bearing lines the identity is exact
    // (recall/precision 1.0, residual 0): adoption is the identity
    // redistribution — the base's words at the donor's own times.
    let covered = composite.lines.filter { !$0.syllables.isEmpty }
    let coveredDto = LyricsDto(
        lines: covered.map { LyricsLineDto(content: $0.text, offsetMs: $0.startMs) },
        timeSynced: true,
        romanization: .original,
        providerCredit: "lrc.red"
    )
    let coveredBase = CascadeLyrics.from(
        candidate: candidate(.lrcRed, dto: coveredDto, karaoke: nil), trackId: "s15b"
    )!
    let coveredReport = CascadeMerger.mergeWithReport(
        base: coveredBase,
        candidates: [candidate(.liriQo, dto: nil, karaoke: compositeKaraoke(covered, credit: "LiriQo"))]
    )
    check(decision(coveredReport, .liriQo, .wordSync) == .adopted,
          "S15b: the composite's syllables should be adopted over their own line set")
    let adopted = coveredReport.lyrics.wordSync
    check(adopted?.lines.count == 38, "S15b: adopted wordSync should have 38 lines")
    check(adopted?.lines.first?.syllables.first?.startMs == covered.first?.startMs,
          "S15b: redistribution should be the identity here (line starts are syllable starts)")
    check(adopted?.lines.first.map { CascadeLyricsText.normalized($0.plainText) } == covered.first.map { CascadeLyricsText.normalized($0.text) },
          "S15b: adopted first line's syllable text should reconstruct the line text")
    check(coveredReport.lyrics.provenance[.wordSync]?.note?.contains("redistributed") == true,
          "S15b: provenance note should record the redistribution, got \(String(describing: coveredReport.lyrics.provenance[.wordSync]?.note))")
}

// MARK: - S16: official base × the composite's syllables — same song, different line splits (§4.4 revised)

do {
    // lyrics-36 is the official payload for the SAME song the
    // composite was built from — the official provider splits lines
    // at phrase boundaries (77 lines) where the composite's base
    // source used full lines (46). The old §4.4 called this its
    // stated limit; the revised §4.4 exists precisely for this
    // shape: the stream gate measures recall 0.963 / precision 1.0 /
    // residual p95 0ms / coverage 0.974 on this pair, so the timing
    // is redistributed over the official lines' own words and the
    // base stays exact.
    let payload = userFixtures.officials.first { $0.entry == "lyrics-36" }!
    check(payload.lines.count == 77, "S16: lyrics-36 should have 77 lines")
    let base = realOfficialBase(payload, trackId: "s16")
    let baseOffsets = base.lines.map { $0.offsetMs }

    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.liriQo, dto: nil, karaoke: compositeKaraoke(userFixtures.composite.lines, credit: "LiriQo"))]
    )
    check(report.lyrics.hasWordSync, "S16: wordSync should be adopted onto the official base via redistribution (46 donor lines over 77 base lines)")
    check(report.lyrics.wordSync?.lines.count == base.lines.count,
          "S16: redistributed wordSync should cover every official line")
    check(report.lyrics.provenance[.wordSync]?.source == .liriQo,
          "S16: wordSync provenance should be the donor")
    check(report.lyrics.lines.map { $0.offsetMs } == baseOffsets,
          "S16: the official base's line offsets must be invariant after the fill (task check c)")
    check(report.lyrics.provenance[.text]?.source == .spotifyOfficial,
          "S16: text provenance must stay official")
}

// MARK: - S17: the C1 gate against synthetic pairs (C1Fixtures.json)
//
// Constructed pairs that reproduce, by construction, the verdict
// pattern of the measured set the C1 gate was calibrated on (the
// measurements themselves are recorded in the project reports):
// 17 of the 29 timed pairs adopt, the edition/transcription
// mismatches all reject on the word-stream identity, the
// different-performance pairs reject on the residual guard, and the
// unsynced pair splits (LiriQo adopts lineSync, lrc.red does not).
// Donor word timings are synthesized evenly inside each donor
// line — the gate reads line starts and word streams only, so the
// verdicts are comparable; the redistribution output is checked for
// shape (one line per base line, monotonic starts), not for the
// synthesized times.
//
// Post-2026-12-08 (§4.4 second revision): the timed pairs assert the
// wordSync verdict, whose gate is unchanged, so all 31 verdicts must
// still match. The unsynced pairs assert the lineSync flavour of the
// gate (no precision requirement since the revision); neither of
// their verdicts turns on precision, so they must still match too.

struct C1Pair {
    var title: String
    var donor: String
    var syncType: Int
    var baseLines: [(start: Int?, text: String)]
    var donorLines: [(start: Int, text: String)]
    var expectC1: Bool
    var failReason: String
}

let c1Pairs: [C1Pair] = {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("C1Fixtures.json")
    guard let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let pairs = root["pairs"] as? [[String: Any]] else {
        fatalError("cannot load C1Fixtures.json next to main.swift")
    }
    return pairs.map { pair in
        C1Pair(
            title: pair["title"] as? String ?? "",
            donor: pair["donor"] as? String ?? "",
            syncType: pair["syncType"] as? Int ?? 0,
            baseLines: (pair["baseLines"] as? [[String: Any]] ?? []).map {
                (start: $0["start"] as? Int, text: $0["text"] as? String ?? "")
            },
            donorLines: (pair["donorLines"] as? [[String: Any]] ?? []).map {
                (start: $0["start"] as? Int ?? 0, text: $0["text"] as? String ?? "")
            },
            expectC1: pair["expectC1"] as? Bool ?? false,
            failReason: pair["failReason"] as? String ?? ""
        )
    }
}()

func c1DonorSource(_ donor: String) -> LyricsSourceID {
    switch donor {
    case "lrclib": return .lrclib
    case "liriqo": return .liriQo
    default: return .lrcRed
    }
}

/// Evenly distributed word timings inside each donor line (see the
/// S17 header: the gate never reads intra-line word times).
func c1Karaoke(_ lines: [(start: Int, text: String)], credit: String) -> KaraokeLyricsDto {
    KaraokeLyricsDto(
        lines: lines.enumerated().map { index, line in
            let tokens = CascadeMerger.lineTokens(line.text)
            let nextStart = index + 1 < lines.count ? lines[index + 1].start : line.start + 3_000
            let span = max(nextStart - line.start, tokens.count)
            let syllables = tokens.enumerated().map { wordIndex, token in
                KaraokeSyllableDto(
                    text: token,
                    startMs: line.start + span * wordIndex / max(tokens.count, 1),
                    endMs: line.start + span * (wordIndex + 1) / max(tokens.count, 1),
                    isPartOfWord: false
                )
            }
            return KaraokeLineDto(
                syllables: syllables,
                startMs: line.start,
                endMs: syllables.last?.endMs ?? line.start
            )
        },
        songWriters: [],
        providerCode: nil,
        providerName: credit
    )
}

do {
    check(c1Pairs.count == 31, "S17: expected 31 simulation pairs, got \(c1Pairs.count)")
    let timed = c1Pairs.filter { $0.syncType == 1 }
    check(timed.count == 29 && timed.filter { $0.expectC1 }.count == 17,
          "S17: fixture set should hold 29 timed pairs with 17 C1 passes")

    for pair in c1Pairs {
        let source = c1DonorSource(pair.donor)
        var base = CascadeLyrics(trackId: "s17")
        base.lines = pair.baseLines.map {
            CascadeLine(content: $0.text, offsetMs: pair.syncType == 1 ? $0.start : nil)
        }
        base.lineSynced = pair.syncType == 1
        base.provenance[.text] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)
        if pair.syncType == 1 {
            base.provenance[.lineSync] = ComponentProvenance(source: .spotifyOfficial, fetchedAt: fetchedAt, note: nil)
        }
        let donorDto = LyricsDto(
            lines: pair.donorLines.map { LyricsLineDto(content: $0.text, offsetMs: $0.start) },
            timeSynced: true,
            romanization: .original,
            providerCredit: pair.donor
        )
        let report = CascadeMerger.mergeWithReport(
            base: base,
            candidates: [candidate(source, dto: donorDto, karaoke: c1Karaoke(pair.donorLines, credit: pair.donor))]
        )
        let label = "\(pair.title) × \(pair.donor)"
        if pair.syncType == 1 {
            let adopted = decision(report, source, .wordSync) == .adopted
            check(adopted == pair.expectC1,
                  "S17: \(label) wordSync verdict should be \(pair.expectC1 ? "adopt" : "reject"), got \(String(describing: decision(report, source, .wordSync)))")
            if !pair.expectC1, let reason = rejectionReason(report, source, .wordSync) {
                let needle = pair.failReason == "stream" ? "word stream"
                    : pair.failReason == "residual" ? "residual p95" : "coverage"
                check(reason.contains(needle),
                      "S17: \(label) rejection should be the \(pair.failReason) check, got \(reason)")
            }
            if pair.expectC1, let wordSync = report.lyrics.wordSync {
                check(wordSync.lines.count == base.lines.count,
                      "S17: \(label) redistributed wordSync should cover every base line")
                var previous = Int.min
                var monotonic = true
                for line in wordSync.lines {
                    for syllable in line.syllables {
                        if syllable.startMs < previous { monotonic = false }
                        previous = syllable.startMs
                    }
                }
                check(monotonic, "S17: \(label) redistributed starts should be monotonic")
            }
        } else {
            // Unsynced base: the simulation's verdict is a TEXT
            // identity judgement (its residual guard needs both sides
            // timed). Assert that judgement directly on the gate —
            // in the lineSync flavour (recall + coverage; precision
            // has not been a lineSync requirement since the §4.4
            // revision of 2026-12-08, and neither unsynced pair's
            // verdict turns on it: the failing one fails on recall
            // 0.0, the passing one clears precision too) — and the
            // merge-level lineSync decision too whenever the donor
            // record actually carries timing — the passing pair's
            // LiriQo record is a plain (untimed) candidate, which in
            // production is never a lineSync donor at all.
            let assessment = CascadeMerger.assessIdentity(
                base: base.lines,
                donorLines: pair.donorLines.map {
                    CascadeMerger.DonorLine(text: $0.text, startMs: $0.start, words: nil)
                }
            )
            let identityPasses = CascadeMerger.identityRejection(assessment, requireResidual: false, requirePrecision: false) == nil
            check(identityPasses == pair.expectC1,
                  "S17: \(label) text identity verdict should be \(pair.expectC1 ? "pass" : "fail")")
            if pair.donorLines.contains(where: { $0.start > 0 }) {
                let adopted = decision(report, source, .lineSync) == .adopted
                check(adopted == pair.expectC1,
                      "S17: \(label) lineSync verdict should be \(pair.expectC1 ? "adopt" : "reject") (timed donor, unsynced base)")
            }
        }
    }
}

// MARK: - S18: Spicy Line-type pseudo karaoke never blocks real word sync (audit B-2)

/// The pseudo payload SpicyLyrics' Line-type parse publishes: one
/// zero-duration syllable per word, every one sitting exactly on the
/// line start — the whole line lights up at once.
func pseudoKaraoke(_ lines: [CascadeFixtureLine], credit: String) -> KaraokeLyricsDto {
    KaraokeLyricsDto(
        lines: lines.map { line in
            KaraokeLineDto(
                syllables: line.text.split(separator: " ").map {
                    KaraokeSyllableDto(text: String($0), startMs: line.startMs, endMs: line.startMs, isPartOfWord: false)
                },
                startMs: line.startMs,
                endMs: line.startMs + 1_000
            )
        },
        songWriters: [],
        providerCode: nil,
        providerName: credit
    )
}

do {
    let track = fixture("Someone Like You")
    let pseudo = pseudoKaraoke(track.lrcRed, credit: "Spicy Lyrics")
    let real = karaoke(track.liriqo, credit: "LiriQo")!
    check(CascadeLyrics.isPseudoWordSync(pseudo), "S18: Spicy Line shape is recognised as pseudo word sync")
    check(!CascadeLyrics.isPseudoWordSync(real), "S18: real word timing is not pseudo")
    check(!CascadeLyrics.wordSyncIsValid(pseudo), "S18: pseudo payload is not a valid wordSync component")
    check(CascadeLyrics.wordSyncIsValid(real), "S18: real word timing stays a valid wordSync component")

    // Channel B's own line-synced fill has the same pseudo shape.
    let fill = KaraokeLyricsDto.lineSynced(from: syncedDto(track.lrcRed, credit: "LRCLIB"), providerName: "LRCLIB")!
    check(CascadeLyrics.isPseudoWordSync(fill), "S18: the lineSynced(from:) fill is pseudo-shaped too")

    // Adoption order Spicy (rank 1, pseudo) → LiriQo (rank 3, real):
    // the pseudo must not consume the wordSync component.
    let base = officialBase(track.lrcRed, trackId: "s18")
    let report = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [
            candidate(.spicylyrics, dto: syncedDto(track.lrcRed, credit: "Spicy Lyrics"), karaoke: pseudo),
            candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"), karaoke: real)
        ]
    )
    check(decision(report, .liriQo, .wordSync) == .adopted,
          "S18: real word sync is adopted from LiriQo behind the pseudo")
    check(report.lyrics.hasWordSync && report.lyrics.provenance[.wordSync]?.source == .liriQo,
          "S18: wordSync provenance is the real provider, not the pseudo one")
    if case .rejected(let reason)? = decision(report, .spicylyrics, .wordSync) {
        check(reason.contains("pseudo"), "S18: the pseudo rejection is recorded as such (got: \(reason))")
    } else {
        check(false, "S18: Spicy's pseudo should be a recorded wordSync rejection")
    }

    // Pseudo alone: no wordSync component is claimed at all.
    let pseudoOnly = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.spicylyrics, dto: syncedDto(track.lrcRed, credit: "Spicy Lyrics"), karaoke: pseudo)]
    )
    check(!pseudoOnly.lyrics.hasWordSync, "S18: pseudo alone never becomes the wordSync component")
    check(pseudoOnly.lyrics.karaokeForChannelB().map(CascadeLyrics.isPseudoWordSync) == true,
          "S18: channel B still gets its line-timing fill when only pseudo exists")

    // The wholesale-base path (rule 1) does not claim wordSync from
    // a pseudo payload either.
    let adopted = CascadeLyrics.from(
        candidate: candidate(.spicylyrics, dto: syncedDto(track.lrcRed, credit: "Spicy Lyrics"), karaoke: pseudo),
        trackId: "s18b"
    )
    check(adopted != nil && adopted!.hasLineSync && !adopted!.hasWordSync,
          "S18: a pseudo-carrying candidate becomes a text+lineSync base, never a wordSync one")
}

// MARK: - S20: karaoke priority is source-general, and the word-sync search continues downward (user rules R1/R3, 2026-12-08)

do {
    let track = fixture("Someone Like You")
    let base = officialBase(track.lrcRed, trackId: "s20")

    // R3 canonical case at the merger: the official base already has
    // text + lineSync, the rank-1 source brings line sync only (no
    // karaoke at all), and the word sync is adopted from the lower
    // source that has it — the search does not stop at the line sync.
    let lineOnlyFirst = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [
            candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"), karaoke: nil),
            candidate(.petit, dto: nil, karaoke: karaoke(track.liriqo, credit: "PetitLyrics"))
        ]
    )
    check(decision(lineOnlyFirst, .petit, .wordSync) == .adopted,
          "S20: word sync is adopted from the lower source behind a line-sync-only rank 1")
    check(lineOnlyFirst.lyrics.provenance[.wordSync]?.source == .petit,
          "S20: wordSync provenance is the lower source, not the line-sync source")

    // R1: the pseudo exclusion is a shape rule, not a Spicy rule —
    // the same fill shape attributed to LRCLIB is rejected the same
    // way, and lrc.red's real word sync behind it is adopted.
    let lrclibPseudo = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [
            candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"),
                      karaoke: pseudoKaraoke(track.lrcRed, credit: "LRCLIB")),
            candidate(.lrcRed, dto: syncedDto(track.lrcRed, credit: "lrc.red"),
                      karaoke: karaoke(track.lrcRed, credit: "lrc.red"))
        ]
    )
    if case .rejected(let reason)? = decision(lrclibPseudo, .lrclib, .wordSync) {
        check(reason.contains("pseudo"), "S20: LRCLIB's pseudo is rejected as pseudo (got: \(reason))")
    } else {
        check(false, "S20: LRCLIB's pseudo should be a recorded wordSync rejection")
    }
    check(decision(lrclibPseudo, .lrcRed, .wordSync) == .adopted,
          "S20: real word sync is adopted from lrc.red behind LRCLIB's pseudo")

    // R1 again, Petit in front: pseudo rejected, LiriQo's real word
    // sync adopted.
    let petitPseudo = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [
            candidate(.petit, dto: syncedDto(track.lrcRed, credit: "PetitLyrics"),
                      karaoke: pseudoKaraoke(track.lrcRed, credit: "PetitLyrics")),
            candidate(.liriQo, dto: syncedDto(track.liriqo, credit: "LiriQo"),
                      karaoke: karaoke(track.liriqo, credit: "LiriQo"))
        ]
    )
    check(decision(petitPseudo, .liriQo, .wordSync) == .adopted
          && petitPseudo.lyrics.provenance[.wordSync]?.source == .liriQo,
          "S20: real word sync is adopted from LiriQo behind PetitLyrics' pseudo")

    // R1 boundary: a MIXED payload — real word timing on most lines,
    // the line-start fill on the lines the provider left untimed
    // (the lrc.red / LiriQo mixed-track shape) — is real word sync,
    // not pseudo: the pseudo rule only fires when EVERY line is the
    // fill shape.
    var mixed = karaoke(track.lrcRed, credit: "lrc.red")!
    let firstLine = mixed.lines[0]
    mixed.lines[0] = KaraokeLineDto(
        syllables: firstLine.syllables.map {
            KaraokeSyllableDto(text: $0.text, startMs: firstLine.startMs, endMs: firstLine.startMs, isPartOfWord: false)
        },
        startMs: firstLine.startMs,
        endMs: firstLine.endMs
    )
    check(!CascadeLyrics.isPseudoWordSync(mixed) && CascadeLyrics.wordSyncIsValid(mixed),
          "S20: a mixed payload (one fill line among real timing) stays a valid wordSync component")

    // R3 over a textless base: rank 1 becomes the base wholesale
    // (text + lineSync, no karaoke), rank 2's word sync still fills
    // the wordSync component — the merged result is complete, with
    // each component credited to its own source. (The LRCLIB fixture
    // lines carry no word timings of their own, so rank 2's payload
    // is built from the same line texts with staggered word timing —
    // the shape a word-synced record for this text takes.)
    func staggeredKaraoke(_ lines: [CascadeFixtureLine], credit: String) -> KaraokeLyricsDto {
        KaraokeLyricsDto(
            lines: lines.map { line in
                let words = line.text.split(separator: " ").map(String.init)
                return KaraokeLineDto(
                    syllables: words.enumerated().map { index, word in
                        KaraokeSyllableDto(
                            text: word,
                            startMs: line.startMs + 50 + index * 120,
                            endMs: line.startMs + 50 + (index + 1) * 120,
                            isPartOfWord: false
                        )
                    },
                    startMs: line.startMs + 50,
                    endMs: line.startMs + 50 + words.count * 120
                )
            },
            songWriters: [],
            providerCode: nil,
            providerName: credit
        )
    }
    let wholesale = CascadeMerger.mergeWithReport(
        base: CascadeLyrics(trackId: "s20e"),
        candidates: [
            candidate(.lrclib, dto: syncedDto(track.lrclib, credit: "LRCLIB"), karaoke: nil),
            candidate(.petit, dto: nil, karaoke: staggeredKaraoke(track.lrclib, credit: "PetitLyrics"))
        ]
    )
    check(wholesale.lyrics.isComplete,
          "S20: line sync from rank 1 + word sync from rank 2 completes the merge")
    check(wholesale.lyrics.provenance[.lineSync]?.source == .lrclib
          && wholesale.lyrics.provenance[.wordSync]?.source == .petit,
          "S20: each component is credited to the source that supplied it")
}

// MARK: - S19: channel B upgrade decision (audit B-4)

do {
    let track = fixture("Someone Like You")
    let fill = KaraokeLyricsDto.lineSynced(from: syncedDto(track.lrcRed, credit: "LRCLIB"), providerName: "LRCLIB")!
    let real = karaoke(track.liriqo, credit: "LiriQo")!
    let otherReal = karaoke(track.lrcRed, credit: "lrc.red")!
    check(CascadeLyrics.channelBShouldUpgrade(current: nil, stored: real),
          "S19: nothing shown yet — any stored payload applies")
    check(CascadeLyrics.channelBShouldUpgrade(current: fill, stored: real),
          "S19: real word sync replaces the line-timing fill in the open view")
    check(!CascadeLyrics.channelBShouldUpgrade(current: real, stored: fill),
          "S19: the fill never downgrades real word sync on screen")
    check(!CascadeLyrics.channelBShouldUpgrade(current: real, stored: otherReal),
          "S19: an equal-class payload does not churn the open view")
}

// MARK: - S21: the abridged-base device case (log 2026-12-08-1034) — lineSync adoption on an abridged text base
//
// A synthetic pair reproducing the measured device case (the live
// records themselves are not kept in this repository). The text
// source's record is text-only: 17 lines that omit the sung "are
// these embers of ours" refrains and collapse the four-line la-la
// outro into one line. The donor's record is the SAME performance
// with line sync over 28 lines. The device's merge originally
// rejected the donor's lineSync at word stream precision 0.838
// (recall 0.987, coverage 1.000 — the base is almost fully
// contained in the donor; the donor's extra words are the refrains
// the base text never wrote down), and delivered text only.
//
// That rejection was the §4.4 C1 gate working as then designed.
// The user then decided (2026-12-08, design §4.4 second revision)
// that lineSync no longer requires precision: precision measures
// the donor's extra words, which never enter an adopted lineSync
// (offsets derive onto the base's own lines only), while recall
// and coverage carry the edition defence. This test now pins the
// NEW verdict — LRCLIB's lineSync is adopted, the derived offsets
// are the donor's starts on the 13 text-matched lines — and pins
// that the wordSync flavour of the gate still rejects this very
// pair on precision, exactly as before.
do {
    let lrcRedText = [
        "We were walking home beneath the lanterns",
        "It was getting cold at 9 o'clock that evening",
        "I remember you chased me through the fair",
        "You were so warm that I forgot the winter entirely",
        "Always and always, I'll never forget",
        "Everything we promised will stay here in my chest",
        "I won't let the winter take the light from my heart",
        "In my soul, deep inside, are these embers of ours",
        "You called me out to the old pier one day",
        "I was so nervous I did not know what to say",
        "I remember when you smiled at me, so bright",
        "Cause I thought we'd be watching the parade, not staring at your light",
        "Always and always, I'll never forget",
        "Everything we promised will stay here in my chest",
        "I won't let the winter take the light from my heart",
        "In my soul, deep inside, are these embers of ours",
        "La la la"
    ]
    let lrclibLines: [(Int, String)] = [
        (12_000, "We were walking home beneath the lanterns"),
        (17_300, "It was getting cold at nine o'clock that evening"),
        (22_800, "I remember you followed me through the fair"),
        (28_100, "You were so warm that I forgot the winter entirely"),
        (33_400, "Always and always, I'll never forget"),
        (38_600, "Everything we promised will stay here in my chest"),
        (43_900, "I won't let the winter take the light from my heart"),
        (49_200, "In my soul, deep inside, are these embers of ours"),
        (54_500, ""),
        (62_800, "Are these embers of ours"),
        (65_100, ""),
        (70_600, "(Embers of ours)"),
        (75_900, "You called me out to the old pier one day"),
        (81_200, "I was so nervous I did not know what to say"),
        (86_500, "I remember when you smiled at me, so bright"),
        (91_800, "'Cause I thought we'd be watching the parade"),
        (94_400, "Not staring at your light"),
        (99_700, "Always and always, I'll never forget"),
        (105_000, "Everything we promised will stay here in my chest"),
        (110_300, "I won't let the winter take the light from my heart"),
        (115_600, "In my soul, deep inside, are these embers of ours"),
        (120_900, ""),
        (133_700, "Are these embers of ours"),
        (136_800, "La, la-la, la-la, la, la"),
        (142_100, "La, la-la, la-la, la-la-la-la"),
        (147_400, "La, la-la, la-la, la-la-la-la"),
        (152_700, "La, la-la, la-la, la-la-la-la"),
        (158_000, "")
    ]
    let textDto = LyricsDto(
        lines: lrcRedText.map { LyricsLineDto(content: $0, offsetMs: nil) },
        timeSynced: false,
        romanization: .original,
        providerCredit: "lrc.red"
    )
    let syncedDto = LyricsDto(
        lines: lrclibLines.map { LyricsLineDto(content: $0.1, offsetMs: $0.0) },
        timeSynced: true,
        romanization: .original,
        providerCredit: "LRCLIB"
    )
    let report = CascadeMerger.mergeWithReport(
        base: CascadeLyrics(trackId: "s21"),
        candidates: [
            candidate(.lrcRed, dto: textDto, karaoke: nil),
            candidate(.lrclib, dto: syncedDto, karaoke: nil)
        ]
    )
    check(decision(report, .lrcRed, .text) == .becameBase,
          "S21: the rank-1 text-only record becomes the base, as on device")
    check(decision(report, .lrclib, .lineSync) == .adopted,
          "S21: LRCLIB lineSync is adopted under the revised gate (recall + coverage, no precision) (got \(String(describing: decision(report, .lrclib, .lineSync))))")
    check(rejectionReason(report, .lrclib, .lineSync) == nil,
          "S21: no lineSync rejection is recorded for LRCLIB anymore (got \(rejectionReason(report, .lrclib, .lineSync) ?? "none"))")
    check(report.lyrics.hasLineSync && report.lyrics.provenance[.lineSync]?.source == .lrclib,
          "S21: the merged lyrics carry LRCLIB's line sync")
    check(!report.lyrics.hasWordSync,
          "S21: wordSync is not fabricated — no candidate carried karaoke")
    // Derived offsets: the 13 base lines whose normalized text
    // matches a donor line exactly take that donor line's start
    // verbatim; the rest interpolate by word position (or ride the
    // last anchor past the anchored range) and stay monotonic.
    let offsets = report.lyrics.lines.map { $0.offsetMs }
    check(offsets.allSatisfy { $0 != nil } && offsets.count == 17,
          "S21: every base line receives a derived offset")
    let anchors: [Int: Int] = [
        0: 12_000, 3: 28_100, 4: 33_400, 5: 38_600, 6: 43_900,
        7: 49_200, 8: 75_900, 9: 81_200, 10: 86_500, 12: 99_700,
        13: 105_000, 14: 110_300, 15: 115_600
    ]
    for (index, start) in anchors {
        check(offsets[index] == start,
              "S21: anchored base line \(index) takes the donor start \(start), got \(offsets[index] ?? -1)")
    }
    let flat = offsets.compactMap { $0 }
    check(zip(flat, flat.dropFirst()).allSatisfy { $0 <= $1 },
          "S21: derived offsets are monotonic non-decreasing")
    check((offsets[1] ?? 0) > 12_000 && (offsets[1] ?? 0) < 28_100
          && (offsets[2] ?? 0) > 12_000 && (offsets[2] ?? 0) < 28_100,
          "S21: the two non-matching verse lines interpolate between their neighbouring anchors")
    check((offsets[11] ?? 0) > 86_500 && (offsets[11] ?? 0) < 99_700,
          "S21: the split-line verse interpolates between its neighbouring anchors")
    let assessment = CascadeMerger.assessIdentity(
        base: report.lyrics.lines,
        donorLines: syncedDto.lines.map {
            CascadeMerger.DonorLine(text: $0.content, startMs: $0.offsetMs, words: nil)
        }
    )
    check(abs(assessment.recall - 0.987) < 0.002,
          "S21: recall should reproduce the measured 0.987, got \(assessment.recall)")
    check(abs(assessment.precision - 0.838) < 0.002,
          "S21: precision should reproduce the measured 0.838, got \(assessment.precision)")
    check(assessment.coverage > 0.99,
          "S21: coverage should reproduce the measured 1.000, got \(assessment.coverage)")
    check(CascadeMerger.identityRejection(assessment, requireResidual: false, requirePrecision: false) == nil,
          "S21: the lineSync flavour of the gate passes this pair")
    check(CascadeMerger.identityRejection(assessment, requireResidual: true)?.contains("precision 0.838") == true,
          "S21: the wordSync flavour still rejects this pair on precision 0.838 — that gate is unchanged (got \(CascadeMerger.identityRejection(assessment, requireResidual: true) ?? "none"))")
}

// MARK: - S22: pair adoption (audit A-2) and derivation/residual fallbacks (audit A-3)

/// Synthetic word-timed karaoke over (startMs, text) lines: word i
/// starts 300ms after the previous one, so the payload is real word
/// sync (never the line-timing pseudo shape).
func syntheticKaraoke(_ lines: [(Int, String)], credit: String) -> KaraokeLyricsDto {
    KaraokeLyricsDto(
        lines: lines.map { start, text in
            let words = text.split(separator: " ").map(String.init)
            return KaraokeLineDto(
                syllables: words.enumerated().map { index, word in
                    KaraokeSyllableDto(text: word, startMs: start + index * 300,
                                       endMs: start + index * 300 + 250, isPartOfWord: false)
                },
                startMs: start, endMs: start + words.count * 300)
        },
        songWriters: [], providerCode: nil, providerName: credit)
}

let s22Texts = [
    "alpha bravo charlie delta echo foxtrot golf hotel india juliet",
    "kilo lima mike november oscar papa quebec romeo sierra tango",
    "uniform victor whiskey xray yankee zulu apple banana cherry dragon",
    "eagle falcon gorilla hamster iguana jaguar koala lemur monkey narwhal",
    "octopus panda quokka rabbit snake tiger umbrella violin whale yak",
    "zebra anchor beacon castle dagger ember fjord glacier harbor island"
]
let s22Starts = [1_000, 5_000, 9_000, 13_000, 17_000, 21_000]

do {
    // A-2: the base has text only and NO source offers a standalone
    // lineSync, but a donor carries lineSync+wordSync together. The
    // old chain rejected the word sync outright ("base has no line
    // sync to re-anchor to") — the abridged-base × SpicyLyrics
    // shape the device log confirmed. The pair is now adopted: the
    // donor's own line timing becomes the anchor (provenance says
    // so), the base text never changes.
    let textCandidate = candidate(.lrcRed, dto: textOnlyDto(
        zip(s22Starts, s22Texts).map { CascadeFixtureLine(startMs: $0, text: $1, words: []) },
        credit: "lrc.red"), karaoke: nil)
    let karaokeCandidate = candidate(.liriQo, dto: nil, karaoke: syntheticKaraoke(
        Array(zip(s22Starts, s22Texts)), credit: "LiriQo"))
    let report = CascadeMerger.mergeWithReport(
        base: CascadeLyrics(trackId: "s22a"), candidates: [textCandidate, karaokeCandidate])
    check(report.lyrics.provenance[.text]?.source == .lrcRed, "S22a: text stays the base source's")
    check(report.lyrics.lines.map(\.content) == s22Texts, "S22a: base text is unchanged")
    check(report.lyrics.hasLineSync && report.lyrics.provenance[.lineSync]?.source == .liriQo,
          "S22a: the pair donor's line timing is adopted as the anchor line sync")
    check(report.lyrics.provenance[.lineSync]?.note?.contains("pair anchor") == true,
          "S22a: line-sync provenance records the pair adoption")
    check(report.lyrics.lines.map { $0.offsetMs } == s22Starts,
          "S22a: adopted line offsets are the donor's own line starts")
    check(report.lyrics.hasWordSync && report.lyrics.provenance[.wordSync]?.source == .liriQo,
          "S22a: the word sync is adopted with its pair (no chain rejection)")
    check(report.decisions.contains { $0.source == .liriQo && $0.component == .wordSync && $0.outcome == .adopted },
          "S22a: word-sync decision is adopted, not the old chain rejection")
}

do {
    // A-2 negative: a different song's karaoke must not pair-adopt —
    // the word-sync identity gate applies in full on this path.
    let textCandidate = candidate(.lrcRed, dto: textOnlyDto(
        zip(s22Starts, s22Texts).map { CascadeFixtureLine(startMs: $0, text: $1, words: []) },
        credit: "lrc.red"), karaoke: nil)
    let foreign = (0..<6).map { i in (1_000 + i * 4_000, (0..<10).map { "foreign\($0)line\(i)" }.joined(separator: " ")) }
    let foreignCandidate = candidate(.liriQo, dto: nil, karaoke: syntheticKaraoke(foreign, credit: "LiriQo"))
    let report = CascadeMerger.mergeWithReport(
        base: CascadeLyrics(trackId: "s22b"), candidates: [textCandidate, foreignCandidate])
    check(!report.lyrics.hasWordSync && !report.lyrics.hasLineSync,
          "S22b: a foreign song's karaoke is not pair-adopted")
    check(rejectionReason(report, .liriQo, .wordSync) != nil,
          "S22b: the word sync is rejected by the identity gate")
}

do {
    // A-3 (i): lineSync derivation with ZERO exact-text line pairs.
    // Every donor line differs from its base line in exactly one of
    // twenty words, so no line pair matches exactly, but the word
    // streams are the same song (recall 0.95) and every line is
    // word-anchored. The old derivation returned nil on empty line
    // anchors and the adoption died; offsets now interpolate over
    // the word anchors.
    let donorLines: [(Int, String)] = (0..<6).map { line in
        (1_000 + line * 4_000, (0..<20).map { "l\(line)w\($0)" }.joined(separator: " "))
    }
    let baseLines: [(Int, String)] = donorLines.map { start, text in
        var words = text.split(separator: " ").map(String.init)
        words[19] = "zz\(words[19])"
        return (start, words.joined(separator: " "))
    }
    let base = CascadeMerger.merge(base: CascadeLyrics(trackId: "s22c"), candidates: [candidate(.lrcRed, dto: textOnlyDto(
        baseLines.map { CascadeFixtureLine(startMs: $0.0, text: $0.1, words: []) }, credit: "lrc.red"), karaoke: nil)])
    let donorDto = LyricsDto(
        lines: donorLines.map { LyricsLineDto(content: $0.1, offsetMs: $0.0) },
        timeSynced: true, romanization: .original, providerCredit: "LRCLIB")
    let donor = candidate(.lrclib, dto: donorDto, karaoke: nil)
    let assessment = CascadeMerger.assessIdentity(
        base: base.lines,
        donorLines: CascadeLyrics.effectiveLines(from: donorDto).map {
            CascadeMerger.DonorLine(text: $0.content, startMs: $0.offsetMs, words: nil)
        })
    check(assessment.lineAnchors.isEmpty && !assessment.anchors.isEmpty,
          "S22c: fixture shape — no exact line pairs, word anchors exist")
    let report = CascadeMerger.mergeWithReport(base: base, candidates: [donor])
    check(decision(report, .lrclib, .lineSync) == .adopted,
          "S22c: lineSync is adopted via word-anchor derivation despite zero line pairs")
    check(report.lyrics.lines.map { $0.offsetMs } == donorLines.map { $0.0 },
          "S22c: derived offsets equal the donor line starts")
}

do {
    // A-3 (ii): the wordSync residual guard with ZERO exact-text
    // line pairs. The base is timed; the karaoke donor's lines all
    // differ slightly in wording, so the old guard found no drift
    // material and rejected ("could not verify"). Drifts are now
    // computed from line pairs linked through anchored words.
    let donorLines: [(Int, String)] = (0..<6).map { line in
        (1_000 + line * 4_000, (0..<20).map { "l\(line)w\($0)" }.joined(separator: " "))
    }
    let baseLines: [(Int, String)] = donorLines.map { start, text in
        var words = text.split(separator: " ").map(String.init)
        words[19] = "zz\(words[19])"
        return (start, words.joined(separator: " "))
    }
    var data = LyricsData()
    data.timeSynchronized = true
    data.providedBy = "Spotify"
    data.lines = baseLines.map { LyricsLine(offsetMs: Int32($0.0), content: $0.1) }
    let base = CascadeLyrics.official(trackId: "s22d", lyrics: Lyrics(data: data), fetchedAt: fetchedAt)
    let karaokeDto = KaraokeLyricsDto(
        lines: donorLines.map { start, text in
            let words = text.split(separator: " ").map(String.init)
            return KaraokeLineDto(
                syllables: words.enumerated().map { index, word in
                    KaraokeSyllableDto(text: word, startMs: start + index * 200,
                                       endMs: start + index * 200 + 180, isPartOfWord: false)
                },
                startMs: start, endMs: start + words.count * 200)
        },
        songWriters: [], providerCode: nil, providerName: "LiriQo")
    let donor = candidate(.liriQo, dto: nil, karaoke: karaokeDto)
    let assessment = CascadeMerger.assessIdentity(
        base: base.lines,
        donorLines: karaokeDto.lines.map { line in
            CascadeMerger.DonorLine(
                text: line.syllables.map(\.text).joined(separator: " "),
                startMs: line.startMs,
                words: line.syllables.map {
                    CascadeMerger.DonorWord(text: $0.text, startMs: $0.startMs, endMs: $0.endMs)
                })
        })
    check(assessment.lineAnchors.isEmpty, "S22d: fixture shape — no exact line pairs")
    check(assessment.residualP95Ms != nil && assessment.residualP95Ms! < 1,
          "S22d: the residual is verified from word-anchored line pairs (0ms drift)")
    let report = CascadeMerger.mergeWithReport(base: base, candidates: [donor])
    check(decision(report, .liriQo, .wordSync) == .adopted && report.lyrics.hasWordSync,
          "S22d: wordSync is adopted — the residual guard no longer rejects for missing material")
}

// MARK: - S23: audit2 A-2 — a wordless donor line must not dilute recall

do {
    // Ten lines of four words each. The donor (a partially covered
    // Petit wordsSynced record) carries real word timing for nine
    // lines; the fifth line's words carry timing but no text.
    let lines: [CascadeFixtureLine] = (0..<10).map { lineIndex in
        let start = 1000 + lineIndex * 2000
        let words = (0..<4).map { wordIndex in
            CascadeFixtureWord(
                text: "w\(lineIndex)\(wordIndex)",
                startMs: start + wordIndex * 400,
                endMs: start + wordIndex * 400 + 300
            )
        }
        return CascadeFixtureLine(
            startMs: start,
            text: words.map(\.text).joined(separator: " "),
            words: words
        )
    }
    let base = officialBase(lines, trackId: "s23")
    let wordlessIndex = 4

    func donorKaraoke(keepingWordlessLine: Bool) -> KaraokeLyricsDto {
        var karaokeLines: [KaraokeLineDto] = []
        for (index, line) in lines.enumerated() {
            if index == wordlessIndex {
                // The pre-fix conversion dropped this line outright;
                // the fixed conversion keeps it as a line-synced
                // fill — its own words, all lit at the line start.
                guard keepingWordlessLine else { continue }
                karaokeLines.append(KaraokeLineDto(
                    syllables: line.words.map {
                        KaraokeSyllableDto(text: $0.text, startMs: line.startMs, endMs: line.startMs, isPartOfWord: false)
                    },
                    startMs: line.startMs,
                    endMs: line.startMs + 1600
                ))
            } else {
                karaokeLines.append(KaraokeLineDto(
                    syllables: line.words.map {
                        KaraokeSyllableDto(text: $0.text, startMs: $0.startMs, endMs: $0.endMs, isPartOfWord: false)
                    },
                    startMs: line.startMs,
                    endMs: line.words.last?.endMs ?? line.startMs
                ))
            }
        }
        return KaraokeLyricsDto(lines: karaokeLines, songWriters: [], providerCode: nil, providerName: "PetitLyrics")
    }

    let oldReport = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.petit, dto: syncedDto(lines, credit: "PetitLyrics"),
                               karaoke: donorKaraoke(keepingWordlessLine: false))]
    )
    check(rejectionReason(oldReport, .petit, .wordSync) != nil && !oldReport.lyrics.hasWordSync,
          "S23: with the wordless line dropped, recall dilutes to 36/40 = 0.90 and wordSync is rejected (the A-2 defect)")
    check(rejectionReason(oldReport, .petit, .wordSync)?.contains("word stream") == true,
          "S23: the old-shape rejection is the word-stream identity gate, got \(String(describing: rejectionReason(oldReport, .petit, .wordSync)))")

    let newReport = CascadeMerger.mergeWithReport(
        base: base,
        candidates: [candidate(.petit, dto: syncedDto(lines, credit: "PetitLyrics"),
                               karaoke: donorKaraoke(keepingWordlessLine: true))]
    )
    check(decision(newReport, .petit, .wordSync) == .adopted,
          "S23: with the wordless line kept as a fill, recall is 40/40 and wordSync is adopted")
    check(newReport.lyrics.hasWordSync && newReport.lyrics.provenance[.wordSync]?.source == .petit,
          "S23: the adopted wordSync is attributed to Petit")
}

if failures > 0 {
    fatalError("\(failures) CascadeMerge check(s) failed")
}
print("CascadeMerge: all checks passed")
