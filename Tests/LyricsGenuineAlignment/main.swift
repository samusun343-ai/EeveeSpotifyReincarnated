import Foundation

// LyricsGenuineAlignment: the proofs the genuine-attribute
// transplants (translation / syllable fills) require before
// anything moves between the genuine response and a provider's.
// The cases are the shapes measured on the project's verification
// tracks (2026-12-01, one provider's timings against another's):
// same-lineage timings agree exactly; cross-lineage timings of the
// same version sit a systematic ~0.5s apart; providers add credit
// lines and merge lines the other source keeps apart.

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

// Same lineage (Our Memories: LRCLIB against LiriQo agreed on all
// 24 lines at 0ms): everything proves out, shifts are zero.
let base = lines([(1000, "First line"), (3000, "Second line"), (5000, "Third line")])
check(LyricsGenuineAlignment.sameLines(base: base, donor: base), "identical lists are the same lines")
let identicalPairings = LyricsGenuineAlignment.syllablePairings(base: base, donor: base)
check(identicalPairings.count == 3 && identicalPairings.allSatisfy { $0.shiftMs == 0 }, "identical lists pair with zero shift")

// Cross-lineage (Stand Out Fit In: QQ-derived against LRCLIB,
// median drift 525ms, max 1053ms): the translation proof ignores
// timing and holds; syllable pairings form and re-anchor by each
// line's own shift.
let shifted = lines([(1525, "First line"), (3760, "Second line"), (6053, "Third line")])
check(LyricsGenuineAlignment.sameLines(base: base, donor: shifted), "same texts at other timings are the same lines for translation")
let shiftedPairings = LyricsGenuineAlignment.syllablePairings(base: base, donor: shifted)
check(shiftedPairings.map { $0.shiftMs } == [-525, -760, -1053], "cross-lineage pairings re-anchor per line")

// A provider's extra lines (LiriQo's credit lines) break the
// positional proof: no translation transplant.
let withCredits = lines([(0, "Lyrics by: Someone"), (500, "Produced by: Someone")] + base.map { ($0.startMs + 6000, $0.text) })
check(!LyricsGenuineAlignment.sameLines(base: withCredits, donor: base), "extra credit lines break the translation proof")

// One line's text differs (another edit of the song): the
// translation proof fails wholesale; the syllable pairing skips
// just that line.
let edited = lines([(1000, "First line"), (3000, "Second line (radio edit)"), (5000, "Third line")])
check(!LyricsGenuineAlignment.sameLines(base: base, donor: edited), "one differing line breaks the translation proof")
let editedPairings = LyricsGenuineAlignment.syllablePairings(base: base, donor: edited)
check(editedPairings.map { $0.baseIndex } == [0, 2], "syllable pairing skips the differing line only")

// Merged lines (the TTML shape): the merged text is not exactly
// either line's text, so it pairs with nothing.
let merged = lines([(1000, "First line, Second line"), (5000, "Third line")])
check(!LyricsGenuineAlignment.sameLines(base: merged, donor: base), "merged lines break the translation proof")
check(LyricsGenuineAlignment.syllablePairings(base: merged, donor: base).map { $0.baseIndex } == [1], "a merged line pairs with nothing")

// Beyond the drift window there is no pairing; inside it there is.
let far = lines([(3500, "First line"), (3000, "Second line"), (5000, "Third line")])
check(LyricsGenuineAlignment.syllablePairings(base: base, donor: far).map { $0.baseIndex } == [1, 2], "a line 2.5s off pairs with nothing")
let near = lines([(2500, "First line"), (3000, "Second line"), (5000, "Third line")])
check(LyricsGenuineAlignment.syllablePairings(base: base, donor: near).first?.shiftMs == -1500, "a line 1.5s off pairs and re-anchors")

// Repeated identical lines pair in order, each with its nearest.
let repeats = lines([(10000, "Oh"), (10500, "Oh"), (11000, "Yeah")])
let repeatsGenuine = lines([(10200, "Oh"), (10400, "Oh"), (11000, "Yeah")])
let repeatPairings = LyricsGenuineAlignment.syllablePairings(base: repeats, donor: repeatsGenuine)
check(repeatPairings.map { $0.donorIndex } == [0, 1, 2], "repeats pair in order")

// Comparison form: case, spacing and the "♪" placeholder for a
// textless line count as the same line for the translation proof,
// but a syllable pairing needs the exact text (spans count its
// characters).
let sloppy = lines([(1000, "first  line"), (3000, "♪"), (5000, "Third line")])
let tidy = lines([(1000, "First line"), (3000, ""), (5000, "Third line")])
check(LyricsGenuineAlignment.sameLines(base: sloppy, donor: tidy), "comparison form equates case, spacing and the placeholder")
check(LyricsGenuineAlignment.syllablePairings(base: sloppy, donor: tidy).map { $0.baseIndex } == [2], "syllable pairing demands the exact text")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}

print("LyricsGenuineAlignment: all checks passed")
