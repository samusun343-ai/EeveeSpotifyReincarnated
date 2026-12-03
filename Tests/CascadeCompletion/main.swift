import Foundation

// LyricsCompletion: the cascade fill's decisions — whether a
// donor's translation transplants onto the base, which lines
// gain syllables and where the spans land, and whether the
// syllable fill runs at all. The proofs underneath (windows,
// pairings, the drift cap) are LyricsGenuineAlignment's own
// suite; these cases pin what the completion does with a passed
// or failed proof, in the shapes the alignment suite measured.

var failures = 0

func check(_ condition: Bool, _ label: String) {
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

func lines(_ pairs: [(Int, String)]) -> [(startMs: Int, text: String)] {
    pairs.map { (startMs: $0.0, text: $0.1) }
}

let base = lines([(1000, "First line"), (3000, "Second line"), (5000, "Third line")])

// MARK: - Translation fill

// The plain case: the donor's body is the base's lines, so the
// alternative's lines transplant whole.
check(
    LyricsCompletion.translationFill(
        base: base, donor: base,
        alternativeLines: ["一行目", "二行目", "三行目"]
    ) == ["一行目", "二行目", "三行目"],
    "identical bodies fill the translation whole"
)

// The donor's credit lines sit at the head (LiriQo's shape): the
// window after them selects the song's lines out of the
// alternative, whose lines map onto the donor's whole body.
let creditDonor = lines(
    [(0, "Lyrics by: Someone"), (500, "Produced by: Someone")]
        + base.map { ($0.startMs + 6000, $0.text) }
)
check(
    LyricsCompletion.translationFill(
        base: base, donor: creditDonor,
        alternativeLines: ["作詞: 誰か", "作曲: 誰か", "一行目", "二行目", "三行目"]
    ) == ["一行目", "二行目", "三行目"],
    "head credit lines fill the window after them"
)

// One differing line (another edit of the song): no window
// proves out, and nothing fills — a translation belonging to
// another version's lines is worse than none.
let edited = lines([(1000, "First line"), (3000, "Second line (radio edit)"), (5000, "Third line")])
check(
    LyricsCompletion.translationFill(
        base: base, donor: edited,
        alternativeLines: ["一行目", "二行目（ラジオ編集）", "三行目"]
    ) == nil,
    "a differing line fills no translation"
)

// A donor shorter than the base proves nothing either.
check(
    LyricsCompletion.translationFill(
        base: creditDonor, donor: base,
        alternativeLines: ["一行目", "二行目", "三行目"]
    ) == nil,
    "a shorter donor fills no translation"
)

// A passage repeated verbatim windows at both of its positions.
// When the two windows select DIFFERENT alternative lines, the
// fill is genuinely ambiguous — the base's chorus occurs once in
// the body the alternative maps onto, and either selection could
// be the wrong occurrence — so nothing fills.
let chorus = lines([(1000, "Chorus"), (3000, "Verse"), (5000, "Chorus")])
let chorusDonor = lines([
    (0, "Chorus"), (2000, "Verse"), (4000, "Chorus"),
    (6000, "Chorus"), (8000, "Verse"), (10000, "Chorus")
])
check(
    LyricsCompletion.translationFill(
        base: chorus, donor: chorusDonor,
        alternativeLines: [
            "コーラス（1番）", "ヴァース", "コーラス（1番）",
            "コーラス（2番）", "ヴァース", "コーラス（2番）"
        ]
    ) == nil,
    "windows selecting different lines fill nothing (ambiguity)"
)

// When both windows select the SAME lines, there is nothing to
// be ambiguous about and the fill proceeds.
check(
    LyricsCompletion.translationFill(
        base: chorus, donor: chorusDonor,
        alternativeLines: [
            "コーラス", "ヴァース", "コーラス",
            "コーラス", "ヴァース", "コーラス"
        ]
    ) == ["コーラス", "ヴァース", "コーラス"],
    "windows selecting the same lines fill"
)

// MARK: - Syllable fill gate

// The fill runs only while karaoke is enabled and the base is
// timed: with karaoke off, served syllables would render as
// karaoke highlighting against the setting, so nothing is ever
// filled; an unsynced base has no line starts to anchor to.
check(LyricsCompletion.syllableFillRuns(karaokeEnabled: true, baseIsUnsynced: false),
      "karaoke on, timed base: the syllable fill runs")
check(!LyricsCompletion.syllableFillRuns(karaokeEnabled: false, baseIsUnsynced: false),
      "karaoke off: no syllables are ever filled")
check(!LyricsCompletion.syllableFillRuns(karaokeEnabled: true, baseIsUnsynced: true),
      "unsynced base: the syllable fill does not run")
check(!LyricsCompletion.syllableFillRuns(karaokeEnabled: false, baseIsUnsynced: true),
      "karaoke off and unsynced: the syllable fill does not run")

// MARK: - Syllable fills

func spans(_ perLine: [[(Int64, Int64)]]) -> [[(startMs: Int64, endMs: Int64)]] {
    perLine.map { $0.map { (startMs: $0.0, endMs: $0.1) } }
}

// Same lineage (timings agree exactly): spans land unchanged.
let exactFills = LyricsCompletion.syllableFills(
    base: base, donor: base,
    donorSpans: spans([[(1000, 1400), (1500, 1900)], [(3000, 3400)], [(5000, 5600)]])
)
check(exactFills.map { $0.baseIndex } == [0, 1, 2], "identical timings fill every line")
check(exactFills.first?.spans.map { [$0.startMs, $0.endMs] } == [[1000, 1400], [1500, 1900]],
      "identical timings leave spans unchanged")

// Cross-lineage (the donor's production sits ~0.5s later): each
// line's spans re-anchor onto the base line's own start — the
// first span of a filled line starts at the base line's start,
// not the donor's.
let lateDonor = lines([(1525, "First line"), (3760, "Second line"), (6053, "Third line")])
let lateFills = LyricsCompletion.syllableFills(
    base: base, donor: lateDonor,
    donorSpans: spans([[(1525, 1900), (2000, 2400)], [(3760, 4100)], [(6053, 6500)]])
)
check(lateFills.map { $0.baseIndex } == [0, 1, 2], "cross-lineage timings fill every line")
check(lateFills.first?.spans.map { [$0.startMs, $0.endMs] } == [[1000, 1375], [1475, 1875]],
      "spans re-anchor onto the base line's start")
check(lateFills.last?.spans.first?.startMs == 5000,
      "each line re-anchors by its own shift")

// Beyond the drift cap (2s) a line pairs with nothing and keeps
// the base's timing; the cap is per line, so the rest still
// complete.
let farDonor = lines([(3500, "First line"), (3000, "Second line"), (5000, "Third line")])
let farFills = LyricsCompletion.syllableFills(
    base: base, donor: farDonor,
    donorSpans: spans([[(3500, 3900)], [(3000, 3400)], [(5000, 5600)]])
)
check(farFills.map { $0.baseIndex } == [1, 2],
      "a line beyond the drift cap fills nothing, the rest still fill")

// A donor line carrying no spans fills nothing for its pair.
let sparseFills = LyricsCompletion.syllableFills(
    base: base, donor: base,
    donorSpans: spans([[(1000, 1400)], [], [(5000, 5600)]])
)
check(sparseFills.map { $0.baseIndex } == [0, 2],
      "a donor line without spans fills nothing")

// A line whose text differs (another edit) pairs with nothing;
// its neighbours are unaffected.
let editedFills = LyricsCompletion.syllableFills(
    base: base, donor: edited,
    donorSpans: spans([[(1000, 1400)], [(3000, 3400)], [(5000, 5600)]])
)
check(editedFills.map { $0.baseIndex } == [0, 2],
      "a differing line fills nothing, its neighbours still fill")

// MARK: - Cascade configuration (order, enabled, official's place)

// The serve's decisions over the user's configuration, in the
// shapes the engine walks them: the base is the first active
// source that yields lyrics, and completion mines only the
// active sources below it.
func walk(
    _ settings: LyricsCascadeSettings,
    hasLyrics: (LyricsCascadeSource) -> Bool
) -> (base: LyricsCascadeSource?, donors: [LyricsCascadeSource]) {
    guard settings.enabled else { return (nil, []) }
    guard let base = settings.activeOrder.first(where: hasLyrics) else {
        return (nil, [])
    }
    return (base, settings.donors(below: base))
}

// The plain order (the stored value's raw material): every
// source on, Spotify's own lyrics first, the providers below in
// their picker order. The arrangement in effect until the user
// stores their own is defaultArrangement instead — the selected
// provider on top (checked below).
let defaultSettings = LyricsCascadeSettings()
check(defaultSettings.enabled, "the cascade is on by default")
check(
    defaultSettings.activeOrder == LyricsCascadeSource.allCases,
    "the plain order has every source active, official first"
)
check(
    LyricsCascadeSource.allCases.dropFirst().compactMap(\.provider)
        == LyricsSource.allCases,
    "the provider entries follow the source picker's order"
)
check(
    LyricsCascadeSource.official.provider == nil
        && LyricsCascadeSource.entry(for: .notReplaced) == nil
        && LyricsSource.allCases.allSatisfy {
            LyricsCascadeSource.entry(for: $0)?.provider == $0
        },
    "official is the only non-provider entry; every provider maps to its entry"
)

// Plain-order walk: Spotify's own lyrics answer, so they are the
// base and every provider sits below as a potential donor.
let defaultWalk = walk(defaultSettings) { _ in true }
check(defaultWalk.base == .official, "plain-order walk: official is the base when it has lyrics")
check(
    defaultWalk.donors == Array(LyricsCascadeSource.allCases.dropFirst()),
    "plain-order walk: every provider is a donor below official"
)

// Spotify's lyrics switched off: they are not consulted at all,
// even though they would have answered — the first provider with
// lyrics is the base instead.
var noOfficial = LyricsCascadeSettings()
noOfficial.disabledSources = [.official]
let noOfficialWalk = walk(noOfficial) { _ in true }
check(noOfficialWalk.base == .spicylyrics,
      "official disabled: the first provider becomes the base")
check(!noOfficialWalk.donors.contains(.official),
      "official disabled: official is never a donor either")

// Spotify's lyrics moved below a provider: the provider is the
// base, and Spotify's own lyrics fill from below like any donor.
var officialSecond = LyricsCascadeSettings()
officialSecond.order = [.lrclib, .official, .spicylyrics, .lrcRed, .liriQo, .genius, .petit]
let officialSecondWalk = walk(officialSecond) { _ in true }
check(officialSecondWalk.base == .lrclib,
      "official ranked second: the provider above it is the base")
check(officialSecondWalk.donors.first == .official,
      "official ranked second: official is the first donor")

// A switched-off provider is skipped wherever it would have been
// consulted — as a base candidate and as a donor.
var noLrclib = LyricsCascadeSettings()
noLrclib.disabledSources = [.lrclib]
let noLrclibWalk = walk(noLrclib) { $0 == .lrclib || $0 == .lrcRed }
check(noLrclibWalk.base == .lrcRed,
      "a disabled provider never becomes the base")
let donorWalk = walk(noLrclib) { $0 == .official }
check(!donorWalk.donors.contains(.lrclib) && donorWalk.donors.first == .spicylyrics,
      "a disabled provider is skipped among the donors")

// Nothing below the last active source: no donors at all. And a
// source outside the active order has no donors either.
check(defaultSettings.donors(below: .petit).isEmpty,
      "the last source has no donors below it")
check(noOfficial.donors(below: .official).isEmpty,
      "a disabled source has no donors below it")

// With the cascade off there is no walk: the engine serves the
// selected provider's own chain instead.
var cascadeOff = LyricsCascadeSettings()
cascadeOff.enabled = false
check(walk(cascadeOff) { _ in true }.base == nil,
      "cascade off: no source is consulted as a cascade entry")

// Reordering follows the list's drag semantics over the whole
// arrangement, disabled sources included.
var reordered = LyricsCascadeSettings()
reordered.move(fromOffsets: IndexSet(integer: 0), toOffset: reordered.normalizedOrder.count)
check(reordered.normalizedOrder.first == .spicylyrics
      && reordered.normalizedOrder.last == .official,
      "moving the first source to the end puts official last")
var movedUp = LyricsCascadeSettings()
movedUp.move(fromOffsets: IndexSet(integer: 3), toOffset: 1)
check(movedUp.normalizedOrder[1] == .lrcRed
      && movedUp.normalizedOrder[0] == .official,
      "moving a source up inserts it at the destination")

// A stored order that predates a source (or repeats one) is
// normalized, not rejected: each known source exactly once, the
// missing ones appended in their default relative places.
var stale = LyricsCascadeSettings()
stale.order = [.genius, .official, .genius]
check(
    stale.normalizedOrder.first == .genius
        && stale.normalizedOrder.count == LyricsCascadeSource.allCases.count
        && Set(stale.normalizedOrder) == Set(LyricsCascadeSource.allCases),
    "a stale stored order normalizes to every source exactly once"
)

// Until the user stores an arrangement, the selected provider
// is the top of the cascade — the selected source IS the
// cascade's top source — with Spotify's own lyrics directly
// below it and the remaining providers in their plain order.
check(
    LyricsCascadeSettings.defaultArrangement(selectedSource: .lrcRed).order
        == [.lrcRed, .official, .spicylyrics, .lrclib, .liriQo, .genius, .petit],
    "default arrangement: the selected provider is the top source"
)
check(
    LyricsCascadeSettings.defaultArrangement(selectedSource: .spicylyrics).order
        == [.spicylyrics, .official, .lrclib, .lrcRed, .liriQo, .genius, .petit],
    "default arrangement: official sits directly below the selected provider"
)
check(
    LyricsCascadeSettings.defaultArrangement(selectedSource: .notReplaced).order
        == LyricsCascadeSource.allCases,
    "default arrangement without a selected provider is the plain order"
)

// The effective default walked: the selected provider answers,
// so it is the base — Spotify's own lyrics are not even
// consulted as the base — and official is the first donor below
// it, the place it fills a missing translation or syllables from.
let effectiveDefault = LyricsCascadeSettings.defaultArrangement(selectedSource: .lrcRed)
let effectiveWalk = walk(effectiveDefault) { _ in true }
check(effectiveWalk.base == .lrcRed,
      "effective default walk: the selected provider is the base")
check(
    effectiveWalk.donors
        == [.official, .spicylyrics, .lrclib, .liriQo, .genius, .petit],
    "effective default walk: official is the first donor below the selected provider"
)

// The selected provider has no lyrics for a song but Spotify
// does: official becomes the base, and only the sources below it
// donate — the selected provider is above the base here, so it
// is not consulted again as a donor.
let officialBaseWalk = walk(effectiveDefault) { $0 == .official }
check(officialBaseWalk.base == .official,
      "effective default walk: official is the base when the selected provider has none")
check(
    officialBaseWalk.donors == [.spicylyrics, .lrclib, .liriQo, .genius, .petit],
    "effective default walk: donors are the sources below the base only"
)

// MARK: - Settings: reconciliation with a changed selection

// A stored arrangement was made under a previous selection:
// when the selection changes, the stored order follows it —
// the new selection goes to the top and is switched on, and
// every other entry keeps its place and state.
var storedArrangement = LyricsCascadeSettings()
storedArrangement.order = [.official, .genius, .lrclib, .spicylyrics, .lrcRed, .liriQo, .petit]
storedArrangement.disabledSources = [.lrcRed]
check(
    storedArrangement.reconcile(withSelectedSource: .lrcRed),
    "reconcile reports a change when the selection sat low and disabled"
)
check(
    storedArrangement.normalizedOrder.first == .lrcRed
        && !storedArrangement.disabledSources.contains(.lrcRed),
    "reconcile puts the new selection on top and enables it"
)
check(
    storedArrangement.normalizedOrder.dropFirst().first == .official
        && storedArrangement.normalizedOrder.last == .petit,
    "reconcile keeps the other entries' relative order"
)
var alreadyAligned = LyricsCascadeSettings.defaultArrangement(selectedSource: .liriQo)
check(
    !alreadyAligned.reconcile(withSelectedSource: .liriQo),
    "reconcile reports no change when the selection already tops the order"
)
check(
    !storedArrangement.reconcile(withSelectedSource: .notReplaced),
    "reconcile does nothing for a non-replacing selection"
)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}

print("CascadeCompletion: all checks passed")
