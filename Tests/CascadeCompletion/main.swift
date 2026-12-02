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

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}

print("CascadeCompletion: all checks passed")
