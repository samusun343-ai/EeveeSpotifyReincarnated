import Foundation
import SwiftUI

// Lyrics downloads and the offline fallback. CustomLyrics and karaoke retain
// upstream behavior. Repository transport checks are scoped to downloads only:
// online, every lyrics view asks the selected provider exactly as upstream does.
// Saved lyrics are used only when the network request failed or by Spotify's
// own offline repository, which reads the native SQLite projection.

enum OfflineLyricsFetchError: Error, CustomStringConvertible {
    /// Spotify answered without a usable title/artist, so the provider cannot be
    /// searched. A definite outcome for this track, though not "no lyrics".
    case noMetadata
    /// Spotify's track service did not answer; the lookup may succeed later.
    case metadataUnavailable
    case timedOut
    var description: String {
        switch self {
        case .noMetadata: return "no title/artist for this track, provider cannot be searched"
        case .metadataUnavailable: return "track title/artist lookup did not answer; try again later"
        case .timedOut: return "lyrics fetch is still running; not a missing song"
        }
    }
}

private func shouldStopProviderFallback(_ error: Error) -> Bool {
    if error is LyricsRequestLimitError { return true }
    guard let transport = error as? URLError else { return false }
    return transport.code == .cancelled || transport.code == .notConnectedToInternet
}

func isUsableSavedLyrics(_ entry: OfflineLyricsStore.Entry) -> Bool {
    (try? Lyrics(serializedBytes: entry.data))?.hasData == true
}

/// The lyrics a saved file shows, as upstream builds them from the provider's answer: a file
/// without lines (an instrumental) gets upstream's prompts, in the language Eevee shows now.
func savedDisplayLyrics(_ entry: OfflineLyricsStore.Entry) -> Lyrics? {
    (try? Lyrics(serializedBytes: entry.data)).flatMap(savedDisplayLyrics)
}

func savedDisplayLyrics(_ saved: Lyrics) -> Lyrics? {
    guard saved.hasData else { return nil }
    var lyrics = saved
    if lyrics.data.lines.isEmpty {
        let empty = LyricsDto(lines: [], timeSynced: false, romanization: .original, translation: nil)
        lyrics.data.lines = empty.toSpotifyLyricsData(source: "").lines
    }
    // A saved file was encoded when it was saved — syllables
    // included if karaoke was on then. Shown while karaoke is off,
    // those syllables would still render as karaoke-style
    // highlighting in the native view (the client follows the
    // response's syncType, not Eevee's setting), so the display
    // copy under karaoke-off carries none and reports line sync.
    // The file itself is not rewritten; the custom view's lyrics
    // travel in the entry's separate karaoke payload, untouched.
    if !UserDefaults.karaokeOptions.enabled {
        for index in lyrics.data.lines.indices {
            lyrics.data.lines[index].syllables = []
        }
        for index in lyrics.data.previewLines.indices {
            lyrics.data.previewLines[index].syllables = []
        }
        if lyrics.data.syncType == .syllableSynced {
            lyrics.data.syncType = .lineSynced
        }
    }
    return lyrics
}

/// The user's timing correction, applied to an answer that did
/// not pass through the selected fetch's DTO tail — a stored
/// answer being served, a download's answer, the native offline
/// projection. Stored answers are saved UNSHIFTED (the playback
/// save keeps the provider's own DTO; only the served copy is
/// shifted), so their serves shift here, at the same semantic
/// points the fetch path shifts its own serve: the correction
/// belongs to the recording, not to the path the answer took.
/// The shift mirrors LyricsDto.applyingTimingOffset at the
/// message level: each timed line moves by the correction
/// (clamped at zero), its syllables by the amount the line
/// itself moved, preview lines with their lines. An unsynced
/// answer has no line times to move and is returned as-is. The
/// custom lyrics view is never fed from these serves (it reads
/// the correction on the playback-position side), so nothing is
/// shifted twice.
func lyricsWithUserTimingOffset(_ lyrics: Lyrics, trackId: String) -> Lyrics {
    let offsets = UserDefaults.lyricsTimingOffsets
    let offsetMs = offsets.effectiveMs(
        forTrackId: trackId, isrc: offsets.isrc(forTrackId: trackId)
    )
    guard offsetMs != 0, lyrics.data.syncType != .unsynced else { return lyrics }

    var shifted = lyrics
    for index in shifted.data.lines.indices {
        let original = Int(shifted.data.lines[index].offsetMs)
        let moved = max(0, original + offsetMs)
        let delta = moved - original
        shifted.data.lines[index].offsetMs = Int32(moved)
        if delta != 0 {
            for syllableIndex in shifted.data.lines[index].syllables.indices {
                let syllable = shifted.data.lines[index].syllables[syllableIndex]
                shifted.data.lines[index].syllables[syllableIndex].startTimeMs =
                    max(0, syllable.startTimeMs + Int64(delta))
                shifted.data.lines[index].syllables[syllableIndex].endTimeMs =
                    max(0, syllable.endTimeMs + Int64(delta))
            }
        }
    }
    for index in shifted.data.previewLines.indices {
        let original = Int(shifted.data.previewLines[index].offsetMs)
        shifted.data.previewLines[index].offsetMs = Int32(max(0, original + offsetMs))
    }
    return shifted
}

/// Names a provider's error in a saved file, for the fallback reason upstream's header shows.
private extension LyricsError {
    static let saved: [LyricsError] = [.noCurrentTrack, .trackMismatch, .decodingError, .noSuchSong,
                                       .unknownError, .invalidSource, .invalidSpicyKey]
    var savedName: String {
        switch self {
        case .noCurrentTrack: return "noCurrentTrack"
        case .trackMismatch: return "trackMismatch"
        case .decodingError: return "decodingError"
        case .noSuchSong: return "noSuchSong"
        case .unknownError: return "unknownError"
        case .invalidSource: return "invalidSource"
        case .invalidSpicyKey: return "invalidSpicyKey"
        }
    }
    /// As upstream records a failed provider: its LyricsError, anything else as unknownError.
    init(failure error: Error) { self = error as? LyricsError ?? .unknownError }
}

/// The selected provider's error from upstream's fetch of a song. After a Genius fallback
/// upstream throws Genius's error, while its header names this one. Kept per song, since a
/// prefetch can fetch another song meanwhile; a few songs at most.
final class SelectedProviderFailure {
    static let shared = SelectedProviderFailure()
    private let lock = NSLock()
    private var errors: [(trackId: String, error: LyricsError)] = []

    func record(trackId: String, error: LyricsError?) {
        lock.lock(); defer { lock.unlock() }
        errors.removeAll { $0.trackId == trackId }
        guard let error else { return }
        errors.append((trackId, error))
        if errors.count > 8 { errors.removeFirst() }
    }

    /// The song's recorded error, forgotten: each request for the song records its own.
    @discardableResult
    func take(trackId: String) -> LyricsError? {
        lock.lock(); defer { lock.unlock() }
        guard let index = errors.firstIndex(where: { $0.trackId == trackId }) else { return nil }
        return errors.remove(at: index).error
    }
}

/// What upstream's lyrics header shows for this answer, set as upstream's fetch sets it.
/// `failure`: the online request's error, when a saved text stands in for it.
/// The state is tagged with the entry's track (beginLyricsState):
/// a saved answer served for one track must not become the header
/// state of another track the user has since moved to.
func applySavedLyricsState(_ entry: OfflineLyricsStore.Entry, trackId: String, failure: Error? = nil) {
    var state = LyricsLoadingState()
    state.wasRomanized = entry.romanized
    state.fallbackError = failure.map(LyricsError.init(failure:))
        ?? LyricsError.saved.first { $0.savedName == entry.fallbackReason }
    state.isEmpty = (try? Lyrics(serializedBytes: entry.data))?.data.lines.isEmpty ?? false
    state.loadedSuccessfully = true
    beginLyricsState(forTrackId: trackId) { $0 = state }
}

/// Colors used whenever there is no server response to take them from.
private func offlineLyricsColors() -> LyricsColors {
    let settings = UserDefaults.lyricsColors
    let color = settings.useStaticColor ? Color(hex: settings.staticColor) : Color.gray
    return LyricsColors.with {
        $0.backgroundColor = color.uInt32
        $0.lineColor = Color.black.uInt32
        $0.activeLineColor = Color.white.uInt32
    }
}

/// The selected provider's saved text, or — offline only — the newest text saved
/// with another provider until the selected one has been downloaded.
func savedOfflineLyricsEntry(trackId: String, allowOtherProvider: Bool) -> OfflineLyricsStore.Entry? {
    let source = UserDefaults.lyricsSource
    guard source.isReplacingLyrics else { return nil }
    let store = OfflineLyricsStore.shared
    if let entry = store.entry(trackId: trackId, source: source.rawValue, options: UserDefaults.lyricsOptions) {
        return entry
    }
    return allowOtherProvider ? otherProviderLyricsEntry(trackId: trackId, source: source) : nil
}

/// The newest text saved with a provider other than `source`.
func otherProviderLyricsEntry(trackId: String, source: LyricsSource) -> OfflineLyricsStore.Entry? {
    guard source.isReplacingLyrics else { return nil }
    let others = LyricsSource.allCases.filter { $0 != source && $0.isReplacingLyrics }.map(\.rawValue)
    return OfflineLyricsStore.shared.fallbackEntry(trackId: trackId, sources: others)
}

/// Online, the selected provider's saved lyrics answer Spotify as the provider's own answer
/// would: the same colors, and the custom lyrics button gets its saved lyrics too. A file
/// without the button's lyrics (Genius fallback text, or lyrics without timing) is used as
/// well: online, those songs have no button lyrics either.
///
/// The saved files are the offline feature's data, so its switch gates
/// this answer too — the same gate the saving side (savePlaybackLyrics)
/// and the download branch apply. With the feature off, nothing saved
/// answers and the provider is asked online as if no file existed.
private func savedSelectedProviderLyrics(trackId: String, originalLyrics: Lyrics?) -> Data? {
    guard UserDefaults.offlineLyricsEnabled,
          let entry = savedOfflineLyricsEntry(trackId: trackId, allowOtherProvider: false),
          var lyrics = savedDisplayLyrics(entry) else { return nil }
    let buttonLyrics = entry.karaoke.flatMap { try? JSONDecoder().decode(KaraokeLyricsDto.self, from: $0) }
    // The stored answer was saved unshifted; the user's timing
    // correction applies to this serve as it does to an online
    // one (lyricsWithUserTimingOffset).
    lyrics = lyricsWithUserTimingOffset(lyrics, trackId: trackId)
    applyLyricsColors(&lyrics, originalLyrics: originalLyrics)
    guard let data = try? lyrics.serializedData() else { return nil }
    // What the provider's fetch does: this request marks the playing song, and the button
    // shows only lyrics this answer brings.
    KaraokePlaybackTracker.shared.updateTrackIdFromLyricsFetch(trackId)
    applySavedLyricsState(entry, trackId: trackId)
    if let buttonLyrics { KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: buttonLyrics) }
    else { KaraokeLyricsStore.shared.remove(trackId: trackId) }
    writeDebugLog("[Lyrics] \(trackId): saved \(UserDefaults.lyricsSource.description) lyrics, no request")
    return data
}

/// Saved text for a lyrics request that already failed (no network). `offline`:
/// another provider's saved text may stand in until the selected one is saved.
func cachedOfflineLyrics(trackId: String, offline: Bool = false) -> Lyrics? {
    cachedOfflineEntry(trackId: trackId, offline: offline)?.lyrics
}

private func cachedOfflineEntry(trackId: String, offline: Bool) -> (entry: OfflineLyricsStore.Entry, lyrics: Lyrics)? {
    guard let entry = savedOfflineLyricsEntry(trackId: trackId, allowOtherProvider: offline),
          var lyrics = savedDisplayLyrics(entry) else { return nil }
    // The stored answer was saved unshifted; the user's timing
    // correction applies to the serves built on this entry (the
    // failed-request stand-in, the offline plugin's downloads).
    lyrics = lyricsWithUserTimingOffset(lyrics, trackId: trackId)
    lyrics.colors = offlineLyricsColors()
    return (entry, lyrics)
}

/// One at a time, in call order: after fast skipping, the playing song's lyrics are applied last.
private let savedLyricsQueue = DispatchQueue(label: "EeveeSpotify.SavedLyrics", qos: .utility)

/// The custom lyrics view and the lyrics header learn a track's lyrics only from a fetch,
/// and offline there is none: Spotify's native view reads its own offline database without
/// asking Eevee. Offline only, when the playing track changes or the network goes away, the
/// header gets the saved text's state and the view the selected provider's saved lyrics.
/// Online the fetch does both, as before.
func publishSavedLyrics(trackId: String) {
    guard UserDefaults.offlineLyricsEnabled,
          EeveeOfflineLyricsDownloader.shared.foreground.isOffline else { return }
    savedLyricsQueue.async {
        // Back online meanwhile: the provider's answer sets both.
        guard EeveeOfflineLyricsDownloader.shared.foreground.isOffline else { return }
        let source = UserDefaults.lyricsSource
        let selected = savedOfflineLyricsEntry(trackId: trackId, allowOtherProvider: false)
        if let entry = selected ?? otherProviderLyricsEntry(trackId: trackId, source: source) {
            applySavedLyricsState(entry, trackId: trackId)
        } else {
            beginLyricsState(forTrackId: trackId)
        }
        guard UserDefaults.karaokeOptions.enabled, source.supportsCustomLyricsView,
              KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) == nil,
              let saved = selected?.karaoke,
              let karaoke = try? JSONDecoder().decode(KaraokeLyricsDto.self, from: saved) else { return }
        KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: karaoke)
    }
}

/// What a saved file holds for a provider's answer: its text, romanized as the options say,
/// whether it was (upstream's rule for the header), and the custom view's lyrics.
/// An instrumental is saved without lines: savedDisplayLyrics adds the prompts when shown.
private func offlineEntry(_ dto: LyricsDto, used: LyricsSource, source: LyricsSource, options: LyricsOptions,
                          karaoke: KaraokeLyricsDto?) -> (lyrics: Lyrics, karaoke: Data?, romanized: Bool) {
    var savedDTO = dto
    let romanize = options.romanization && dto.romanization == .canBeRomanized
    let japanese = romanize && LyricsRomanization.prefersJapaneseReadings(dto.lines.lazy.map(\.content))
    savedDTO.lines = dto.lines.map { line in
        let content = romanize ? LyricsRomanization.romanizeLine(line.content, japanese: japanese) : line.content
        // Syllables span the text they were timed against: a
        // romanizing save rewrites that text, so its syllables go;
        // an unromanized save keeps them for the saved response.
        return LyricsLineDto(
            content: content,
            offsetMs: line.offsetMs.map { Int(Int32(clamping: $0)) },
            syllables: romanize ? nil : line.syllables
        )
    }
    if romanize { savedDTO.romanization = .romanized }
    var lyrics = Lyrics.with { $0.data = savedDTO.toSpotifyLyricsData(source: used.description) }
    if dto.lines.isEmpty { lyrics.data.lines = [] }
    // The custom view's lyrics are made as playback makes them: a provider's own (Spicy Lyrics),
    // or upstream's line-synced view of the provider's answer. Only the selected provider's,
    // since the custom view follows it; nothing for a provider or song online has none for.
    let viewLyrics = used == source && source.supportsCustomLyricsView
        ? karaoke ?? KaraokeLyricsDto.lineSynced(from: dto, providerName: used.description) : nil
    return (lyrics, viewLyrics.flatMap { try? JSONEncoder().encode($0) }, savedDTO.romanization == .romanized)
}

/// The selected provider answered while a downloaded song played: save that answer, so the
/// song has the same lyrics offline without waiting for its turn in the download queue.
/// A Genius fallback is not saved here: online it can stand in for a provider that was only
/// busy, and the download queue still asks the provider.
func savePlaybackLyrics(trackId: String, dto: LyricsDto, source: LyricsSource) {
    guard UserDefaults.offlineLyricsEnabled, source == UserDefaults.lyricsSource, source.isReplacingLyrics,
          dto.lines.contains(where: { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return }
    let options = UserDefaults.lyricsOptions.downloadOptions
    // Spicy Lyrics publishes its word timing while parsing this very answer.
    let karaoke = source.supportsCustomLyricsView ? KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) : nil
    DispatchQueue.main.async {
        guard EeveeOfflineLyricsDownloader.shared.isDownloaded(trackId) else { return }
        DispatchQueue.global(qos: .utility).async {
            let store = OfflineLyricsStore.shared
            guard UserDefaults.lyricsSource == source, UserDefaults.lyricsOptions.downloadOptions == options,
                  store.entry(trackId: trackId, source: source.rawValue, options: options) == nil else { return }
            let (lyrics, savedKaraoke, romanized) = offlineEntry(dto, used: source, source: source,
                                                                 options: options, karaoke: karaoke)
            guard let data = try? lyrics.serializedData(),
                  (try? store.save(trackId: trackId, source: source.rawValue, options: options, data: data,
                                   karaoke: savedKaraoke, romanized: romanized)) == true else { return }
            LyricsNotFoundStore.shared.succeeded(trackId, source: source.rawValue)
            writeDebugLog("[Lyrics] \(trackId): saved the playing \(source.description) answer for offline")
        }
    }
}

private let petitDownloadRepository = PetitLyricsRepository()

private func downloadRepository(_ source: LyricsSource) -> LyricsRepository? {
    switch source {
    case .genius: return GeniusLyricsRepository.shared
    case .lrclib: return LrclibLyricsRepository.shared
    case .petit: return petitDownloadRepository
    case .spicylyrics: return SpicyLyricsRepository.shared
    case .lrcRed: return LrcRedLyricsRepository.shared
    case .liriQo: return LiriQoLyricsRepository.shared
    case .notReplaced: return nil
    }
}

/// Fetch and save the selected provider's lyrics for a downloaded (usually not
/// playing) track. Never touches playback state: captured metadata, the karaoke
/// track signal, prefetch and lyricsState stay as upstream left them.
@discardableResult
func downloadProviderLyrics(trackId: String, metadata: (title: String, artist: String)?,
                            metadataTimeout: TimeInterval,
                            expectedRevision: OfflineLyricsStore.Revision? = nil,
                            foreground: LyricsForegroundExecution,
                            recheck: Bool = false,
                            isCancelled: @escaping () -> Bool = { false }) throws -> Lyrics {
    let store = OfflineLyricsStore.shared
    let revision = expectedRevision ?? store.revision(trackId: trackId)
    let source = UserDefaults.lyricsSource
    let options = UserDefaults.lyricsOptions.downloadOptions
    func stillWanted() -> Bool {
        !isCancelled() && store.isCurrent(revision, trackId: trackId) && UserDefaults.offlineLyricsEnabled
            && UserDefaults.lyricsSource == source && UserDefaults.lyricsOptions.downloadOptions == options
    }
    guard let repository = downloadRepository(source), stillWanted() else { throw URLError(.cancelled) }
    // URI-only requests (download queue, Spotify's plugin): local catalog first,
    // then Spotify's native track service, then the Web API with the captured token.
    var title = metadata?.title ?? "", artist = metadata?.artist ?? ""
    let needsMetadata = source == .genius || source == .lrclib || source == .petit || source == .lrcRed || source == .liriQo
    func known() -> Bool { !title.isEmpty && !artist.isEmpty }
    if !known(), let found = EeveeOfflineLyricsDownloader.pixieCatalogMetadata(trackId: trackId) {
        title = found.title; artist = found.artist
    }
    func startWhenActive(_ start: () -> Void) throws {
        try foreground.whenNetworkAvailable(isCancelled: { !stillWanted() }, start)
    }
    func requireMetadata() throws {
        var answered = true
        if !known() {
            let lookup = nativeLyricsMetadata(trackId: trackId, timeout: metadataTimeout, startRequest: startWhenActive)
            if let found = lookup.metadata { title = found.title; artist = found.artist }
            if case .unavailable = lookup { answered = false }
        }
        guard stillWanted() else { throw URLError(.cancelled) }
        if !known(), let token = spotifyAccessToken,
           let found = fetchTrackDetails(trackId: trackId, token: token) {
            title = found.title; artist = found.artist
        }
        guard stillWanted() else { throw URLError(.cancelled) }
        // The Web API's nil mixes timeouts with misses; only Spotify's native
        // answer makes a missing title definite.
        guard known() else { throw answered ? OfflineLyricsFetchError.noMetadata : OfflineLyricsFetchError.metadataUnavailable }
    }
    // The provider's word timing comes back with its text, read before the download context ends.
    func fetch(_ repository: LyricsRepository) throws -> (LyricsDto, KaraokeLyricsDto?) {
        let query = LyricsSearchQuery(title: title, primaryArtist: artist, spotifyTrackId: trackId)
        return try LyricsDownloadHTTP.perform(isCancelled: { !stillWanted() }, startRequest: startWhenActive) {
            let dto = try repository.getLyrics(query, options: options)
            // An empty DTO from LRCLIB (or from lrc.red / LiriQo, which answer
            // the same way) is an instrumental: a result, saved without lines.
            if dto.lines.isEmpty && (repository is LrclibLyricsRepository || repository is LrcRedLyricsRepository || repository is LiriQoLyricsRepository) { return (dto, nil) }
            guard dto.lines.contains(where: { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                if repository is GeniusLyricsRepository { throw LyricsError.noSuchSong }
                throw LyricsError.decodingError
            }
            return (dto, LyricsDownloadHTTP.downloadedKaraoke)
        }
    }
    var used = source
    let dto: LyricsDto
    var karaoke: KaraokeLyricsDto?
    var fallbackReason = "none"
    do {
        if needsMetadata { try requireMetadata() }
        guard stillWanted() else { throw URLError(.cancelled) }
        (dto, karaoke) = try fetch(repository)
    } catch {
        // A cooldown/cancellation must not start another provider. Other errors
        // retain the configured Genius fallback, without turning a temporary
        // primary failure into a permanent "no lyrics" marker.
        if shouldStopProviderFallback(error) { throw error }
        guard stillWanted() else { throw URLError(.cancelled) }
        // A recheck of a saved Genius fallback asks the selected provider only.
        guard source != .genius, options.geniusFallback, !recheck else { throw error }
        let primaryError = error
        // Spicy can search by ID alone. Genius needs verified track metadata,
        // including when the automatic catalog scan has only returned URIs.
        if !known() {
            if primaryError is OfflineLyricsFetchError { throw primaryError }
            do { try requireMetadata() }
            catch OfflineLyricsFetchError.noMetadata {
                if case LyricsError.noSuchSong = primaryError { throw OfflineLyricsFetchError.noMetadata }
                throw primaryError
            }
        }
        used = .genius
        fallbackReason = LyricsError(failure: primaryError).savedName
        do {
            (dto, _) = try fetch(GeniusLyricsRepository.shared)
        } catch {
            if shouldStopProviderFallback(error) { throw error }
            // Both providers must report a genuine miss before the worker may
            // remember it. An invalid primary API key is not a missing song.
            if case LyricsError.noSuchSong = primaryError { throw error }
            throw primaryError
        }
    }
    // A download teaches the timing offsets' alias map what this
    // fetch resolved, exactly as a playback fetch does: without
    // this, a track only ever downloaded never records its ISRC,
    // and the shared timing correction for its recording is never
    // found under its duplicate track IDs. recordIsrc ignores a
    // nil or empty value, so an unresolved fetch records nothing.
    var downloadTimingOffsets = UserDefaults.lyricsTimingOffsets
    downloadTimingOffsets.recordIsrc(dto.resolvedIsrc, forTrackId: trackId)
    UserDefaults.lyricsTimingOffsets = downloadTimingOffsets

    guard stillWanted() else { throw URLError(.cancelled) }
    // The fetch's word timing rides the DTO into the saved response
    // as syllables, the same pairing the playback fetch makes.
    let servedDto = karaoke.map { dto.attachingSyllables(from: $0) } ?? dto
    let (lyrics, savedKaraoke, romanized) = offlineEntry(servedDto, used: used, source: source, options: options, karaoke: karaoke)
    let data = try lyrics.serializedData()
    guard try store.save(trackId: trackId, source: source.rawValue, options: options, data: data, karaoke: savedKaraoke,
                         romanized: romanized, fallbackReason: fallbackReason, revision: revision) else { throw URLError(.cancelled) }
    let outcomes = LyricsNotFoundStore.shared
    outcomes.succeeded(trackId, source: source.rawValue)
    // A Genius fallback stands in until the selected provider is asked again tomorrow.
    if fallbackReason != "none" { outcomes.retryLater(trackId, source: source.rawValue) }
    writeDebugLog("[Lyrics] download \(trackId): \(used.description), \(dto.lines.count) lines saved\(savedKaraoke == nil ? "" : " with the custom view's lyrics")")
    // What Spotify's offline plugin gets, as the saved file shows
    // it — with the user's timing correction applied to this
    // serve (the file itself stays unshifted).
    let display = savedDisplayLyrics(lyrics) ?? lyrics
    return lyricsWithUserTimingOffset(display, trackId: trackId)
}

/// Saved lyrics for a lyrics request that failed in transport (offline).
/// The offline feature's switch gates this stand-in as it gates the
/// rest of the feature: with it off, a failed request stays failed.
func savedLyrics(forFailed url: URL, error: Error?) -> Data? {
    guard UserDefaults.offlineLyricsEnabled,
          let error, (error as? URLError)?.code != .cancelled, url.isLyrics,
          let trackId = extractTrackId(from: url.path),
          let saved = cachedOfflineEntry(trackId: trackId, offline: true) else { return nil }
    if !url.path.contains("/download/") {
        KaraokePlaybackTracker.shared.updateTrackIdFromLyricsFetch(trackId)
        applySavedLyricsState(saved.entry, trackId: trackId)
    }
    return try? saved.lyrics.serializedData()
}

/// Lyrics hook entry point. Spotify's offline-lyrics plugin asks for
/// /color-lyrics/v2/download/track/<id> for downloaded tracks that are usually
/// not playing; those are served from the download path so playback state is
/// untouched. Every other request goes to upstream's getLyricsDataForCurrentTrack.
/// Both of Spotify's delegates, and the response and completion callbacks, ask
/// for the same task: one provider answer per task is shared between them.
func eeveeLyricsData(_ path: String, originalLyrics: Lyrics? = nil, task: URLSessionTask) throws -> Data {
    try eeveeLyricsData(path, originalLyrics: originalLyrics,
                        spotifyHasOwnLyrics: originalLyrics.map { !$0.data.lines.isEmpty } ?? false,
                        task: task)
}

/// eeveeLyricsData with the "Spotify has lyrics of its own for this
/// track" fact stated explicitly: the genuine response arrived AND
/// carries lines. The entry point above derives it from the parsed
/// genuine response; the v3 entry point (eeveeLyricsWrapperData)
/// reads it from the genuine wrapper body instead, because that body
/// does not parse as V1 Lyrics. In the chain below the fact gates
/// the legacy (cascade-off) chain's other-provider saved fallback:
/// with Spotify's own lyrics, those stay as before. The cascade
/// serve does not use the fact — Spotify's own lyrics are one of
/// its entries, consulted in the user's order like any other.
func eeveeLyricsData(_ path: String, originalLyrics: Lyrics?, spotifyHasOwnLyrics: Bool, task: URLSessionTask) throws -> Data {
    guard path.contains("/download/track/") else {
        // The sharing the comment above promises, applied to playback too
        // (the download branch below already wraps itself): the first of
        // the response/completion callbacks to ask runs the provider
        // chain, and the other reuses its result instead of running the
        // whole chain a second time for the same task.
        return try LyricsTaskState.forTask(task).result {
            try eeveeLyricsDataUnshared(path, originalLyrics: originalLyrics, spotifyHasOwnLyrics: spotifyHasOwnLyrics, task: task)
        }
    }
    return try eeveeLyricsDataUnshared(path, originalLyrics: originalLyrics, spotifyHasOwnLyrics: spotifyHasOwnLyrics, task: task)
}

/// eeveeLyricsData without the per-task sharing. Callers go through the
/// entry points above; the download branch wraps its own work in
/// LyricsTaskState, the playback branch is wrapped by the entry point.
private func eeveeLyricsDataUnshared(_ path: String, originalLyrics: Lyrics?, spotifyHasOwnLyrics: Bool, task: URLSessionTask) throws -> Data {
    guard path.contains("/download/track/") else {
        guard let trackId = extractTrackId(from: path) else {
            return try getLyricsDataForCurrentTrack(path, originalLyrics: originalLyrics)
        }
        // The session memo (LyricsServeMemo): a serve of this
        // track under the current settings already ran — or a
        // fetch for it finished late and handed its payload over —
        // so replay the recorded payload instead of running the
        // chain again. Without it, every new request re-ran the
        // whole chain: for a streaming track the provider was
        // asked online every time, and for an official-base
        // cascade serve every donor was re-fetched on every open,
        // because a donor's online answer is never saved and an
        // official base's completion is never filed. The memo is
        // also what the late-result handoff writes to, so a slow
        // fetch's answer lands here even when it missed its own
        // request. A memo hit replays bytes only — the serve's
        // side effects (header state, the button's karaoke) are
        // the recorded serve's own, exactly as a consumed
        // prefetch's are.
        let fingerprint = lyricsServeFingerprint(forTrackId: trackId)
        let memoKey = lyricsServeKey(route: "v1", trackId: trackId)
        if let memoized = LyricsServeMemo.shared.data(forKey: memoKey, fingerprint: fingerprint) {
            writeDebugLog("[Lyrics] \(trackId): serve memo hit — the chain did not re-run")
            return memoized
        }
        let data = try servePlaybackLyricsData(
            path, originalLyrics: originalLyrics,
            spotifyHasOwnLyrics: spotifyHasOwnLyrics, trackId: trackId
        )
        LyricsServeMemo.shared.store(data, forKey: memoKey, fingerprint: fingerprint)
        return data
    }

    guard UserDefaults.lyricsSource.isReplacingLyrics, UserDefaults.offlineLyricsEnabled else {
        throw LyricsError.invalidSource
    }
    guard let trackId = extractTrackId(from: path) else { throw LyricsError.noCurrentTrack }
    return try LyricsTaskState.forTask(task).result {
        do { return try pluginDownloadLyrics(trackId: trackId).serializedData() }
        catch {
            // Without lyrics from Spotify or the provider, an empty row keeps the
            // audio download from waiting for lyrics. Not a provider "not found" entry.
            if originalLyrics == nil, (error as? URLError)?.code != .cancelled {
                NativeOfflineLyrics.shared.markNoLyrics(trackId: trackId,
                    reason: "Spotify has no lyrics, external lyrics unavailable: \(error)")
            }
            throw error
        }
    }
}

/// The playback serve itself — the cascade under the user's
/// stored arrangement, or the pre-cascade chain below it —
/// without the per-task sharing and the session memo the
/// entry points wrap around it.
private func servePlaybackLyricsData(_ path: String, originalLyrics: Lyrics?, spotifyHasOwnLyrics: Bool, trackId: String) throws -> Data {
    // The cascade (LyricsCascadeSettings) serves when the
    // user has stored an arrangement of their own: the
    // enabled sources — Spotify's own lyrics among them, in
    // the place the user put them — are consulted in the
    // stored order, the first answer with lines becomes the
    // base, and the entries below it fill what it lacks.
    // There is no default order: until an arrangement is
    // stored, and whenever the cascade is switched off, the
    // chain below is the pre-cascade one, unchanged: the
    // selected provider's answer replaces Spotify's, and
    // Spotify's own response only stands when the chain
    // throws (the hooks then deliver the genuine buffer).
    //
    // The cascade is a way of replacing lyrics, so the source
    // setting gates it like it gates every other replacement:
    // with the source set to Spotify itself ("not replaced"),
    // the user's explicit choice is that nothing replaces
    // Spotify's lyrics — the chain below runs instead, whose
    // saved-answer lookups decline for a non-replacing source
    // and whose fetch throws invalidSource, so Spotify's own
    // response stands, uncolored and unfilled. (The cascade
    // used to run here regardless, serving provider lyrics —
    // and recoloring Spotify's — under a setting that says
    // the opposite, with the settings section hidden in that
    // state so the user could not even see why.)
    if UserDefaults.hasStoredLyricsCascadeSettings,
       UserDefaults.lyricsCascadeSettings.enabled,
       UserDefaults.lyricsSource.isReplacingLyrics {
        return try cascadeServedLyricsData(path, genuine: originalLyrics, trackId: trackId)
    }
    // 1. The selected provider's saved lyrics, without asking it again.
    if let saved = savedSelectedProviderLyrics(trackId: trackId, originalLyrics: originalLyrics) { return saved }
    // 2. The provider online, as upstream does. An error recorded by an earlier request
    // for this song (another provider, or a fetch that stopped before asking) is not this one's.
    SelectedProviderFailure.shared.take(trackId: trackId)
    do {
        return try getLyricsDataForCurrentTrack(path, originalLyrics: originalLyrics)
    }
    catch {
        // 3. Spotify has no lyrics of its own (its card may be one Eevee added for saved
        // lyrics) and the provider has none online: lyrics saved with an earlier provider,
        // as offline. With Spotify's own lyrics, those stay as before. This is the
        // offline feature's data, so its switch gates the fallback as well.
        guard !spotifyHasOwnLyrics, UserDefaults.offlineLyricsEnabled, (error as? URLError)?.code != .cancelled,
              let entry = savedOfflineLyricsEntry(trackId: trackId, allowOtherProvider: true),
              var lyrics = savedDisplayLyrics(entry) else { throw error }
        applyLyricsColors(&lyrics, originalLyrics: nil)
        // Upstream's header names the selected provider's error; after a Genius fallback
        // `error` is Genius's, so take the one upstream's fetch recorded for this song.
        applySavedLyricsState(entry, trackId: trackId, failure: SelectedProviderFailure.shared.take(trackId: trackId) ?? error)
        writeDebugLog("[Lyrics] \(trackId): provider has no lyrics online (\(error)); saved lyrics are shown")
        return try lyrics.serializedData()
    }
}

/// What one cascade completion walk did, for the serve's log
/// line and the composite save's provenance: the entries
/// actually consulted as donors, the elements their fills
/// landed, and the donors whose fills landed (a consulted
/// donor that filled nothing contributed nothing to record).
struct CascadeWalkRecord {
    var consultedDonors: [String] = []
    var filledElements: [String] = []
    var contributingDonors: [LyricsCascadeSource] = []
}

/// The cascade's one completion walk, shared by both serve
/// routes (the v2 serve below and the v3 route's genuine base,
/// in LyricsV3Wrapper): the entries below the base, in order,
/// each consulted the same way — a provider's stored answer,
/// then its online one — applying each answer's fill
/// (applyLyricsCompletion) until nothing the donors could fill
/// is missing. The base is re-tested after every fill: a timing
/// fill that promotes the base to line-synced makes its
/// syllable lack visible to the walk as well (the per-donor
/// fill already attempted it on the lines the fill timed).
///
/// The walk's lack test is the completion's own, over the base
/// as it currently stands (LyricsCompletion.missingElements
/// over lyricsCompletionBaseView), with the line-timing lack
/// also kept in its response-level form — an unsynced response
/// times no line. Over every state a base can be in the two
/// forms agree: a response's lines carry starts exactly when
/// its syncType says so, so "some line lacks a start" and
/// "unsynced" test the same bases, a timed line lacking
/// syllables is the syllable lack in both forms, and the
/// translation lack is the same alternative test. The
/// response-level form additionally covers a base with no
/// lines at all, whose lack no donor can cure but which the
/// walk has always still attempted.
///
/// How an entry yields its answer is the caller's: the
/// closures supply a provider's stored and online answers and
/// Spotify's own lyrics (consulted only when the genuine
/// response arrived with lines, which the closure decides),
/// so each route keeps the fetch forms — and side effects —
/// it has always used.
func cascadeComplete(
    _ base: inout Lyrics,
    entries: [LyricsCascadeSource],
    selectedLanguage: String?,
    savedAnswer: (LyricsSource) -> Lyrics?,
    onlineAnswer: (LyricsSource) -> Lyrics?,
    officialAnswer: () -> Lyrics?
) -> CascadeWalkRecord {
    let karaokeEnabled = UserDefaults.karaokeOptions.enabled

    func isMissing() -> Bool {
        base.data.syncType == .unsynced
            || !LyricsCompletion.missingElements(
                in: lyricsCompletionBaseView(base),
                selectedLanguage: selectedLanguage,
                karaokeEnabled: karaokeEnabled
            ).isEmpty
    }

    var record = CascadeWalkRecord()

    /// One consultation: a donor that answered is recorded as
    /// consulted, and what its fill landed is recorded against
    /// its entry.
    func consult(
        _ donor: Lyrics?, label: String, from entry: LyricsCascadeSource
    ) {
        guard let donor else { return }
        record.consultedDonors.append(label)
        let filled = applyLyricsCompletion(
            &base, donor: donor, translationLanguage: selectedLanguage
        )
        if !filled.isEmpty, !record.contributingDonors.contains(entry) {
            record.contributingDonors.append(entry)
        }
        for element in filled where !record.filledElements.contains(element) {
            record.filledElements.append(element)
        }
    }

    guard isMissing() else { return record }

    for entry in entries {
        if !isMissing() { break }
        switch entry {
        case .official:
            consult(officialAnswer(), label: "official(genuine)", from: entry)
        default:
            guard let provider = entry.provider else { continue }
            consult(
                savedAnswer(provider),
                label: "\(entry.rawValue)(saved)", from: entry
            )
            if isMissing() {
                consult(
                    onlineAnswer(provider),
                    label: "\(entry.rawValue)(online)", from: entry
                )
            }
        }
    }

    return record
}

/// One provider's stored answer for a cascade walk, in display
/// form: the stored-answer lookup (cascadeSavedEntry) read as
/// the lyrics it shows. The walk's saved-answer closure on both
/// serve routes is this, per provider.
func cascadeStoredAnswer(trackId: String, provider: LyricsSource) -> Lyrics? {
    cascadeSavedEntry(trackId: trackId, source: provider)
        .flatMap { savedDisplayLyrics($0) }
}

/// One provider's stored answer for the cascade: the entry saved
/// under exactly that provider, gated by the offline feature's
/// switch like every other use of a saved answer.
/// (savedOfflineLyricsEntry is the selected provider's form of
/// this lookup, with the cross-provider fallback the legacy
/// chain's last step adds.) Shared with the v3 route, whose
/// completion walk reads stored answers through it too.
func cascadeSavedEntry(trackId: String, source: LyricsSource) -> OfflineLyricsStore.Entry? {
    guard UserDefaults.offlineLyricsEnabled else { return nil }
    let store = OfflineLyricsStore.shared
    let options = UserDefaults.lyricsOptions
    // A composite built on this provider's answer — the answer
    // with its cascade fills already in — stands before the raw
    // answer: it is strictly the same body, completed. Its
    // provenance is checked, so a composite is only ever taken
    // for the base it declares.
    if let composite = store.entry(
        trackId: trackId, source: OfflineLyricsStore.compositeSourceKey, options: options
    ), composite.composite?.baseSource == source.rawValue {
        return composite
    }
    return store.entry(
        trackId: trackId, source: source.rawValue, options: options
    )
}

/// The cascade's serve for one playback request, under the user's
/// configuration (LyricsCascadeSettings; design.md §11). The
/// enabled sources are consulted in the user's order — Spotify's
/// own lyrics are one entry in that order, not a fixed layer —
/// and the first entry that yields an answer with lines becomes
/// the base. What the base lacks (line timing, syllable timing,
/// the translation in the selected language — the completion's
/// elements) is then filled from the entries below it, in order,
/// and consultation stops as soon as nothing is missing: a base
/// that already carries all of them costs no provider traffic
/// at all. An entry that errors or proves nothing is
/// skipped, so the worst case is the best base exactly as its
/// source produced it. What fills is only what the response can
/// carry — applyLyricsCompletion's guarded transplants — and a
/// lack no donor proves out simply stays missing.
///
/// How an entry yields its answer:
/// - Spotify's own lyrics: the genuine response, when it arrived
///   with lines.
/// - A provider: its stored answer first (the offline feature's
///   data, under its switch), then online. The selected provider's
///   online answer is the full selected fetch through
///   getLyricsDataForCurrentTrack (its Genius fallback included —
///   that fallback is part of how the selected provider's pipeline
///   produces an answer, and the answer's credit names Genius when
///   it served). Any other provider's online answer is a donor
///   fetch (loadCascadeDonorLyricsForTrackId): the same fetch with
///   none of the selected fetch's side effects.
///
/// The finished base gets the colors and header state its origin
/// gets everywhere else: Spotify's own base is colored like every
/// genuine-base serve before it; the selected provider's saved
/// base performs the standalone saved serve's side effects (the
/// header learns the saved state, the button gets the entry's
/// karaoke); a saved base from another provider names the selected
/// provider's error in the header, as the legacy chain's last
/// resort did; an online base from another provider records the
/// plain success, since a donor fetch sets no state of its own.
private func cascadeServedLyricsData(_ path: String, genuine: Lyrics?, trackId: String) throws -> Data {
    let settings = UserDefaults.lyricsCascadeSettings
    let selectedSource = UserDefaults.lyricsSource
    let selectedLanguage = UserDefaults.standard.string(
        forKey: LyricsDto.selectedTranslationLanguageKey
    )

    // An error recorded by an earlier request for this song is not
    // this one's (the legacy chain's step-2 preamble, kept): the
    // stale record goes now, and this serve's own fetches record
    // fresh ones.
    SelectedProviderFailure.shared.take(trackId: trackId)
    var selectedError: Error?

    // A provider's stored answer, mined silently: no header
    // state, no karaoke changes — the way saved answers have
    // always been mined as donors.
    func savedAnswer(_ provider: LyricsSource) -> Lyrics? {
        cascadeStoredAnswer(trackId: trackId, provider: provider)
    }

    // A provider's online answer, or nil when it yields nothing.
    func onlineAnswer(_ provider: LyricsSource) -> Lyrics? {
        if provider == selectedSource {
            do {
                let data = try getLyricsDataForCurrentTrack(path, originalLyrics: genuine)
                return try? Lyrics(serializedBytes: data)
            } catch {
                selectedError = error
                return nil
            }
        }
        return try? loadCascadeDonorLyricsForTrackId(trackId, source: provider)
    }

    // The base walk: the first entry, in the user's order, that
    // yields an answer with lines.
    enum BaseOrigin {
        case official, selectedSaved, selectedOnline, otherSaved, otherOnline
    }
    var base: Lyrics?
    var baseEntry: LyricsCascadeSource?
    var baseOrigin: BaseOrigin?
    var baseSavedEntry: OfflineLyricsStore.Entry?

    for entry in settings.activeOrder {
        switch entry {
        case .official:
            if let genuine, !genuine.data.lines.isEmpty {
                base = genuine
                baseEntry = entry
                baseOrigin = .official
            }
        default:
            guard let provider = entry.provider else { continue }
            if let savedEntry = cascadeSavedEntry(trackId: trackId, source: provider),
               let saved = savedDisplayLyrics(savedEntry) {
                base = saved
                baseEntry = entry
                baseOrigin = provider == selectedSource ? .selectedSaved : .otherSaved
                baseSavedEntry = savedEntry
            } else if let online = onlineAnswer(provider) {
                base = online
                baseEntry = entry
                baseOrigin = provider == selectedSource ? .selectedOnline : .otherOnline
            }
        }
        if base != nil { break }
    }

    guard var base, let baseEntry, let baseOrigin else {
        writeDebugLog("[Lyrics][Cascade] v2 \(trackId): base=none, filled=[]")
        throw selectedError ?? LyricsError.noSuchSong
    }

    // The completion walk over the entries below the base (the
    // one walk, cascadeComplete): each entry consulted the same
    // way — a provider's stored answer, then its online one;
    // Spotify's own entry donates the genuine response itself —
    // until nothing the donors could fill is missing. The
    // record is the serve's own (its log line below, and the
    // composite save's provenance).
    let walk = cascadeComplete(
        &base,
        entries: settings.donors(below: baseEntry),
        selectedLanguage: selectedLanguage,
        savedAnswer: savedAnswer,
        onlineAnswer: onlineAnswer,
        officialAnswer: { genuine.flatMap { $0.data.lines.isEmpty ? nil : $0 } }
    )
    let consultedDonors = walk.consultedDonors
    let filledElements = walk.filledElements
    let contributingDonors = walk.contributingDonors

    // The completed answer is saved back as a composite, so a
    // later offline serve of this track shows what the online
    // serve showed — the fills included — instead of falling
    // back to the base's raw saved answer. The composite is
    // filed under its own store key with its provenance recorded
    // on the entry (OfflineLyricsStore.Entry.Composite): the
    // base provider's credit stays in the data, because the body
    // is the base's, and the entry declares which donors filled
    // what — a composite is never passed off as one provider's
    // own answer. Provider bases only: Spotify's own answer is
    // not Eevee's to file (the store's lookups key saved answers
    // by provider), and a selected-online base whose serve
    // already carries a baked timing correction is skipped while
    // that correction is non-zero — stored answers are unshifted,
    // and a shifted copy must not become the file. The save uses
    // the base BEFORE this serve's own timing shift below.
    if !filledElements.isEmpty, let baseProvider = baseEntry.provider {
        let offsets = UserDefaults.lyricsTimingOffsets
        let baseCarriesBakedShift = baseOrigin == .selectedOnline
            && offsets.effectiveMs(
                forTrackId: trackId, isrc: offsets.isrc(forTrackId: trackId)
            ) != 0
        if !baseCarriesBakedShift, let data = try? base.serializedData() {
            // A base that was itself a composite keeps its
            // recorded provenance: the new entry's record is the
            // union, so no donor's contribution is ever dropped
            // from the account of what the data contains.
            let priorProvenance = baseSavedEntry?.composite
            let allDonors = (priorProvenance?.donorSources ?? [])
                + contributingDonors.map(\.rawValue).filter {
                    !(priorProvenance?.donorSources ?? []).contains($0)
                }
            let allFilled = (priorProvenance?.filledElements ?? [])
                + filledElements.filter {
                    !(priorProvenance?.filledElements ?? []).contains($0)
                }
            let provenance = OfflineLyricsStore.Entry.Composite(
                baseSource: baseProvider.rawValue,
                donorSources: allDonors,
                filledElements: allFilled
            )
            if (try? OfflineLyricsStore.shared.save(
                trackId: trackId,
                source: OfflineLyricsStore.compositeSourceKey,
                options: UserDefaults.lyricsOptions,
                data: data,
                karaoke: baseSavedEntry?.karaoke,
                romanized: baseSavedEntry?.romanized ?? false,
                fallbackReason: baseSavedEntry?.fallbackReason ?? "none",
                composite: provenance
            )) == true {
                writeDebugLog(
                    "[Lyrics][Cascade] v2 \(trackId): composite saved "
                        + "(base=\(baseEntry.rawValue), "
                        + "donors=[\(allDonors.joined(separator: ", "))], "
                        + "filled=[\(allFilled.joined(separator: ", "))])"
                )
            }
        }
    }

    // A provider base that did not pass through the selected
    // fetch (a stored answer, a donor fetch's answer) carries no
    // timing correction yet; the user's correction applies to
    // this serve now — after the composite save, which files the
    // answer as its sources produced it. The selected provider's
    // online base already carries the correction from its fetch,
    // and Spotify's own lyrics are never shifted.
    if baseOrigin == .selectedSaved || baseOrigin == .otherSaved || baseOrigin == .otherOnline {
        base = lyricsWithUserTimingOffset(base, trackId: trackId)
    }

    switch baseOrigin {
    case .official:
        applyLyricsColors(&base, originalLyrics: genuine)
    case .selectedSaved:
        if let baseSavedEntry {
            let buttonLyrics = baseSavedEntry.karaoke.flatMap {
                try? JSONDecoder().decode(KaraokeLyricsDto.self, from: $0)
            }
            KaraokePlaybackTracker.shared.updateTrackIdFromLyricsFetch(trackId)
            applySavedLyricsState(baseSavedEntry, trackId: trackId)
            if let buttonLyrics {
                KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: buttonLyrics)
            } else {
                KaraokeLyricsStore.shared.remove(trackId: trackId)
            }
            writeDebugLog("[Lyrics] \(trackId): saved \(selectedSource.description) lyrics, no request")
        }
        applyLyricsColors(&base, originalLyrics: genuine)
    case .selectedOnline:
        // Colored by getLyricsDataForCurrentTrack; the header
        // state and the button's karaoke were set by the fetch.
        break
    case .otherSaved:
        if let baseSavedEntry {
            applySavedLyricsState(
                baseSavedEntry, trackId: trackId,
                failure: SelectedProviderFailure.shared.take(trackId: trackId) ?? selectedError
            )
        }
        applyLyricsColors(&base, originalLyrics: genuine)
    case .otherOnline:
        var state = LyricsLoadingState()
        state.isEmpty = base.data.lines.isEmpty
        state.loadedSuccessfully = true
        beginLyricsState(forTrackId: trackId) { $0 = state }
        applyLyricsColors(&base, originalLyrics: genuine)
    }

    let baseLabel: String
    switch baseOrigin {
    case .official: baseLabel = "official(genuine)"
    case .selectedSaved: baseLabel = "\(baseEntry.rawValue)(selected saved)"
    case .selectedOnline: baseLabel = "\(baseEntry.rawValue)(selected online)"
    case .otherSaved: baseLabel = "\(baseEntry.rawValue)(saved)"
    case .otherOnline: baseLabel = "\(baseEntry.rawValue)(online)"
    }
    writeDebugLog(
        "[Lyrics][Cascade] v2 \(trackId): base=\(baseLabel), "
            + "donors=[\(consultedDonors.joined(separator: ", "))], "
            + "filled=[\(filledElements.joined(separator: ", "))]"
    )

    return try base.serializedData()
}

/// Completion of a successful Spotify `/download/track/` request. The provider
/// fetch for such a (usually not playing) track can take seconds, so it never
/// runs while Spotify's delegate queue waits: every other Spotify response on
/// that queue would stall behind it. `deliver` gets the provider's payload, or
/// Spotify's own body if there is none. Returns false for every other request,
/// which keeps upstream's path unchanged.
func answerLyricsDownloadAsync(_ url: URL, buffer: Data, task: URLSessionTask,
                               deliver: @escaping (Data) -> Void) -> Bool {
    guard url.path.contains("/download/track/") else { return false }
    DispatchQueue.global(qos: .utility).async {
        let originalLyrics = try? Lyrics(serializedBytes: buffer)
        deliver((try? eeveeLyricsData(url.path, originalLyrics: originalLyrics, task: task)) ?? buffer)
    }
    return true
}

private func pluginDownloadLyrics(trackId: String) throws -> Lyrics {
    if let saved = cachedOfflineLyrics(trackId: trackId) { return saved }
    let execution = EeveeOfflineLyricsDownloader.shared.foreground
    if !execution.isActive || execution.networkUnavailable,
       let cached = cachedOfflineLyrics(trackId: trackId, offline: true) { return cached }
    let semaphore = DispatchSemaphore(value: 0)
    var result: Result<Lyrics, Error>?
    EeveeOfflineLyricsDownloader.shared.lyricsForNativeDownload(trackId: trackId) { response in
        result = response
        semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + 12) == .success, let result else {
        writeDebugLog("[Lyrics] plugin download \(trackId): provider took longer than 12 s")
        throw OfflineLyricsFetchError.timedOut
    }
    var lyrics: Lyrics
    do { lyrics = try result.get() }
    catch let transport as URLError where transport.code == .notConnectedToInternet {
        guard let cached = cachedOfflineLyrics(trackId: trackId, offline: true) else { throw transport }
        lyrics = cached
    }
    lyrics.colors = offlineLyricsColors()
    return lyrics
}
