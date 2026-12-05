import Foundation
import Orion

/// Spotify 9.2 runs the v91 hook set, which leaves LyricsErrorHandlingGroup (and its
/// "has_lyrics = true for every track") off. Spotify then shows its native lyrics
/// preview only for tracks it has lyrics for itself. Mark has_lyrics only for tracks
/// whose provider lyrics we already have saved, so tracks with no lyrics at all keep
/// showing nothing.
struct NativeLyricsAvailabilityGroup: HookGroup { }

class SPTPlayerTrackLyricsAvailabilityHook: ClassHook<NSObject> {
    typealias Group = NativeLyricsAvailabilityGroup
    static let targetName = "SPTPlayerTrack"

    // NSDictionary, not [String: String]: Spotify reads track metadata very often,
    // and a Swift dictionary would be bridged in and out on every call.
    func metadata() -> NSDictionary {
        let meta = orig.metadata()
        guard NativeOfflineLyrics.shared.hasAnyProviderLyrics,
              meta["has_lyrics"] as? String != "true",
              let uri = target.perform(NSSelectorFromString("URI"))?.takeUnretainedValue() as? NSURL,
              let text = uri.absoluteString, text.hasPrefix("spotify:track:"),
              NativeOfflineLyrics.shared.hasProviderLyrics(trackId: String(text.dropFirst(14))),
              let marked = meta.mutableCopy() as? NSMutableDictionary else { return meta }
        marked["has_lyrics"] = "true"
        return marked
    }
}

private let nativeLyricsAvailabilityActivationLock = NSLock()
private var nativeLyricsAvailabilityGroupActivated = false

/// Activates the native has_lyrics marking (NativeLyricsAvailabilityGroup)
/// when it is not active yet, under the same conditions the launch
/// path checks: the native integration active, and SPTPlayerTrack
/// with both metadata() and URI() present. The launch check races
/// the integration's own start (which verifies itself on its
/// queue and only then publishes active), and a launch under a
/// non-replacing source skips the check entirely — in both cases
/// the marking used to stay off for the session. The integration
/// calls this when it publishes itself active (under a replacing
/// source, the launch gate's condition evaluated when the fact
/// becomes true), and the settings binding calls it on a change
/// to a replacing source. Activation is one-way and happens at
/// most once; the hook itself reads the integration's live state
/// on every call, so its marking follows the feature, not the
/// moment of activation.
func activateNativeLyricsAvailabilityGroupIfNeeded() {
    guard NativeOfflineLyrics.shared.isActive,
          let cls = NSClassFromString("SPTPlayerTrack"),
          class_getInstanceMethod(cls, NSSelectorFromString("metadata")) != nil,
          class_getInstanceMethod(cls, NSSelectorFromString("URI")) != nil else {
        return
    }

    nativeLyricsAvailabilityActivationLock.lock()
    if nativeLyricsAvailabilityGroupActivated {
        nativeLyricsAvailabilityActivationLock.unlock()
        return
    }
    nativeLyricsAvailabilityGroupActivated = true
    nativeLyricsAvailabilityActivationLock.unlock()

    NativeLyricsAvailabilityGroup().activate()
    writeDebugLog("[Lyrics] native has_lyrics marking activated")
}
