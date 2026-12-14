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
    private static let artworkRadius: CGFloat = 12
    private static var backdropKey: UInt8 = 0
    private static var strippedKey: UInt8 = 0
    private static var timesKey: UInt8 = 0
    private static weak var backdrop: CoverBackdrop?
    private static weak var cover: UIImage?
    private static var restripUntil: CFTimeInterval = 0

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
        guard (objc_getAssociatedObject(plane, &strippedKey) as? Int) != count || CACurrentMediaTime() < restripUntil else { return }
        objc_setAssociatedObject(plane, &strippedKey, count, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        for sub in plane.subviews where sub !== view { sub.eeveeStripBackgrounds() }
    }

    private static func backdropView(in plane: UIView) -> CoverBackdrop {
        if let existing = objc_getAssociatedObject(plane, &backdropKey) as? CoverBackdrop { return existing }
        let intercepted = EeveeInterceptBackground(plane) { _ in }
        let view = CoverBackdrop(alwaysDark: true)
        view.show(cover)
        backdrop = view
        objc_setAssociatedObject(plane, &backdropKey, view, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if !intercepted { eeveeLog("[EeveeSpotify][Player] Backdrop album color intercept FAILED") }
        return view
    }

    static func follow(_ list: UIScrollView) {
        let middle = list.contentOffset.x + list.bounds.width / 2
        var found: UIImage?
        var widest: CGFloat = 200
        for cell in list.subviews where cell.frame.minX <= middle && middle <= cell.frame.maxX {
            var queue = [cell]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                queue += view.subviews
                if let image = view as? UIImageView, let picture = image.image, image.bounds.width > widest {
                    widest = image.bounds.width
                    found = picture
                }
            }
        }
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
        PlayerBackdrop.meter.measure { PlayerBackdrop.follow(target) }
    }
}

class PlayerArtworkHook: ClassHook<UIView> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard PlayerPlacement.contains(target) else { return }
        PlayerBackdrop.styleArtwork(target)
    }
}

class PlayerDurationHook: ClassHook<UIViewController> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl19DurationElementUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        PlayerBackdrop.monospaceTimes(target)
        ChapterRiseProbe.sample(in: target.viewIfLoaded)
    }
}

/// Diagnostic for the report of a podcast chapter title rising
/// forever beneath the progress bar (upstream issue #353). No
/// Eevee code moves NPV labels cumulatively — the backdrop frame
/// assignment and the monospace time font are both idempotent —
/// so the mechanism cannot be identified from code alone. This
/// probe watches the labels inside the duration unit (progress
/// bar, times, chapter title) and logs any label whose text is
/// unchanged while its window position keeps moving up, with the
/// label's class, font and frame, so one reproduction in a debug
/// log identifies the moving view and whether Eevee's font swap
/// touched it. Sampling is throttled and logging is capped; it
/// changes no layout.
enum ChapterRiseProbe {
    private struct Seen {
        var text: String
        var minY: CGFloat
        var fontSize: CGFloat
        var logged: Int
    }

    private static var seen: [ObjectIdentifier: Seen] = [:]
    private static var lastSample: CFTimeInterval = 0
    private static var totalLogs = 0

    static func sample(in host: UIView?) {
        guard let host, host.window != nil else { return }
        let now = CACurrentMediaTime()
        guard now - lastSample >= 2 else { return }
        lastSample = now
        if seen.count > 128 { seen.removeAll() }

        var queue = [host]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue += view.subviews
            guard let label = view as? UILabel, !label.isHidden,
                  let text = label.text, !text.isEmpty else { continue }
            let frame = label.convert(label.bounds, to: nil)
            let id = ObjectIdentifier(label)
            guard var previous = seen[id] else {
                seen[id] = Seen(text: text, minY: frame.minY,
                                fontSize: label.font.pointSize, logged: 0)
                continue
            }
            defer { seen[id] = previous }
            if previous.text != text {
                previous = Seen(text: text, minY: frame.minY,
                                fontSize: label.font.pointSize, logged: 0)
                continue
            }
            let rise = previous.minY - frame.minY
            previous.minY = frame.minY
            previous.fontSize = label.font.pointSize
            guard rise > 2, previous.logged < 6, totalLogs < 40 else { continue }
            previous.logged += 1
            totalLogs += 1
            eeveeLog("[EeveeSpotify][ChapterRise] %@ \"%@\" rose %.1fpt to y=%.1f font=%.1f%@ frame=%@ unit=%@",
                     NSStringFromClass(type(of: label)),
                     String(text.prefix(24)),
                     Double(rise), Double(frame.minY),
                     Double(label.font.pointSize),
                     label.font.fontName.contains("Mono") ? " mono" : "",
                     NSCoder.string(for: frame),
                     NSCoder.string(for: host.convert(host.bounds, to: nil)))
        }
    }
}

// MARK: Lyrics card

/// A user-picked surface background (card / fullscreen) as a pane
/// tint, read live from the settings so a change reaches the
/// surface already on screen. Same 0.5 alpha the palette tint
/// uses: the pick leads, the player backdrop still shows through
/// the glass, and the payload's text colors — resolved against
/// the palette background — stay as readable as they were.
@available(iOS 26.0, *)
private func surfaceBackgroundTint(_ hex: String?) -> UIColor? {
    guard let hex, let argb = LyricsColorResolver.parseHex(hex) else { return nil }
    return UIColor(
        red: CGFloat((argb >> 16) & 0xFF) / 255,
        green: CGFloat((argb >> 8) & 0xFF) / 255,
        blue: CGFloat(argb & 0xFF) / 255,
        alpha: 0.5
    )
}

@available(iOS 26.0, *)
enum PlayerLyricsCard {
    static let meter = PerfMeter("Glass][LyricsCard")
    private static var paneKey: UInt8 = 0
    private static var strippedCardKey: UInt8 = 0
    private static var tintKey: UInt8 = 0
    private static var watchKey: UInt8 = 0
    private static weak var currentCard: UIView?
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
    /// held (or did not yet hold) at first layout: the card showed
    /// with no tint (its own background stripped, the pane untinted)
    /// until the NPV was closed and reopened enough times for a
    /// layout to land after the colors did, and a settings change
    /// never reached a card already on screen. The watch closes
    /// both gaps: while the card is on screen it re-reads twice a
    /// second, which also picks up a gradient layer materialized
    /// after the strip ran and a background pick changed in
    /// settings. The cost per tick is one sublayer scan of one
    /// card, and ticks do no work off screen.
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
        currentCard = card
        LyricsColorsChangeObserver.registerIfNeeded()
        stripOncePerCard(in: cell, card: card)

        let glass = GlassKit.pane(in: cell, key: UnsafeRawPointer(&paneKey))
        if glass.frame != cell.bounds {
            glass.frame = cell.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            glass.cornerConfiguration = .uniformCorners(radius: .fixed(16))
        }
        applyTint(card: card, cell: cell)
        LyricsTextRecolorView.apply(in: card)
        watch(card)
    }

    /// The watch's re-read: the same tint the next layout would
    /// apply, plus the strip's layer hiding for a gradient that
    /// appeared after the strip ran (see GradientWatch).
    static func refresh(_ card: UIView) {
        guard let cell = cell(of: card), cell.bounds.height >= 40 else { return }
        hideUnhiddenCardGradients(of: card)
        applyTint(card: card, cell: cell)
        LyricsTextRecolorView.apply(in: card)
    }

    /// A lyrics color settings change: re-tint the card on screen
    /// now rather than at the watch's next tick.
    static func refreshCurrent() {
        if let currentCard { refresh(currentCard) }
    }

    private static func cell(of card: UIView) -> UIView? {
        guard let cellClass else { return nil }
        var ancestor = card.superview
        while let view = ancestor, !view.isKind(of: cellClass) { ancestor = view.superview }
        return ancestor
    }

    private static func applyTint(card: UIView, cell: UIView) {
        // A picked card background wins over the palette gradient;
        // it is read on every apply, so changing or clearing the
        // pick in settings reaches the card already on screen.
        if let picked = surfaceBackgroundTint(UserDefaults.lyricsColors.cardBackgroundOverride) {
            GlassKit.tint(GlassKit.pane(in: cell, key: UnsafeRawPointer(&paneKey)), picked)
            return
        }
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
    /// layer). The previous code scanned the cell once for an
    /// opaque `layer.backgroundColor` and intercepted it: the only
    /// match that scan could ever land was the Element_List cell
    /// itself, whose background color is list dressing, not the
    /// palette — and once that cell was intercepted its layer read
    /// transparent forever, so the tint froze at that first
    /// non-palette color (or at nothing, when no subview was opaque
    /// yet at first layout) while the palette went to the gradient,
    /// invisible to the scan. Returning to a track, or changing the
    /// color settings, therefore kept showing the first colors the
    /// cell ever had. The fullscreen page is built the same way
    /// (its own BackgroundModel + gradientLayer); its color
    /// survives because GlassLyricsPage never strips the page's
    /// gradient.
    ///
    /// So the tint is read from the gradient itself: the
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
    /// (The previous gate was once per cell, so a recreated card in
    /// a reused cell was never stripped and its gradient rendered
    /// over the pane with the previous track's colors.)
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

/// Re-applying a lyrics color settings change to the text Spotify
/// already rendered. Spotify caches the delivered payload per
/// track, so the playing / cached / returned-to track's line
/// labels keep the delivered text colors until a re-request that
/// returning to the track does not trigger (device-confirmed
/// 2026-12-14). The delivered palette is remembered
/// (LyricsDeliveredColors); labels still carrying its line/active
/// colors are remapped to what the current settings resolve to.
/// Runs on the card's layout/watch refresh and the page's
/// layout/watch refresh, so it also catches Spotify re-coloring
/// labels from its cached model as the active line advances, and
/// a cached track's surfaces being rebuilt on return.
@available(iOS 26.0, *)
enum LyricsTextRecolorView {
    private static var loggedKey: String?

    static func apply(in root: UIView) {
        let trackId = KaraokePlaybackTracker.shared.currentTrackId()
            ?? KaraokePlaybackTracker.shared.playerReportedTrackId()
        applyDuetAlignment(in: root, trackId: trackId)
        let settings = UserDefaults.lyricsColors
        guard let recolor = LyricsDeliveredColors.textRecolor(
            trackId: trackId, settings: settings) else { return }
        var changed = 0
        var queue = [root]
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            queue += view.subviews
            guard let label = view as? UILabel else { continue }
            if let attributed = label.attributedText, attributed.length > 0 {
                if let remapped = remapped(attributed, with: recolor, trait: label.traitCollection) {
                    label.attributedText = remapped
                    changed += 1
                }
            } else if let color = label.textColor,
                      let mapped = mappedColor(color, with: recolor, trait: label.traitCollection) {
                label.textColor = mapped
                changed += 1
            }
        }
        guard changed > 0 else { return }
        LyricsDeliveredColors.noteViewApplied(trackId: trackId, settings: settings)
        let key = "\(trackId ?? "?"):\(recolor.target.line):\(recolor.target.activeLine)"
        if loggedKey != key {
            loggedKey = key
            eeveeLog("[EeveeSpotify][Glass] Lyrics text recolored on cached payload: %d labels", changed)
        }
    }

    /// Duet left/right on Spotify's own lyrics card/page. The
    /// delivered protobuf cannot carry singer sides, but the
    /// karaoke store holds them (TTML/Spicy): match each rendered
    /// label's text against the store's lines and set its
    /// alignment — lead leading, other singer trailing, group
    /// centered. A text sung by both sides is ambiguous and left
    /// alone. Runs with the recolor watch, so labels Spotify
    /// rebuilds as lines advance are re-aligned.
    private static var duetLogKey: String?

    private static func applyDuetAlignment(in root: UIView, trackId: String?) {
        // One log line per distinct outcome, so a single device log
        // separates "TTML never reached the store" (no entry /
        // opposite=0) from "store has sides but labels do not match"
        // (matched=0) from "matched and applied" (applied>0) — the
        // 2026-12-14 device report "card does not split" had none of
        // these, so the failing stage was not identifiable.
        func logOnce(_ message: String) {
            let key = "\(trackId ?? "?")|\(message)"
            guard duetLogKey != key else { return }
            duetLogKey = key
            eeveeLog("[EeveeSpotify][Glass] Duet alignment \(trackId ?? "?"): \(message)")
        }
        guard UserDefaults.karaokeOptions.duetAlignment else {
            logOnce("skipped, duetAlignment setting off")
            return
        }
        guard let trackId else {
            logOnce("skipped, no current track id")
            return
        }
        guard let karaoke = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) else {
            logOnce("skipped, karaoke store empty for track")
            return
        }
        let oppositeCount = karaoke.lines.filter { $0.isOppositeAligned == true }.count
        guard oppositeCount > 0 else {
            logOnce("skipped, store has no opposite lines (\(karaoke.metadataSummary))")
            return
        }
        func normalize(_ text: String) -> String {
            text.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        var sides: [String: NSTextAlignment] = [:]
        var ambiguous = Set<String>()
        for line in karaoke.lines {
            let key = normalize(line.plainText)
            guard !key.isEmpty else { continue }
            let side: NSTextAlignment = line.isGroupAgent == true ? .center
                : (line.isOppositeAligned == true ? .right : .left)
            if let existing = sides[key], existing != side {
                ambiguous.insert(key)
            } else {
                sides[key] = side
            }
        }
        var labels = 0, matched = 0, ambiguousHits = 0, applied = 0, alreadyAligned = 0
        var queue = [root]
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            queue += view.subviews
            guard let label = view as? UILabel,
                  let text = label.text, !text.isEmpty else { continue }
            labels += 1
            let key = normalize(text)
            guard let side = sides[key] else { continue }
            if ambiguous.contains(key) { ambiguousHits += 1; continue }
            matched += 1
            // Alignment is invisible when the label's frame hugs its
            // text (leading-anchored, content-sized): widen it to
            // its superview so leading/trailing/center can show.
            // Spotify's next layout may restore the frame; the
            // watch re-applies this on its tick.
            if let superview = label.superview, superview.bounds.width > 0,
               label.frame.width < superview.bounds.width * 0.85 {
                let inset = min(label.frame.minX,
                                max(superview.bounds.width - label.frame.maxX, 0))
                label.frame = CGRect(x: inset, y: label.frame.minY,
                                     width: superview.bounds.width - inset * 2,
                                     height: label.frame.height)
            }
            guard label.textAlignment != side else { alreadyAligned += 1; continue }
            label.textAlignment = side
            applied += 1
            if let attributed = label.attributedText, attributed.length > 0 {
                let mutable = NSMutableAttributedString(attributedString: attributed)
                // Keep Spotify's paragraph attributes (line spacing
                // etc.); only the alignment changes.
                let existing = attributed.attribute(
                    .paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                let style = (existing?.mutableCopy() as? NSMutableParagraphStyle)
                    ?? NSMutableParagraphStyle()
                style.alignment = side
                mutable.addAttribute(.paragraphStyle, value: style,
                                     range: NSRange(location: 0, length: mutable.length))
                label.attributedText = mutable
            }
        }
        logOnce("opposite=\(oppositeCount) labels=\(labels) matched=\(matched) "
            + "ambiguous=\(ambiguousHits) applied=\(applied) already=\(alreadyAligned) "
            + "root=\(NSStringFromClass(type(of: root)))")
    }

    private static func remapped(_ attributed: NSAttributedString,
                                 with recolor: LyricsColorResolver.TextRecolor,
                                 trait: UITraitCollection) -> NSAttributedString? {
        var result: NSMutableAttributedString?
        attributed.enumerateAttribute(
            .foregroundColor, in: NSRange(location: 0, length: attributed.length)
        ) { value, range, _ in
            guard let color = value as? UIColor,
                  let mapped = mappedColor(color, with: recolor, trait: trait) else { return }
            if result == nil { result = NSMutableAttributedString(attributedString: attributed) }
            result?.addAttribute(.foregroundColor, value: mapped, range: range)
        }
        return result
    }

    private static func mappedColor(_ color: UIColor,
                                    with recolor: LyricsColorResolver.TextRecolor,
                                    trait: UITraitCollection) -> UIColor? {
        let resolved = color.resolvedColor(with: trait)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard resolved.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        let argb = UInt32(min(max(a, 0), 1) * 255) << 24
            | UInt32(min(max(r, 0), 1) * 255) << 16
            | UInt32(min(max(g, 0), 1) * 255) << 8
            | UInt32(min(max(b, 0), 1) * 255)
        guard let mapped = recolor.remapped(argb) else { return nil }
        return UIColor(
            red: CGFloat((mapped >> 16) & 0xFF) / 255,
            green: CGFloat((mapped >> 8) & 0xFF) / 255,
            blue: CGFloat(mapped & 0xFF) / 255,
            alpha: CGFloat((mapped >> 24) & 0xFF) / 255)
    }
}

// MARK: Lyrics page

@available(iOS 26.0, *)
enum GlassLyricsPage {
    static let meter = PerfMeter("Glass][LyricsPage")
    private static var paneKey: UInt8 = 0
    private static var tintKey: UInt8 = 0
    private static weak var currentPage: UIView?

    static func style(_ page: UIView) {
        guard page.bounds.height >= 200 else { return }
        currentPage = page
        LyricsColorsChangeObserver.registerIfNeeded()
        if objc_getAssociatedObject(page, &paneKey) == nil {
            let intercepted = EeveeInterceptBackground(page) { [weak page] color in
                // Same reasoning as the lyrics card: the page's own
                // (payload) background color must lead over the player
                // backdrop, or custom colors never show here either.
                // Kept per page, not in a shared static: a reused
                // page must not inherit the previous track's tint.
                guard let page else { return }
                objc_setAssociatedObject(page, &tintKey, color.withAlphaComponent(0.5),
                                         .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                applyTint(page)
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
        if glass.frame != page.bounds {
            glass.frame = page.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        applyTint(page)
        LyricsTextRecolorView.apply(in: page)
        watch(page)
    }

    /// Between layouts, Spotify re-colors line labels from its
    /// cached payload as the active line advances; without a
    /// periodic re-apply, a settings change would hold only until
    /// the next line change painted the delivered colors back.
    /// Same cadence and cost shape as the card's GradientWatch.
    private final class PageWatch {
        weak var page: UIView?
        private var timer: Timer?
        init(page: UIView) { self.page = page }
        func start() {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self, let page = self.page else { self?.stop(); return }
                guard page.window != nil else { return }
                GlassLyricsPage.applyTint(page)
                LyricsTextRecolorView.apply(in: page)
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

    private static var watchKey: UInt8 = 0

    private static func watch(_ page: UIView) {
        let watch: PageWatch
        if let existing = objc_getAssociatedObject(page, &watchKey) as? PageWatch {
            watch = existing
        } else {
            watch = PageWatch(page: page)
            objc_setAssociatedObject(page, &watchKey, watch, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        watch.start()
    }

    /// A lyrics color settings change: re-tint the page on screen
    /// now. The picked fullscreen background is read live in
    /// applyTint, so changing or clearing it applies immediately
    /// instead of at the next presentation.
    static func refreshCurrent() {
        if let currentPage {
            applyTint(currentPage)
            LyricsTextRecolorView.apply(in: currentPage)
        }
    }

    private static func applyTint(_ page: UIView) {
        guard let glass = objc_getAssociatedObject(page, &paneKey) as? UIVisualEffectView else { return }
        let picked = surfaceBackgroundTint(UserDefaults.lyricsColors.fullscreenBackgroundOverride)
        let palette = objc_getAssociatedObject(page, &tintKey) as? UIColor
        GlassKit.tint(glass, picked ?? palette)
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

/// Lyrics color settings changed: the card and page already on
/// screen re-tint immediately. Registered once, from the first
/// card/page layout (the surfaces it refreshes only exist then).
@available(iOS 26.0, *)
enum LyricsColorsChangeObserver {
    private static var registered = false

    static func registerIfNeeded() {
        guard !registered else { return }
        registered = true
        NotificationCenter.default.addObserver(
            forName: .eeveeLyricsColorsChanged, object: nil, queue: .main
        ) { _ in
            PlayerLyricsCard.refreshCurrent()
            GlassLyricsPage.refreshCurrent()
        }
    }
}
