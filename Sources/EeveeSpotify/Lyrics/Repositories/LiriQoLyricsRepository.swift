import Foundation

/// LiriQo as a standalone lyrics source.
///
/// An aggregator over 11 providers (Apple Music, Musixmatch, NetEase,
/// PetitLyrics, LRCLIB, ...) that often has a song the other sources
/// do not — but it is slow (several seconds) and tightly rate-limited,
/// so it is only ever asked once per track, without retries. Outcomes
/// are cached in memory for the session (LRU, 100 entries); only
/// definitive outcomes are cached — a 429, a server error or a network
/// failure is never recorded as a miss, so a rate-limited track is
/// asked again on the next play instead of staying lyric-less for the
/// whole session. LiriQo asks for attribution, so its credits name the
/// upstream provider.
///
/// This was the final stage of the former combined
/// lrc.red + LRCLIB + LiriQo source; the sources are separate now and
/// never fall back to each other.
class LiriQoLyricsRepository: LyricsRepository {
    static let shared = LiriQoLyricsRepository()

    private let session: URLSession

    private static let baseUrl = "https://api.liriqo-alfarrizi.my.id/v1"

    // MARK: - Session cache

    private enum LiriQoCacheEntry {
        case hit(dto: LyricsDto, karaoke: KaraokeLyricsDto?)
        case miss
    }

    private static let liriQoCacheCapacity = 100

    private let liriQoCacheLock = NSLock()
    private var liriQoCache: [String: LiriQoCacheEntry] = [:]
    private var liriQoCacheOrder: [String] = []

    // In-flight de-duplication, kept from the 7.6.0 base (upstream T14):
    // concurrent requests for the same track share one fetch instead of
    // each asking the rate-limited provider again.
    private final class InFlightFetch {
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<(dto: LyricsDto, karaoke: KaraokeLyricsDto?), Error>?
    }

    private var inFlight: [String: InFlightFetch] = [:]

    private init() {
        let liriQoConfiguration = URLSessionConfiguration.ephemeral
        liriQoConfiguration.httpAdditionalHeaders = [
            "User-Agent": LyricsProviderSupport.userAgent
        ]
        liriQoConfiguration.timeoutIntervalForRequest = 30
        liriQoConfiguration.timeoutIntervalForResource = 30
        liriQoConfiguration.allowsExpensiveNetworkAccess = true
        liriQoConfiguration.allowsConstrainedNetworkAccess = true
        liriQoConfiguration.waitsForConnectivity = false
        session = URLSession(configuration: liriQoConfiguration)
    }

    // MARK: - LyricsRepository

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        try getLiriQoLyrics(query, options: options)
    }

    private func getLiriQoLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        let cacheKey = liriQoCacheKey(for: query, options: options)

        if let entry = cachedLiriQoEntry(for: cacheKey) {
            switch entry {
            case .hit(let dto, let karaoke):
                writeDebugLog("[LiriQo] Session cache hit for \(query.title)/\(query.primaryArtist)")

                if let karaoke {
                    // A download saves the custom view's lyrics with its text; playback hands them to the view.
                    if LyricsDownloadHTTP.isDownloading {
                        LyricsDownloadHTTP.downloadedKaraoke = karaoke
                    } else {
                        KaraokeLyricsStore.shared.set(trackId: query.spotifyTrackId, lyrics: karaoke)
                    }
                }

                return dto
            case .miss:
                writeDebugLog("[LiriQo] Session cache hit (no lyrics) for \(query.title)/\(query.primaryArtist)")
                throw LyricsError.noSuchSong
            }
        }

        // T14 (base) in-flight de-duplication, adapted to this file's
        // download-aware karaoke handoff: a second caller for the same
        // track waits for the running fetch and replays its outcome.
        liriQoCacheLock.lock()
        if let running = inFlight[cacheKey] {
            liriQoCacheLock.unlock()
            writeDebugLog("[LiriQo] Waiting for the fetch already running for \(query.title)/\(query.primaryArtist)")

            guard running.done.wait(timeout: .now() + 40) == .success, let outcome = running.outcome else {
                throw LiriQoTransientError.transient
            }

            switch outcome {
            case .success(let result):
                if let karaoke = result.karaoke {
                    if LyricsDownloadHTTP.isDownloading {
                        LyricsDownloadHTTP.downloadedKaraoke = karaoke
                    } else {
                        KaraokeLyricsStore.shared.set(trackId: query.spotifyTrackId, lyrics: karaoke)
                    }
                }
                return result.dto
            case .failure(let error):
                throw error
            }
        }
        let fetch = InFlightFetch()
        inFlight[cacheKey] = fetch
        liriQoCacheLock.unlock()

        defer {
            liriQoCacheLock.lock()
            inFlight[cacheKey] = nil
            liriQoCacheLock.unlock()
            fetch.done.signal()
            // Wake every waiter, not just one.
            for _ in 0..<8 { fetch.done.signal() }
        }

        do {
            let (dto, karaoke) = try fetchLiriQoLyrics(query, options: options)
            fetch.outcome = .success((dto: dto, karaoke: karaoke))
            storeLiriQoEntry(.hit(dto: dto, karaoke: karaoke), for: cacheKey)

            if let karaoke {
                // A download saves the custom view's lyrics with its text; playback hands them to the view.
                if LyricsDownloadHTTP.isDownloading {
                    LyricsDownloadHTTP.downloadedKaraoke = karaoke
                } else {
                    KaraokeLyricsStore.shared.set(trackId: query.spotifyTrackId, lyrics: karaoke)
                }
            }

            return dto
        } catch {
            fetch.outcome = .failure(error)
            // Only a definitive "no lyrics" may be remembered. Anything
            // else (LiriQoTransientError, URLError, decodingError, ...)
            // leaves no trace, so the next play asks again.
            if (error as? LyricsError) == .noSuchSong {
                storeLiriQoEntry(.miss, for: cacheKey)
            } else {
                writeDebugLog("[LiriQo] Transient failure for \(query.title)/\(query.primaryArtist), not caching: \(error)")
            }

            throw error
        }
    }

    /// The Spotify track ID is the stable identity; fall back to the
    /// normalized title/artist pair when a query carries none. The
    /// romanization flag is part of the key because a fetch with it on
    /// can return romanized line text (see fetchLiriQoLyrics) — replaying
    /// that for a romanization-off request, or vice versa, would be wrong.
    private func liriQoCacheKey(for query: LyricsSearchQuery, options: LyricsOptions) -> String {
        let base: String

        if !query.spotifyTrackId.isEmpty {
            base = "id:\(query.spotifyTrackId)"
        } else {
            base = "meta:\(LyricsProviderSupport.normalizedForMatch(query.title))|\(LyricsProviderSupport.normalizedForMatch(query.primaryArtist))"
        }

        return options.romanization ? base + "#rom" : base
    }

    private func cachedLiriQoEntry(for key: String) -> LiriQoCacheEntry? {
        liriQoCacheLock.lock()
        defer { liriQoCacheLock.unlock() }

        guard let entry = liriQoCache[key] else {
            return nil
        }

        // Refresh recency so replayed tracks survive eviction.
        liriQoCacheOrder.removeAll { $0 == key }
        liriQoCacheOrder.append(key)

        return entry
    }

    private func storeLiriQoEntry(_ entry: LiriQoCacheEntry, for key: String) {
        liriQoCacheLock.lock()
        defer { liriQoCacheLock.unlock() }

        liriQoCache[key] = entry
        liriQoCacheOrder.removeAll { $0 == key }
        liriQoCacheOrder.append(key)

        while liriQoCacheOrder.count > Self.liriQoCacheCapacity {
            liriQoCache[liriQoCacheOrder.removeFirst()] = nil
        }
    }

    private func fetchLiriQoLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> (dto: LyricsDto, karaoke: KaraokeLyricsDto?) {
        // LiriQo accepts the track's ISRC and duration alongside
        // title/artist, and resolves far more precisely with them
        // (measured when the source was adopted: /lyrics?isrc=…
        // returns the recording itself instead of a text match). Pass
        // both whenever the query knows them.
        var parameters: [String: String] = [
            "title": query.title,
            "artist": query.primaryArtist
        ]

        if let isrc = query.isrc, !isrc.isEmpty {
            parameters["isrc"] = isrc
        }

        if let durationSeconds = query.durationSeconds, durationSeconds > 0 {
            parameters["duration"] = String(durationSeconds)
        }

        let queryString = parameters.queryString

        let (data, statusCode) = try LyricsProviderSupport.perform(
            "\(Self.baseUrl)/lyrics?\(queryString)",
            session: session,
            logTag: "LiriQo"
        )

        guard statusCode == 200 else {
            LyricsProviderSupport.logHttpFailure(logTag: "LiriQo", statusCode: statusCode, context: "Lyrics for \(query.title)/\(query.primaryArtist)")

            // A rate limit or a server-side failure may clear by the next
            // play, so it must not be remembered as "no lyrics" (the
            // session cache only stores noSuchSong — see getLiriQoLyrics).
            // A 404 means the aggregator has nothing for this query, and
            // other 4xx would repeat identically: both are definitive.
            if statusCode == 429 || statusCode >= 500 {
                throw LiriQoTransientError.transient
            }

            throw LyricsError.noSuchSong
        }

        let response: LiriQoLyricsResponse
        do {
            response = try JSONDecoder().decode(LiriQoLyricsResponse.self, from: data)
        } catch {
            let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[LiriQo] Decode error for \(query.title)/\(query.primaryArtist): \(error). Body: \(body.prefix(300))")
            throw LyricsError.decodingError
        }

        // LiriQo reports some failures as HTTP 200 with an error field.
        // Its wording does not say whether the failure is definitive, so
        // treat it as transient: the worst case is one repeated request
        // on the next play, never a session-long false "no lyrics".
        if let errorMessage = response.error, !errorMessage.isEmpty {
            writeDebugLog("[LiriQo] API error for \(query.title)/\(query.primaryArtist): \(errorMessage)")
            throw LiriQoTransientError.transient
        }

        if let count = response.count, count == 0 {
            throw LyricsError.noSuchSong
        }

        // Pick the best usable candidate (primary is normally also in
        // tracks, and stays first in the list so it wins ties).
        let candidates = [response.primary].compactMap { $0 } + (response.tracks ?? [])

        guard let track = bestLiriQoTrack(candidates, query: query) else {
            throw LyricsError.noSuchSong
        }

        // The chosen candidate's ISRC becomes the DTO's identity only
        // on a full normalized title+artist match: a lesser match may
        // be a different recording, and its ISRC must not be adopted
        // (same rule as the lrc.red stage's verified hits). The one
        // exception is identity by construction: when the candidate's
        // ISRC is the queried track's own ISRC, it names this
        // recording regardless of how its title is spelled.
        let resolvedIsrc: String? = {
            guard let isrc = track.isrc, !isrc.isEmpty else { return nil }
            if let queryIsrc = query.isrc, queryIsrc == isrc { return isrc }
            let fullMatch = LyricsProviderSupport.normalizedForMatch(track.title ?? "") == LyricsProviderSupport.normalizedForMatch(query.title)
                && LyricsProviderSupport.normalizedForMatch(track.artist ?? "") == LyricsProviderSupport.normalizedForMatch(query.primaryArtist)
            return fullMatch ? isrc : nil
        }()

        func finish(_ dto: LyricsDto, _ karaoke: KaraokeLyricsDto?) -> (dto: LyricsDto, karaoke: KaraokeLyricsDto?) {
            var dto = dto
            if dto.resolvedIsrc == nil {
                dto.resolvedIsrc = resolvedIsrc
            }
            return (dto: dto, karaoke: karaoke)
        }

        let providerCredit: String
        if let upstreamProvider = track.upstreamProvider, !upstreamProvider.isEmpty {
            providerCredit = "LiriQo (\(upstreamProvider))"
        } else if let provider = track.provider, !provider.isEmpty {
            providerCredit = "LiriQo (\(provider))"
        } else {
            providerCredit = "LiriQo"
        }

        // Placeholder text ("暂无歌词" — "no lyrics yet" — and its
        // kin) is not lyric content: upstreams serve it in the timed
        // payload of tracks that have no lyrics, and it used to be
        // returned as a one-line "synced" result. Such lines are
        // dropped before anything is built; a track whose timed
        // content is only placeholders falls through to its lrc/plain
        // forms, and to a miss if those are placeholders too.
        let usableTimed = (track.timed ?? []).filter { line in
            guard let text = line.text else { return false }
            return !LyricsMatchVerification.isPlaceholderLyricLine(text)
        }

        if !usableTimed.isEmpty {
            // Upstream timing is not trustworthy as-is (zero-filled
            // starts, null ends, out-of-order lines have all been
            // observed), so everything below works on normalized lines.
            let entries = normalizeTimedLines(usableTimed)

            guard !entries.isEmpty else {
                throw LyricsError.noSuchSong
            }

            var lines: [LyricsLineDto] = []
            var karaokeLines: [KaraokeLineDto] = []
            let hasWordTimedLines = entries.contains { !$0.words.isEmpty }

            for entry in entries {
                lines.append(LyricsLineDto(
                    content: entry.text.lyricsNoteIfEmpty,
                    offsetMs: entry.startMs
                ))

                if !entry.words.isEmpty, !entry.text.isEmpty {
                    let syllables = entry.words.map {
                        KaraokeSyllableDto(
                            text: $0.text,
                            startMs: $0.startMs,
                            endMs: $0.endMs,
                            isPartOfWord: false
                        )
                    }

                    karaokeLines.append(KaraokeLineDto(
                        syllables: syllables,
                        startMs: entry.startMs,
                        endMs: max(entry.endMs, syllables.last?.endMs ?? entry.endMs)
                    ))
                } else if hasWordTimedLines, !entry.text.isEmpty {
                    // Wordless line inside a word-synced track (an
                    // instrumental break, a backing line): publishing
                    // karaoke without it would leave a hole in the custom
                    // lyrics view, and CustomLyrics' line-synced fill
                    // skips tracks that already have an entry. Fill it
                    // SpicyLyrics Line-style — every word lights up at the
                    // line's start. Pure line tracks publish no karaoke
                    // here at all and keep using that shared fill.
                    let pseudoSyllables = entry.text
                        .split(whereSeparator: { $0.isWhitespace })
                        .map {
                            KaraokeSyllableDto(
                                text: String($0),
                                startMs: entry.startMs,
                                endMs: entry.startMs,
                                isPartOfWord: false
                            )
                        }

                    if !pseudoSyllables.isEmpty {
                        karaokeLines.append(KaraokeLineDto(
                            syllables: pseudoSyllables,
                            startMs: entry.startMs,
                            endMs: entry.endMs
                        ))
                    }
                }
            }

            var dto = LyricsDto(
                lines: lines,
                timeSynced: true,
                romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
                providerCredit: providerCredit
            )

            // Translation, when the payload carries one that aligns with
            // certainty: the track's TTML holds translations keyed by the
            // same line keys its timed lines carry (verified live with
            // YOASOBI "アイドル": 74/74 keys covered). A timestamped
            // `translation` string whose timestamps pair with the
            // lines' offsets within tolerance is the only other
            // accepted form.
            if let ttml = track.ttml, !ttml.isEmpty {
                dto.translation = LyricsTranslationVerification.verified(
                    ttmlTranslation(from: ttml, lineKeys: entries.map(\.key)),
                    originalLines: lines.map(\.content)
                )
            }

            if dto.translation == nil, let translationText = track.translation {
                dto.translation = LyricsTranslationVerification.verified(
                    translationFromTimedLrc(translationText, dtoLines: lines),
                    originalLines: lines.map(\.content)
                )
            }

            // Handed to the caller instead of the karaoke store directly,
            // so the result can be cached and replayed as-is.
            var karaoke = karaokeLines.isEmpty ? nil : KaraokeLyricsDto(
                lines: karaokeLines,
                songWriters: [],
                providerCode: track.provider,
                providerName: "LiriQo"
            )

            // A provider-supplied romanization replaces the line text
            // itself (the Genius Romanizations model), so the word
            // karaoke built from the original script no longer matches
            // the body and is dropped — CustomLyrics then rebuilds
            // line-style karaoke from the romanized lines.
            if options.romanization,
               let romanizationText = track.romanization,
               let romanized = romanizedDto(from: dto, romanizationText: romanizationText) {
                dto = romanized
                karaoke = nil
            }

            return finish(dto, karaoke)
        }

        // Tracks that carry only an `lrc` string: parse it into timed
        // lines when it has timestamps, plain lines otherwise.
        // Placeholder lines are dropped the same way as in the timed
        // payload above.
        if let lrc = track.lrc, !lrc.isEmpty {
            let parsed = Self.parseLrc(lrc)
            let timed = parsed.timed.filter {
                !LyricsMatchVerification.isPlaceholderLyricLine($0.text)
            }
            let plain = parsed.plain.filter {
                !LyricsMatchVerification.isPlaceholderLyricLine($0)
            }

            if !timed.isEmpty {
                let lines = timed.map {
                    LyricsLineDto(content: $0.text.lyricsNoteIfEmpty, offsetMs: $0.startMs)
                }

                var dto = LyricsDto(
                    lines: lines,
                    timeSynced: true,
                    romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
                    providerCredit: providerCredit
                )

                if let translationText = track.translation {
                    dto.translation = LyricsTranslationVerification.verified(
                        translationFromTimedLrc(translationText, dtoLines: lines),
                        originalLines: lines.map(\.content)
                    )
                }

                if options.romanization,
                   let romanizationText = track.romanization,
                   let romanized = romanizedDto(from: dto, romanizationText: romanizationText) {
                    dto = romanized
                }

                return finish(dto, nil)
            }

            if !plain.isEmpty {
                return finish(LyricsDto(
                    lines: plain.map { LyricsLineDto(content: $0) },
                    timeSynced: false,
                    romanization: plain.canBeRomanized ? .canBeRomanized : .original,
                    providerCredit: providerCredit
                ), nil)
            }
        }

        guard let plainLyrics = track.plain, !plainLyrics.isEmpty else {
            throw LyricsError.noSuchSong
        }

        // A plain payload of only placeholder lines is a miss, not a
        // one-line lyric sheet (measured: Migu answering "暂无歌词"
        // for an instrumental concerto).
        let texts = plainLyrics.components(separatedBy: "\n")
            .filter { !LyricsMatchVerification.isPlaceholderLyricLine($0) }

        guard texts.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw LyricsError.noSuchSong
        }

        return finish(LyricsDto(
            lines: texts.map { LyricsLineDto(content: $0) },
            timeSynced: false,
            romanization: texts.canBeRomanized ? .canBeRomanized : .original,
            providerCredit: providerCredit
        ), nil)
    }

    /// One LiriQo timed line after normalization, with its TTML line key
    /// and word timings carried along.
    private struct NormalizedTimedLine {
        var text: String
        var startMs: Int
        var endMs: Int
        var key: String?
        var words: [(text: String, startMs: Int, endMs: Int)]
    }

    /// Makes LiriQo's timed data safe to build DTOs from. Upstream
    /// payloads arrive with zero-filled starts (one observed track had
    /// 24 lines all starting at 0), null ends and occasionally
    /// out-of-order lines; fed downstream as-is, that breaks the native
    /// view's seek/highlight assumptions. Following SpicyLyrics'
    /// normalizeMonotonicTiming: sort by start (stable, so equal starts
    /// keep their payload order), clamp line starts to be non-decreasing
    /// with every end at or after its start, then chain the syllables so
    /// no syllable starts before the previous one ends.
    private func normalizeTimedLines(_ timed: [LiriQoTimedLine]) -> [NormalizedTimedLine] {
        var entries: [NormalizedTimedLine] = []

        for line in timed {
            guard let text = line.text else { continue }

            let startMs = max(0, Int(line.start ?? 0))
            let endMs = Int(line.end ?? Double(startMs))

            let words = (line.words ?? []).compactMap { word -> (text: String, startMs: Int, endMs: Int)? in
                guard let wordText = word.text, !wordText.isEmpty else { return nil }

                let wordStartMs = Int(word.start ?? Double(startMs))

                return (text: wordText, startMs: wordStartMs, endMs: Int(word.end ?? Double(wordStartMs)))
            }

            entries.append(NormalizedTimedLine(
                text: text,
                startMs: startMs,
                endMs: endMs,
                key: line.key,
                words: words
            ))
        }

        entries.sort { $0.startMs < $1.startMs }

        var previousStartMs = Int.min
        for index in entries.indices {
            entries[index].startMs = max(entries[index].startMs, previousStartMs)
            entries[index].endMs = max(entries[index].endMs, entries[index].startMs)
            previousStartMs = entries[index].startMs
        }

        var previousSyllableEndMs = Int.min
        for lineIndex in entries.indices {
            for wordIndex in entries[lineIndex].words.indices {
                var word = entries[lineIndex].words[wordIndex]
                word.startMs = max(word.startMs, previousSyllableEndMs)
                word.endMs = max(word.endMs, word.startMs)
                previousSyllableEndMs = word.endMs
                entries[lineIndex].words[wordIndex] = word
            }
        }

        return entries
    }

    /// Extracts the translation embedded in a TTML document (the form
    /// Apple Music payloads carry), aligned by line key: the caller
    /// passes the key of every DTO line in order, and a translation is
    /// returned only when every key resolves — a partial or shifted
    /// translation is never attached.
    private func ttmlTranslation(from ttml: String, lineKeys: [String?]) -> LyricsTranslationDto? {
        let parserDelegate = LrcRedTTMLParser()
        let xmlParser = XMLParser(data: Data(ttml.utf8))
        xmlParser.delegate = parserDelegate

        guard xmlParser.parse() else {
            return nil
        }

        return parserDelegate.translation(matchingLineKeys: lineKeys)
    }

    /// Accepts a track's `translation` string only in its timestamped
    /// (LRC) form, and only when LyricsTranslationAlignment can pair
    /// it with the body with certainty: unique timestamps, and every
    /// stamp pairing with a distinct body offset within a small
    /// tolerance — the translation's centisecond stamps and the body's
    /// word-timing offsets are two roundings of the same performance
    /// and routinely differ by a few milliseconds (measured 0–9ms on
    /// 米津玄師 "Lemon" via qq_portato), so the verbatim-offset rule
    /// this replaces discarded genuine translations over 1ms. The
    /// pairing tolerates omissions: a translation that leaves out
    /// the lines already in its own language has fewer stamps than
    /// the body, and the unpaired body lines take their own text
    /// (alignedLinesAllowingOmissions). The plain-text form LiriQo
    /// currently serves for NetEase tracks (米津玄師 "Lemon":
    /// 42 translation lines vs 43 body lines — the untranslated
    /// credit line is simply omitted) carries no timestamps to pair
    /// by, so it is still not used. The language code is detected
    /// from the text itself rather than guessed.
    private func translationFromTimedLrc(_ translationText: String, dtoLines: [LyricsLineDto]) -> LyricsTranslationDto? {
        let parsed = Self.parseLrc(translationText)

        guard let lines = LyricsTranslationAlignment.alignedLinesAllowingOmissions(
            translationTimed: parsed.timed,
            bodyLines: dtoLines.map { (offsetMs: $0.offsetMs, text: $0.content) }
        ) else {
            return nil
        }

        guard let languageCode = NSLinguisticTagger.dominantLanguage(for: lines.joined(separator: "\n")) else {
            return nil
        }

        return LyricsTranslationDto(languageCode: languageCode, lines: lines)
    }

    /// Adopts a provider-supplied romanization the way Genius adopts a
    /// "Genius Romanizations" entry: the romanized text becomes the line
    /// text and the DTO is marked `.romanized`. Only an exact line-count
    /// match is accepted — a romanization whose lines do not correspond
    /// one-to-one with the body is a crash risk (the original project's
    /// issue #452 was exactly that), so any mismatch keeps the local
    /// `.canBeRomanized` / `.original` judgement.
    private func romanizedDto(from dto: LyricsDto, romanizationText: String) -> LyricsDto? {
        let parsed = Self.parseLrc(romanizationText)

        let romanizedLines: [String]

        if !parsed.timed.isEmpty {
            // Timestamped form: pair lines by timestamp, not by
            // position, so the pairing is provable rather than assumed.
            // Duplicate timestamps would make it ambiguous — reject.
            var textByTimestamp: [Int: String] = [:]

            for entry in parsed.timed {
                guard textByTimestamp[entry.startMs] == nil else {
                    return nil
                }

                textByTimestamp[entry.startMs] = entry.text
            }

            guard textByTimestamp.count == dto.lines.count else {
                return nil
            }

            var lines: [String] = []

            for line in dto.lines {
                guard let offsetMs = line.offsetMs, let text = textByTimestamp[offsetMs] else {
                    return nil
                }

                lines.append(text)
            }

            romanizedLines = lines
        } else {
            romanizedLines = parsed.plain
        }

        guard romanizedLines.count == dto.lines.count else {
            return nil
        }

        var romanized = dto
        romanized.lines = zip(dto.lines, romanizedLines).map { line, text in
            var line = line
            line.content = text
            return line
        }
        romanized.romanization = .romanized

        return romanized
    }

    /// Picks the best usable LiriQo candidate. A candidate is only in
    /// the running if it *verifies* against the query (title, artist
    /// and duration — see LyricsMatchVerification) and carries real
    /// lyric content: candidates matching nothing used to stay in the
    /// pool, so when they were the only "usable" ones their content
    /// was served for a different song (measured with an instrumental
    /// concerto, whose match-nothing candidate's one timed line was a
    /// "no lyrics yet" placeholder). Among verified candidates, an
    /// exact normalized title+artist match beats a looser verified one;
    /// at equal match quality, word sync beats line sync beats plain —
    /// judged from the payload itself (timed lines carrying word
    /// timings), not from the server's syncLevel label. Candidates are
    /// listed primary-first and earlier candidates win full ties, so
    /// the server's own choice still prevails whenever nothing
    /// outranks it.
    private func bestLiriQoTrack(_ candidates: [LiriQoTrack], query: LyricsSearchQuery) -> LiriQoTrack? {
        let verified = candidates.filter { track in
            hasUsableContent(track)
                && LyricsMatchVerification.titlesMatch(queryTitle: query.title, candidateTitle: track.title ?? "")
                && LyricsMatchVerification.artistsMatch(queryArtist: query.primaryArtist, candidateArtist: track.artist ?? "")
                && LyricsMatchVerification.durationsCompatible(querySeconds: query.durationSeconds, candidateSeconds: track.duration)
        }

        let wantedTitle = LyricsProviderSupport.normalizedForMatch(query.title)
        let wantedArtist = LyricsProviderSupport.normalizedForMatch(query.primaryArtist)

        func rank(of track: LiriQoTrack, index: Int) -> (Int, Int, Int) {
            let exact = LyricsProviderSupport.normalizedForMatch(track.title ?? "") == wantedTitle
                && LyricsProviderSupport.normalizedForMatch(track.artist ?? "") == wantedArtist
            let match = exact ? 2 : 1

            let sync: Int
            if let timed = track.timed, !timed.isEmpty {
                sync = timed.contains { $0.words?.isEmpty == false } ? 2 : 1
            } else if let lrc = track.lrc, !lrc.isEmpty, !Self.parseLrc(lrc).timed.isEmpty {
                sync = 1
            } else {
                sync = 0
            }

            return (match, sync, -index)
        }

        return verified.enumerated().max { lhs, rhs in
            rank(of: lhs.element, index: lhs.offset) < rank(of: rhs.element, index: rhs.offset)
        }?.element
    }

    /// Whether a candidate carries any real lyric content: at least
    /// one non-placeholder line in its timed, lrc or plain form.
    /// Placeholder-only payloads ("暂无歌词" and kin) are how several
    /// upstreams say "no lyrics", and must not make a candidate usable.
    private func hasUsableContent(_ track: LiriQoTrack) -> Bool {
        if let timed = track.timed, timed.contains(where: { line in
            line.text.map { !$0.isEmpty && !LyricsMatchVerification.isPlaceholderLyricLine($0) } ?? false
        }) {
            return true
        }

        if let lrc = track.lrc, !lrc.isEmpty {
            let parsed = Self.parseLrc(lrc)

            if parsed.timed.contains(where: { !LyricsMatchVerification.isPlaceholderLyricLine($0.text) })
                || parsed.plain.contains(where: { !LyricsMatchVerification.isPlaceholderLyricLine($0) }) {
                return true
            }
        }

        if let plain = track.plain, !plain.isEmpty,
           plain.components(separatedBy: "\n").contains(where: {
               !$0.trimmingCharacters(in: .whitespaces).isEmpty
                   && !LyricsMatchVerification.isPlaceholderLyricLine($0)
           }) {
            return true
        }

        return false
    }

    /// Parses a raw LRC string into timed lines and plain lines. Metadata
    /// tags ([ti:], [ar:], [al:], [by:], [length:], …) are dropped, as are
    /// empty lines. A line with at least one [mm:ss.xx] timestamp counts
    /// as timed (first timestamp wins); any other text line is plain.
    static func parseLrc(_ lrc: String) -> (timed: [(startMs: Int, text: String)], plain: [String]) {
        var timed: [(startMs: Int, text: String)] = []
        var plain: [String] = []

        guard let timestampRegex = try? NSRegularExpression(
            pattern: "\\[(\\d+):(\\d+(?:\\.\\d+)?)\\]"
        ) else {
            return (timed, plain)
        }

        for rawLine in lrc.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            guard !line.isEmpty else { continue }

            let matches = timestampRegex.matches(in: line, range: line.range)

            if let first = matches.first,
               let minuteRange = Range(first.range(at: 1), in: line),
               let secondsRange = Range(first.range(at: 2), in: line),
               let minute = Int(line[minuteRange]),
               let seconds = Double(line[secondsRange]) {
                let text = timestampRegex
                    .stringByReplacingMatches(in: line, range: line.range, withTemplate: "")
                    .trimmingCharacters(in: .whitespaces)

                if !text.isEmpty {
                    timed.append((startMs: minute * 60 * 1000 + Int(seconds * 1000), text: text))
                }

                continue
            }

            // Metadata tag line: [key:value] with a non-numeric key.
            if line.hasPrefix("["), line.contains(":") {
                continue
            }

            plain.append(line)
        }

        return (timed, plain)
    }
}

/// A LiriQo failure that may succeed on a later attempt (rate limit,
/// server error, or an API error field of unknown definiteness). Kept
/// distinct from `LyricsError.noSuchSong` — a definitive "no lyrics" —
/// because only the latter may be recorded in the session cache.
private enum LiriQoTransientError: Error {
    case transient
}

// MARK: - LiriQo response models

private struct LiriQoLyricsResponse: Decodable {
    var error: String?
    var count: Int?
    var primary: LiriQoTrack?
    var tracks: [LiriQoTrack]?
}

private struct LiriQoTrack: Decodable {
    var provider: String?
    var upstreamProvider: String?
    var syncLevel: String?
    var title: String?
    var artist: String?
    /// The recording's ISRC, when the aggregator's payload carries one
    /// (not observed in every response; decoded opportunistically).
    /// Adopted only on a full normalized title+artist match — see
    /// fetchLiriQoLyrics.
    var isrc: String?
    /// The recording's duration in seconds, when the payload carries
    /// one; candidates are verified against the query's duration.
    var duration: Double?
    var plain: String?
    var timed: [LiriQoTimedLine]?
    /// Some providers (notably Apple Music via LiriQo) ship lyrics only as
    /// a raw LRC string instead of `plain`/`timed` — observed live with
    /// Koruru "Our Memories", whose primary track carries nothing else.
    var lrc: String?
    /// The source TTML document, when the upstream provides one (Apple
    /// Music does). Its embedded translations are keyed by the same line
    /// keys the `timed` lines carry, which is what makes them safely
    /// alignable — see ttmlTranslation(from:lineKeys:).
    var ttml: String?
    /// Provider-supplied translation text (NetEase's tlyric, via LiriQo).
    /// Observed live as untimed plain text whose line count differs from
    /// the body, which cannot be aligned safely; only a timestamped form
    /// is ever used — see translationFromTimedLrc(_:dtoLines:).
    var translation: String?
    /// Provider-supplied romanization text (e.g. a romalrc). Adopted
    /// only on an exact line-count match — see romanizedDto(from:...).
    var romanization: String?
}

private struct LiriQoTimedLine: Decodable {
    var text: String?
    // Times are absolute milliseconds. They arrive as integers, but are
    // decoded as Double so a fractional value from any upstream provider
    // cannot fail the whole response.
    var start: Double?
    var end: Double?
    var words: [LiriQoWord]?
    var isInstrumental: Bool?
    /// Line key ("L1", "L2", ...) matching the `for` attributes of the
    /// translations embedded in the track's TTML, when present.
    var key: String?
}

private struct LiriQoWord: Decodable {
    var text: String?
    var start: Double?
    var end: Double?
}
