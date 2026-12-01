import Foundation

/// Helpers shared by the lrc.red and LiriQo repositories: the bounded
/// synchronous request both are built on, HTTP failure logging, the
/// title/artist normalization their matchers share, and the TTML
/// translation parser both use. (The two repositories were one
/// combined source until the sources were split; what was genuinely
/// shared lives here rather than in either repository.)
enum LyricsProviderSupport {
    /// The identifying User-Agent both repositories send (the
    /// providers' terms require it); their sessions carry it as a
    /// header and `perform` sets it on every request.
    static let userAgent = "EeveeSpotifyReincarnated v\(EeveeSpotify.version) (+https://github.com/samusun343-ai/EeveeSpotifyReincarnated; contact: https://github.com/samusun343-ai/EeveeSpotifyReincarnated/issues)"
    static func perform(
        _ stringUrl: String,
        session: URLSession,
        logTag: String
    ) throws -> (Data, Int) {
        guard let url = URL(string: stringUrl) else {
            throw LyricsError.decodingError
        }

        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let semaphore = DispatchSemaphore(value: 0)
        var data: Data?
        var statusCode = 0
        var error: Error?

        let task = session.dataTask(with: request) { responseData, response, err in
            data = responseData
            statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            error = err
            semaphore.signal()
        }

        try LyricsDownloadHTTP.start(task)
        // Bounded wait (audit P4): the bound is the session's own
        // configured request timeout (lrc.red 10s, LiriQo 30s — LiriQo
        // normally answers in ~6s and its session was deliberately
        // given room), so any response the session would deliver still
        // arrives; only a completion that never fires is cut, and the
        // no-data path below throws, which the stage logic treats as a
        // transient failure (floor kept, next stage tried, never cached
        // as a miss). 404 stays a returned status in a download too:
        // the stage logic reads it as that stage's miss.
        let waitTimeout: TimeInterval = session.configuration.timeoutIntervalForRequest
        try LyricsDownloadHTTP.wait(semaphore, task: task, accepting: [404], timeout: waitTimeout, onTimeout: .cancelAndReturn)

        if let error = error {
            writeDebugLog("[\(logTag)] Request error for \(stringUrl): \(error)")
            throw error
        }

        guard let data else {
            writeDebugLog("[\(logTag)] No data returned for \(stringUrl)")
            throw LyricsError.decodingError
        }

        writeDebugLog("[\(logTag)] \(stringUrl) -> \(data.count) bytes (HTTP \(statusCode))")
        return (data, statusCode)
    }

    static func logHttpFailure(logTag: String, statusCode: Int, context: String) {
        let category: String

        switch statusCode {
        case 429:
            category = "rate limited (HTTP 429)"
        case 503:
            category = "server busy (HTTP 503)"
        case 404:
            category = "not found (HTTP 404)"
        default:
            category = "HTTP \(statusCode)"
        }

        writeDebugLog("[\(logTag)] \(context) failed: \(category)")
    }

    static func normalizedForMatch(_ value: String) -> String {
        value
            .strippedTrackTitle
            .lowercased()
            .removingApostrophes
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

class LrcRedTTMLParser: NSObject, XMLParserDelegate {
    private(set) var lineEntries: [(key: String?, text: String)] = []

    private var insideParagraph = false
    private var currentLineText = ""
    private var currentLineKey: String?

    private var translationsDepth = 0
    private var translationLanguageCode: String?
    private var translationLinesByKey: [String: String] = [:]
    private var insideFirstTranslation = false
    private var firstTranslationEnded = false
    private var insideTranslationText = false
    private var currentTranslationKey: String?
    private var currentTranslationText = ""

    /// The collected translation, aligned to the given line keys in
    /// order — or nil unless a language was found and EVERY key
    /// resolves. Partial coverage is rejected outright: Spotify renders
    /// translation lines positionally against the body, so a gap would
    /// silently shift every line after it.
    func translation(matchingLineKeys keys: [String?]) -> LyricsTranslationDto? {
        guard let languageCode = translationLanguageCode, !translationLinesByKey.isEmpty else {
            return nil
        }

        var lines: [String] = []

        for key in keys {
            guard let key, let text = translationLinesByKey[key] else {
                return nil
            }

            lines.append(text)
        }

        return LyricsTranslationDto(languageCode: languageCode, lines: lines)
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch elementName {
        case "p":
            insideParagraph = true
            currentLineText = ""
            currentLineKey = attributeDict["lrc:key"]
                ?? attributeDict["itunes:key"]
                ?? attributeDict["key"]
                ?? attributeDict["xml:id"]
        case "translations":
            translationsDepth += 1
        case "translation":
            translationsDepth += 1

            if !firstTranslationEnded {
                insideFirstTranslation = true
                translationLanguageCode = attributeDict["xml:lang"]
            }
        case "text":
            if translationsDepth > 0, insideFirstTranslation, let key = attributeDict["for"] {
                insideTranslationText = true
                currentTranslationKey = key
                currentTranslationText = ""
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideParagraph {
            currentLineText += string
        }

        if insideTranslationText {
            currentTranslationText += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "p":
            let text = currentLineText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                lineEntries.append((key: currentLineKey, text: text))
            }
            insideParagraph = false
            currentLineText = ""
            currentLineKey = nil
        case "translations":
            translationsDepth = max(0, translationsDepth - 1)
        case "translation":
            translationsDepth = max(0, translationsDepth - 1)

            if insideFirstTranslation {
                insideFirstTranslation = false
                firstTranslationEnded = true
            }
        case "text":
            if insideTranslationText, let key = currentTranslationKey {
                translationLinesByKey[key] = currentTranslationText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            insideTranslationText = false
            currentTranslationKey = nil
            currentTranslationText = ""
        default:
            break
        }
    }
}

// MARK: - Helpers

extension String {
    /// lrc.red search misses results when the query contains apostrophes,
    /// so queries are sent without them (both straight and typographic).
    var removingApostrophes: String {
        self
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2018}", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\u{00B4}", with: "")
    }
}
