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
/// restore under the new options (a no-op online). Mirrors
/// invalidateLyricsForSourceChange for the lyrics source.
func invalidateKaraokeOptionsChange() {
    KaraokeLyricsStore.shared.notify()
    if let trackId = KaraokePlaybackTracker.shared.currentTrackId() {
        publishSavedLyrics(trackId: trackId)
    }
}
