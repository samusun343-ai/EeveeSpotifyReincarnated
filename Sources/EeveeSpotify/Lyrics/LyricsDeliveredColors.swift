import Foundation

/// What Eevee last delivered to Spotify for each track, color-wise.
///
/// Spotify caches the delivered lyrics payload per track in its own
/// model layer: changing the lyrics color settings re-tints the
/// Glass card/page backgrounds (view-side), but the text colors
/// baked into the payload Spotify already holds stay until Spotify
/// happens to request that track's lyrics again — device-confirmed
/// 2026-12-14: the playing / just-played / cached track kept the
/// old text colors, the next track picked the new ones up. There
/// is no Eevee-side cache to clear for that (Eevee's own caches
/// hold uncolored components and resolve at delivery), and no way
/// to make Spotify re-request a track it already has.
///
/// So the delivered palette is remembered here, together with
/// Spotify's original palette it was resolved from. A settings
/// change can then be re-applied to what is already on screen:
/// the current settings resolve against the remembered original,
/// and the rendered line labels are remapped from the delivered
/// text colors to the newly resolved ones (see
/// `LyricsColorResolver.TextRecolor` and the Glass card/page
/// refresh). Returning to a track re-runs that refresh on layout,
/// so its cached payload is recolored at the view layer even
/// though Spotify never re-asked. The recorded request URL is
/// also dropped from the shared URL cache on a color change, so
/// if Spotify's stack does revalidate over HTTP, the response is
/// re-patched instead of served from cache untouched.
enum LyricsDeliveredColors {
    struct Record {
        /// Spotify's own palette for the track, when a response
        /// provided one; nil when the delivery had no original to
        /// resolve against (provider replacement on an error
        /// response, saved lyrics).
        var original: LyricsColorResolver.Palette?
        /// The palette actually delivered to Spotify — the colors
        /// its cached model and rendered labels still carry.
        var delivered: LyricsColorResolver.Palette
        /// The palette last re-applied at the view layer after a
        /// settings change, when that already happened once: the
        /// labels then carry these colors, not the delivered ones,
        /// and the next change must remap from both.
        var viewApplied: LyricsColorResolver.Palette?
        /// The `/color-lyrics/v2` request that produced the
        /// delivery, for URL-cache invalidation.
        var requestURL: URL?
    }

    private static let lock = NSLock()
    private static var records: [String: Record] = [:]
    private static var order: [String] = []
    /// Enough for the playing track, its neighbours and a session's
    /// worth of returns; older records are dropped FIFO.
    private static let capacity = 64

    static func record(trackId: String?,
                       original: LyricsColorResolver.Palette?,
                       delivered: LyricsColorResolver.Palette) {
        guard let trackId, !trackId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if var existing = records[trackId] {
            // A fresh delivery supersedes any view-layer recolor:
            // Spotify's model now holds these colors.
            existing.original = original ?? existing.original
            existing.delivered = delivered
            existing.viewApplied = nil
            records[trackId] = existing
        } else {
            records[trackId] = Record(original: original, delivered: delivered,
                                      viewApplied: nil, requestURL: nil)
            order.append(trackId)
            while order.count > capacity {
                records[order.removeFirst()] = nil
            }
        }
    }

    static func noteRequestURL(trackId: String?, url: URL?) {
        guard let trackId, !trackId.isEmpty, let url else { return }
        lock.lock()
        defer { lock.unlock() }
        if var existing = records[trackId] {
            existing.requestURL = url
            records[trackId] = existing
        } else {
            records[trackId] = Record(
                original: nil,
                delivered: LyricsColorResolver.Palette(background: 0, line: 0, activeLine: 0),
                viewApplied: nil, requestURL: url)
            order.append(trackId)
            while order.count > capacity {
                records[order.removeFirst()] = nil
            }
        }
    }

    /// The remap that brings a track's rendered text colors from
    /// what Spotify cached (or what a previous settings change
    /// already re-applied at the view layer) to what the current
    /// settings resolve to. Nil when the track was never delivered
    /// through Eevee, or when the current settings resolve to the
    /// delivered text colors already.
    static func textRecolor(trackId: String?,
                            settings: LyricsColorOptions) -> LyricsColorResolver.TextRecolor? {
        guard let trackId, !trackId.isEmpty else { return nil }
        lock.lock()
        let record = records[trackId]
        lock.unlock()
        guard let record, record.delivered.background != 0 else { return nil }
        // With no recorded original, resolve against the delivered
        // palette as the "original": a text pick then applies over
        // the delivered background exactly as it would have at
        // delivery, and no pick means no change.
        let resolved = LyricsColorResolver.resolve(
            settings: settings, original: record.original ?? record.delivered)
        var sources = [record.delivered]
        if let viewApplied = record.viewApplied, viewApplied != record.delivered {
            sources.append(viewApplied)
        }
        let recolor = LyricsColorResolver.TextRecolor(sources: sources, target: resolved)
        return recolor.isIdentity ? nil : recolor
    }

    /// Marks the view layer as carrying the current settings'
    /// colors for the track, so the next change remaps from them
    /// as well as from the delivered palette.
    static func noteViewApplied(trackId: String?, settings: LyricsColorOptions) {
        guard let trackId, !trackId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var record = records[trackId], record.delivered.background != 0 else { return }
        record.viewApplied = LyricsColorResolver.resolve(
            settings: settings, original: record.original ?? record.delivered)
        records[trackId] = record
    }

    /// Drops the recorded lyrics requests from the shared URL
    /// cache. Spotify's model cache is the layer that actually
    /// holds the stale colors (handled by the view-layer remap);
    /// this covers the HTTP layer underneath it, so a revalidation
    /// or a fresh request for a cached track reaches the delegate
    /// hooks and is re-patched with the current colors instead of
    /// being served untouched. Returns how many URLs were dropped.
    @discardableResult
    static func purgeRequestCache() -> Int {
        lock.lock()
        let urls = records.values.compactMap(\.requestURL)
        lock.unlock()
        for url in urls {
            URLCache.shared.removeCachedResponse(for: URLRequest(url: url))
        }
        return urls.count
    }
}
