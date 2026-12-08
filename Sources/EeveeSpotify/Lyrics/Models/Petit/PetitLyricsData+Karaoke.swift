import Foundation

extension PetitLyricsData {
    /// Builds the channel-B karaoke DTO from a wordsSynced (type 3)
    /// record — PetitLyrics as a word-sync donor (overnight
    /// analysis B). Each Petit word carries start/end times in ms,
    /// a character count, and its text, which map directly onto
    /// Eevee's syllable model (one Petit word = one syllable, never
    /// part of a larger word). Pure and host-testable: the
    /// repository hands the result to the same KaraokeLyricsStore
    /// record / download handoff Spicy and LiriQo use, and no extra
    /// request is made — the data is already in the response the
    /// line-synced path fetched.
    ///
    /// Returns nil when the record carries no usable word text
    /// (older responses without `wordstring` stay line-only, exactly
    /// as before this donor path existed). A word without an
    /// `endtime` ends where the next word starts; the last word of
    /// a line ends at its own start (clamped by the line's span).
    ///
    /// A line whose words carry timing but no text — a partially
    /// covered wordsSynced record — is kept as a line-synced fill
    /// (audit2 A-2): dropping it removed its words from the donor
    /// stream the cascade's identity check aligns, diluting word
    /// recall until wordSync fell below the adoption gate. The fill
    /// is the shape KaraokeLyricsDto.lineSynced builds — the line's
    /// own words, all lit at the line's start — so the line stays
    /// in the stream at the timing the record does carry.
    func karaokeLyrics() -> KaraokeLyricsDto? {
        var karaokeLines: [KaraokeLineDto] = []
        var fillLineIndexes: [Int] = []
        var hasWordTimedLine = false
        for line in lines {
            var syllables: [KaraokeSyllableDto] = []
            for (index, word) in line.words.enumerated() {
                guard let text = word.wordstring, !text.isEmpty else { continue }
                let nextStart = line.words.dropFirst(index + 1).first?.starttime
                let end = word.endtime ?? nextStart ?? word.starttime
                syllables.append(KaraokeSyllableDto(
                    text: text,
                    startMs: word.starttime,
                    endMs: max(end, word.starttime),
                    isPartOfWord: false
                ))
            }
            if !syllables.isEmpty {
                hasWordTimedLine = true
                karaokeLines.append(KaraokeLineDto(
                    syllables: syllables,
                    startMs: syllables.first!.startMs,
                    endMs: syllables.last!.endMs
                ))
                continue
            }
            // The wordless-line fill (audit2 A-2). A line with no
            // words at all has no timing anywhere in the record and
            // still drops out, as do text-less break lines.
            guard let firstWord = line.words.first else { continue }
            let tokens = line.linestring
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            guard !tokens.isEmpty else { continue }
            let start = firstWord.starttime
            fillLineIndexes.append(karaokeLines.count)
            karaokeLines.append(KaraokeLineDto(
                syllables: tokens.map {
                    KaraokeSyllableDto(text: $0, startMs: start, endMs: start, isPartOfWord: false)
                },
                startMs: start,
                endMs: max(line.words.last?.endtime ?? start, start)
            ))
        }
        // A record with no word-timed line at all is the legacy
        // line-only shape and stays without karaoke, as before.
        guard hasWordTimedLine else { return nil }
        // Fill lines end where the next line starts, like the
        // line-synced conversion; without a later start they keep
        // the record's own last word end, or a nominal span.
        for index in fillLineIndexes {
            let line = karaokeLines[index]
            var endMs = line.endMs
            if index + 1 < karaokeLines.count, karaokeLines[index + 1].startMs > line.startMs {
                endMs = karaokeLines[index + 1].startMs
            }
            if endMs <= line.startMs { endMs = line.startMs + 4000 }
            karaokeLines[index] = KaraokeLineDto(
                syllables: line.syllables,
                startMs: line.startMs,
                endMs: endMs
            )
        }
        return KaraokeLyricsDto(
            lines: karaokeLines,
            songWriters: [],
            providerCode: nil,
            providerName: "PetitLyrics"
        )
    }
}
