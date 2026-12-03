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
///
/// The completion is a walk over ELEMENTS (see `Element` below):
/// everything a response can carry that a donor can supply and a
/// base can lack. Each element has the same shape — a "missing"
/// test against the base as it currently stands, and a guarded
/// fill from one donor — and the walk consults donors in order,
/// re-testing what is still missing after every fill, so a later
/// element can build on an earlier one's fill (syllables anchor
/// onto line timings the timing fill just supplied). Colors are
/// NOT an element: they are the user's own setting
/// (applyLyricsColors), never a donor's to give. Response-level
/// identity (provider, language, cap status) is not an element
/// either: it describes the base itself, not a lack in it.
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
        // The alternative maps onto the donor's body positionally,
        // so a window reaching past the alternative's end has no
        // lines to select. The serve-side callers gate the counts
        // before calling, but the precondition belongs to the
        // function itself: an alternative shorter than the donor's
        // body (an omission-form translation that was not
        // expanded, say) fills nothing here — it must never trap
        // on the range and take the host app down with it.
        guard windows.allSatisfy({ $0.upperBound <= alternativeLines.count }) else {
            return nil
        }
        let candidates = windows.map { Array(alternativeLines[$0]) }

        guard let filled = candidates.first,
              candidates.allSatisfy({ $0 == filled }) else {
            return nil
        }

        return filled
    }

    /// An omission-form translation, expanded to the donor body's
    /// full length, or nil when the omission cannot be proven.
    ///
    /// Some translations omit the lines that need no translating —
    /// the ones already in the target language (a mixed-language
    /// song's English lines inside its English translation, an
    /// untranslated credit line). Such an alternative is shorter
    /// than the body it translates, and the serve's count gate
    /// used to refuse it wholesale: mixed-language songs, where
    /// the form is systematic, got no translation at all.
    ///
    /// The expansion is a proof, not a guess, in three parts:
    /// - the shortage must be exactly the lines that could have
    ///   been omitted: lines whose own text is in the target
    ///   language (per `lineLanguage`), plus the lines with no
    ///   linguistic content (♪ / blank — their translation is
    ///   themselves in every form);
    /// - every remaining donor line consumes the next alternative
    ///   line, in order, and no consumed line may be confidently
    ///   in a language other than the target — a translation's
    ///   lines are in the target language, so a substantial line
    ///   the detector places elsewhere breaks the hypothesis;
    /// - the alternative must be consumed exactly: nothing left
    ///   over, nothing missing.
    /// The expanded lines put the donor's own text back at the
    /// omitted positions, which is what the full form carries
    /// there. Anything unprovable returns nil and the alternative
    /// is refused, exactly as before this expansion existed.
    /// `lineLanguage` is injected (the production adapter is
    /// NSLinguisticTagger) so the proof itself stays a plain
    /// function of the two line lists.
    static func expandedAlternativeLines(
        donorLines: [String],
        alternativeLines: [String],
        targetLanguage: String,
        lineLanguage: (String) -> String?
    ) -> [String]? {
        guard !alternativeLines.isEmpty,
              alternativeLines.count < donorLines.count else {
            return nil
        }

        let target = targetLanguage
            .lowercased()
            .split(separator: "-")
            .first
            .map(String.init) ?? targetLanguage.lowercased()

        // The lines this translation could have omitted: already
        // in the target language, or with no language to detect.
        let omittable = donorLines.map { line in
            LyricsGenuineAlignment.comparisonForm(line).isEmpty
                || lineLanguage(line) == target
        }

        guard donorLines.count - alternativeLines.count
                == omittable.filter({ $0 }).count
        else { return nil }

        var expanded: [String] = []
        expanded.reserveCapacity(donorLines.count)
        var alternativeIndex = 0

        for (index, donorLine) in donorLines.enumerated() {
            if omittable[index] {
                expanded.append(donorLine)
                continue
            }
            guard alternativeIndex < alternativeLines.count else { return nil }
            let consumed = alternativeLines[alternativeIndex]
            alternativeIndex += 1
            // A consumed line confidently in another language —
            // and long enough for the detection to mean anything —
            // breaks the hypothesis: either this is not this
            // body's translation, or the omissions are elsewhere.
            if let language = lineLanguage(consumed), language != target,
               LyricsGenuineAlignment.comparisonForm(consumed).count >= 4 {
                return nil
            }
            expanded.append(consumed)
        }

        guard alternativeIndex == alternativeLines.count else { return nil }
        return expanded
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

    // MARK: - The generalized walk: elements and missing tests

    /// One element of a lyrics answer: a thing the response can
    /// carry, a donor can supply, and a base can lack. The raw
    /// values are the names the serve's log line and the
    /// composite save's provenance record.
    enum Element: String, CaseIterable {
        case lineTiming, syllables, translation
    }

    /// Dependency order: timings first (syllables anchor on
    /// them), then syllables, then translation (independent, but
    /// its window proof reads the same line lists).
    static let elementOrder: [Element] = [.lineTiming, .syllables, .translation]

    /// A base response reduced to what the missing tests read:
    /// each line's start (nil where the response carries no
    /// timing for it — an unsynced response times no line), its
    /// text and whether it carries syllables, and the
    /// translations the response carries, as language → line
    /// count.
    struct BaseView {
        var lines: [(startMs: Int?, text: String, hasSyllables: Bool)]
        var alternatives: [(language: String, lineCount: Int)]
    }

    /// Whether one element is missing from the base as it
    /// currently stands — the walk's only lack test, per element,
    /// with no element kind special-cased anywhere else:
    /// - lineTiming: some line carries no start.
    /// - syllables: only while karaoke is enabled (served
    ///   syllables render as karaoke highlighting whatever the
    ///   setting says), some TIMED line carries no syllables. An
    ///   untimed line lacks an anchor, not syllables; whether it
    ///   counts is decided after the timing fill, by re-testing.
    /// - translation: a language is selected in Spotify's own
    ///   translation UI and no alternative in it carries a line.
    static func isMissing(
        _ element: Element,
        in base: BaseView,
        selectedLanguage: String?,
        karaokeEnabled: Bool
    ) -> Bool {
        switch element {
        case .lineTiming:
            return base.lines.contains { $0.startMs == nil }
        case .syllables:
            guard karaokeEnabled else { return false }
            return base.lines.contains { $0.startMs != nil && !$0.hasSyllables }
        case .translation:
            guard let selectedLanguage, !selectedLanguage.isEmpty else { return false }
            return !base.alternatives.contains {
                $0.language == selectedLanguage && $0.lineCount > 0
            }
        }
    }

    /// The elements missing from the base, in dependency order.
    static func missingElements(
        in base: BaseView,
        selectedLanguage: String?,
        karaokeEnabled: Bool
    ) -> [Element] {
        elementOrder.filter {
            isMissing(
                $0, in: base,
                selectedLanguage: selectedLanguage, karaokeEnabled: karaokeEnabled
            )
        }
    }

    // MARK: - Line timing fill

    /// The fraction of a base's pairable lines a donor's pairing
    /// must cover before any timing from that donor is trusted.
    /// Measured on the harness corpus (188 real tracks, 485
    /// provider answers; work-cascade-harness): filled
    /// unconditionally, 5.6% of filled lines carried a wrong time
    /// (>2s off the truth), and the errors concentrated in
    /// low-coverage pairings — a different edit of the song —
    /// not in ambiguous repeated lines: error rate by coverage
    /// band was 16.8% below 50%, 5.7% at 50–80%, 6.9% at
    /// 80–95%, and 0.0% at 95% and above. With the gate at 95%,
    /// 12,768 lines filled at 98.9% correct and 0.05% wrong; the
    /// self-donor check filled 27,040/27,040 lines, all correct.
    static let timingCoverageGate = 0.95

    /// Monotone text pairing between base and donor lines: each
    /// base line pairs with the first later donor line whose
    /// comparison form equals its own (LyricsGenuineAlignment's
    /// reduction — the same identity proof family as the
    /// translation windows and the syllable pairings). Lines
    /// whose form is empty (pure "♪" / blank) can prove nothing
    /// and never pair. A base line with more than one candidate
    /// is reported ambiguous; the greedy first candidate is still
    /// returned, and the caller decides whether ambiguous
    /// pairings may fill.
    static func linePairings(
        base: [(startMs: Int?, text: String)],
        donor: [(startMs: Int?, text: String)]
    ) -> (pairs: [Int: Int], ambiguous: Set<Int>) {
        let donorForms = donor.map { LyricsGenuineAlignment.comparisonForm($0.text) }
        var pairs: [Int: Int] = [:]
        var ambiguous: Set<Int> = []
        var lastDonor = -1
        for (baseIndex, baseLine) in base.enumerated() {
            let form = LyricsGenuineAlignment.comparisonForm(baseLine.text)
            guard !form.isEmpty else { continue }
            let candidates = donorForms.indices.filter {
                $0 > lastDonor && donorForms[$0] == form
            }
            guard let first = candidates.first else { continue }
            pairs[baseIndex] = first
            if candidates.count > 1 { ambiguous.insert(baseIndex) }
            lastDonor = first
        }
        return (pairs, ambiguous)
    }

    /// The line-timing fill from one donor: the starts the base's
    /// untimed lines gain, as base index → start ms. Empty when
    /// nothing fills — including when the coverage gate refuses
    /// the donor wholesale: below `timingCoverageGate` the two
    /// answers are likely different edits of the song and NO
    /// timing from this donor is trusted (the whole-or-nothing
    /// shape the translation fill already uses). At or above the
    /// gate, ambiguous pairings fill too: measured on the corpus,
    /// repeated lines (choruses) are the ambiguity and the
    /// monotone first candidate is right for them, while the
    /// wrong fills concentrate in the low-coverage cases the gate
    /// refuses. Lines whose text form is empty (blank / "♪"
    /// spacers) can prove nothing and never pair; once the gate
    /// passes they take the previous timed line's start (or the
    /// next one's, at the head of the song) — a spacer's position
    /// is presentation, not content, and an untimed line inside a
    /// timed answer would otherwise be the one line the client
    /// cannot place.
    static func lineTimingFill(
        base: [(startMs: Int?, text: String)],
        donor: [(startMs: Int?, text: String)]
    ) -> [Int: Int] {
        guard base.contains(where: { $0.startMs == nil }),
              donor.contains(where: { $0.startMs != nil })
        else { return [:] }

        let (pairs, _) = linePairings(base: base, donor: donor)

        // Coverage over the lines that could pair at all:
        // untimed lines with a non-empty text form.
        let pairable = base.indices.filter {
            base[$0].startMs == nil
                && !LyricsGenuineAlignment.comparisonForm(base[$0].text).isEmpty
        }
        let covered = pairable.filter { pairs[$0] != nil }
        guard !pairable.isEmpty,
              Double(covered.count) / Double(pairable.count) >= timingCoverageGate
        else { return [:] }

        var result = base.map(\.startMs)
        var filled: [Int: Int] = [:]
        for (baseIndex, donorIndex) in pairs where result[baseIndex] == nil {
            guard let donorStart = donor[donorIndex].startMs else { continue }
            result[baseIndex] = donorStart
            filled[baseIndex] = donorStart
        }

        // Spacer lines: no text to prove a pairing with, so they
        // take the previous timed line's start (or the next
        // one's, at the head of the song).
        var lastStart: Int?
        for index in base.indices {
            if let start = result[index] {
                lastStart = start
            } else if LyricsGenuineAlignment.comparisonForm(base[index].text).isEmpty,
                      let start = lastStart {
                result[index] = start
                filled[index] = start
            }
        }
        var nextStart: Int?
        for index in base.indices.reversed() {
            if let start = result[index] {
                nextStart = start
            } else if result[index] == nil,
                      LyricsGenuineAlignment.comparisonForm(base[index].text).isEmpty,
                      let start = nextStart {
                result[index] = start
                filled[index] = start
            }
        }

        return filled
    }

    /// Whether every line that carries text has a start — the
    /// state a completed base's syncType is promoted to
    /// lineSynced in. Spacer lines (empty text form) prove
    /// nothing and do not block the promotion; the timing fill
    /// positions them from their neighbours.
    static func allTextLinesTimed(_ lines: [(startMs: Int?, text: String)]) -> Bool {
        lines.allSatisfy {
            $0.startMs != nil
                || LyricsGenuineAlignment.comparisonForm($0.text).isEmpty
        }
    }
}
