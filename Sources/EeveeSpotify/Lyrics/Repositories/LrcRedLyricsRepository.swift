import Foundation

/// lrc.red as a standalone lyrics source.
///
/// A free, public catalogue keyed by ISRC (the provider advertises
/// ~30M tracks) with line- and word-synced lyrics, CDN-cached and
/// fast. Word-synced results are published to KaraokeLyricsStore like
/// SpicyLyrics'. Where lrc.red supplies a translation that can be
/// aligned to the lyric lines with certainty (TTML translations keyed
/// by line), it is revived into `LyricsDto.translation` through the
/// shared translation guard (LyricsTranslationVerification).
///
/// lrc.red's terms require an identifying User-Agent and a visible
/// credit, so every request carries the app name + repository link
/// and every returned LyricsDto carries providerCredit "lrc.red".
///
/// This was stage 1 of the former combined lrc.red + LRCLIB + LiriQo
/// source; the sources are separate now and never fall back to each
/// other.
class LrcRedLyricsRepository: LyricsRepository {
    static let shared = LrcRedLyricsRepository()

    private let session: URLSession

    private static let baseUrl = "https://lrc.red"

    private init() {
        let lrcRedConfiguration = URLSessionConfiguration.ephemeral
        lrcRedConfiguration.httpAdditionalHeaders = [
            "User-Agent": LyricsProviderSupport.userAgent
        ]
        lrcRedConfiguration.timeoutIntervalForRequest = 10
        lrcRedConfiguration.timeoutIntervalForResource = 10
        lrcRedConfiguration.allowsExpensiveNetworkAccess = true
        lrcRedConfiguration.allowsConstrainedNetworkAccess = true
        lrcRedConfiguration.waitsForConnectivity = false
        session = URLSession(configuration: lrcRedConfiguration)
    }

    // MARK: - LyricsRepository

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        try getLrcRedLyrics(query)
    }

    private func getLrcRedLyrics(_ query: LyricsSearchQuery) throws -> LyricsDto {
        let (isrc, track, verified) = try resolveLrcRedTrack(query)

        var dto: LyricsDto

        switch track.sync ?? "" {
        case "word", "line":
            dto = try fetchLrcRedSyncedLyrics(isrc: isrc, track: track, query: query)
        default:
            // "none" (or unknown): the track exists but has no timing.
            // The TTML still carries the text, so serve it as plain lyrics.
            dto = try fetchLrcRedPlainLyrics(isrc: isrc, track: track)
        }

        // Propagate the resolved ISRC onto the DTO so the fetch can
        // record the recording's identity in the ISRC alias map. Resolution
        // only ever returns verified tracks now (see resolveLrcRedTrack),
        // so the ISRC is always this recording's own; the flag is kept
        // to make that contract explicit at the point of adoption.
        if verified {
            dto.resolvedIsrc = isrc
        }

        return dto
    }

    /// Resolves the query to an lrc.red track whose metadata verifies
    /// against the query, returning its ISRC and track record.
    ///
    /// When the query already knows the track's own ISRC (the Web API
    /// resolution step supplies it), the catalogue is keyed by ISRC, so
    /// the track is fetched directly — no text search at all. The
    /// fetched record is still verified: an ISRC names a recording,
    /// but the metadata it resolves to must be the queried song before
    /// its lyrics are served under this track.
    ///
    /// Otherwise the text search runs (raw title, then stripped title),
    /// and only a hit that verifies may be used. The previous
    /// unverified first-hit fallback is gone: when no hit verified,
    /// the audit measured it serving a different work's lyrics (an
    /// instrumental "Spring" received a choir piece's text), so a
    /// non-verifying hit list is a miss for this stage and the chain
    /// moves on. The chosen hit's track record is verified once more
    /// after fetching — it, not the search snippet, is the record
    /// whose lyrics get served.
    private func resolveLrcRedTrack(_ query: LyricsSearchQuery) throws -> (isrc: String, track: LrcRedTrackResponse, verified: Bool) {
        if let queryIsrc = query.isrc, !queryIsrc.isEmpty,
           let track = try? fetchLrcRedTrack(isrc: queryIsrc),
           lrcRedTrack(track, matches: query) {
            writeDebugLog("[lrc.red] Resolved \(query.title)/\(query.primaryArtist) directly by ISRC \(queryIsrc)")
            return (queryIsrc, track, true)
        }

        var hits = try fetchLrcRedSearchHits(title: query.title, artist: query.primaryArtist)

        if hits.isEmpty {
            // lrc.red search matches against its catalog titles, which omit
            // "(feat. …)"-style suffixes that Spotify track titles carry —
            // searching with the raw title returns zero hits for such tracks
            // (verified with Koruru "Our Memories (feat. Nakasa)"). Retry
            // once with the stripped title before giving up on this stage.
            let strippedTitle = query.title.strippedTrackTitle

            if strippedTitle != query.title {
                writeDebugLog("[lrc.red] No hits for raw title \(query.title), retrying with stripped title \(strippedTitle)")
                hits = try fetchLrcRedSearchHits(title: strippedTitle, artist: query.primaryArtist)
            }
        }

        guard let hit = bestLrcRedHit(hits, query: query),
              let isrc = hit.isrc, !isrc.isEmpty else {
            throw LyricsError.noSuchSong
        }

        let track = try fetchLrcRedTrack(isrc: isrc)

        guard lrcRedTrack(track, matches: query) else {
            writeDebugLog("[lrc.red] Track record for \(isrc) failed verification against \(query.title)/\(query.primaryArtist), treating as a miss")
            throw LyricsError.noSuchSong
        }

        return (isrc, track, true)
    }

    /// Whether an lrc.red track record is the queried track: title,
    /// artist and (when both are known) duration must all agree.
    private func lrcRedTrack(_ track: LrcRedTrackResponse, matches query: LyricsSearchQuery) -> Bool {
        LyricsMatchVerification.titlesMatch(queryTitle: query.title, candidateTitle: track.title ?? "")
            && LyricsMatchVerification.artistsMatch(queryArtist: query.primaryArtist, candidateArtist: track.artist ?? "")
            && LyricsMatchVerification.durationsCompatible(querySeconds: query.durationSeconds, candidateSeconds: track.duration)
    }

    private func fetchLrcRedSearchHits(title: String, artist: String) throws -> [LrcRedSearchResponse.Hit] {
        // lrc.red search fails on queries containing apostrophes
        // (observed by other integrators), so strip them beforehand.
        let searchText = "\(title) \(artist)".removingApostrophes
        let stringUrl = "\(Self.baseUrl)/search.json?\((["q": searchText]).queryString)"

        let (data, statusCode) = try LyricsProviderSupport.perform(stringUrl, session: session, logTag: "lrc.red")

        guard statusCode == 200 else {
            LyricsProviderSupport.logHttpFailure(logTag: "lrc.red", statusCode: statusCode, context: "Search for \(title)/\(artist)")
            throw LyricsError.noSuchSong
        }

        let response: LrcRedSearchResponse
        do {
            response = try JSONDecoder().decode(LrcRedSearchResponse.self, from: data)
        } catch {
            let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[lrc.red] Search decode error: \(error). Body: \(body.prefix(300))")
            throw LyricsError.decodingError
        }

        return response.hits ?? []
    }

    /// The best hit that *verifies* against the query — title, artist
    /// and (when both are known) duration must all agree (see
    /// LyricsMatchVerification). A title-only match no longer counts:
    /// it adopts a same-titled song by a different artist. When the
    /// query's duration is known, the verified hit closest to it wins;
    /// otherwise the first verified hit does.
    private func bestLrcRedHit(_ hits: [LrcRedSearchResponse.Hit], query: LyricsSearchQuery) -> LrcRedSearchResponse.Hit? {
        let verified = hits.filter { hit in
            LyricsMatchVerification.titlesMatch(queryTitle: query.title, candidateTitle: hit.title ?? "")
                && LyricsMatchVerification.artistsMatch(queryArtist: query.primaryArtist, candidateArtist: hit.artist ?? "")
                && LyricsMatchVerification.durationsCompatible(querySeconds: query.durationSeconds, candidateSeconds: hit.duration)
        }

        if let queryDuration = query.durationSeconds {
            return verified.min { lhs, rhs in
                abs((lhs.duration ?? .infinity) - Double(queryDuration))
                    < abs((rhs.duration ?? .infinity) - Double(queryDuration))
            }
        }

        return verified.first
    }


    private func fetchLrcRedTrack(isrc: String) throws -> LrcRedTrackResponse {
        let (data, statusCode) = try LyricsProviderSupport.perform(
            "\(Self.baseUrl)/s/\(isrc).json",
            session: session,
            logTag: "lrc.red"
        )

        guard statusCode == 200 else {
            LyricsProviderSupport.logHttpFailure(logTag: "lrc.red", statusCode: statusCode, context: "Track metadata for \(isrc)")
            throw LyricsError.noSuchSong
        }

        do {
            return try JSONDecoder().decode(LrcRedTrackResponse.self, from: data)
        } catch {
            writeDebugLog("[lrc.red] Track decode error for \(isrc): \(error)")
            throw LyricsError.decodingError
        }
    }

    private func fetchLrcRedSyncedLyrics(
        isrc: String,
        track: LrcRedTrackResponse,
        query: LyricsSearchQuery
    ) throws -> LyricsDto {
        let lrcUrl = track.files?.lrc ?? "\(Self.baseUrl)/s/\(isrc).lrc"
        let (data, statusCode) = try LyricsProviderSupport.perform(lrcUrl, session: session, logTag: "lrc.red")

        guard statusCode == 200 else {
            LyricsProviderSupport.logHttpFailure(logTag: "lrc.red", statusCode: statusCode, context: "Synced lyrics file for \(isrc)")
            throw LyricsError.noSuchSong
        }

        guard let lrcText = String(data: data, encoding: .utf8) else {
            throw LyricsError.noSuchSong
        }

        var timedLines: [(startMs: Int, text: String, words: [LrcRedTimedWord])] = []

        for rawLine in lrcText.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            // Lines without a leading timestamp are metadata tags
            // ([ti:], [ar:], [length:], ...) or untimed text — skip them.
            guard let match = line.firstMatch(
                "\\[(?<minute>\\d+):(?<seconds>\\d+\\.\\d+|\\d+)\\] ?(?<content>.*)"
            ) else {
                continue
            }

            var captures: [String: String] = [:]

            for name in ["minute", "seconds", "content"] {
                let matchRange = match.range(withName: name)

                if let substringRange = Range(matchRange, in: line) {
                    captures[name] = String(line[substringRange])
                }
            }

            guard let minute = captures["minute"].flatMap(Int.init),
                  let seconds = captures["seconds"].flatMap(Float.init),
                  let content = captures["content"] else {
                continue
            }

            let parsed = parseEnhancedLrcLine(content)

            timedLines.append((
                startMs: minute * 60 * 1000 + Int(seconds * 1000),
                text: parsed.text,
                words: parsed.words
            ))
        }

        guard !timedLines.isEmpty else {
            throw LyricsError.noSuchSong
        }

        var lines: [LyricsLineDto] = []
        var karaokeLines: [KaraokeLineDto] = []
        let hasWordTimedLines = timedLines.contains { !$0.words.isEmpty }

        for (index, timedLine) in timedLines.enumerated() {
            lines.append(LyricsLineDto(
                content: timedLine.text.lyricsNoteIfEmpty,
                offsetMs: timedLine.startMs
            ))

            let lineEndMs = index + 1 < timedLines.count
                ? timedLines[index + 1].startMs
                : timedLine.startMs + 4000

            if !timedLine.words.isEmpty {
                var syllables: [KaraokeSyllableDto] = []

                for (wordIndex, word) in timedLine.words.enumerated() {
                    let wordEndMs = wordIndex + 1 < timedLine.words.count
                        ? timedLine.words[wordIndex + 1].startMs
                        : lineEndMs

                    syllables.append(KaraokeSyllableDto(
                        text: word.text,
                        startMs: word.startMs,
                        endMs: wordEndMs,
                        isPartOfWord: false
                    ))
                }

                karaokeLines.append(KaraokeLineDto(
                    syllables: syllables,
                    startMs: timedLine.startMs,
                    endMs: lineEndMs
                ))
            } else if hasWordTimedLines, !timedLine.text.isEmpty {
                // Mixed track: this line has no word timings, but other
                // lines do — and because a karaoke entry is published
                // below, CustomLyrics' line-synced fill (which skips
                // tracks that already have an entry) would never cover
                // this line. Fill it the way SpicyLyrics fills Line-type
                // songs: split the line into words that all light up at
                // the line's start. Pure line tracks (no word timings
                // anywhere) still publish nothing here and keep using
                // that shared fill.
                let pseudoSyllables = timedLine.text
                    .split(whereSeparator: { $0.isWhitespace })
                    .map {
                        KaraokeSyllableDto(
                            text: String($0),
                            startMs: timedLine.startMs,
                            endMs: timedLine.startMs,
                            isPartOfWord: false
                        )
                    }

                if !pseudoSyllables.isEmpty {
                    karaokeLines.append(KaraokeLineDto(
                        syllables: pseudoSyllables,
                        startMs: timedLine.startMs,
                        endMs: lineEndMs
                    ))
                }
            }
        }

        if !karaokeLines.isEmpty {
            let karaoke = KaraokeLyricsDto(
                lines: karaokeLines,
                songWriters: track.songwriters ?? [],
                providerCode: nil,
                providerName: "lrc.red"
            )
            // A download saves the custom view's lyrics with its text; playback hands them to the view.
            if LyricsDownloadHTTP.isDownloading {
                LyricsDownloadHTTP.downloadedKaraoke = karaoke
            } else {
                KaraokeLyricsStore.shared.set(
                    trackId: query.spotifyTrackId,
                    lyrics: karaoke
                )
            }
        }

        var dto = LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "lrc.red"
        )

        // The synced DTO is built from the .lrc file, but the track's
        // TTML can carry a translation keyed by line — the same
        // document the plain path reads. Attach it under the strict
        // gate in lrcRedSyncedTranslation; any doubt leaves the DTO
        // untranslated rather than risking a shifted translation.
        if dto.translation == nil {
            dto.translation = LyricsTranslationVerification.verified(
                lrcRedSyncedTranslation(
                    isrc: isrc,
                    track: track,
                    lineTexts: timedLines.map(\.text)
                ),
                originalLines: timedLines.map(\.text)
            )
        }

        return dto
    }

    /// Fetches the track's TTML once more on the synced path and
    /// extracts its embedded translation, but only when alignment
    /// with the DTO built from the .lrc file is exact: the TTML's
    /// line texts must equal the DTO's line texts in count and in
    /// every position. The translation itself is then keyed by line
    /// through the parser, which additionally requires every key to
    /// resolve. Any failure — fetch, parse, count or text mismatch,
    /// missing keys — returns nil; a missing or shifted translation
    /// must never fail or corrupt a synced result that already works.
    private func lrcRedSyncedTranslation(
        isrc: String,
        track: LrcRedTrackResponse,
        lineTexts: [String]
    ) -> LyricsTranslationDto? {
        let ttmlUrl = track.files?.ttml ?? "\(Self.baseUrl)/s/\(isrc).ttml"

        let data: Data

        do {
            let (fetchedData, statusCode) = try LyricsProviderSupport.perform(ttmlUrl, session: session, logTag: "lrc.red")

            guard statusCode == 200 else {
                LyricsProviderSupport.logHttpFailure(logTag: "lrc.red", statusCode: statusCode, context: "TTML (synced translation) for \(isrc)")
                return nil
            }

            data = fetchedData
        } catch {
            writeDebugLog("[lrc.red] TTML fetch for synced translation of \(isrc) failed: \(error)")
            return nil
        }

        let parserDelegate = LrcRedTTMLParser()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = parserDelegate

        guard xmlParser.parse() else {
            return nil
        }

        let entries = parserDelegate.lineEntries

        guard entries.count == lineTexts.count else {
            writeDebugLog("[lrc.red] Synced translation for \(isrc) rejected: TTML has \(entries.count) lines, DTO has \(lineTexts.count)")
            return nil
        }

        for (entry, lineText) in zip(entries, lineTexts) {
            guard entry.text == lineText else {
                writeDebugLog("[lrc.red] Synced translation for \(isrc) rejected: TTML line text differs from the synced lyrics")
                return nil
            }
        }

        return parserDelegate.translation(matchingLineKeys: entries.map(\.key))
    }

    /// Splits one enhanced-LRC line body into its plain text and its
    /// word timings. Word tags look like `<00:28.25>the ` — the text after
    /// a tag runs until the next tag and usually carries its own spacing.
    private func parseEnhancedLrcLine(_ content: String) -> (text: String, words: [LrcRedTimedWord]) {
        guard content.contains("<") else {
            return (content, [])
        }

        guard let regex = try? NSRegularExpression(
            pattern: "<(?<minute>\\d+):(?<seconds>\\d+\\.\\d+|\\d+)>(?<segment>[^<]*)"
        ) else {
            return (content.removeMatches("<[^>]*>"), [])
        }

        var rawText = ""
        var words: [LrcRedTimedWord] = []

        for match in regex.matches(in: content, range: content.range) {
            var captures: [String: String] = [:]

            for name in ["minute", "seconds", "segment"] {
                let matchRange = match.range(withName: name)

                if let substringRange = Range(matchRange, in: content) {
                    captures[name] = String(content[substringRange])
                }
            }

            guard let minute = captures["minute"].flatMap(Int.init),
                  let seconds = captures["seconds"].flatMap(Float.init),
                  let segment = captures["segment"] else {
                continue
            }

            rawText += segment

            let wordText = segment.trimmingCharacters(in: .whitespaces)
            if !wordText.isEmpty {
                words.append(LrcRedTimedWord(
                    text: wordText,
                    startMs: minute * 60 * 1000 + Int(seconds * 1000)
                ))
            }
        }

        if words.isEmpty {
            // Tags present but none of them were word timings.
            return (content.removeMatches("<[^>]*>"), [])
        }

        return (rawText.trimmingCharacters(in: .whitespaces), words)
    }

    private func fetchLrcRedPlainLyrics(isrc: String, track: LrcRedTrackResponse) throws -> LyricsDto {
        let ttmlUrl = track.files?.ttml ?? "\(Self.baseUrl)/s/\(isrc).ttml"
        let (data, statusCode) = try LyricsProviderSupport.perform(ttmlUrl, session: session, logTag: "lrc.red")

        guard statusCode == 200 else {
            LyricsProviderSupport.logHttpFailure(logTag: "lrc.red", statusCode: statusCode, context: "TTML for \(isrc)")
            throw LyricsError.noSuchSong
        }

        let parserDelegate = LrcRedTTMLParser()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = parserDelegate

        guard xmlParser.parse(), !parserDelegate.lineEntries.isEmpty else {
            throw LyricsError.noSuchSong
        }

        let texts = parserDelegate.lineEntries.map(\.text)

        var dto = LyricsDto(
            lines: texts.map { LyricsLineDto(content: $0) },
            timeSynced: false,
            romanization: texts.canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "lrc.red"
        )

        // The plain lines come from this very document, so a translation
        // keyed to the same lines aligns exactly — the parser only
        // returns one when every line's key resolves (see its comment).
        dto.translation = LyricsTranslationVerification.verified(
            parserDelegate.translation(matchingLineKeys: parserDelegate.lineEntries.map(\.key)),
            originalLines: texts
        )

        return dto
    }
}

private struct LrcRedSearchResponse: Decodable {
    struct Hit: Decodable {
        var isrc: String?
        var title: String?
        var artist: String?
        var album: String?
        var duration: Double?
    }

    var hits: [Hit]?
    var next: String?
}

private struct LrcRedTrackResponse: Decodable {
    struct Files: Decodable {
        var ttml: String?
        var lrc: String?
        var lyricsfile: String?
    }

    var isrc: String?
    var title: String?
    var artist: String?
    /// The recording's duration in seconds, decoded so the record can
    /// be verified against the query (see lrcRedTrack(_:matches:)).
    var duration: Double?
    var sync: String?
    var lines: Int?
    var songwriters: [String]?
    var files: Files?
}

private struct LrcRedTimedWord {
    var text: String
    var startMs: Int
}

/// Parses a TTML document of the shape lrc.red serves and LiriQo
/// embeds: every `<p>` is one lyric line (all character data inside it,
/// including nested `<span>` word elements, is concatenated), each
/// carrying a line key when the document provides one (`lrc:key`), and
/// the head can hold `<translations>` — `<text for="L1">` elements keyed
/// to those same line keys, grouped per language in `<translation>`
/// elements. Only the first translation language is collected.
