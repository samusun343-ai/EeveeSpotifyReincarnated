import Foundation

extension UserDefaults {
    @UserDefault(
        key: "karaokeOptions",
        defaultValue: KaraokeOptions()
    )
    static var karaokeOptions
}

/// Call after the karaoke settings change. Everything that decides
/// karaoke availability from the options — the footer button, an open
/// custom lyrics view, the offline restore of a track's saved karaoke —
/// reads them fresh but only re-evaluates on its own triggers (layout,
/// a store write, a track change), and a settings write is none of
/// them: without this, the playing track keeps the old state until the
/// next track starts, so toggling karaoke in settings appears to do
/// nothing for the song on screen. The notification is the one the
/// store's writes already post, so both listeners re-evaluate through
/// their existing path; the saved-lyrics publish re-runs the offline
/// restore under the new options (a no-op online). The prefetched
/// native answer is dropped as well: it was serialized under the old
/// options — syllables included when karaoke was on — and the native
/// view renders served syllables as karaoke regardless of the
/// setting, so the playing track's next serve must be rebuilt under
/// the new options. (An answer Spotify already holds cannot be
/// recalled; the gate applies from the next serve on.) Mirrors
/// invalidateLyricsForSourceChange for the lyrics source.
func invalidateKaraokeOptionsChange() {
    KaraokeLyricsStore.shared.notify()
    discardPrefetchedLyrics()
    if let trackId = KaraokePlaybackTracker.shared.currentTrackId() {
        publishSavedLyrics(trackId: trackId)
    }
}
