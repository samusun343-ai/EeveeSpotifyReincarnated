import Foundation

/// Pairs a timestamped translation with the body's lines when the two
/// clocks disagree slightly — the alignment half of source-supplied
/// translation adoption (the other half, LyricsTranslationVerification,
/// judges the paired text itself).
///
/// The translation strings providers ship are LRC with centisecond
/// stamps, while the body's offsets come from word timings at full
/// millisecond precision; the two roundings of the same performance
/// routinely differ by a few milliseconds. Measured on a genuine case
/// (米津玄師 "Lemon" via LiriQo's qq_portato track: 54 body lines, 54
/// translation lines), the per-line disagreement ran 0–9ms (median
/// 4ms) — yet the previous rule, which demanded every body offset
/// appear verbatim among the translation's timestamps, discarded the
/// whole translation over a 1ms rounding difference on the first line.
///
/// Pairing is therefore by timestamp order on both sides — the k-th
/// earliest body line takes the k-th earliest translation line — and
/// every pair must agree within `toleranceMs`. The count must still
/// match exactly and the translation's timestamps must be unique:
/// without those, pairing is a guess, and a shifted translation is
/// worse than none. The tolerance is ~2.8× the largest genuine drift
/// measured, while translation stamps in the measured catalogues are
/// always hundreds of milliseconds apart, so a 25ms window cannot
/// reach a neighbouring line's stamp; a different song's translation
/// (measured cross-pairing drift: up to 167 seconds) stays rejected
/// by orders of magnitude.
enum LyricsTranslationAlignment {
    /// Maximum |body offset − translation timestamp| for one pair.
    static let toleranceMs = 25

    /// The translation's lines reordered into body order, or nil when
    /// the two cannot be aligned with certainty: a count mismatch, a
    /// body line without an offset, a duplicated translation
    /// timestamp, or any pair further apart than the tolerance.
    static func alignedLines(
        translationTimed: [(startMs: Int, text: String)],
        bodyOffsetsMs: [Int?]
    ) -> [String]? {
        guard !translationTimed.isEmpty,
              translationTimed.count == bodyOffsetsMs.count else {
            return nil
        }

        let sortedTranslation = translationTimed.sorted { $0.startMs < $1.startMs }

        for index in sortedTranslation.indices.dropFirst() {
            // A repeated timestamp would make the pairing ambiguous.
            guard sortedTranslation[index].startMs != sortedTranslation[index - 1].startMs else {
                return nil
            }
        }

        var bodyEntries: [(index: Int, offsetMs: Int)] = []

        for (index, offsetMs) in bodyOffsetsMs.enumerated() {
            guard let offsetMs else {
                return nil
            }

            bodyEntries.append((index: index, offsetMs: offsetMs))
        }

        let sortedBody = bodyEntries.sorted { $0.offsetMs < $1.offsetMs }

        var lines = [String](repeating: "", count: bodyOffsetsMs.count)

        for (body, translation) in zip(sortedBody, sortedTranslation) {
            guard abs(body.offsetMs - translation.startMs) <= toleranceMs else {
                return nil
            }

            lines[body.index] = translation.text
        }

        return lines
    }

    /// The omission-tolerant pairing: a translation that leaves
    /// out the lines already in its own language — a mixed-language
    /// song's translation omits its target-language lines, an
    /// untranslated credit line is simply absent — has FEWER
    /// stamps than the body has lines, and the strict pairing
    /// above refuses it wholesale. Here every translation stamp
    /// must still pair with a distinct body offset within
    /// `toleranceMs` — that pairing is the proof the translation
    /// belongs to this body — and the body lines no stamp pairs
    /// with take their own text, which is what the translation's
    /// full form carries for them (their translation is
    /// themselves). Pairing is monotone in timestamp order on
    /// both sides: a body offset too early for one stamp is too
    /// early for every later stamp, so a skipped body line is
    /// unambiguously an omission. A stamp that pairs with
    /// nothing, a duplicated stamp, or a body line without an
    /// offset refuses the whole translation, as above. With equal
    /// counts this reduces to the strict pairing exactly.
    static func alignedLinesAllowingOmissions(
        translationTimed: [(startMs: Int, text: String)],
        bodyLines: [(offsetMs: Int?, text: String)]
    ) -> [String]? {
        guard !translationTimed.isEmpty,
              translationTimed.count <= bodyLines.count else {
            return nil
        }

        let sortedTranslation = translationTimed.sorted { $0.startMs < $1.startMs }

        for index in sortedTranslation.indices.dropFirst() {
            // A repeated timestamp would make the pairing ambiguous.
            guard sortedTranslation[index].startMs != sortedTranslation[index - 1].startMs else {
                return nil
            }
        }

        var bodyEntries: [(index: Int, offsetMs: Int)] = []

        for (index, line) in bodyLines.enumerated() {
            guard let offsetMs = line.offsetMs else {
                return nil
            }

            bodyEntries.append((index: index, offsetMs: offsetMs))
        }

        let sortedBody = bodyEntries.sorted { $0.offsetMs < $1.offsetMs }

        // Every body line starts as its own translation; the
        // paired ones are overwritten with the translation's text.
        var lines = bodyLines.map(\.text)
        var bodyPosition = 0

        for translation in sortedTranslation {
            // Body lines too early for this stamp are omissions:
            // no later stamp can pair with them either.
            while bodyPosition < sortedBody.count,
                  sortedBody[bodyPosition].offsetMs < translation.startMs - toleranceMs {
                bodyPosition += 1
            }

            guard bodyPosition < sortedBody.count,
                  abs(sortedBody[bodyPosition].offsetMs - translation.startMs) <= toleranceMs
            else {
                return nil
            }

            lines[sortedBody[bodyPosition].index] = translation.text
            bodyPosition += 1
        }

        return lines
    }
}
