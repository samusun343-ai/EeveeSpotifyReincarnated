import EeveeSpotifyC
import Orion
import UIKit

struct PlayerBackdropGroup: HookGroup {}
struct PlayerLyricsCardGroup: HookGroup {}

// MARK: Placement

// The tilt view is shared with playlist and album headers, which keep their own look.
enum PlayerPlacement {
    private static var key: UInt8 = 0

    static func contains(_ view: UIView) -> Bool {
        if let verdict = objc_getAssociatedObject(view, &key) as? Bool { return verdict }
        guard view.window != nil else { return false }
        var ancestor = view.superview
        var inside = false
        while let next = ancestor, !inside {
            let name = NSStringFromClass(type(of: next))
            inside = name.contains("NowPlaying_") && !name.contains("NowPlaying_BarImpl")
            ancestor = next.superview
        }
        objc_setAssociatedObject(view, &key, inside, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return inside
    }
}

// MARK: Backdrop

enum PlayerBackdrop {
    static let meter = PerfMeter("Player][Backdrop")
    /// Per-hook meters (overnight analysis C, P7): style, follow,
    /// artwork and times used to share the one Backdrop meter, so
    /// the device measurement could not tell L1 (background strip)
    /// from L2 (cover follow). The Backdrop tag itself is unchanged
    /// — the checklist's existing readings stay comparable.
    static let followMeter = PerfMeter("Player][CoverFollow")
    static let artworkMeter = PerfMeter("Player][Artwork")
    static let timesMeter = PerfMeter("Player][Times")
    private static let artworkRadius: CGFloat = 12
    private static var backdropKey: UInt8 = 0
    private static var strippedKey: UInt8 = 0
    private static var timesKey: UInt8 = 0
    private static weak var backdrop: CoverBackdrop?
    private static weak var cover: UIImage?
    private static var restripUntil: CFTimeInterval = 0
    private static var lastStripAt: CFTimeInterval = 0
    private static weak var centerCell: UIView?
    private static weak var centerImageView: UIImageView?

    static func style(plane: UIView) {
        guard plane.bounds.height >= 200 else { return }
        let view = backdropView(in: plane)
        if view.superview !== plane { plane.insertSubview(view, at: 0) }
        view.frame = plane.bounds
        // The appearance accent tints the NPV backdrop itself (the
        // user's ask: the accent on the NPV background — not on the
        // lyrics card, whose colors are the lyrics color settings).
        // Read live from the stored value on every layout pass, so
        // an accent change reaches the backdrop without the relaunch
        // the color swaps work from; no custom accent (-1) leaves
        // the backdrop exactly as it was.
        let accentRGB = UserDefaults.accentRGB
        view.setAccentColor(accentRGB >= 0 ? Theme.color(accentRGB) : nil)
        let count = plane.subviews.count
        // A track change can recolor subviews without adding any, so stripping repeats briefly after one.
        // P2 (analysis C): inside that window the strip used to rerun
        // on EVERY layout pass; a changed subview count still strips
        // immediately, but window repeats are debounced to ~250ms.
        let now = CACurrentMediaTime()
        let countChanged = (objc_getAssociatedObject(plane, &strippedKey) as? Int) != count
        guard countChanged || (now < restripUntil && now - lastStripAt >= 0.25) else { return }
        lastStripAt = now
        objc_setAssociatedObject(plane, &strippedKey, count, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        for sub in plane.subviews where sub !== view { sub.eeveeStripBackgrounds() }
    }

    private static func backdropView(in plane: UIView) -> CoverBackdrop {
        if let existing = objc_getAssociatedObject(plane, &backdropKey) as? CoverBackdrop { return existing }
        let intercepted = EeveeInterceptBackground(plane) { _ in }
        let view = CoverBackdrop()
        view.show(cover)
        backdrop = view
        objc_setAssociatedObject(plane, &backdropKey, view, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if !intercepted { eeveeLog("[EeveeSpotify][Player] Backdrop album color intercept FAILED") }
        return view
    }

    static func follow(_ list: UIScrollView) {
        let middle = list.contentOffset.x + list.bounds.width / 2
        // P3 (analysis C): layoutSubviews fires constantly while the
        // cover list scrolls, and the BFS below ran unconditionally
        // every time. The centered cell is found with frame checks
        // only; if it is the same cell still showing the image we
        // already adopted, the scan cannot find anything new and is
        // skipped.
        var centered: UIView?
        for cell in list.subviews where cell.frame.minX <= middle && middle <= cell.frame.maxX {
            centered = cell
            break
        }
        if let centered, centered === centerCell,
           let imageView = centerImageView, imageView.image === cover, cover != nil {
            return
        }
        var found: UIImage?
        var foundView: UIImageView?
        var widest: CGFloat = 200
        for cell in list.subviews where cell.frame.minX <= middle && middle <= cell.frame.maxX {
            var queue = [cell]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                queue += view.subviews
                if let image = view as? UIImageView, let picture = image.image, image.bounds.width > widest {
                    widest = image.bounds.width
                    found = picture
                    foundView = image
                }
            }
        }
        centerCell = centered
        centerImageView = foundView
        guard let found, found !== cover else { return }
        cover = found
        restripUntil = CACurrentMediaTime() + 2
        backdrop?.show(found)
    }

    static func styleArtwork(_ tilt: UIView) {
        let size = tilt.bounds.size
        guard size.width >= 200 else { return }
        for view in tilt.subviews where view.bounds.size == size && view.layer.cornerRadius != artworkRadius {
            view.layer.cornerRadius = artworkRadius
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
        }
        guard tilt.layer.shadowPath?.boundingBox != tilt.bounds else { return }
        tilt.layer.shadowColor = UIColor.black.cgColor
        tilt.layer.shadowOpacity = 0.45
        tilt.layer.shadowRadius = 32
        tilt.layer.shadowOffset = CGSize(width: 0, height: 12)
        tilt.layer.shadowPath = UIBezierPath(roundedRect: tilt.bounds, cornerRadius: artworkRadius).cgPath
    }

    private static let timeFont = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    static func monospaceTimes(_ unit: UIViewController) {
        guard let host = unit.viewIfLoaded else { return }
        let cached = objc_getAssociatedObject(unit, &timesKey) as? NSHashTable<UILabel>
        var labels = cached?.allObjects.filter { $0.isDescendant(of: host) } ?? []
        if labels.count < 2 {
            labels = []
            var queue = [host]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                queue += view.subviews
                if let label = view as? UILabel, label.font.pointSize <= 11 { labels.append(label) }
            }
            let table = NSHashTable<UILabel>.weakObjects()
            labels.forEach { table.add($0) }
            objc_setAssociatedObject(unit, &timesKey, table, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        for label in labels where label.font != timeFont { label.font = timeFont }
    }
}

class PlayerBackgroundHook: ClassHook<UIViewController> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let plane = target.viewIfLoaded else { return }
        PlayerBackdrop.meter.measure { PlayerBackdrop.style(plane: plane) }
    }
}

class PlayerCoverListHook: ClassHook<UICollectionView> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC35NowPlaying_ContentLayerPlatformImpl24AccessibleCollectionView"

    func layoutSubviews() {
        orig.layoutSubviews()
        PlayerBackdrop.followMeter.measure { PlayerBackdrop.follow(target) }
    }
}

class PlayerArtworkHook: ClassHook<UIView> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard PlayerPlacement.contains(target) else { return }
        PlayerBackdrop.artworkMeter.measure { PlayerBackdrop.styleArtwork(target) }
    }
}

class PlayerDurationHook: ClassHook<UIViewController> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl19DurationElementUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        PlayerBackdrop.timesMeter.measure { PlayerBackdrop.monospaceTimes(target) }
    }
}

// MARK: Lyrics card

@available(iOS 26.0, *)
enum PlayerLyricsCard {
    static let meter = PerfMeter("Glass][LyricsCard")
    private static var paneKey: UInt8 = 0
    private static var strippedCardKey: UInt8 = 0
    private static var tintKey: UInt8 = 0
    private static var watchKey: UInt8 = 0
    private static let cellClass: AnyClass? = NSClassFromString("_TtC12Element_List18CollectionViewCell")

    /// Weak box so the strip gate can key on the card view's identity
    /// without retaining it.
    private final class WeakView {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    /// Re-reads the card's gradient between layouts, for as long as
    /// the card view lives. Layout is the only other re-read trigger,
    /// and nothing in the color's own path produces one: the palette
    /// reaches the gradient when the element's state is (re)sent —
    /// for the playing track that is when the lyrics response lands,
    /// which can be seconds after the card's first layout — and a
    /// sublayer addition or a `colors` write on the layer does not
    /// lay the view out. On a static NPV no further layout follows,
    /// so a layout-only read kept the tint at whatever the gradient
    /// held (or did not yet hold) at first layout, and the fix only
    /// showed from the next track, whose card is configured — and
    /// laid out — after its prefetched colors are already in place.
    /// The watch closes that gap: while the card is on screen it
    /// re-reads twice a second, which also picks up a gradient layer
    /// materialized after the strip ran. The cost per tick is one
    /// sublayer scan of one card, and ticks do no work off screen.
    private final class GradientWatch {
        weak var card: UIView?
        private var timer: Timer?

        init(card: UIView) { self.card = card }

        func start() {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self, let card = self.card else { self?.stop(); return }
                guard card.window != nil else { return }
                PlayerLyricsCard.refresh(card)
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        deinit { timer?.invalidate() }
    }

    static func style(_ card: UIView) {
        guard let cell = cell(of: card), cell.bounds.height >= 40 else { return }

        stripOncePerCard(in: cell, card: card)

        let glass = GlassKit.pane(in: cell, key: UnsafeRawPointer(&paneKey))
        if glass.frame != cell.bounds {
            glass.frame = cell.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            glass.cornerConfiguration = .uniformCorners(radius: .fixed(16))
        }
        applyTint(card: card, cell: cell)
        watch(card)
    }

    /// The watch's re-read: the same tint the next layout would
    /// apply, plus the strip's layer hiding for a gradient that
    /// appeared after the strip ran (see GradientWatch).
    static func refresh(_ card: UIView) {
        guard let cell = cell(of: card), cell.bounds.height >= 40 else { return }
        hideUnhiddenCardGradients(of: card)
        applyTint(card: card, cell: cell)
    }

    private static func cell(of card: UIView) -> UIView? {
        guard let cellClass else { return nil }
        var ancestor = card.superview
        while let view = ancestor, !view.isKind(of: cellClass) { ancestor = view.superview }
        return ancestor
    }

    private static func applyTint(card: UIView, cell: UIView) {
        guard let gradient = gradientTint(of: card) else { return }
        if (objc_getAssociatedObject(cell, &tintKey) as? UIColor) != gradient.color {
            objc_setAssociatedObject(cell, &tintKey, gradient.color, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            eeveeLog("[EeveeSpotify][Glass] Lyrics card tint from gradient: top %@ bottom %@ -> %@ on %@ %@",
                     hex(gradient.top), hex(gradient.bottom), hex(gradient.color),
                     NSStringFromClass(type(of: card)), NSCoder.string(for: card.frame))
        }
        GlassKit.tint(GlassKit.pane(in: cell, key: UnsafeRawPointer(&paneKey)), gradient.color)
    }

    private static func watch(_ card: UIView) {
        let watch: GradientWatch
        if let existing = objc_getAssociatedObject(card, &watchKey) as? GradientWatch {
            watch = existing
        } else {
            watch = GradientWatch(card: card)
            objc_setAssociatedObject(card, &watchKey, watch, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        watch.start()
    }

    /// The strip hides the card's gradient sublayers at its first
    /// layout. The gradient layer is lazy — the binder materializes
    /// it when the first background model is applied, which can be
    /// after that layout — and a layer added later was never hidden,
    /// so it would render over the pane. Hide it the way the strip
    /// hides gradient sublayers, leaving Eevee's own GradientView
    /// layers alone.
    private static func hideUnhiddenCardGradients(of card: UIView) {
        guard let sublayers = card.layer.sublayers else { return }
        for layer in sublayers where layer is CAGradientLayer && !layer.isHidden {
            if layer.delegate is GradientView { continue }
            layer.isHidden = true
        }
    }

    /// The card's background color never travels through any view's
    /// `backgroundColor`. In the 9.2.6 binary the card's view model
    /// (Lyrics_CardElementImpl.CardViewModel) carries a
    /// BackgroundColorModel — backgroundColorTop, backgroundColorBottom,
    /// usesSolidBackground — and CardView renders it with its own
    /// CAGradientLayer (`gradientLayer` stored property; CardView has
    /// no +layerClass, so the gradient is a sublayer of the card's
    /// layer). An earlier version of this code scanned the cell for an
    /// opaque `layer.backgroundColor` and intercepted it: the only
    /// match that scan could ever land was the Element_List cell
    /// itself, whose background color is list dressing, not the
    /// palette — and once that cell was intercepted its layer read
    /// transparent forever, so the tint froze at that first non-palette
    /// color while the palette went to the gradient, invisible to the
    /// scan. The fullscreen page is built the same way (its own
    /// BackgroundModel + gradientLayer); its color survives because
    /// GlassLyricsPage never strips the page's gradient.
    ///
    /// So the tint is now read from the gradient itself: the
    /// bottom-most gradient sublayer that covers the card holds the
    /// current palette, and reading is stateless — a rebind to a new
    /// track updates the gradient colors, and the next read picks
    /// them up, whether the card view was rebound or recreated. The
    /// reads happen on every layout and, between layouts, from the
    /// GradientWatch above: the colors can land long after the last
    /// layout (see there), and nothing in that path lays the card
    /// out again.
    /// The tint is the gradient's end colors blended, at 0.5 alpha:
    /// at 0.2 the pane showed almost only the (dark) player backdrop,
    /// so a custom background never visibly applied in the NPV and
    /// dark-derived text colors were stranded on it; at 0.5 the card's
    /// color leads, which is what the payload's text colors were
    /// resolved against.
    private static func gradientTint(of card: UIView) -> (color: UIColor, top: UIColor, bottom: UIColor)? {
        if let sublayers = card.layer.sublayers {
            for layer in sublayers {
                guard let gradient = layer as? CAGradientLayer,
                      let colors = gradient.colors as? [CGColor],
                      let first = colors.first, let last = colors.last,
                      covers(gradient, in: card) else { continue }
                let top = UIColor(cgColor: first)
                let bottom = UIColor(cgColor: last)
                return (blended(top, bottom).withAlphaComponent(0.5), top, bottom)
            }
        }
        // Solid fallback: if a future bind paints the card view itself
        // instead of the gradient, that color is the background.
        if let background = card.backgroundColor ?? card.layer.backgroundColor.map({ UIColor(cgColor: $0) }) {
            return (background.withAlphaComponent(0.5), background, background)
        }
        return nil
    }

    /// The background gradient spans the card; small gradient layers
    /// inside it (a button's, say) are not the card's background.
    private static func covers(_ layer: CALayer, in card: UIView) -> Bool {
        let bounds = card.bounds
        let cardArea = bounds.width * bounds.height
        return cardArea > 0
            && layer.frame.width >= bounds.width * 0.8
            && layer.frame.width * layer.frame.height >= cardArea * 0.6
    }

    private static func blended(_ first: UIColor, _ last: UIColor) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard first.getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              last.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else { return first }
        return UIColor(red: (r1 + r2) / 2, green: (g1 + g2) / 2, blue: (b1 + b2) / 2, alpha: (a1 + a2) / 2)
    }

    private static func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "n/a" }
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }

    /// Stripping is what makes the pane tint the card's only
    /// background, and it hides the stock gradient — whose colors stay
    /// readable on the hidden layer, which is what gradientTint reads.
    /// It runs once per card view: a rebound card is already stripped,
    /// while a recreated card (new CardView in a reused cell) brings a
    /// fresh, unstripped subtree that must not render over the pane.
    private static func stripOncePerCard(in cell: UIView, card: UIView) {
        if let box = objc_getAssociatedObject(cell, &strippedCardKey) as? WeakView, box.view === card { return }
        objc_setAssociatedObject(cell, &strippedCardKey, WeakView(card), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        cell.eeveeStripBackgrounds()
    }
}

class PlayerLyricsCardHook: ClassHook<UIView> {
    typealias Group = PlayerLyricsCardGroup
    static let targetName = "_TtC22Lyrics_CardElementImpl8CardView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard #available(iOS 26.0, *) else { return }
        PlayerLyricsCard.meter.measure { PlayerLyricsCard.style(target) }
    }
}

// MARK: Lyrics page

@available(iOS 26.0, *)
enum GlassLyricsPage {
    static let meter = PerfMeter("Glass][LyricsPage")
    private static var paneKey: UInt8 = 0
    private static weak var pane: UIVisualEffectView?
    private static var tint: UIColor?

    static func style(_ page: UIView) {
        guard page.bounds.height >= 200 else { return }
        if objc_getAssociatedObject(page, &paneKey) == nil {
            let intercepted = EeveeInterceptBackground(page) { color in
                // Same reasoning as the lyrics card: the page's own
                // (payload) background color must lead over the player
                // backdrop, or custom colors never show here either.
                tint = color.withAlphaComponent(0.5)
                if let pane { GlassKit.tint(pane, tint) }
            }
            if !intercepted { eeveeLog("[EeveeSpotify][Glass] Lyrics page album color intercept FAILED") }
        }
        // The page is presented over the player; clearing up to the transition view lets the player's backdrop through.
        var ancestor: UIView? = page
        while let view = ancestor, !(view is UIWindow), !NSStringFromClass(type(of: view)).hasPrefix("UITransition") {
            view.layer.backgroundColor = nil
            ancestor = view.superview
        }
        let glass = GlassKit.pane(in: page, key: UnsafeRawPointer(&paneKey))
        pane = glass
        if glass.frame != page.bounds {
            glass.frame = page.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        GlassKit.tint(glass, tint)
    }
}

class GlassLyricsPageHook: ClassHook<UIView> {
    typealias Group = PlayerLyricsCardGroup
    static let targetName = "_TtC32Lyrics_FullscreenElementPageImpl14FullscreenView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard #available(iOS 26.0, *) else { return }
        GlassLyricsPage.meter.measure { GlassLyricsPage.style(target) }
    }
}

// MARK: Fullscreen controls visibility

/// The fullscreen lyrics page's bottom control row (vocal removal,
/// volume, share, context menu) renders almost exactly on the Sing
/// presentation's background: on device the glyphs measured ≈ #141424
/// over a ≈ #09091D background (contrast ≈ 1.06:1), while the page's
/// own chrome — the header, the progress bar, the play button — is
/// white and perfectly visible (device report 2026-12-09). The
/// palette is not the cause: the Sing background and the lyrics text
/// render Spotify's genuine vocal-removal colors (for the reported
/// track, background #000000 / text #507A95 — the slate the text
/// shows), so the row's color comes from a client-side source the
/// delivered payload cannot correct; the normal palette's text color
/// in particular has to stay dark, because in the non-Sing view it
/// sits on the track color. The guarantee is therefore applied where
/// the row is drawn: while the page lives, a control glyph whose
/// color has no contrast against the page's own gradient background
/// is raised to white, the color the page already uses for its
/// header and footer. Readable controls are left exactly as they
/// are — the active mic already carries the Sing text color — a
/// glyph sitting on a light chip fill keeps its dark color, and an
/// override is handed back when the page's background stops being
/// dark, so the non-Sing view keeps Spotify's own colors. Like the
/// card's GradientWatch, a watch re-checks between layouts: the
/// row's colors are (re)applied by binders whose updates do not lay
/// the page out.
@available(iOS 26.0, *)
enum FullscreenControls {
    static let meter = PerfMeter("Glass][FullscreenControls")
    private static var watchKey: UInt8 = 0
    private static var overridesKey: UInt8 = 0
    private static var loggedKey: UInt8 = 0

    private final class Watch {
        weak var page: UIView?
        private var timer: Timer?

        init(page: UIView) { self.page = page }

        func start() {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self, let page = self.page else { self?.stop(); return }
                guard page.window != nil else { return }
                FullscreenControls.ensureVisible(in: page)
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        deinit { timer?.invalidate() }
    }

    private final class Override {
        weak var view: UIView?
        let color: UIColor
        let isLabelText: Bool

        init(view: UIView, color: UIColor, isLabelText: Bool) {
            self.view = view
            self.color = color
            self.isLabelText = isLabelText
        }
    }

    private final class OverrideBox {
        var entries: [ObjectIdentifier: Override] = [:]
    }

    static func style(_ page: UIView) {
        ensureVisible(in: page)
        let watch: Watch
        if let existing = objc_getAssociatedObject(page, &watchKey) as? Watch {
            watch = existing
        } else {
            watch = Watch(page: page)
            objc_setAssociatedObject(page, &watchKey, watch, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        watch.start()
    }

    static func ensureVisible(in page: UIView) {
        let box = overrideBox(in: page)
        guard let background = pageBackground(in: page), luminance(of: background) <= 0.10,
              let controls = findControls(in: page), !controls.isHidden else {
            restore(box)
            return
        }
        var queue = [controls]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue += view.subviews
            guard view is UIButton || view is UIImageView || view is UILabel, !view.isHidden else { continue }
            let id = ObjectIdentifier(view)
            if box.entries[id] != nil {
                if color(of: view) == .white { continue }
                // The client recolored the view after our override;
                // its color is authoritative again, so drop the
                // record without restoring over it and judge the new
                // color on its own below.
                box.entries[id] = nil
            }
            guard !sitsOnLightFill(view, within: controls) else { continue }
            guard let color = color(of: view), contrast(color, background) < 2.0 else { continue }
            box.entries[id] = Override(view: view, color: color, isLabelText: view is UILabel)
            setColor(.white, on: view)
            if objc_getAssociatedObject(page, &loggedKey) == nil {
                objc_setAssociatedObject(page, &loggedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                eeveeLog("[EeveeSpotify][Glass] Fullscreen controls raised to white: %@ color %@ on background %@",
                         NSStringFromClass(type(of: view)), hex(color), hex(background))
            }
        }
    }

    private static func overrideBox(in page: UIView) -> OverrideBox {
        if let box = objc_getAssociatedObject(page, &overridesKey) as? OverrideBox { return box }
        let box = OverrideBox()
        objc_setAssociatedObject(page, &overridesKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return box
    }

    private static func restore(_ box: OverrideBox) {
        for (id, entry) in Array(box.entries) {
            if let view = entry.view, color(of: view) == .white {
                setColor(entry.color, on: view)
            }
            box.entries[id] = nil
        }
    }

    private static func color(of view: UIView) -> UIColor? {
        if let label = view as? UILabel { return label.textColor }
        return view.tintColor
    }

    private static func setColor(_ color: UIColor, on view: UIView) {
        if let label = view as? UILabel {
            label.textColor = color
        } else {
            view.tintColor = color
        }
    }

    /// The page's own background: the bottom-most gradient sublayer
    /// covering the page, read the way PlayerLyricsCard.gradientTint
    /// reads the card's — the fullscreen page is built the same way
    /// (its own BackgroundModel + gradientLayer), and GlassLyricsPage
    /// never strips the page's gradient.
    private static func pageBackground(in page: UIView) -> UIColor? {
        if let sublayers = page.layer.sublayers {
            for layer in sublayers {
                guard let gradient = layer as? CAGradientLayer,
                      let colors = gradient.colors as? [CGColor],
                      let first = colors.first, let last = colors.last,
                      covers(gradient, in: page) else { continue }
                return blended(UIColor(cgColor: first), UIColor(cgColor: last))
            }
        }
        if let background = page.backgroundColor ?? page.layer.backgroundColor.map({ UIColor(cgColor: $0) }) {
            return background
        }
        return nil
    }

    private static func covers(_ layer: CALayer, in page: UIView) -> Bool {
        let bounds = page.bounds
        let pageArea = bounds.width * bounds.height
        return pageArea > 0
            && layer.frame.width >= bounds.width * 0.8
            && layer.frame.width * layer.frame.height >= pageArea * 0.6
    }

    private static func findControls(in page: UIView) -> UIView? {
        var queue = [page]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue += view.subviews
            let name = NSStringFromClass(type(of: view))
            if name.contains("Lyrics_FullscreenElementPageImpl") && name.hasSuffix("ControlsView") {
                return view
            }
        }
        return nil
    }

    /// A glyph drawn on a light chip fill is readable whatever the
    /// page behind it does; leave it (and its fill) alone.
    private static func sitsOnLightFill(_ view: UIView, within controls: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            for color in [candidate.backgroundColor, candidate.layer.backgroundColor.map({ UIColor(cgColor: $0) })] {
                if let color, alpha(of: color) >= 0.5, luminance(of: color) > 0.3 { return true }
            }
            if candidate === controls { break }
            current = candidate.superview
        }
        return false
    }

    private static func blended(_ first: UIColor, _ last: UIColor) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard first.getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              last.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else { return first }
        return UIColor(red: (r1 + r2) / 2, green: (g1 + g2) / 2, blue: (b1 + b2) / 2, alpha: 1)
    }

    private static func alpha(of color: UIColor) -> CGFloat {
        var white: CGFloat = 0, alpha: CGFloat = 0
        if color.getWhite(&white, alpha: &alpha) { return alpha }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &alpha) else { return 0 }
        return alpha
    }

    private static func luminance(of color: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return 1 }
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    private static func contrast(_ first: UIColor, _ second: UIColor) -> CGFloat {
        let l1 = luminance(of: first), l2 = luminance(of: second)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "n/a" }
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

class FullscreenControlsHook: ClassHook<UIView> {
    typealias Group = PlayerLyricsCardGroup
    static let targetName = "_TtC32Lyrics_FullscreenElementPageImpl14FullscreenView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard #available(iOS 26.0, *) else { return }
        FullscreenControls.meter.measure { FullscreenControls.style(target) }
    }
}
