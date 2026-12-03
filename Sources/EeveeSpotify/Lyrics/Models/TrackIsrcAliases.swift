import Foundation

/// The track ID → ISRC map, kept when the offline lyrics cache
/// (LyricsOfflineCache) was retired in favour of the saved-lyrics
/// store (OfflineLyricsStore). The cache's entries are gone, but this
/// one recorded fact is still load-bearing: timing corrections are
/// shared across duplicate track IDs of one recording under the
/// recording's ISRC (see LyricsTimingOffsets), and a track's own
/// metadata resolution usually never reaches the step that could
/// supply its ISRC — so the ISRC a fetch once resolved for a track is
/// remembered here, keyed by that track's ID.
///
/// An alias is only ever recorded from a trusted resolution: the
/// producing stage's verified match (`LyricsDto.resolvedIsrc`) or the
/// track's own metadata from the ID-keyed Web API step
/// (`LyricsSearchQuery.isrc`). An alias can therefore never point one
/// track at another song's recording.
///
/// Storage keeps the retired cache's file and format — a JSON object
/// of track ID → LyricsIdentity ISRC key, in the same directory — so
/// maps written before the retirement are read as-is. The retired
/// cache's entry files (*.elc) in the same directory are deleted on
/// first use: nothing reads them any more, and lyrics now live and
/// die with the track's download in the saved-lyrics store instead of
/// in a second store that quietly kept copies.
final class TrackIsrcAliases {
    static let shared = TrackIsrcAliases()

    private static let directory: URL = {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
        let directory = base.appendingPathComponent("EeveeSpotify/LyricsCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    private static let aliasesFileURL = directory
        .appendingPathComponent("identity-aliases.json")

    private let lock = NSLock()
    private let fileManager = FileManager.default

    /// Track ID → ISRC identity key, loaded lazily from disk.
    private var aliasesCache: [String: String]?

    private init() {
        deleteRetiredCacheEntries()
    }

    /// The ISRC on file for a track, if one of its fetches ever
    /// resolved one. Used by the timing offsets, whose corrections are
    /// shared across duplicate track IDs of one recording under
    /// exactly this identity.
    func isrc(forTrackId trackId: String) -> String? {
        guard !trackId.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }

        guard let key = loadAliasesLocked()[trackId] else { return nil }
        return LyricsIdentity.isrc(fromKey: key)
    }

    /// Records the ISRC a fetch resolved for a track. Nil or empty
    /// values record nothing: an unresolved fetch must not erase (or
    /// invent) an identity.
    func record(trackId: String, isrc: String?) {
        guard !trackId.isEmpty, let isrc, !isrc.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        var aliases = loadAliasesLocked()
        let key = LyricsIdentity.isrcKey(isrc)
        guard aliases[trackId] != key else { return }

        aliases[trackId] = key
        aliasesCache = aliases
        saveAliasesLocked()
    }

    // MARK: - Files

    private func loadAliasesLocked() -> [String: String] {
        if let aliasesCache {
            return aliasesCache
        }

        let aliases: [String: String]
        if let data = try? Data(contentsOf: Self.aliasesFileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            aliases = decoded
        } else {
            aliases = [:]
        }

        aliasesCache = aliases
        return aliases
    }

    private func saveAliasesLocked() {
        guard let aliasesCache,
              let data = try? JSONEncoder().encode(aliasesCache) else { return }
        try? data.write(to: Self.aliasesFileURL, options: .atomic)
    }

    /// The retired cache's entry files, removed once: they are
    /// unreadable by any current code path (the format's only reader
    /// is gone), and the lyrics they held are re-fetched on demand or
    /// re-saved by the saved-lyrics store for downloaded tracks.
    private func deleteRetiredCacheEntries() {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: Self.directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        for url in urls where url.pathExtension == "elc" {
            try? fileManager.removeItem(at: url)
        }
    }
}
