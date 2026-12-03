import Foundation

/// Whether — and how — a base response's lines and a donor
/// response's lines are the same lines, for the cascade's fills in
/// CustomLyrics.x.swift (a donor's translation and syllable timing
/// completing the base — Spotify's own response — where it lacks
/// them). Two independently produced line lists of one song are
/// NOT interchangeable by position alone, and the checks here exist
/// because of what real pairs look like (measured 2026-12-01 on the
/// project's verification tracks, one provider's timings against
/// another's — the genuine response is a third production of the
/// same kind):
///
/// - Providers add lines Spotify does not serve (LiriQo's word
///   timings for Stand Out Fit In open with two credit lines) and
///   merge or split lines differently (lrc.red's TTML serves
///   "I just wanna be myself, I can't be someone else" as one
///   line), so counts and positions diverge even for one version.
/// - Timing productions of the same version disagree: QQ-derived
///   timings sit a systematic ~0.5s from LRCLIB's (median 525ms,
///   max 1053ms across 52 text-equal pairs), while same-lineage
///   timings agree exactly (Our Memories: 24/24 pairs at 0ms).
/// - Pairing by time alone corrupts: 17 of SOFI's 69 time-paired
///   lines had different texts.
///
/// Every fill therefore proves its pairing here first, and an
/// unproven line or response is left exactly as the base served
/// it — a translation or syllable span belonging to another
/// version's lines is worse than none.
enum LyricsGenuineAlignment {
    /// The largest start difference two timings of the same line
    /// may have for a syllable pairing to count as the same line.
    /// Measured same-version pairs from independent timing
    /// productions drift at most ~1.05s (above); an edit that adds
    /// or removes material shifts the lines after it by more and
    /// breaks the exact-text pairing besides. The pairing re-anchors
    /// by each line's own shift, so a systematic offset between the
    /// two productions is absorbed rather than merely tolerated.
    static let maxSyllableStartDriftMs = 2000

    /// Whether the two line lists are the same lines in the same
    /// order: equal counts, and every pair equal once reduced to
    /// comparison form. This is the proof a translation fill needs:
    /// alternatives are untimed line strings the client maps onto
    /// the body positionally, so the bodies must be positionally
    /// the same lines — the starts play no part, which is why this
    /// check ignores them.
    static func sameLines(
        base: [(startMs: Int, text: String)],
        donor: [(startMs: Int, text: String)]
    ) -> Bool {
        guard base.count == donor.count else { return false }

        return zip(base, donor).allSatisfy {
            comparisonForm($0.text) == comparisonForm($1.text)
        }
    }

    /// The donor windows a translation fill may draw from: every
    /// contiguous run of donor lines that IS the base's lines —
    /// same count, every pair equal in comparison form — with the
    /// donor's remaining lines confined to the two edges. This is
    /// `sameLines` with the one relaxation real pairs earn: a
    /// provider's extra lines sit at the head or tail of its answer
    /// (LiriQo's word timings for Stand Out Fit In open with two
    /// credit lines Spotify does not serve), never interleaved
    /// with the song's lines, so a donor whose extras are edges
    /// still proves the song's lines are the same lines in the
    /// same order. An extra line in the middle — a verse the base
    /// lacks, a merged or split line — breaks every window and
    /// nothing fills, exactly as before. Starts play no part, as
    /// in `sameLines`. Several windows can match when the song
    /// repeats a passage verbatim; the caller decides whether the
    /// candidates those windows select are interchangeable.
    static func translationWindows(
        base: [(startMs: Int, text: String)],
        donor: [(startMs: Int, text: String)]
    ) -> [Range<Int>] {
        guard !base.isEmpty, donor.count >= base.count else { return [] }

        let baseForms = base.map { comparisonForm($0.text) }
        let donorForms = donor.map { comparisonForm($0.text) }

        return (0...(donor.count - base.count)).compactMap { start in
            let window = start..<(start + base.count)
            return zip(window, baseForms).allSatisfy {
                donorForms[$0.0] == $0.1
            } ? window : nil
        }
    }

    /// Pairs base lines with donor lines for a syllable fill, in
    /// base order, each donor line claimed at most once. A pair
    /// forms only when the texts are EXACTLY equal — a syllable is
    /// a character span into the text it was timed against, so
    /// near-equality is not enough — and the donor line is the
    /// nearest unclaimed one within maxSyllableStartDriftMs.
    /// `shiftMs` is what the donor line's syllable times move by to
    /// sit on the base line's own start (base − donor). Lines that
    /// form no pair are simply absent from the result and keep the
    /// base's own timing.
    static func syllablePairings(
        base: [(startMs: Int, text: String)],
        donor: [(startMs: Int, text: String)]
    ) -> [(baseIndex: Int, donorIndex: Int, shiftMs: Int)] {
        var claimed: Set<Int> = []
        var pairings: [(baseIndex: Int, donorIndex: Int, shiftMs: Int)] = []

        for (baseIndex, baseLine) in base.enumerated() {
            var best: (index: Int, drift: Int)?

            for (donorIndex, donorLine) in donor.enumerated() {
                guard !claimed.contains(donorIndex),
                      donorLine.text == baseLine.text else {
                    continue
                }

                let drift = abs(donorLine.startMs - baseLine.startMs)

                guard drift <= maxSyllableStartDriftMs else { continue }

                if best == nil || drift < best!.drift {
                    best = (donorIndex, drift)
                }
            }

            if let best {
                claimed.insert(best.index)
                pairings.append((
                    baseIndex: baseIndex,
                    donorIndex: best.index,
                    shiftMs: baseLine.startMs - donor[best.index].startMs
                ))
            }
        }

        return pairings
    }

    /// The form line texts are compared in for `sameLines`:
    /// trimmed, lowercased, whitespace collapsed — the same
    /// reduction the lyricsfile word pairing uses — with the "♪" a
    /// textless line is served with counting as the empty line it
    /// stands for (the genuine response serves those lines empty).
    /// Internal, not private: the completion's line-timing
    /// pairing (LyricsCompletion) proves line identity by this
    /// same reduction, and the two must never drift into separate
    /// copies of it.
    static func comparisonForm(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed == "♪" {
            return ""
        }

        return trimmed
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}
