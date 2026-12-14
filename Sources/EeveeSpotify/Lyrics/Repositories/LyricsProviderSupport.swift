import Foundation

/// Plumbing shared by the lrc.red and LiriQo lyrics repositories
/// (`LrcRedLyricsRepository` and `LiriQoLyricsRepository`): the
/// identifying User-Agent both providers are asked to send, the
/// bounded synchronous request both sessions are driven with, the title/artist
/// normalization both candidate pickers match with, and the parser
/// for the TTML document shape both providers serve.
enum LyricsProviderSupport {
    /// lrc.red's terms require an identifying User-Agent; LiriQo
    /// receives the same one so both providers can tell this client
    /// apart from generic traffic.
    static let userAgent = "EeveeSpotifyReincarnated v\(EeveeSpotify.version) (+https://github.com/SideloadLabs/EeveeSpotifyReincarnated; contact: https://github.com/SideloadLabs/EeveeSpotifyReincarnated/issues)"

    static func makeSession(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = [
            "User-Agent": userAgent
        ]
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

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

        task.resume()

        // Bounded wait: the session's own request timeout plus slack.
        // A completion that never fires must not block the calling
        // worker forever; on timeout the task is cancelled and the
        // request is treated as a transient failure.
        let waitTimeout = session.configuration.timeoutIntervalForRequest + 5

        if semaphore.wait(timeout: .now() + waitTimeout) == .timedOut {
            task.cancel()
            writeDebugLog("[\(logTag)] Request timed out for \(stringUrl)")
            throw LyricsError.unknownError
        }

        if let error = error {
            writeDebugLog("[\(logTag)] Request error for \(stringUrl): \(error)")
            throw error
        }

        guard let data else {
            writeDebugLog("[\(logTag)] No data returned for \(stringUrl)")
            throw LyricsError.decodingError
        }

        // A 429 is a rate limit in every context (audit D1): convert
        // it here, at the one choke point both repositories share, so
        // playback and prefetch surface the same typed error the
        // download gate already throws — instead of each repository
        // mapping it to its own failure shape (lrc.red recorded it as
        // "no such song"; LiriQo as a generic transient error), which
        // left the cascade's rate-limit handling unreachable outside
        // downloads.
        if statusCode == 429 {
            writeDebugLog("[\(logTag)] \(stringUrl) -> rate limited (HTTP 429)")
            throw LyricsRequestLimitError()
        }

        writeDebugLog("[\(logTag)] \(stringUrl) -> \(data.count) bytes (HTTP \(statusCode))")
        return (data, statusCode)
    }

    /// Logs a non-200 response with its failure category distinguished —
    /// rate limited (429), server busy (503), not found (404), anything
    /// else by bare status — so field reports ("this one song shows no
    /// lyrics") can be told apart from logs alone.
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
