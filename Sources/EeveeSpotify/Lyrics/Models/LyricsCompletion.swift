import Foundation

/// The cascade fill's decisions, factored out of
/// `applyLyricsCompletion` (CustomLyrics.x.swift) so the rules
/// themselves are host-testable: the completion works on the
/// protobuf response, which only exists inside the tweak, but
/// every choice it makes — whether a translation transplants,
/// which lines gain syllables and where those syllables land,
/// whether the syllable fill runs at all — is a function of the
/// two responses' line lists and span times, decided here over
/// plain values. The proofs the fills require live in
/// LyricsGenuineAlignment; this file is what the completion does
/// with a passed proof.
enum LyricsCompletion {
    /// The translation fill's choice: the donor alternative's
    /// lines that transplant onto the base, or nil when nothing
    /// fills. The donor's body must first prove out as the base's
    /// lines in the same order — LyricsGenuineAlignment's window:
    /// the donor's lines contain the base's as one contiguous
    /// run, with any extra donor lines (its credit lines) confined
    /// to the edges — and the alternative's lines for that run
    /// (the alternative maps onto the donor's own body
    /// positionally) are what transplants. When several windows
    /// match (a passage repeated verbatim), the fill proceeds
    /// only if every window selects the same alternative lines;
    /// a genuine ambiguity fills nothing.
    static func translationFill(
        base: [(startMs: Int, text: String)],
        donor: [(startMs: Int, text: String)],
        alternativeLines: [String]
    ) -> [String]? {
        let windows = LyricsGenuineAlignment.translationWindows(
            base: base,
            donor: donor
        )
        let candidates = windows.map { Array(alternativeLines[$0]) }

        guard let filled = candidates.first,
              candidates.allSatisfy({ $0 == filled }) else {
            return nil
        }

        return filled
    }

    /// Whether the syllable fill runs at all. Only while karaoke
    /// is enabled: syllable timing in a native response renders
    /// as karaoke highlighting whatever the setting says (the
    /// client keys off syncType), so with karaoke off nothing
    /// counts as missing and no fill happens. And never on an
    /// unsynced base: it has no real line starts to anchor spans
    /// to.
    static func syllableFillRuns(karaokeEnabled: Bool, baseIsUnsynced: Bool) -> Bool {
        karaokeEnabled && !baseIsUnsynced
    }

    /// The syllable fills: for each proven pairing (see
    /// LyricsGenuineAlignment.syllablePairings), the donor line's
    /// syllable spans re-anchored onto the base line's own start —
    /// every span moves by the pairing's shift (base − donor), so
    /// a systematic offset between the two timing productions is
    /// absorbed per line. A pairing whose donor line carries no
    /// spans fills nothing, and a line that forms no pairing —
    /// its text differs, or its nearest match starts more than
    /// the drift cap away — is simply absent: per line, not per
    /// response, so the lines that prove out still complete.
    static func syllableFills(
        base: [(startMs: Int, text: String)],
        donor: [(startMs: Int, text: String)],
        donorSpans: [[(startMs: Int64, endMs: Int64)]]
    ) -> [(baseIndex: Int, donorIndex: Int, spans: [(startMs: Int64, endMs: Int64)])] {
        LyricsGenuineAlignment.syllablePairings(base: base, donor: donor)
            .compactMap { pairing in
                let spans = donorSpans[pairing.donorIndex]

                guard !spans.isEmpty else { return nil }

                return (
                    baseIndex: pairing.baseIndex,
                    donorIndex: pairing.donorIndex,
                    spans: spans.map { span in
                        (
                            startMs: span.startMs + Int64(pairing.shiftMs),
                            endMs: span.endMs + Int64(pairing.shiftMs)
                        )
                    }
                )
            }
    }
}
