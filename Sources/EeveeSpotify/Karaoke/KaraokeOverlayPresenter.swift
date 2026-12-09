import UIKit
import SwiftUI

/// Presents the custom karaoke lyrics view as a full-screen modal, on top
/// of whatever screen is currently shown — the "overlay" approach (Option D)
/// rather than replacing Spotify's native LyricsViewControllerImplementation,
/// since that would need a live-runtime hook point we weren't able to find
/// safely (Spotify's anti-instrumentation protections crash on Frida attach
/// before enumeration/hooking can happen).
final class KaraokeOverlayPresenter {
    private(set) static var isPresented = false
    // Type-erased on purpose: KaraokeLyricsView is iOS 15+, and a stored
    // property's type is a declaration-level use that the runtime
    // #available guard inside present() cannot cover — naming the
    // concrete UIHostingController<KaraokeLyricsView> here fails the
    // availability check in the normal (pre-iOS 15 deployment target)
    // build. Only UIViewController API is used through this reference
    // (presentingViewController, dismiss), so nothing is lost.
    private static weak var hostingController: UIViewController?

    /// The flag alone cannot be trusted: the hosting controller can
    /// disappear without the view's onDismiss ever running — the
    /// Eevee settings sheet's close dismisses everything from the
    /// root, Spotify can tear down the modal stack that contains
    /// the presenter, and a scene rebuild discards the hierarchy
    /// outright (cant-go-back analysis, 2026-12-09). Each of those
    /// left the flag set, so karaoke could never open again until
    /// the app restarted. Reconcile the flag with the real
    /// hierarchy on entry: a hosting controller that is gone
    /// (deallocated with its hierarchy) or no longer presented
    /// (UIKit clears presentingViewController on ANY dismissal
    /// route) means nothing is presented, whatever the flag says.
    private static func reconcilePresentationState() {
        guard isPresented else { return }
        if let hosting = hostingController, hosting.presentingViewController != nil {
            return
        }
        isPresented = false
        hostingController = nil
    }

    static func present() {
        reconcilePresentationState()
        guard !isPresented else { return }
        guard UserDefaults.karaokeOptions.enabled, UserDefaults.customLyricsViewSourceAllowed else {
            writeDebugLog("[Karaoke] present() skipped: custom lyrics view disabled in settings or unsupported by the lyrics source")
            return
        }
        guard #available(iOS 15.0, *) else {
            writeDebugLog("[Karaoke] present() skipped: requires iOS 15+")
            return
        }
        guard let host = topVC() else {
            writeDebugLog("[Karaoke] present() called but no top view controller found")
            return
        }
        guard let trackId = KaraokePlaybackTracker.shared.currentTrackId(),
              let lyrics = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) else {
            writeDebugLog("[Karaoke] present() called but no karaoke (Syllable) data available for current track")
            return
        }

        let view = KaraokeLyricsView(trackId: trackId, lyrics: lyrics, onDismiss: {
            guard isPresented else { return }
            isPresented = false
            hostingController?.dismiss(animated: true)
            hostingController = nil
        })
        let hosting = UIHostingController(rootView: view)
        hosting.overrideUserInterfaceStyle = .dark
        // Glass needs the player visible behind it; the animated backdrop is opaque.
        let glass = KaraokeGlass.isEnabled
        hosting.modalPresentationStyle = glass ? .overFullScreen : .fullScreen
        hosting.view.backgroundColor = glass ? .clear : .black

        hostingController = hosting
        isPresented = true
        host.present(hosting, animated: true)
    }

    /// True if karaoke data exists for the current track — callers (e.g.
    /// whatever decides whether to show a "Karaoke" button at all) should
    /// check this rather than always presenting and risking a no-op.
    static func isAvailableForCurrentTrack() -> Bool {
        guard UserDefaults.karaokeOptions.enabled, UserDefaults.customLyricsViewSourceAllowed else { return false }
        guard let trackId = KaraokePlaybackTracker.shared.currentTrackId() else { return false }
        return KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) != nil
    }

    /// Walks from WindowHelper's root view controller (resolved fresh on
    /// every access, so a rebuilt scene is picked up) down to whatever's
    /// actually topmost right now.
    private static func topVC() -> UIViewController? {
        guard var top = WindowHelper.shared.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}
