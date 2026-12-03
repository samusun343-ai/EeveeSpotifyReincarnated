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
// stores their own is unconfiguredArrangement instead — the
// selected provider alone (checked below).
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

// Until the user stores an arrangement there is no default
// order: the unconfigured arrangement switches ONLY the
// selected provider on — Spotify's own lyrics included,
// everything else is off — so the cascade has no donors and
// does not run at all (the serve gates on a stored arrangement
// existing; these cases pin the arrangement's own shape). The
// list's order is the settings screen's display order: the
// selected provider first, the rest in their plain order.
let unconfigured = LyricsCascadeSettings.unconfiguredArrangement(selectedSource: .lrcRed)
check(
    unconfigured.order
        == [.lrcRed, .official, .spicylyrics, .lrclib, .liriQo, .genius, .petit],
    "unconfigured arrangement: the selected provider heads the display order"
)
check(
    unconfigured.activeOrder == [.lrcRed],
    "unconfigured arrangement: the selected provider is the only active source"
)
check(
    unconfigured.disabledSources.contains(.official),
    "unconfigured arrangement: Spotify's own lyrics are switched off like any other source"
)
check(
    LyricsCascadeSettings.unconfiguredArrangement(selectedSource: .notReplaced).activeOrder.isEmpty,
    "unconfigured arrangement without a selected provider has no active source"
)

// The unconfigured arrangement walked: the selected provider is
// the base when it answers, and there is nothing below it to
// donate — no completion is possible. And Spotify's own lyrics
// are not consulted at all: a song only they have has no base
// here (in the real serve, the unconfigured state never reaches
// the walk — the pre-cascade chain runs instead).
let unconfiguredWalk = walk(unconfigured) { _ in true }
check(unconfiguredWalk.base == .lrcRed,
      "unconfigured walk: the selected provider is the base")
check(unconfiguredWalk.donors.isEmpty,
      "unconfigured walk: there are no donors")
check(
    walk(unconfigured) { $0 == .official }.base == nil,
    "unconfigured walk: official alone answering makes no base"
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
var alreadyAligned = LyricsCascadeSettings()
alreadyAligned.order = [.liriQo, .official, .spicylyrics, .lrclib, .lrcRed, .genius, .petit]
check(
    !alreadyAligned.reconcile(withSelectedSource: .liriQo),
    "reconcile reports no change when the selection already tops the order"
)
check(
    !storedArrangement.reconcile(withSelectedSource: .notReplaced),
    "reconcile does nothing for a non-replacing selection"
)

// MARK: - Line timing fill (the generalized walk's new element)

func timed(_ pairs: [(Int?, String)]) -> [(startMs: Int?, text: String)] {
    pairs.map { (startMs: $0.0, text: $0.1) }
}

let unsyncedBase = timed([(nil, "First line"), (nil, "Second line"), (nil, "Third line")])
let timedDonor = timed([(1000, "First line"), (3000, "Second line"), (5000, "Third line")])

// An unsynced base and a donor carrying the same lines timed:
// every line gains the donor's start.
check(
    LyricsCompletion.lineTimingFill(base: unsyncedBase, donor: timedDonor)
        == [0: 1000, 1: 3000, 2: 5000],
    "an unsynced base gains every start from a timed donor"
)

// An untimed donor has no timing to give.
check(
    LyricsCompletion.lineTimingFill(base: unsyncedBase, donor: unsyncedBase).isEmpty,
    "an untimed donor fills no timing"
)

// The coverage gate at its boundary: 19 of 20 pairable lines
// paired is exactly 95% and fills; 18 of 20 is not proven to be
// the same edit and the donor is refused wholesale.
let twentyUntimed: [(startMs: Int?, text: String)] = (0..<20).map {
    (startMs: nil, text: "Line \($0)")
}
let nineteenDonor: [(startMs: Int?, text: String)] = (0..<19).map {
    (startMs: 1000 + $0 * 2000, text: "Line \($0)")
} + [(startMs: 99000, text: "A line the base does not have")]
check(
    LyricsCompletion.lineTimingFill(base: twentyUntimed, donor: nineteenDonor).count == 19,
    "coverage exactly at the 95% gate fills"
)
let eighteenDonor: [(startMs: Int?, text: String)] = (0..<18).map {
    (startMs: 1000 + $0 * 2000, text: "Line \($0)")
} + [(startMs: 99000, text: "A line the base does not have"),
     (startMs: 101000, text: "Another line the base does not have")]
check(
    LyricsCompletion.lineTimingFill(base: twentyUntimed, donor: eighteenDonor).isEmpty,
    "coverage below the 95% gate fills nothing"
)

// A donor whose lines diverge (another edit of the song) pairs
// too little of the base and is refused the same way.
let otherEdit = timed([
    (1000, "First line"), (3000, "Second line (radio edit)"), (5000, "Third line"),
    (7000, "Extra verse"), (9000, "Another extra")
])
check(
    LyricsCompletion.lineTimingFill(base: unsyncedBase, donor: otherEdit).isEmpty,
    "a donor whose lines diverge fills no timing"
)

// Repeated lines are ambiguous pairings, and under the gate
// they still fill: the monotone first candidate is the right
// one for a chorus, and the gate has already proven the two
// answers are the same edit.
let chorusBase = timed([(nil, "Chorus"), (nil, "Verse"), (nil, "Chorus")])
let chorusTimed = timed([(1000, "Chorus"), (3000, "Verse"), (5000, "Chorus")])
check(
    LyricsCompletion.lineTimingFill(base: chorusBase, donor: chorusTimed)
        == [0: 1000, 1: 3000, 2: 5000],
    "repeated lines fill from their first monotone candidate"
)
let chorusPairing = LyricsCompletion.linePairings(base: chorusBase, donor: chorusTimed)
check(
    chorusPairing.pairs == [0: 0, 1: 1, 2: 2] && chorusPairing.ambiguous == [0],
    "the first chorus line is the ambiguous pairing"
)

// Spacer lines (blank / "♪") prove nothing and never pair; once
// the gate passes they take the previous timed line's start —
// and a leading spacer takes the next one's.
let spacerBase = timed([(nil, "♪"), (nil, "First line"), (nil, ""), (nil, "Second line")])
let spacerDonor = timed([(500, "First line"), (2500, "Second line")])
check(
    LyricsCompletion.lineTimingFill(base: spacerBase, donor: spacerDonor)
        == [0: 500, 1: 500, 2: 500, 3: 2500],
    "spacer lines are positioned from their timed neighbours"
)

// A partially timed base: the timed lines keep their own
// starts, and the gate's coverage counts only the untimed
// pairable lines.
let partialBase = timed([(1000, "First line"), (nil, "Second line"), (nil, "Third line")])
let shiftedDonor = timed([(1500, "First line"), (3500, "Second line"), (5500, "Third line")])
check(
    LyricsCompletion.lineTimingFill(base: partialBase, donor: shiftedDonor)
        == [1: 3500, 2: 5500],
    "a partially timed base gains only its untimed lines' starts"
)

// MARK: - Missing tests (per element, against the base as it stands)

func view(
    _ lines: [(Int?, String, Bool)],
    alternatives: [(String, Int)] = []
) -> LyricsCompletion.BaseView {
    LyricsCompletion.BaseView(
        lines: lines.map { (startMs: $0.0, text: $0.1, hasSyllables: $0.2) },
        alternatives: alternatives.map { (language: $0.0, lineCount: $0.1) }
    )
}

let bareBase = view([(nil, "First line", false), (nil, "Second line", false)])
check(
    LyricsCompletion.isMissing(.lineTiming, in: bareBase, selectedLanguage: nil, karaokeEnabled: true),
    "an untimed base lacks line timing"
)
check(
    !LyricsCompletion.isMissing(.syllables, in: bareBase, selectedLanguage: nil, karaokeEnabled: true),
    "an untimed base lacks no syllables: there is no start to anchor them to"
)
check(
    LyricsCompletion.missingElements(in: bareBase, selectedLanguage: "ja", karaokeEnabled: true)
        == [.lineTiming, .translation],
    "missing elements come back in dependency order"
)

let timedNoSyllables = view([(1000, "First line", false), (3000, "Second line", true)])
check(
    !LyricsCompletion.isMissing(.lineTiming, in: timedNoSyllables, selectedLanguage: nil, karaokeEnabled: true),
    "a timed base lacks no line timing"
)
check(
    LyricsCompletion.isMissing(.syllables, in: timedNoSyllables, selectedLanguage: nil, karaokeEnabled: true),
    "a timed line without syllables lacks syllables while karaoke is on"
)
check(
    !LyricsCompletion.isMissing(.syllables, in: timedNoSyllables, selectedLanguage: nil, karaokeEnabled: false),
    "with karaoke off, syllables are never missing"
)

let translatedBase = view([(1000, "First line", true)], alternatives: [("ja", 1)])
check(
    !LyricsCompletion.isMissing(.translation, in: translatedBase, selectedLanguage: "ja", karaokeEnabled: true),
    "a base carrying the selected language lacks no translation"
)
check(
    LyricsCompletion.isMissing(.translation, in: translatedBase, selectedLanguage: "en", karaokeEnabled: true),
    "a translation in another language does not fill the selected one's lack"
)
check(
    !LyricsCompletion.isMissing(.translation, in: translatedBase, selectedLanguage: nil, karaokeEnabled: true),
    "no selected language, no translation lack"
)

// The syncType promotion's test: every text line timed, spacer
// lines proving nothing either way.
check(LyricsCompletion.allTextLinesTimed(timedDonor),
      "every text line timed: the base promotes to line-synced")
check(!LyricsCompletion.allTextLinesTimed(unsyncedBase),
      "an untimed base does not promote")
check(
    LyricsCompletion.allTextLinesTimed(timed([(1000, "First line"), (nil, "♪")])),
    "a spacer line does not block the promotion"
)

// MARK: - The generalized walk, composed from the primitives

// One base, three lacks, three donors: the walk the serve
// performs, at the decision layer. The base is unsynced and
// carries no translation; donor one times it, donor two's
// syllables anchor onto the filled timings, donor three's
// translation transplants. Each element is attempted only
// while it is missing, in dependency order — the composition
// applyLyricsCompletion performs per donor.
var walkBase = LyricsCompletion.BaseView(
    lines: [
        (startMs: nil, text: "First line", hasSyllables: false),
        (startMs: nil, text: "Second line", hasSyllables: false),
        (startMs: nil, text: "Third line", hasSyllables: false),
    ],
    alternatives: []
)
var walkStarts: [Int?] = [nil, nil, nil]

let walkTiming = LyricsCompletion.lineTimingFill(
    base: walkBase.lines.map { (startMs: $0.startMs, text: $0.text) },
    donor: timedDonor
)
for (index, startMs) in walkTiming { walkStarts[index] = startMs }
check(walkStarts == [1000, 3000, 5000], "walk: the first donor times the base")
walkBase.lines = zip(walkStarts, walkBase.lines).map {
    (startMs: $0.0, text: $0.1.text, hasSyllables: $0.1.hasSyllables)
}
check(
    LyricsCompletion.missingElements(in: walkBase, selectedLanguage: "ja", karaokeEnabled: true)
        == [.syllables, .translation],
    "walk: after the timing fill, syllables and translation are what remain missing"
)

let walkTimedIndices = walkStarts.indices.filter { walkStarts[$0] != nil }
let walkSyllableFills = LyricsCompletion.syllableFills(
    base: walkTimedIndices.map {
        (startMs: walkStarts[$0]!, text: walkBase.lines[$0].text)
    },
    donor: lines([(1000, "First line"), (3000, "Second line"), (5000, "Third line")]),
    donorSpans: spans([[(1000, 1400)], [(3000, 3400)], [(5000, 5600)]])
)
check(
    walkSyllableFills.map { walkTimedIndices[$0.baseIndex] } == [0, 1, 2],
    "walk: the second donor's syllables anchor onto the filled timings"
)

check(
    LyricsCompletion.translationFill(
        base: lines([(1000, "First line"), (3000, "Second line"), (5000, "Third line")]),
        donor: lines([(1000, "First line"), (3000, "Second line"), (5000, "Third line")]),
        alternativeLines: ["一行目", "二行目", "三行目"]
    ) == ["一行目", "二行目", "三行目"],
    "walk: the third donor fills the translation"
)

// MARK: - Omission-form translations

// translationFill's own precondition: an alternative shorter
// than the donor's body (an omission form that was never
// expanded) fills nothing — and must not trap on the window
// range while deciding so. The serve-side gates used to be the
// only thing standing between this shape and a crash.
check(
    LyricsCompletion.translationFill(
        base: base, donor: base,
        alternativeLines: ["一行目", "二行目"]
    ) == nil,
    "a short alternative fills nothing instead of trapping"
)

// A stub detector for the expansion cases: kana marks Japanese,
// ASCII letters mark English, anything else is undetectable.
func stubLineLanguage(_ text: String) -> String? {
    if text.contains(where: { $0.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) }) {
        return "ja"
    }
    if text.contains(where: { $0.isLetter }) {
        return "en"
    }
    return nil
}

// A mixed body: two Japanese lines, one line already in the
// target language, one ♪ spacer. The omission-form translation
// carries only the two Japanese lines' translations.
let mixedDonor = [
    "朝の光の中で", "We were running fast", "夜の静けさ", "♪"
]
let omissionAlternative = ["In the morning light", "The quiet of the night"]

check(
    LyricsCompletion.expandedAlternativeLines(
        donorLines: mixedDonor,
        alternativeLines: omissionAlternative,
        targetLanguage: "en-US",
        lineLanguage: stubLineLanguage
    ) == ["In the morning light", "We were running fast", "The quiet of the night", "♪"],
    "the omission form expands with the omitted lines' own text"
)

// The expanded alternative then fills through the ordinary
// window proof, end to end.
check(
    LyricsCompletion.translationFill(
        base: lines([(1000, "朝の光の中で"), (3000, "We were running fast"), (5000, "夜の静けさ"), (7000, "♪")]),
        donor: lines([(1000, "朝の光の中で"), (3000, "We were running fast"), (5000, "夜の静けさ"), (7000, "♪")]),
        alternativeLines: LyricsCompletion.expandedAlternativeLines(
            donorLines: mixedDonor,
            alternativeLines: omissionAlternative,
            targetLanguage: "en",
            lineLanguage: stubLineLanguage
        ) ?? []
    ) == ["In the morning light", "We were running fast", "The quiet of the night", "♪"],
    "the expanded alternative fills the translation"
)

// A shortage that does not equal the omittable lines refuses:
// one line too many for the omissions there are.
check(
    LyricsCompletion.expandedAlternativeLines(
        donorLines: mixedDonor,
        alternativeLines: ["In the morning light", "An extra line", "The quiet of the night"],
        targetLanguage: "en",
        lineLanguage: stubLineLanguage
    ) == nil,
    "a shortage that is not the omissions refuses the expansion"
)

// A consumed line confidently in another language breaks the
// hypothesis: this is not this body's translation.
check(
    LyricsCompletion.expandedAlternativeLines(
        donorLines: mixedDonor,
        alternativeLines: ["朝の光のなかで", "The quiet of the night"],
        targetLanguage: "en",
        lineLanguage: stubLineLanguage
    ) == nil,
    "a consumed line in the wrong language refuses the expansion"
)

// A full-length alternative is not an omission form at all.
check(
    LyricsCompletion.expandedAlternativeLines(
        donorLines: mixedDonor,
        alternativeLines: ["One", "Two", "Three", "Four"],
        targetLanguage: "en",
        lineLanguage: stubLineLanguage
    ) == nil,
    "a full-length alternative is not expanded"
)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}

print("CascadeCompletion: all checks passed")
