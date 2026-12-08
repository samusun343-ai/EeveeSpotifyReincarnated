import Foundation

// Host test suite for F4 (cascade design §4.10): the version 2
// offline entry (save/read round trip with provenance and
// fingerprint), version 1 readability (including the real old-fork
// composite entry from the user's device data, read as v1 — never
// migrated, never mistaken for a cascade result), the ON/OFF
// fingerprint separation, the serial download walk (adoption order,
// early stop, budget cut-off with partial save, rate-limit stop),
// and the saved-result resolution every serve path shares.
//
// Host substitutes follow the CascadeMerge/CascadeJob pattern:
// `LyricsDto` and the protobuf message types are stand-ins with the
// real types' field shapes; `UserDefaults.lyricsSource` is backed by
// a plain variable; `UserDefaults.lyricsOptions` is a settable
// variable here because the material builder's romanization rule
// reads it through the real `LyricsDto` conversion in production —
// in this suite the material is inspected before that conversion,
// so the options are passed explicitly.

func isUsableSavedLyrics(_ entry: OfflineLyricsStore.Entry) -> Bool { true }

// Test double, verbatim from Tests/LyricsMatchVerification (same
// note applies): LyricsIdentity.fingerprintComponent builds on
// String.strippedTrackTitle, whose real home (String+Extension.swift)
// imports UIKit and NaturalLanguage and cannot join a host suite.
// The helpers below are that implementation verbatim — same
// regexes, same semantics — so the identity code under test is the
// production one.
extension String {
    var range: NSRange {
        NSRange(self.startIndex..., in: self)
    }

    func removeMatches(_ pattern: String) -> String {
        try! NSRegularExpression(pattern: pattern)
            .stringByReplacingMatches(
                in: self,
                range: self.range,
                withTemplate: ""
            )
    }

    var strippedTrackTitle: String {
        String(
            self
            .removeMatches("\\(.*\\)")
            .removeMatches("- .*")
            .trimmingCharacters(in: .whitespaces)
        )
    }
}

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
private var lyricsOptionsStorage = LyricsOptions(
    romanization: false, lrclibUrl: "https://example.test/api",
    geniusFallback: true, showFallbackReasons: false, hideOnError: false)

extension UserDefaults {
    static var lyricsSource: LyricsSource {
        get { lyricsSourceStorage }
        set { lyricsSourceStorage = newValue }
    }
    static var lyricsOptions: LyricsOptions {
        get { lyricsOptionsStorage }
        set { lyricsOptionsStorage = newValue }
    }
}

var failures = 0
func check(_ value: Bool, _ message: String) {
    if !value {
        failures += 1
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

func section(_ name: String) { print("-- \(name)") }

// MARK: - Fixtures

let trackId = "0123456789ABCDEFGHIJKL"
let lineTexts = ["first line here", "second line now", "third line end"]
let lineOffsets = [1_000, 5_000, 9_000]
let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
let options = LyricsOptions(
    romanization: false, lrclibUrl: "https://example.test/api",
    geniusFallback: true, showFallbackReasons: false, hideOnError: false)

/// The official response as a stub protobuf value: text present,
/// not time-synchronized (the common incomplete case).
func officialBase(trackId: String) -> CascadeLyrics {
    var data = LyricsData()
    data.timeSynchronized = false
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

func tempFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
}

// MARK: - The walk: adoption order, early stop, failures

section("walk")
do {
    var asked: [LyricsSource] = []
    let walk = CascadeDownloadWalk(
        isRateLimitError: { _ in false },
        now: { fetchedAt },
        fetch: { source, _ in
            asked.append(source)
            switch source {
            case .lrclib:
                return CascadeCandidate(source: .lrclib, fetchedAt: fetchedAt,
                                        dto: syncedDto(source: .lrclib), karaoke: nil)
            case .lrcRed:
                return CascadeCandidate(source: .lrcRed, fetchedAt: fetchedAt,
                                        dto: syncedDto(source: .lrcRed), karaoke: alignedKaraoke())
            default:
                return CascadeCandidate(source: LyricsSourceID(source), fetchedAt: fetchedAt, dto: nil, karaoke: nil)
            }
        })
    let outcome = walk.run(trackId: trackId, base: officialBase(trackId: trackId),
                           sources: [.lrclib, .lrcRed, .liriQo],
                           query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                           isCancelled: { false })
    check(asked == [.lrclib, .lrcRed], "walk kept asking after every component was filled: \(asked)")
    check(outcome.merged.hasText && outcome.merged.hasLineSync && outcome.merged.hasWordSync,
          "walk did not complete the merged result")
    check(outcome.merged.provenance[.text]?.source == .spotifyOfficial, "text did not stay official")
    check(outcome.merged.provenance[.lineSync]?.source == .lrclib, "lineSync not adopted from rank 1")
    check(outcome.merged.provenance[.wordSync]?.source == .lrcRed, "wordSync not adopted from rank 2")
    check(!outcome.incomplete && outcome.failures.isEmpty, "clean walk reported problems")
}

// A failing source is skipped; a rate limit stops the walk.
struct StubError: Error { let rateLimited: Bool }
do {
    var asked: [LyricsSource] = []
    let walk = CascadeDownloadWalk(
        isRateLimitError: { ($0 as? StubError)?.rateLimited == true },
        now: { fetchedAt },
        fetch: { source, _ in
            asked.append(source)
            if source == .lrclib { throw StubError(rateLimited: false) }
            if source == .lrcRed { throw StubError(rateLimited: true) }
            return CascadeCandidate(source: .liriQo, fetchedAt: fetchedAt,
                                    dto: syncedDto(source: .liriQo), karaoke: alignedKaraoke())
        })
    let outcome = walk.run(trackId: trackId, base: CascadeLyrics(trackId: trackId),
                           sources: [.lrclib, .lrcRed, .liriQo],
                           query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                           isCancelled: { false })
    check(asked == [.lrclib, .lrcRed], "rate limit did not stop the walk: \(asked)")
    check(outcome.failures.count == 2 && outcome.rateLimitError != nil, "failures/rate limit not recorded")
    check(!outcome.merged.hasText, "a walk that gathered nothing reported text")
}

// Audit D4: a rate-limit stop AFTER partial progress, and a
// cancellation, both mark the outcome incomplete — previously only
// the budget cut-off did, so a 429-stopped entry was saved as if it
// were the completed cascade and no re-download ever filled it.
do {
    let walk = CascadeDownloadWalk(
        isRateLimitError: { ($0 as? StubError)?.rateLimited == true },
        now: { fetchedAt },
        fetch: { source, _ in
            if source == .lrclib {
                return CascadeCandidate(source: .lrclib, fetchedAt: fetchedAt,
                                        dto: syncedDto(source: .lrclib), karaoke: nil)
            }
            throw StubError(rateLimited: true)
        })
    let outcome = walk.run(trackId: trackId, base: officialBase(trackId: trackId),
                           sources: [.lrclib, .lrcRed, .liriQo],
                           query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                           isCancelled: { false })
    check(outcome.merged.hasLineSync && !outcome.merged.hasWordSync,
          "partial progress before the 429 is wrong")
    check(outcome.incomplete, "a 429-stopped walk was not marked incomplete (audit D4)")
    let summary = CascadeOfflineMaterial.provenanceSummary(for: outcome.merged, incomplete: outcome.incomplete)
    check(summary["incomplete"] == "wordSync",
          "the 429 shortfall is not in the provenance summary: \(summary)")
}
do {
    let walk = CascadeDownloadWalk(
        isRateLimitError: { _ in false },
        now: { fetchedAt },
        fetch: { source, _ in
            CascadeCandidate(source: LyricsSourceID(source), fetchedAt: fetchedAt,
                             dto: syncedDto(source: source), karaoke: nil)
        })
    let outcome = walk.run(trackId: trackId, base: CascadeLyrics(trackId: trackId),
                           sources: [.lrclib, .lrcRed],
                           query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                           isCancelled: { true })
    check(outcome.incomplete, "a cancelled walk was not marked incomplete (audit D4)")
    check(!outcome.merged.hasText, "a walk cancelled before its first fetch gathered something")
}

// Audit D4: the marker the download paths consult.
do {
    func entry(provenance: [String: String]?) -> OfflineLyricsStore.Entry {
        OfflineLyricsStore.Entry(
            version: 2, options: options, data: Data(), karaoke: nil,
            romanized: false, fallbackReason: "none",
            cascadeFingerprint: "cascade/on/1/prefetch/standard", provenance: provenance, isrc: nil)
    }
    check(CascadeOffline.isIncomplete(entry(provenance: ["text": "official", "incomplete": "wordSync"])),
          "an entry with the incomplete marker is not recognised as incomplete")
    check(!CascadeOffline.isIncomplete(entry(provenance: ["text": "official", "lineSync": "lrclib"])),
          "a completed entry was recognised as incomplete")
    check(!CascadeOffline.isIncomplete(entry(provenance: nil)),
          "a v1 entry (no provenance) was recognised as incomplete")
}

// Budget cut-off: partial result, marked incomplete.
do {
    var clock = fetchedAt
    let walk = CascadeDownloadWalk(
        budget: 60,
        isRateLimitError: { _ in false },
        now: { clock },
        fetch: { source, _ in
            clock = clock.addingTimeInterval(61)
            return CascadeCandidate(source: LyricsSourceID(source), fetchedAt: fetchedAt,
                                    dto: syncedDto(source: source), karaoke: nil)
        })
    let outcome = walk.run(trackId: trackId, base: CascadeLyrics(trackId: trackId),
                           sources: [.lrclib, .lrcRed],
                           query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                           isCancelled: { false })
    check(outcome.incomplete, "budget cut-off was not marked incomplete")
    check(outcome.merged.hasText && outcome.merged.hasLineSync && !outcome.merged.hasWordSync,
          "partial result after cut-off is wrong")
    let summary = CascadeOfflineMaterial.provenanceSummary(for: outcome.merged, incomplete: outcome.incomplete)
    check(summary["text"] == "lrclib" && summary["lineSync"] == "lrclib"
          && summary["incomplete"] == "wordSync",
          "provenance summary does not record the shortfall: \(summary)")
}

// Karaoke priority in the walk (user rules R1/R3, 2026-12-08): the
// rank-1 source's payload is the line-start pseudo shape (what a
// line-only parse publishes), the rank-2 source carries real word
// sync — the walk must not stop at the pseudo, the saved material's
// karaoke must be the real word sync from rank 2, and provenance
// must credit it there. (The repositories' download-context
// handoff that makes rank 2's karaoke reachable at all — lrc.red
// and LiriQo setting `downloadedKaraoke` — is production glue the
// host cannot run; this case pins the walk+merge half it feeds.)
do {
    func pseudoKaraoke() -> KaraokeLyricsDto {
        let lines = zip(lineTexts, lineOffsets).map { text, start in
            KaraokeLineDto(
                syllables: text.split(separator: " ").map {
                    KaraokeSyllableDto(text: String($0), startMs: start, endMs: start, isPartOfWord: false)
                },
                startMs: start,
                endMs: start + 1_000
            )
        }
        return KaraokeLyricsDto(lines: lines, songWriters: [], providerCode: nil, providerName: "Spicy Lyrics")
    }
    var asked: [LyricsSource] = []
    let walk = CascadeDownloadWalk(
        isRateLimitError: { _ in false },
        now: { fetchedAt },
        fetch: { source, _ in
            asked.append(source)
            switch source {
            case .spicylyrics:
                return CascadeCandidate(source: .spicylyrics, fetchedAt: fetchedAt,
                                        dto: syncedDto(source: .spicylyrics), karaoke: pseudoKaraoke())
            case .liriQo:
                return CascadeCandidate(source: .liriQo, fetchedAt: fetchedAt,
                                        dto: syncedDto(source: .liriQo), karaoke: alignedKaraoke())
            default:
                return CascadeCandidate(source: LyricsSourceID(source), fetchedAt: fetchedAt, dto: nil, karaoke: nil)
            }
        })
    let outcome = walk.run(trackId: trackId, base: officialBase(trackId: trackId),
                           sources: [.spicylyrics, .liriQo, .lrclib],
                           query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                           isCancelled: { false })
    check(asked == [.spicylyrics, .liriQo],
          "walk stopped at the pseudo instead of asking the next source: \(asked)")
    check(outcome.merged.hasWordSync && outcome.merged.provenance[.wordSync]?.source == .liriQo,
          "walk did not adopt the real word sync from the lower source")
    let material = CascadeOfflineMaterial.make(from: outcome.merged, options: options, incomplete: outcome.incomplete)
    check(material.karaoke != nil && !CascadeLyrics.isPseudoWordSync(material.karaoke!),
          "the saved karaoke is the pseudo fill, not the adopted real word sync")
    check(material.provenance["wordSync"] == "liriQo",
          "saved provenance does not credit wordSync to the lower source: \(material.provenance)")
}

// MARK: - (a) Version 2 round trip

section("v2 round trip")
let payloadData = Data([9, 8, 7, 6])
let fingerprintA = "cascade/on/1,7/prefetch/standard"
do {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    let merged = CascadeMerger.merge(base: officialBase(trackId: trackId), candidates: [
        CascadeCandidate(source: .lrclib, fetchedAt: fetchedAt, dto: syncedDto(source: .lrclib), karaoke: alignedKaraoke())
    ])
    check(merged.hasText && merged.hasLineSync && merged.hasWordSync, "fixture merge incomplete")
    let material = CascadeOfflineMaterial.make(from: merged, options: options, incomplete: false)
    check(material.provenance == ["text": "official", "lineSync": "lrclib", "wordSync": "lrclib"],
          "material provenance wrong: \(material.provenance)")
    check(material.karaoke?.lines.count == 3, "material lost the word sync")
    let karaokeData = try JSONEncoder().encode(material.karaoke!)
    check(try store.saveCascade(trackId: trackId, options: options, data: payloadData,
                                karaoke: karaokeData, cascadeFingerprint: fingerprintA,
                                provenance: material.provenance), "v2 save failed")
    // The file lives under the cascade key, not a provider key.
    check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("cascade-\(trackId).json").path),
          "v2 entry is not under the cascade key")
    check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("1-\(trackId).json").path),
          "v2 entry leaked into a provider key")

    let reopened = OfflineLyricsStore(directory: folder)
    let entry = reopened.cascadeEntry(trackId: trackId, options: options, fingerprint: fingerprintA)
    check(entry != nil, "v2 entry did not survive reopening")
    check(entry?.version == 2 && entry?.data == payloadData, "v2 payload changed across reopening")
    check(entry?.cascadeFingerprint == fingerprintA, "v2 fingerprint changed across reopening")
    check(entry?.provenance == material.provenance, "v2 provenance changed across reopening")
    let decodedKaraoke = entry?.karaoke.flatMap { try? JSONDecoder().decode(KaraokeLyricsDto.self, from: $0) }
    // The merger re-anchored the syllables onto the adopted line
    // starts (1,000/5,000/9,000), so the first syllable sits at the
    // first line's start, not at the donor's +50ms.
    check(decodedKaraoke?.lines.first?.syllables.first?.startMs == 1_000, "v2 karaoke payload changed across reopening")
    // Listings and removal cover cascade files like any saved lyrics.
    check(reopened.savedTrackIds() == [trackId], "cascade file missing from saved track ids")
    check(reopened.hasCascadeFile(trackId: trackId), "hasCascadeFile disagrees with the saved file")
    try reopened.remove(trackIds: [trackId])
    check(reopened.cascadeEntry(trackId: trackId, options: options, fingerprint: fingerprintA) == nil,
          "removed cascade entry was still read")
}

// MARK: - (b) Version 1 still reads as before, and never as a cascade result

section("v1 compatibility")
do {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    check(try store.save(trackId: trackId, source: 5, options: options, data: payloadData), "v1 save failed")
    let reopened = OfflineLyricsStore(directory: folder)
    let entry = reopened.entry(trackId: trackId, source: 5, options: options)
    check(entry?.version == 1 && entry?.data == payloadData, "v1 entry no longer reads")
    check(entry?.cascadeFingerprint == nil && entry?.provenance == nil, "v1 entry gained cascade fields")
    check(reopened.cascadeEntry(trackId: trackId, options: options, fingerprint: fingerprintA) == nil,
          "a v1 entry was returned as a cascade result")
    check(CascadeOffline.savedEntry(store: reopened, trackId: trackId, options: options,
                                    fingerprint: fingerprintA) == nil,
          "the shared serve resolution returned a v1 entry as a cascade result")
}

// MARK: - (c) Fingerprint separation between configurations and modes

section("fingerprint separation")
do {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    check(try store.saveCascade(trackId: trackId, options: options, data: payloadData,
                                cascadeFingerprint: fingerprintA,
                                provenance: ["text": "official"]), "v2 save failed")
    check(store.cascadeEntry(trackId: trackId, options: options, fingerprint: fingerprintA) != nil,
          "entry not readable under its own fingerprint")
    let fingerprintB = "cascade/on/7,1/prefetch/standard"
    check(store.cascadeEntry(trackId: trackId, options: options, fingerprint: fingerprintB) == nil,
          "entry leaked into another cascade configuration")
    // The mode fingerprints themselves: ON is the cascade's identity,
    // OFF is the single-source identity, and they never coincide.
    UserDefaults.lyricsCascade = LyricsCascadeOptions(enabled: true, orderedSources: [1, 7])
    let onFingerprint = UserDefaults.lyricsModeFingerprint
    UserDefaults.lyricsSource = .genius
    check(UserDefaults.lyricsModeFingerprint == onFingerprint,
          "ON fingerprint moved with the inert single-source selection (U2)")
    UserDefaults.lyricsCascade = LyricsCascadeOptions(enabled: false, orderedSources: [1, 7])
    let offFingerprint = UserDefaults.lyricsModeFingerprint
    check(offFingerprint.hasPrefix("single/") && offFingerprint != onFingerprint,
          "OFF fingerprint is not the single-source identity")
    check(store.cascadeEntry(trackId: trackId, options: options, fingerprint: offFingerprint) == nil,
          "cascade entry was readable under the OFF mode's fingerprint")
    UserDefaults.standard.removeObject(forKey: "lyricsCascade")
}

// MARK: - (d) A saved result is served as-is: no walk runs

section("serve as-is")
do {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    check(try store.saveCascade(trackId: trackId, options: options, data: payloadData,
                                cascadeFingerprint: fingerprintA,
                                provenance: ["text": "official"]), "v2 save failed")
    var fetchCount = 0
    let walk = CascadeDownloadWalk(
        isRateLimitError: { _ in false },
        now: { fetchedAt },
        fetch: { source, _ in
            fetchCount += 1
            return CascadeCandidate(source: LyricsSourceID(source), fetchedAt: fetchedAt,
                                    dto: syncedDto(source: source), karaoke: nil)
        })
    // The order every serve path follows (downloadCascadeLyrics, the
    // downloader's skip check, the plugin path): resolve the saved
    // result first; walk only when there is none.
    var served = CascadeOffline.savedEntry(store: store, trackId: trackId,
                                           options: options, fingerprint: fingerprintA)
    if served == nil {
        _ = walk.run(trackId: trackId, base: CascadeLyrics(trackId: trackId), sources: [.lrclib],
                     query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                     isCancelled: { false })
    }
    check(served?.data == payloadData, "the saved result was not the served one")
    check(fetchCount == 0, "a provider was asked although a saved cascade result exists")
    // Under another fingerprint there is no saved result, and the
    // walk does run — the separation in (c) is what forces it.
    served = CascadeOffline.savedEntry(store: store, trackId: trackId, options: options,
                                       fingerprint: "cascade/on/7/prefetch/off")
    check(served == nil, "saved result leaked under a foreign fingerprint")
    if served == nil {
        _ = walk.run(trackId: trackId, base: CascadeLyrics(trackId: trackId), sources: [.lrclib],
                     query: LyricsSearchQuery(title: "t", primaryArtist: "a", spotifyTrackId: trackId),
                     isCancelled: { false })
    }
    check(fetchCount == 1, "walk did not run when no saved result applies")
}

// MARK: - (e) A v1 entry in the old fork's format reads as version 1

section("v1 entry in the old format")
do {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("RealV1Entry.json")
    let fixtureTrackId = "syntheticV1EntryTrack0"
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture, to: folder.appendingPathComponent("90-\(fixtureTrackId).json"))
    // The entry's own options, as the old fork saved them (matches()
    // compares romanization / lrclibUrl / geniusFallback).
    let entryOptions = LyricsOptions(
        romanization: true, lrclibUrl: "https://lrclib.net/api",
        geniusFallback: true, showFallbackReasons: true, hideOnError: false)
    let store = OfflineLyricsStore(directory: folder)
    let entry = store.entry(trackId: fixtureTrackId, source: 90, options: entryOptions)
    check(entry != nil, "the v1 entry no longer reads")
    check(entry?.version == 1, "the entry is not version 1")
    check(entry?.cascadeFingerprint == nil && entry?.provenance == nil,
          "the v1 entry was treated as a cascade result")
    // Its payload is a synthetic syllableSynced composite protobuf
    // in the old entry's shape (6,665 bytes).
    check(entry?.data.count == 6_665, "the v1 entry's payload changed: \(entry?.data.count ?? -1)")
    check(store.fallbackEntry(trackId: fixtureTrackId, sources: [90])?.data == entry?.data,
          "the v1 entry is not reachable as a fallback either")
    check(store.cascadeEntry(trackId: fixtureTrackId, options: entryOptions, fingerprint: fingerprintA) == nil,
          "the v1 entry was returned as a cascade result")
    // Nothing was migrated: the file on disk is byte-identical.
    let onDisk = try Data(contentsOf: folder.appendingPathComponent("90-\(fixtureTrackId).json"))
    let original = try Data(contentsOf: fixture)
    check(onDisk == original, "reading the v1 entry modified it")
}

// MARK: - Audit A-5/A-7: walk source filtering and piggyback upgrade judgement

section("download walk sources when metadata fails (audit A-5)")
do {
    check(CascadeOffline.walkSources(configured: [.lrclib, .spicylyrics, .lrcRed], metadataResolved: true)
            == [.lrclib, .spicylyrics, .lrcRed],
          "A-5: with metadata, every configured source walks")
    check(CascadeOffline.walkSources(configured: [.lrclib, .spicylyrics, .lrcRed], metadataResolved: false)
            == [.spicylyrics],
          "A-5: without metadata, only the id-only source (SpicyLyrics) still walks")
    check(CascadeOffline.walkSources(configured: [.lrclib, .lrcRed], metadataResolved: false).isEmpty,
          "A-5: with no id-only source configured, nothing walks and the caller surfaces the metadata error")
}

section("piggyback save upgrade judgement (audit A-7)")
do {
    let order: [LyricsSourceID] = [.lrclib, .lrcRed, .liriQo]
    func merged(_ components: [LyricsComponentKind: LyricsSourceID]) -> CascadeLyrics {
        var lyrics = CascadeLyrics(trackId: "a7")
        for (kind, source) in components {
            lyrics.provenance[kind] = ComponentProvenance(source: source, fetchedAt: fetchedAt, note: nil)
        }
        return lyrics
    }
    let savedAll: [String: String] = ["text": "official", "lineSync": "lrclib", "wordSync": "liriQo"]
    check(!CascadeOffline.isUpgrade(savedProvenance: savedAll,
                                    merged: merged([.text: .spotifyOfficial, .lineSync: .lrclib, .wordSync: .liriQo]),
                                    order: order),
          "A-7: the same components from the same sources are not an upgrade")
    check(CascadeOffline.isUpgrade(savedProvenance: savedAll,
                                   merged: merged([.text: .spotifyOfficial, .lineSync: .lrclib, .wordSync: .lrcRed]),
                                   order: order),
          "A-7: a word sync re-adopted from a higher-ranked source IS an upgrade (the old kind-set check froze it)")
    check(!CascadeOffline.isUpgrade(savedProvenance: savedAll,
                                    merged: merged([.text: .spotifyOfficial, .lineSync: .lrclib, .wordSync: .liriQo]),
                                    order: order),
          "A-7: a lower-ranked re-adoption is not an upgrade")
    check(CascadeOffline.isUpgrade(savedProvenance: ["text": "official", "lineSync": "lrclib"],
                                   merged: merged([.text: .spotifyOfficial, .lineSync: .lrclib, .wordSync: .liriQo]),
                                   order: order),
          "A-7: a component kind the entry lacks is an upgrade")
    check(CascadeOffline.isUpgrade(savedProvenance: ["text": "official", "lineSync": "lrclib", "wordSync": "liriQo", "incomplete": "walk-interrupted"],
                                   merged: merged([.text: .spotifyOfficial, .lineSync: .lrclib, .wordSync: .liriQo]),
                                   order: order),
          "A-7: an interrupted walk's partial entry is always upgraded by a delivered merge")
}

// MARK: - ISRC identity: one confirmed result per recording

section("ISRC identity keying")
let trackB = "ZYXWVUTSRQPONMLK987654"
let isrcA = "USRC12345678"
let isrcB = "USRC87654321"
let foreignFingerprint = "cascade/on/7,1/prefetch/standard"
do {
    // Normalization: spelling variants of one ISRC are one key;
    // values that are not ISRC-shaped are never keyed (the caller
    // falls back to the track key, so a malformed value can never
    // merge two recordings).
    check(LyricsIdentity.normalizedIsrc("us-rc1-23-45678") == isrcA,
          "ISRC: the hyphenated lowercase spelling did not normalize to the canonical key")
    check(LyricsIdentity.normalizedIsrc(isrcA) == isrcA, "ISRC: the canonical form changed")
    check(LyricsIdentity.normalizedIsrc("USRC123") == nil, "ISRC: a short value was accepted as a key")
    check(LyricsIdentity.normalizedIsrc("USRC123456789") == nil, "ISRC: a 13-character value was accepted as a key")
    check(LyricsIdentity.normalizedIsrc("") == nil && LyricsIdentity.normalizedIsrc(nil) == nil,
          "ISRC: an empty/absent value was accepted as a key")
}
do {
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    // Saved under the ISRC identity by one track ID...
    check(try store.saveCascade(trackId: trackId, isrc: isrcA, options: options, data: payloadData,
                                cascadeFingerprint: fingerprintA,
                                provenance: ["text": "official"]), "ISRC: the save under the ISRC key failed")
    check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("cascade-isrc-\(isrcA).json").path),
          "ISRC: the entry is not under the ISRC key")
    check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("cascade-\(trackId).json").path),
          "ISRC: the entry leaked into the saving track's key")
    // ...served to another track ID of the same recording. This is
    // the sharing the identity policy reserves for the ISRC key:
    // the store has no title/artist input at all, so the `meta:`
    // fingerprint can never become a storage key here.
    let shared = CascadeOffline.savedEntry(store: store, trackId: trackB, isrc: isrcA,
                                           options: options, fingerprint: fingerprintA)
    check(shared?.data == payloadData && shared?.isrc == isrcA,
          "ISRC: the result saved by one track ID was not served to another track ID of the recording")
    check(store.cascadeEntry(trackId: trackB, isrc: "us-rc1-23-45678", options: options, fingerprint: fingerprintA) != nil,
          "ISRC: a hyphenated spelling did not resolve to the same key")
    // Without an ISRC there is no sharing: the other track has nothing.
    check(store.cascadeEntry(trackId: trackB, options: options, fingerprint: fingerprintA) == nil,
          "ISRC: a track without the recording identity was served the shared entry")
    // A different recording's ISRC finds nothing.
    check(store.cascadeEntry(trackId: trackB, isrc: isrcB, options: options, fingerprint: fingerprintA) == nil,
          "ISRC: a different recording's key served this recording's entry")
    // The fingerprint stays a separate axis under the ISRC key.
    check(store.cascadeEntry(trackId: trackB, isrc: isrcA, options: options, fingerprint: foreignFingerprint) == nil,
          "ISRC: the shared entry leaked under another configuration's fingerprint")
    // Reopening keeps the sharing (the key is the file, not memory).
    let reopened = OfflineLyricsStore(directory: folder)
    check(reopened.cascadeEntry(trackId: trackB, isrc: isrcA, options: options, fingerprint: fingerprintA)?.data == payloadData,
          "ISRC: the shared entry did not survive reopening")
    // The shared file belongs to no track in listings or totals.
    check(reopened.savedTrackIds().isEmpty, "ISRC: the shared file was listed as a track's file")
    check(reopened.summary().files == 1 && reopened.summary().tracks == 0,
          "ISRC: the shared file skewed the summary's track count")
    // Removing one member track keeps the shared entry for the
    // others, but the removed track itself is never served again.
    try reopened.remove(trackIds: [trackB])
    check(reopened.cascadeEntry(trackId: trackB, isrc: isrcA, options: options, fingerprint: fingerprintA) == nil,
          "ISRC: a removed download was served through the recording's key")
    check(reopened.cascadeEntry(trackId: trackId, isrc: isrcA, options: options, fingerprint: fingerprintA) != nil,
          "ISRC: removing one track ID lost the recording's shared entry")
}
do {
    // Lazy migration: a legacy track-keyed entry keeps reading for
    // its own track (with or without an ISRC at hand), is NOT
    // shared to another track ID, and moves under the ISRC key
    // only when a later save files it there. The legacy file is
    // never deleted by the move.
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    check(try store.saveCascade(trackId: trackId, options: options, data: payloadData,
                                cascadeFingerprint: fingerprintA,
                                provenance: ["text": "official"]), "ISRC migration: the legacy save failed")
    check(store.cascadeEntry(trackId: trackId, isrc: isrcA, options: options, fingerprint: fingerprintA)?.data == payloadData,
          "ISRC migration: the legacy entry stopped reading for its own track once its ISRC was known")
    check(store.cascadeEntry(trackId: trackB, isrc: isrcA, options: options, fingerprint: fingerprintA) == nil,
          "ISRC migration: a legacy track-keyed entry was shared to another track ID without a confirmed ISRC save")
    let migratedPayload = Data([5, 5, 5, 5])
    check(try store.saveCascade(trackId: trackB, isrc: isrcA, options: options, data: migratedPayload,
                                cascadeFingerprint: fingerprintA,
                                provenance: ["text": "official"]), "ISRC migration: the ISRC save failed")
    check(store.cascadeEntry(trackId: trackId, isrc: isrcA, options: options, fingerprint: fingerprintA)?.data == migratedPayload,
          "ISRC migration: after the ISRC save, the first track was not served the shared entry")
    check(store.cascadeEntry(trackId: trackId, options: options, fingerprint: fingerprintA)?.data == payloadData,
          "ISRC migration: the track-keyed read changed (it must keep returning the legacy entry)")
    check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("cascade-\(trackId).json").path),
          "ISRC migration: the legacy track-keyed file was deleted")
}
do {
    // A file whose recorded ISRC disagrees with its key is not
    // served: copy the ISRC file under a different recording's key.
    let folder = tempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = OfflineLyricsStore(directory: folder)
    check(try store.saveCascade(trackId: trackId, isrc: isrcA, options: options, data: payloadData,
                                cascadeFingerprint: fingerprintA,
                                provenance: ["text": "official"]), "ISRC mismatch: the save failed")
    try FileManager.default.copyItem(
        at: folder.appendingPathComponent("cascade-isrc-\(isrcA).json"),
        to: folder.appendingPathComponent("cascade-isrc-\(isrcB).json"))
    let reopened = OfflineLyricsStore(directory: folder)
    check(reopened.cascadeEntry(trackId: trackB, isrc: isrcB, options: options, fingerprint: fingerprintA) == nil,
          "ISRC mismatch: an entry recorded under another ISRC was served through this key")
    check(reopened.cascadeEntry(trackId: trackB, isrc: isrcA, options: options, fingerprint: fingerprintA) != nil,
          "ISRC mismatch: the genuine entry stopped reading")
}

if failures > 0 {
    FileHandle.standardError.write(Data("\(failures) check(s) failed\n".utf8))
    exit(1)
}
print("CascadeOffline tests passed")
