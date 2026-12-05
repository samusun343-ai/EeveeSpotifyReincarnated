import UIKit
import Orion

// Every version-dependent hook target name lives here, so adding a
// Spotify version means extending this one switchboard instead of
// editing a switch in every hook file. The mapping for each name is
// exactly what the per-file switches/ternaries returned before the
// consolidation — no version loses or gains a target.
struct HookTargetNameHelper {
    static var lyricsScrollProvider: String {
        switch EeveeSpotify.hookTarget {
        case .lastAvailableiOS14, .v91:
            return "Lyrics_CoreImpl.ScrollProvider"
        case .v924:
            // 9.2.4 renamed the provider and dropped the old module
            // names entirely: neither Lyrics_CoreImpl nor the previous
            // ScrollProvider name exists in that build.
            return "Lyrics_NPVCommunicatorImpl.LyricsScrollDataProvider"
        default:
            return "Lyrics_NPVCommunicatorImpl.ScrollProvider"
        }
    }

    static var lyricsFullscreenViewController: String {
        switch EeveeSpotify.hookTarget {
        case .lastAvailableiOS14:
            return "Lyrics_CoreImpl.FullscreenViewController"
        case .lastAvailableiOS15:
            return "Lyrics_FullscreenPageImpl.FullscreenViewController"
        default:
            return "Lyrics_FullscreenElementPageImpl.FullscreenElementViewController"
        }
    }

    static var lyricsOnlyViewController: String {
        switch EeveeSpotify.hookTarget {
        case .lastAvailableiOS14:
            return "Lyrics_CoreImpl.LyricsOnlyViewController"
        case .v924:
            // No LyricsOnlyViewController exists in 9.2.4. The only hook
            // using this name (ShowAttributes) sits in
            // LyricsErrorHandlingGroup, which the modern init path never
            // activates; the dummy UIView keeps any stray activation
            // harmless instead of pointing at a missing class.
            return "UIView"
        default:
            return "Lyrics_NPVCommunicatorImpl.LyricsOnlyViewController"
        }
    }

    static var errorViewController: String {
        switch EeveeSpotify.hookTarget {
        case .lastAvailableiOS14:
            return "Lyrics_CoreImpl.ErrorViewController"
        case .v924:
            // 9.2.4 has no ErrorViewController in the lyrics module —
            // its error UI is LyricsErrorView, a view, which a
            // UIViewController hook cannot target. Dummy UIView, like
            // the other absent targets; the hook's group
            // (LyricsErrorHandlingGroup) is not activated on the
            // modern path anyway, so HideOnError's 9.2.4 behaviour is
            // unchanged apart from no longer naming a missing class.
            return "UIView"
        default:
            return "Lyrics_NPVCommunicatorImpl.ErrorViewController"
        }
    }

    /// Target of the legacy AllTracksLyrics LyricsScrollProviderHook,
    /// which predates this switchboard and named its class directly.
    static var allTracksLyricsScrollProvider: String {
        switch EeveeSpotify.hookTarget {
        case .v924:
            return "Lyrics_NPVCommunicatorImpl.LyricsScrollDataProvider"
        default:
            return "Lyrics_CoreImpl.LyricsScrollProvider"
        }
    }

    static var nowPlayingPlaybackController: String {
        switch EeveeSpotify.hookTarget {
        case .v924:
            // Renamed in 9.2.4; the SPT-prefixed class no longer exists.
            return "NowPlaying_ViewImpl.NowPlayingPlaybackControllerImplementation"
        default:
            return "SPTNowPlayingPlaybackControllerImplementation"
        }
    }

    static var playerTrack: String {
        switch EeveeSpotify.hookTarget {
        case .v90:
            return "SPTPlayerTrackImplementation"
        default:
            return "SPTPlayerTrack"
        }
    }

    static var nowPlayingScrollViewController: String {
        switch EeveeSpotify.hookTarget {
        case .v91, .v924:
            return "UIView" // Dummy target for 9.1.6; the legacy class is gone in 9.2.4 too
        default:
            return "NowPlaying_ScrollImpl.NowPlayingScrollViewController"
        }
    }

    static var sessionDelegateBootstrap: String {
        switch EeveeSpotify.hookTarget {
        case .lastAvailableiOS14:
            return "SPTCoreURLSessionDataDelegate"
        default:
            return "SPTDataLoaderService"
        }
    }

    static var popUpContainer: String {
        switch EeveeSpotify.hookTarget {
        case .v91, .v924:
            // For 9.1.x and 9.2.4, use dummy UIView to avoid crashes
            // (SPTEncorePopUpContainer does not exist in either)
            return "UIView"
        case .lastAvailableiOS14:
            return "SPTEncorePopUpContainer"
        default:
            return "SPTEncorePopUpContainer" // Use older class for compatibility
        }
    }

    static var encoreLabel: String {
        switch EeveeSpotify.hookTarget {
        case .v91, .v924:
            return "UIView"
        default:
            return "SPTEncoreLabel"
        }
    }

    static var freeTierArtistHubResolver: String {
        switch EeveeSpotify.hookTarget {
        case .v91, .v924:
            return "UIView"
        default:
            return "SPTFreeTierArtistHubRemoteURLResolver"
        }
    }
}
