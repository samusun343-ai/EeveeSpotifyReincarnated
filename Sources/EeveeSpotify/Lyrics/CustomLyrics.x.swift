import Orion
import SwiftUI
import MediaPlayer

struct BaseLyricsGroup: HookGroup { }

struct LegacyLyricsGroup: HookGroup { }
struct ModernLyricsGroup: HookGroup { }
struct V91LyricsGroup: HookGroup { }            // 9.1.x-safe subset
struct LyricsErrorHandlingGroup: HookGroup { }  // not activated on 9.1.x
struct LyricsAvailabilityGroup: HookGroup { }   // 9.1.x+: has_lyrics forcing only (CustomLyrics+AllTracksLyrics)

var lyricsState = LyricsLoadingState()

// lyricsState is mutated by whichever fetch is running (a prefetch and a
// real fetch can overlap during rapid skipping) and read by the attributes
// UI. All access goes through this lock so the struct is never observed
// half-updated. Concurrent fetches can still replace each other's state,
// but always as a whole — last writer wins.
private let lyricsStateLock = NSLock()

func updateLyricsState(_ update: (inout LyricsLoadingState) -> Void) {
    lyricsStateLock.lock()
    update(&lyricsState)
    lyricsStateLock.unlock()
}

func currentLyricsState() -> LyricsLoadingState {
    lyricsStateLock.lock()
    defer { lyricsStateLock.unlock() }
    return lyricsState
}


private let geniusLyricsRepository = GeniusLyricsRepository()
private let petitLyricsRepository = PetitLyricsRepository()

// Overload for 9.1.6 where we only have track ID from URL
private func loadCustomLyricsForTrackId(_ trackId: String) throws -> Lyrics {
    try loadCustomLyricsForTrackId(trackId, source: UserDefaults.lyricsSource, isCascadeDonor: false)
}

/// A cascade donor's online answer: one provider's lyrics for a
/// track, fetched exactly as the selected provider's fetch fetches
/// them (same metadata resolution, same repository), but with none
/// of the selected fetch's side effects — no lyrics-header state,
/// no karaoke publication, no playback save, no timing correction,
/// no Genius fallback (Genius is a cascade entry of its own). The
/// answer is mined for what a base lacks, never served as-is.
func loadCascadeDonorLyricsForTrackId(_ trackId: String, source donorSource: LyricsSource) throws -> Lyrics {
    try loadCustomLyricsForTrackId(trackId, source: donorSource, isCascadeDonor: true)
}

private func loadCustomLyricsForTrackId(_ trackId: String, source requestedSource: LyricsSource, isCascadeDonor: Bool) throws -> Lyrics {

    var source = requestedSource

    var currentTitle: String? = nil
    var currentArtist: String? = nil
    var currentIsrc: String? = nil
    var currentDurationSeconds: Int? = nil
    var hasMetadata = false
    // Which resolution step produced the metadata, and what the player
    // observer last reported as the playing track. Both are recorded in the
    // success log: a title/artist pair is only as trustworthy as the step
    // that supplied it, and the misattribution fixed below was only visible
    // in hindsight because neither was logged.
    var metadataStep = "none"
    let reportedTrackId = KaraokePlaybackTracker.shared.playerReportedTrackId()

    let needsMetadata = source == .genius || source == .lrclib || source == .petit || source == .lrcRed || source == .liriQo

    // 1. Use cached metadata if it's for the same track
    if let captured = capturedTrackMetadata(for: trackId) {
        currentTitle = captured.title
        currentArtist = captured.artist
        currentIsrc = captured.isrc
        hasMetadata = true
        metadataStep = "captured"
    }

    // 2. Try statefulPlayer (most reliable on modern Spotify)
    if !hasMetadata {
        if let player = statefulPlayer,
           let track = player.currentTrack() {
            let currentId = track.URI().spt_trackIdentifier()

            if currentId == trackId {
                currentTitle = track.trackTitle()
                currentArtist = track.artistName()
                hasMetadata = true
                metadataStep = "statefulPlayer"
                storeCapturedTrackMetadata(trackId: trackId, title: currentTitle, artist: currentArtist)
            }
        }
    }

    // 3. MPNowPlayingInfoCenter — must be read on the main thread.
    // It always describes the playing track, so it must not be used for another track
    // (Spotify also loads lyrics for tracks that aren't playing yet).
    // Adoption therefore requires a *positive* ID match: the player observer
    // must have reported this request's track as the playing one. Treating a
    // missing report (nil) as a match filed the playing track's lyrics under
    // whatever other track ID was being requested (and poisoned the
    // captured metadata with that pairing), so nil is now a non-match and
    // resolution falls through to the ID-keyed Web API step instead.
    let nowPlayingIsThisTrack = reportedTrackId == trackId
    if !hasMetadata && nowPlayingIsThisTrack {
        var npTitle: String? = nil
        var npArtist: String? = nil
        if Thread.isMainThread {
            npTitle = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
            npArtist = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String
        } else {
            DispatchQueue.main.sync {
                npTitle = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                npArtist = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String
            }
        }
        if let title = npTitle, let artist = npArtist, !title.isEmpty, !artist.isEmpty {
            currentTitle = title
            currentArtist = artist
            hasMetadata = true
            metadataStep = "nowPlaying"
            // Only reached on a confirmed ID match (see the guard above), so
            // this pairing is safe to promote into the capture.
            storeCapturedTrackMetadata(trackId: trackId, title: title, artist: artist)
        }
    }

    // 4. Spotify Web API fallback using captured Bearer token. This is
    // also the only step that can supply the track's ISRC (the response
    // carries `external_ids.isrc`): the request is keyed by this exact
    // track ID, so the ISRC is certainly this track's own — the trust
    // the track → ISRC alias recording requires.
    if !hasMetadata, let token = spotifyAccessToken {
        if let info = fetchTrackDetails(trackId: trackId, token: token) {
            currentTitle = info.title
            currentArtist = info.artist
            currentIsrc = info.isrc
            currentDurationSeconds = info.durationSeconds
            hasMetadata = true
            metadataStep = "webAPI"
            storeCapturedTrackMetadata(trackId: trackId, title: currentTitle, artist: currentArtist, isrc: currentIsrc)
        }
    }

    if needsMetadata && !hasMetadata {
        writeDebugLog("[Lyrics] \(trackId): no title/artist for \(source.description), cannot search (reportedId=\(reportedTrackId ?? "nil"))")
        throw LyricsError.noSuchSong
    }

    let searchQuery = LyricsSearchQuery(
        title: currentTitle ?? "",
        primaryArtist: currentArtist ?? "",
        spotifyTrackId: trackId,
        isrc: currentIsrc,
        durationSeconds: currentDurationSeconds
    )
    
    let options = UserDefaults.lyricsOptions

    var repository: LyricsRepository

    switch source {
    case .genius:
        repository = geniusLyricsRepository
    case .lrclib:
        repository = LrclibLyricsRepository.shared
    case .lrcRed:
        repository = LrcRedLyricsRepository.shared
    case .liriQo:
        repository = LiriQoLyricsRepository.shared
    case .petit:
        repository = petitLyricsRepository
    case .spicylyrics:
        repository = SpicyLyricsRepository.shared
    case .notReplaced:
        throw LyricsError.invalidSource
    }
    
    var lyricsDto: LyricsDto
    // Karaoke data the repository itself published while fetching (word-synced
    // sources), captured so its word timing can ride the DTO as syllables.
    var repositoryKaraoke: KaraokeLyricsDto?

    if !isCascadeDonor {
        updateLyricsState { $0 = LyricsLoadingState() }
    }

    // Upstream #277's fetch guard, combined with the explicit
    // removals below: the previous entry stays while the fetch
    // runs, and settle drops it at the end if this fetch (fresh
    // fetch or fallback) never set a new one.
    let karaokeMark = KaraokeLyricsStore.shared.mark()
    // A donor fetch's repositories publish their own karaoke into
    // the shared store while fetching, like any fetch. The custom
    // view follows the selected provider, never a donor, so what a
    // donor fetch set is restored away at the end: the entry that
    // predates the fetch (the selected fetch's, if any) goes back,
    // and an entry this fetch created goes.
    //
    // The restore is scoped to this fetch's own publications by
    // a writer token (KaraokeLyricsStore.pushWriter): a bare
    // serial check cannot tell writers apart, so a selected fetch
    // for the same track publishing while this donor runs used to
    // satisfy the check too — and the restore then overwrote the
    // selected fetch's fresh entry with the stale prior one (or
    // removed it). With the token, the restore touches the store
    // only when the last set since the mark is this fetch's own.
    let priorKaraoke = isCascadeDonor
        ? KaraokeLyricsStore.shared.lyrics(forTrackId: searchQuery.spotifyTrackId)
        : nil
    let karaokeWriter = isCascadeDonor ? "donor-\(UUID().uuidString)" : nil
    if let karaokeWriter {
        KaraokeLyricsStore.shared.pushWriter(karaokeWriter)
    }
    defer {
        if isCascadeDonor {
            if let karaokeWriter,
               KaraokeLyricsStore.shared.wasSet(
                   trackId: searchQuery.spotifyTrackId, since: karaokeMark,
                   byWriter: karaokeWriter
               ) {
                if let priorKaraoke {
                    KaraokeLyricsStore.shared.set(
                        trackId: searchQuery.spotifyTrackId, lyrics: priorKaraoke
                    )
                } else {
                    KaraokeLyricsStore.shared.remove(trackId: searchQuery.spotifyTrackId)
                }
            }
        } else {
            KaraokeLyricsStore.shared.settle(trackId: searchQuery.spotifyTrackId, since: karaokeMark)
        }
    }
    defer {
        // Registered after the restore above, so it runs first:
        // the restore's own set is not this fetch's publication.
        if karaokeWriter != nil {
            KaraokeLyricsStore.shared.popWriter()
        }
    }

    // A fresh fetch keeps any existing entry for this track until its
    // outcome is known. Removing it up front made the custom lyrics
    // button vanish for the whole fetch (seconds) and reappear on
    // completion — and flicker when fetches overlapped. The entry is
    // removed on the paths below where this fetch produces nothing,
    // so the button still only shows for lyrics a fetch produced.
    do {
        lyricsDto = try repository.getLyrics(searchQuery, options: options)
    }
    catch let error {
        if !isCascadeDonor {
            if let lyricsError = error as? LyricsError {
                updateLyricsState { $0.fallbackError = lyricsError }
            } else {
                updateLyricsState { $0.fallbackError = .unknownError }
            }
        }

        // Attempt Genius fallback if enabled and the primary source isn't already Genius.
        // Genius requires title + artist to search — only attempt if we have them.
        // A donor fetch never falls back: Genius is a cascade entry
        // of its own and is consulted at its own place in the order.
        let canFallbackToGenius = !isCascadeDonor
            && source != .genius
            && UserDefaults.lyricsOptions.geniusFallback
            && !(currentTitle ?? "").isEmpty
            && !(currentArtist ?? "").isEmpty
        if canFallbackToGenius {
            source = .genius
            do {
                lyricsDto = try geniusLyricsRepository.getLyrics(searchQuery, options: options)
            } catch {
                // Neither source produced lyrics: the entry preserved
                // during the fetch goes now (see the branch's note).
                KaraokeLyricsStore.shared.remove(trackId: searchQuery.spotifyTrackId)
                throw error
            }

            // Pin the producing source onto the DTO itself, so
            // anything that later serves or saves this DTO
            // attributes the lyrics to Genius, their true
            // producer, not to the selected source whose pipeline
            // produced them as a fallback. The live serve is
            // unaffected — `source` is .genius here, which the
            // credit restates.
            if lyricsDto.providerCredit == nil {
                lyricsDto.providerCredit = LyricsSource.genius.description
            }
        } else {
            // This fetch produced nothing: the entry preserved during
            // the fetch goes now (see the branch's note). A donor
            // fetch leaves the store to its restore-on-exit instead.
            if !isCascadeDonor {
                KaraokeLyricsStore.shared.remove(trackId: searchQuery.spotifyTrackId)
            }
            throw error
        }
    }
    if !isCascadeDonor {
        SelectedProviderFailure.shared.record(trackId: searchQuery.spotifyTrackId, error: currentLyricsState().fallbackError)
    }

    if isCascadeDonor {
        // Only karaoke this fetch itself published is this donor's;
        // an entry still in the store from before it belongs to the
        // selected fetch and must not ride this donor's DTO. The
        // writer token makes "itself" exact under the same race as
        // the restore: a concurrent selected fetch's publication
        // is not this fetch's, even when it is the latest set.
        repositoryKaraoke = karaokeWriter.map {
            KaraokeLyricsStore.shared.wasSet(
                trackId: searchQuery.spotifyTrackId, since: karaokeMark, byWriter: $0
            )
        } == true
            ? KaraokeLyricsStore.shared.lyrics(forTrackId: searchQuery.spotifyTrackId)
            : nil
    } else {
        repositoryKaraoke = KaraokeLyricsStore.shared.lyrics(forTrackId: searchQuery.spotifyTrackId)
        if repositoryKaraoke == nil {
            // The fetch published no karaoke of its own, so an entry still
            // in the store is the one preserved from before it. Drop it so
            // publishLineSyncedKaraokeLyrics installs this fetch's karaoke
            // below instead of leaving the previous one in place.
            KaraokeLyricsStore.shared.remove(trackId: searchQuery.spotifyTrackId)
        }
        SelectedProviderFailure.shared.record(trackId: searchQuery.spotifyTrackId, error: currentLyricsState().fallbackError)
    }

    // The fetch's own word timing also rides the DTO as syllables,
    // so the native response can be syllable-synced, not just the
    // custom view. (The line-synced fill below is not word timing
    // and never becomes syllables.)
    if let repositoryKaraoke {
        lyricsDto = lyricsDto.attachingSyllables(from: repositoryKaraoke)
    }
    
    if !isCascadeDonor {
        updateLyricsState {
            $0.wasRomanized = lyricsDto.romanization == .romanized
                || (lyricsDto.romanization == .canBeRomanized && UserDefaults.lyricsOptions.romanization)
        }
    }

    // A donor fetch is logged as one: from the log alone it must
    // be possible to tell a cascade donor consultation from the
    // selected provider's own fetch — the two produce identical
    // lines otherwise, and a serve's fills cannot be traced back
    // to the fetches that fed them.
    writeDebugLog("[Lyrics]\(isCascadeDonor ? "[Donor]" : "") \(trackId): \(source.description), \(lyricsDto.lines.count) lines, synced=\(lyricsDto.timeSynced), metadata=\(metadataStep), reportedId=\(reportedTrackId ?? "nil")")

    if isCascadeDonor {
        // A donor's answer is mined for what a base lacks, never
        // served as it stands: no karaoke publication, no playback
        // save, no timing correction (the base carries its own),
        // and no ISRC alias recording — those are all the selected
        // fetch's provenance.
        return Lyrics.with {
            $0.data = lyricsDto.toSpotifyLyricsData(source: source.description)
        }
    }

    publishLineSyncedKaraokeLyrics(lyricsDto, trackId: searchQuery.spotifyTrackId, source: source, since: karaokeMark)
    savePlaybackLyrics(trackId: searchQuery.spotifyTrackId, dto: lyricsDto, source: source)

    // The user's timing correction applies to the native lyrics view only.
    // The karaoke overlay compensates on the playback-position side (see
    // KaraokeLyricsView), so the DTO handed to it above stays unshifted.
    // The correction is shared across duplicate track IDs of one
    // recording: the ISRC this very fetch resolved and verified is
    // the identity — it is recorded for later fetches just below,
    // and using it here too is what lets a duplicate's first play
    // share the correction instead of only teaching it for the
    // next one. The ISRC on file for this track (recorded by an
    // earlier fetch) and this resolution's own ISRC follow.
    var timingOffsets = UserDefaults.lyricsTimingOffsets
    let timingIdentityIsrc = lyricsDto.resolvedIsrc
        ?? timingOffsets.isrc(forTrackId: searchQuery.spotifyTrackId)
        ?? searchQuery.isrc
    let timingOffsetMs = timingOffsets.effectiveMs(
        forTrackId: searchQuery.spotifyTrackId,
        isrc: timingIdentityIsrc
    )

    // Teach the alias map what this fetch resolved, so later plays of
    // this track — whose metadata resolution usually never reaches the
    // Web API step — and its timing-offset sharing can find the
    // recording identity without re-deriving it.
    timingOffsets.recordIsrc(
        lyricsDto.resolvedIsrc ?? searchQuery.isrc,
        forTrackId: searchQuery.spotifyTrackId
    )
    UserDefaults.lyricsTimingOffsets = timingOffsets

    let lyrics = Lyrics.with {
        $0.data = lyricsDto
            .applyingTimingOffset(timingOffsetMs)
            .toSpotifyLyricsData(source: source.description)
    }

    return lyrics
}

/// Feeds the custom lyrics view for sources that only have line-level timing.
/// Spicy Lyrics publishes its own (word/syllable) data while parsing, so what it
/// set during this fetch is never overwritten.
private func publishLineSyncedKaraokeLyrics(_ dto: LyricsDto, trackId: String, source: LyricsSource, since mark: Int) {
    guard source.supportsCustomLyricsView, !trackId.isEmpty,
          !KaraokeLyricsStore.shared.wasSet(trackId: trackId, since: mark) else { return }
    guard let karaoke = KaraokeLyricsDto.lineSynced(from: dto, providerName: source.description) else { return }
    KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: karaoke)
}

private func loadCustomLyricsForCurrentTrack() throws -> Lyrics {
    
    guard
        let track = statefulPlayer?.currentTrack() ??
                    nowPlayingScrollViewController?.loadedTrack
        else {
            throw LyricsError.noCurrentTrack
        }
    
    let trackTitle = track.trackTitle()
    let artistName = track.artistName()

    let searchQuery = LyricsSearchQuery(
        title: trackTitle,
        primaryArtist: artistName,
        spotifyTrackId: track.trackIdentifier
    )
    
    let options = UserDefaults.lyricsOptions
    var source = UserDefaults.lyricsSource
    
    // switched to swift 5.8 syntax to compile with Theos on Linux.
    var repository: LyricsRepository

    switch source {
    case .genius:
        repository = geniusLyricsRepository
    case .lrclib:
        repository = LrclibLyricsRepository.shared
    case .lrcRed:
        repository = LrcRedLyricsRepository.shared
    case .liriQo:
        repository = LiriQoLyricsRepository.shared
    case .petit:
        repository = petitLyricsRepository
    case .spicylyrics:
        repository = SpicyLyricsRepository.shared
    case .notReplaced:
        throw LyricsError.invalidSource
    }

    let lyricsDto: LyricsDto
    
    lyricsState = LyricsLoadingState()

    // The custom lyrics button shows only lyrics this fetch produced; whatever it had
    // stays until the fetch ends, so asking again for the same song never hides it.
    let karaokeMark = KaraokeLyricsStore.shared.mark()
    defer { KaraokeLyricsStore.shared.settle(trackId: searchQuery.spotifyTrackId, since: karaokeMark) }
    
    do {
        lyricsDto = try repository.getLyrics(searchQuery, options: options)
    }
    catch let error {
        if let error = error as? LyricsError {
            lyricsState.fallbackError = error
        }
        else {
            lyricsState.fallbackError = .unknownError
        }
        
        if source == .genius || !UserDefaults.lyricsOptions.geniusFallback {
            throw error
        }
        
        source = .genius
        repository = GeniusLyricsRepository()
        
        lyricsDto = try repository.getLyrics(searchQuery, options: options)
    }
    
    lyricsState.isEmpty = lyricsDto.lines.isEmpty
    
    lyricsState.wasRomanized = lyricsDto.romanization == .romanized
        || (lyricsDto.romanization == .canBeRomanized && UserDefaults.lyricsOptions.romanization)
    
    lyricsState.loadedSuccessfully = true

    publishLineSyncedKaraokeLyrics(lyricsDto, trackId: searchQuery.spotifyTrackId, source: source, since: karaokeMark)

    let lyrics = Lyrics.with {
        $0.data = lyricsDto.toSpotifyLyricsData(source: source.description)
    }
    
    return lyrics
}

/// Extracts the Spotify track ID from a `/color-lyrics/v2/track/{trackId}` URL path.
/// Returns nil if the path doesn't match the expected format.
func extractTrackId(from path: String) -> String? {
    guard let range = path.range(of: #"/track/([a-zA-Z0-9]+)"#, options: .regularExpression) else {
        return nil
    }
    let trackId = String(path[range].split(separator: "/").last ?? "")
    return trackId.isEmpty ? nil : trackId
}

// MARK: - Lyrics prefetch
// Holds the result of the most recently completed prefetch. It's consumed (and
// cleared) by the next getLyricsDataForCurrentTrack call for the same track. If
// the real request arrives before prefetch finishes, or is for a different
// track, the prefetch result is simply ignored — this is a best-effort handoff,
// not a general cache.
private struct PrefetchedLyrics {
    let trackId: String
    let source: LyricsSource
    let data: Data
}
private var prefetchedResult: PrefetchedLyrics?

// Track ID currently being prefetched, to avoid duplicate background fetches.
private var prefetchingTrackId: String?

/// Coordinates the bounded wait in getLyricsDataForCurrentTrack with the
/// fetch it waits on: if the fetch finishes after the caller has already
/// given up and fallen back to Spotify's own response, the result is handed
/// over via storeLateLyricsResult instead of being dropped.
private final class LyricsFetchHandoff {
    let lock = NSLock()
    var callerGaveUp = false
}

// Guards both prefetch variables: the result is produced on a global queue,
// consumed on Spotify's own request threads, and invalidated from the
// settings UI, so every check-and-set sequence below runs under this lock.
private let prefetchStateLock = NSLock()

/// Drops the prefetched answer waiting for Spotify's lyrics
/// request, if any, along with the in-flight marker. The waiting
/// answer was serialized under whatever settings produced it, so a
/// settings change that alters what a served response may contain
/// must drop it for the next serve to reflect the change.
func discardPrefetchedLyrics() {
    prefetchStateLock.lock()
    prefetchedResult = nil
    prefetchingTrackId = nil
    prefetchStateLock.unlock()
}

/// Drops everything remembered from the previous provider. Call when the lyrics
/// source changes so the next visit to any track fetches from the new one.
func invalidateLyricsForSourceChange() {
    discardPrefetchedLyrics()
    KaraokeLyricsStore.shared.clear()
    // A stored cascade arrangement was made under the previous
    // selection: bring it in line with the new one, so the source
    // the user just chose is the cascade's top source (and not,
    // as could happen, a disabled entry the cascade never
    // consults).
    UserDefaults.reconcileStoredLyricsCascadeArrangement()
    writeDebugLog("[Lyrics] provider changed — cleared prefetch and custom lyrics view caches")
}

/// Kicks off a background lyrics fetch for `trackId` so the result is ready
/// before Spotify fires its `/color-lyrics/v2` request.
/// Safe to call multiple times — duplicate calls for the same track are ignored.
func prefetchLyricsIfNeeded(trackId: String) {
    let source = UserDefaults.lyricsSource
    guard source.isReplacingLyrics else { return }
    
    prefetchStateLock.lock()
    // A waiting result from another provider is stale, not "already done".
    if let waiting = prefetchedResult, waiting.source != source { prefetchedResult = nil }
    // Already have a result waiting, or already fetching — nothing to do.
    let shouldFetch = prefetchedResult?.trackId != trackId && prefetchingTrackId != trackId
    if shouldFetch { prefetchingTrackId = trackId }
    prefetchStateLock.unlock()
    
    guard shouldFetch else { return }

    writeDebugLog("[Lyrics] prefetch start for \(trackId)")

    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            prefetchStateLock.lock()
            if prefetchingTrackId == trackId {
                prefetchingTrackId = nil
            }
            prefetchStateLock.unlock()
        }
        do {
            var lyrics = try loadCustomLyricsForTrackId(trackId)

            // Apply color so the prefetched payload is fully valid on its own.
            // Mirrors the logic in getLyricsDataForCurrentTrack; prefetch has no
            // access to Spotify's original lyrics object, so displayOriginalColors
            // can't be honored here — falls back to the static/bg/gray logic.
            let lyricsColorsSettings = UserDefaults.lyricsColors
            if !lyricsColorsSettings.displayOriginalColors {
                let color: Color
                if lyricsColorsSettings.useStaticColor {
                    color = Color(hex: lyricsColorsSettings.staticColor)
                } else if let uiColor = backgroundViewModel?.color() {
                    color = Color(uiColor).normalized(lyricsColorsSettings.normalizationFactor)
                } else {
                    color = Color.gray
                }
                lyrics.colors = LyricsColors.with {
                    $0.backgroundColor = color.uInt32
                    $0.lineColor = Color.black.uInt32
                    $0.activeLineColor = Color.white.uInt32
                }
            }

            // The provider may have been switched while this was in flight.
            guard UserDefaults.lyricsSource == source else {
                writeDebugLog("[Lyrics] prefetch for \(trackId) discarded: provider changed")
                KaraokeLyricsStore.shared.remove(trackId: trackId)
                return
            }

            if let data = try? lyrics.serializedData() {
                prefetchStateLock.lock()
                prefetchedResult = PrefetchedLyrics(trackId: trackId, source: source, data: data)
                prefetchStateLock.unlock()
                writeDebugLog("[Lyrics] prefetch complete for \(trackId)")
            }
        } catch {
            writeDebugLog("[Lyrics] prefetch failed for \(trackId): \(error)")
        }
    }
}

/// Hands over the result of a fetch that outlived the bounded wait in
/// getLyricsDataForCurrentTrack. The Now Playing lyrics card is fed by a
/// one-shot /color-lyrics response substitution: once the caller fell back
/// to Spotify's own response, the card's content is settled for that
/// request, and the finished lyrics used to be dropped on the floor — they
/// reached KaraokeLyricsStore (so the custom lyrics button and the one-line
/// bar appeared), but nothing ever served them to the card. Storing the
/// colored, serialized payload as the track's prefetched result means the
/// next lyrics request for the same track (re-entering Now Playing,
/// replaying the track, a queue revisit) is served instantly, and the Now
/// Playing scroll view is nudged to re-render in case its lyrics provider
/// re-evaluates on reload.
private func storeLateLyricsResult(_ fetched: Lyrics, trackId: String, source: LyricsSource, originalLyrics: Lyrics?) {
    // The provider may have been switched while this was in flight.
    guard UserDefaults.lyricsSource == source else {
        writeDebugLog("[Lyrics] late result for \(trackId) discarded: provider changed")
        return
    }

    var lyrics = fetched

    // Same coloring as the on-time path in getLyricsDataForCurrentTrack.
    let lyricsColorsSettings = UserDefaults.lyricsColors

    if lyricsColorsSettings.displayOriginalColors, let originalLyrics = originalLyrics {
        lyrics.colors = originalLyrics.colors
    }
    else {
        var color: Color

        if lyricsColorsSettings.useStaticColor {
            color = Color(hex: lyricsColorsSettings.staticColor)
        }
        else if let uiColor = backgroundViewModel?.color() {
            color = Color(uiColor)
                .normalized(lyricsColorsSettings.normalizationFactor)
        }
        else {
            color = Color.gray
        }

        lyrics.colors = LyricsColors.with {
            $0.backgroundColor = color.uInt32
            $0.lineColor = Color.black.uInt32
            $0.activeLineColor = Color.white.uInt32
        }
    }

    guard let data = try? lyrics.serializedData() else { return }

    prefetchStateLock.lock()
    // Single slot, same rule as the prefetch path: never evict another
    // track's waiting result for this one.
    let slotFree = prefetchedResult == nil || prefetchedResult?.trackId == trackId
    if slotFree {
        prefetchedResult = PrefetchedLyrics(trackId: trackId, source: source, data: data)
    }
    prefetchStateLock.unlock()

    guard slotFree else {
        writeDebugLog("[Lyrics] late result for \(trackId) not stored: a result for another track is waiting")
        return
    }

    writeDebugLog("[Lyrics] late result for \(trackId) stored; will be served on the next lyrics request for this track")

    // If this is the track on screen, ask the Now Playing scroll view to
    // re-render (the same reloadData the HideOnError path performs after
    // mutating providers). If Spotify's lyrics provider keeps the state it
    // already settled on, this is a no-op and the stored result still lands
    // on the next natural re-request. A nil reported track ID means the
    // player observer isn't attached (9.1.x), where the lyrics request
    // itself is the current-track signal — assume this is the track. (This
    // default is safe here, unlike metadata adoption in
    // loadCustomLyricsForTrackId: the worst case is a spurious reloadData,
    // never wrong lyrics filed under another track's ID.)
    let isCurrentTrack = KaraokePlaybackTracker.shared.playerReportedTrackId().map { $0 == trackId } ?? true
    guard isCurrentTrack else { return }

    DispatchQueue.main.async {
        if let controller = nowPlayingScrollViewController {
            controller.collectionView().reloadData()
        }
        else if let controller = npvScrollViewController {
            controller.collectionView().reloadData()
        }
    }
}

func getLyricsDataForCurrentTrack(_ originalPath: String, originalLyrics: Lyrics? = nil) throws -> Data {
    
    // track id from URL path; player objects are nil on 9.1.6
    // path: /color-lyrics/v2/track/{trackId}
    guard let trackIdentifier = extractTrackId(from: originalPath), !trackIdentifier.isEmpty else {
        throw LyricsError.noCurrentTrack
    }

    // The current-track signal until the player observer reports one.
    KaraokePlaybackTracker.shared.updateTrackIdFromLyricsFetch(trackIdentifier)

    clearCapturedTrackMetadata(unlessTrackId: trackIdentifier)

    // Use a prefetched result if one finished in time for this track.
    // Note: if displayOriginalColors is on, the prefetched payload won't carry
    // Spotify's true original colors (prefetch has no access to `originalLyrics`),
    // so it falls back to static/bg/gray coloring in that case — see the caveat
    // in prefetchLyricsIfNeeded.
    prefetchStateLock.lock()
    var consumedPrefetch: PrefetchedLyrics?
    if let prefetched = prefetchedResult, prefetched.trackId == trackIdentifier,
       prefetched.source == UserDefaults.lyricsSource {
        consumedPrefetch = prefetched
        prefetchedResult = nil
    }
    prefetchStateLock.unlock()
    
    if let prefetched = consumedPrefetch {
        writeDebugLog("[Lyrics] using prefetched result for \(trackIdentifier)")
        return prefetched.data
    }

    // Bounded wait around the synchronous fallback fetch, specifically
    // because a track stuck "queued" (503) on SpicyLyrics has a retry loop
    // (performQuery) that can legitimately run for up to ~26s — and this
    // function runs on whatever thread Spotify itself calls it from, not a
    // background one. Without a bound, skipping through several
    // back-to-back queued tracks could each block that thread for a long
    // stretch, one after another. This is the leading theory for lyrics
    // "breaking" after rapid skipping and needing an app restart to
    // recover — a real, reachable blocking path — though I don't have a
    // direct log capture of that exact failure to confirm the mechanism
    // beyond this.
    //
    // The underlying fetch keeps running in the background past the
    // timeout. Its result still reaches KaraokeLyricsStore through
    // loadCustomLyricsForTrackId itself, and the handoff below stores the
    // finished payload as this track's prefetched result (see
    // storeLateLyricsResult), so the Now Playing card — whose content was
    // already settled by the fallback response this caller returns — is
    // served on its next request for the track. Only THIS caller stops
    // waiting; a slow fetch isn't wasted, it's just no longer something
    // Spotify's own thread sits through.
    //
    // The bound is 18s. Callers of this function no longer wait on
    // Spotify's delegate queue (the hooks deliver asynchronously and
    // share one fetch per task), so the bound only decides whether THIS
    // request gets the answer or the finished result lands on the next
    // one. The chain's slowest stage (LiriQo) is allowed 30s by its own
    // session and typically answers in ~6s after two fast misses, so a
    // 12s bound cut off chains that were about to succeed; 18s matches
    // the outer envelope the hooks previously allowed themselves. Past
    // it, the late-result handoff above still applies unchanged.
    let fallbackTimeout: TimeInterval = 18.0
    let semaphore = DispatchSemaphore(value: 0)
    var fetchedLyrics: Lyrics?
    var fetchedError: Error?
    let handoff = LyricsFetchHandoff()
    let sourceAtStart = UserDefaults.lyricsSource
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            let lyrics = try loadCustomLyricsForTrackId(trackIdentifier)

            handoff.lock.lock()
            let callerGaveUp = handoff.callerGaveUp
            if !callerGaveUp {
                fetchedLyrics = lyrics
            }
            handoff.lock.unlock()

            if callerGaveUp {
                storeLateLyricsResult(lyrics, trackId: trackIdentifier, source: sourceAtStart, originalLyrics: originalLyrics)
            }
        } catch {
            handoff.lock.lock()
            if !handoff.callerGaveUp {
                fetchedError = error
            }
            handoff.lock.unlock()
        }
        semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + fallbackTimeout) == .success else {
        handoff.lock.lock()
        handoff.callerGaveUp = true
        let finishedInRaceWindow = fetchedLyrics
        handoff.lock.unlock()

        // The fetch completed in the same instant the wait expired — its
        // closure saw a caller that hadn't given up yet, so the handoff is
        // this caller's job.
        if let finishedInRaceWindow = finishedInRaceWindow {
            storeLateLyricsResult(finishedInRaceWindow, trackId: trackIdentifier, source: sourceAtStart, originalLyrics: originalLyrics)
        }

        writeDebugLog("[Lyrics] \(trackIdentifier): \(UserDefaults.lyricsSource.description) took longer than \(fallbackTimeout)s — Spotify's own lyrics are used for this song")
        throw LyricsError.noSuchSong
    }
    if let fetchedError = fetchedError {
        writeDebugLog("[Lyrics] \(trackIdentifier): \(UserDefaults.lyricsSource.description) failed: \(fetchedError)")
        throw fetchedError
    }
    guard var lyrics = fetchedLyrics else {
        throw LyricsError.noSuchSong
    }

    applyLyricsColors(&lyrics, originalLyrics: originalLyrics)
    return try lyrics.serializedData()
}

/// The colors Spotify's lyrics view gets with a provider's lyrics. Shared with the saved
/// lyrics that answer a request online (OfflineLyricsSupport), so both look the same.
func applyLyricsColors(_ lyrics: inout Lyrics, originalLyrics: Lyrics?) {
    let lyricsColorsSettings = UserDefaults.lyricsColors
    
    if lyricsColorsSettings.displayOriginalColors, let originalLyrics = originalLyrics {
        lyrics.colors = originalLyrics.colors
    }
    else {
        // no track object on 9.1.6: static color, else background color, else gray
        var color: Color
        
        if lyricsColorsSettings.useStaticColor {
            color = Color(hex: lyricsColorsSettings.staticColor)
        }
        else if let uiColor = backgroundViewModel?.color() {
            color = Color(uiColor)
                .normalized(lyricsColorsSettings.normalizationFactor)
        }
        else {
            color = Color.gray
        }
        
        lyrics.colors = LyricsColors.with {
            $0.backgroundColor = color.uInt32
            $0.lineColor = Color.black.uInt32
            $0.activeLineColor = Color.white.uInt32
        }
    }
}

/// Completes a base response with the attributes a lower entry's
/// answer carries and the base lacks — the cascade's fill.
/// Which response is the base and which entries donate is the
/// cascade serve's business (cascadeServedLyricsData in
/// OfflineLyricsSupport, under the user's configured order);
/// this function is the fill itself, applied per donor. Two
/// attributes fill, the ones a donor's answer can have while the
/// base for the same track does not:
///
/// - a translation in the language the user selected in Spotify's
///   own translation UI, when the base has no real
///   alternative in it;
/// - syllable timing for lines the base timed only by
///   line, from a donor whose lines carry it — only while karaoke
///   is enabled, since syllable timing in a native response renders
///   as karaoke highlighting regardless of the setting.
///
/// Each fill is gated by LyricsGenuineAlignment's proof that the
/// two responses' lines are the same lines — a different edit of
/// the song fails the proof and the base stands alone, because a
/// translation or syllable span belonging to another version's
/// lines is worse than none. applyLyricsColors is the same move
/// for colors, from before the cascade had a name.
///
/// Returns the names of the elements this donor filled
/// ("translation", "syllables"), so the cascade's serve can log
/// what a serve actually completed; empty when the donor filled
/// nothing.
@discardableResult
func applyLyricsCompletion(_ lyrics: inout Lyrics, donor: Lyrics?, translationLanguage: String?) -> [String] {
    guard let donorData = donor?.data, !donorData.lines.isEmpty else {
        return []
    }

    var filledElements: [String] = []

    let baseLines = lyrics.data.lines.map { (startMs: Int($0.offsetMs), text: $0.content) }
    let donorLines = donorData.lines.map { (startMs: Int($0.offsetMs), text: $0.content) }

    // Translation: the whole response is filled or nothing is —
    // alternatives map onto the body positionally, so the donor's
    // body must first prove out as the base's lines in the same
    // order. LyricsCompletion.translationFill makes the choice
    // (the window proof, and the ambiguity rule for passages
    // repeated verbatim).
    if let translationLanguage, !translationLanguage.isEmpty,
       !lyrics.data.alternatives.contains(where: {
           $0.language == translationLanguage && !$0.lines.isEmpty
       }),
       let alternative = donorData.alternatives.first(where: {
           $0.language == translationLanguage && !$0.lines.isEmpty
       }),
       alternative.lines.count == donorData.lines.count {
        if let filledLines = LyricsCompletion.translationFill(
            base: baseLines,
            donor: donorLines,
            alternativeLines: alternative.lines
        ) {
            var filled = alternative
            filled.lines = filledLines

            if let existingIndex = lyrics.data.alternatives.firstIndex(where: {
                $0.language == translationLanguage
            }) {
                lyrics.data.alternatives[existingIndex] = filled
            } else {
                lyrics.data.alternatives.append(filled)
            }

            filledElements.append("translation")

            // Real schema field 19 is the response's list of the
            // languages a translation exists in; keep it naming
            // exactly the languages with a real (non-empty)
            // alternative after the fill.
            lyrics.data.translationLanguages = lyrics.data.alternatives
                .filter { !$0.lines.isEmpty }
                .map(\.language)
                .reduce(into: [String]()) { languages, language in
                    if !languages.contains(language) {
                        languages.append(language)
                    }
                }
        }
    }

    // Syllables: fill, line by line, the timed lines that have
    // none, re-anchored onto each base line's own start. Per line,
    // not per response: a line that cannot prove its pairing keeps
    // the base's line timing and the rest still complete. An
    // unsynced base has no real line starts to anchor to and is
    // never filled. Only while karaoke is enabled: the client
    // renders served syllables as karaoke highlighting whatever
    // the setting says (it keys off syncType), so with karaoke off
    // the base keeps its line timing and is never upgraded to
    // syllableSynced.
    if LyricsCompletion.syllableFillRuns(
        karaokeEnabled: UserDefaults.karaokeOptions.enabled,
        baseIsUnsynced: lyrics.data.syncType == .unsynced
    ) {
        var filledAny = false

        let fills = LyricsCompletion.syllableFills(
            base: baseLines,
            donor: donorLines,
            donorSpans: donorData.lines.map { line in
                line.syllables.map { (startMs: $0.startTimeMs, endMs: $0.endTimeMs) }
            }
        )

        for fill in fills {
            guard lyrics.data.lines[fill.baseIndex].syllables.isEmpty else {
                continue
            }

            lyrics.data.lines[fill.baseIndex].syllables = zip(
                donorData.lines[fill.donorIndex].syllables,
                fill.spans
            ).map { syllable, span in
                var syllable = syllable
                syllable.startTimeMs = span.startMs
                syllable.endTimeMs = span.endMs
                return syllable
            }
            filledAny = true
        }

        if filledAny {
            filledElements.append("syllables")
            lyrics.data.syncType = .syllableSynced

            if !lyrics.data.previewLines.isEmpty {
                lyrics.data.previewLines = Array(
                    lyrics.data.lines.prefix(lyrics.data.previewLines.count)
                )
            }
        }
    }

    return filledElements
}
