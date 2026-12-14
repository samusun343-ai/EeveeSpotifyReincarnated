import Orion
import SwiftUI
import UIKit

struct KaraokeTeaserGroup: HookGroup {}

/// The one-line lyrics preview Spotify shows over the artwork /
/// canvas in the NPV (`CanvasNowPlayingLyricsElementView`, renamed
/// from `CanvasNowPlayingLyricsView` in 9.2.6 — the same class the
/// declutter hook can hide). Its stock tap behaviour is Spotify's
/// own (not observable from here); with the setting on, a tap
/// instead toggles the synced lyrics over the artwork/canvas area
/// only — title, seek bar and controls below stay Spotify's,
/// untouched. With the setting off nothing is attached and the
/// stock behaviour is exactly as before.
class KaraokeTeaserHook: ClassHook<UIView> {
    typealias Group = KaraokeTeaserGroup
    static let targetName = classNameFallback(
        "_TtC17Canvas_CommonImpl33CanvasNowPlayingLyricsElementView",
        "_TtC17Canvas_CommonImpl26CanvasNowPlayingLyricsView"
    )

    func layoutSubviews() {
        orig.layoutSubviews()
        guard #available(iOS 15.0, *) else { return }
        KaraokeArtworkLyrics.attachTap(to: target)
    }
}

@available(iOS 15.0, *)
enum KaraokeArtworkLyrics {
    private static var tapKey: UInt8 = 0
    private static var hosting: UIHostingController<KaraokeLyricsView>?
    private static weak var overlayView: UIView?

    static func attachTap(to teaser: UIView) {
        guard objc_getAssociatedObject(teaser, &tapKey) == nil else { return }
        let tap = UITapGestureRecognizer(target: TapTarget.shared,
                                         action: #selector(TapTarget.handleTap(_:)))
        tap.cancelsTouchesInView = true
        teaser.addGestureRecognizer(tap)
        teaser.isUserInteractionEnabled = true
        objc_setAssociatedObject(teaser, &tapKey, tap, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private final class TapTarget: NSObject {
        static let shared = TapTarget()

        @objc func handleTap(_ sender: UITapGestureRecognizer) {
            guard let teaser = sender.view else { return }
            KaraokeArtworkLyrics.toggle(from: teaser)
        }
    }

    static var isShowing: Bool { overlayView?.superview != nil }

    static func toggle(from teaser: UIView) {
        if isShowing {
            dismiss()
            return
        }
        guard UserDefaults.karaokeOptions.teaserOpensArtworkLyrics,
              UserDefaults.karaokeOptions.enabled,
              UserDefaults.customLyricsViewSourceAllowed,
              KaraokeOverlayPresenter.isAvailableForCurrentTrack(),
              let trackId = KaraokePlaybackTracker.shared.currentTrackId(),
              let lyrics = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId),
              let host = artworkHost(near: teaser) else {
            eeveeLog("[EeveeSpotify][Karaoke] Artwork lyrics not shown: setting off or no lyrics for current track")
            return
        }

        let view = KaraokeLyricsView(trackId: trackId, lyrics: lyrics,
                                     onDismiss: { dismiss() }, embedded: true)
        let hosting = UIHostingController(rootView: view)
        hosting.overrideUserInterfaceStyle = .dark
        hosting.view.backgroundColor = .clear
        hosting.view.frame = host.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(hosting.view)
        host.bringSubviewToFront(hosting.view)
        self.hosting = hosting
        overlayView = hosting.view
        eeveeLog("[EeveeSpotify][Karaoke] Artwork lyrics shown over %@",
                 NSStringFromClass(type(of: host)))
    }

    static func dismiss() {
        overlayView?.removeFromSuperview()
        overlayView = nil
        hosting = nil
    }

    /// The artwork/canvas area: the cover list the gestures attach
    /// to, when it is in the same window; otherwise the teaser's
    /// own container. The overlay is pinned to that area only, so
    /// the NPV elements below it are never covered.
    private static func artworkHost(near teaser: UIView) -> UIView? {
        if let coverClass = NSClassFromString(
            "_TtC35NowPlaying_ContentLayerPlatformImpl24AccessibleCollectionView"),
           let window = teaser.window,
           let cover = window.eeveeFirst(UIView.self, where: { $0.isKind(of: coverClass) }),
           cover.bounds.height > 80 {
            return cover
        }
        var ancestor = teaser.superview
        while let view = ancestor, view.bounds.height < 160 {
            ancestor = view.superview
        }
        return ancestor ?? teaser.superview
    }
}

func activateKaraokeTeaser() {
    guard #available(iOS 15.0, *), UserDefaults.customLyricsViewSourceAllowed else { return }
    guard NSClassFromString(KaraokeTeaserHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Karaoke] Teaser hook skipped: preview class missing")
        return
    }
    KaraokeTeaserGroup().activate()
    eeveeLog("[EeveeSpotify][Karaoke] Lyrics preview tap active")
}
