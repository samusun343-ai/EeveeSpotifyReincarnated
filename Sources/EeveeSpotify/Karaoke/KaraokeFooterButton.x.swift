import Orion
import UIKit

struct KaraokeFooterGroup: HookGroup {}

extension Notification.Name {
    static let eeveeKaraokeLyricsChanged = Notification.Name("EeveeKaraokeLyricsChanged")
}

class KaraokeFooterUnitHook: ClassHook<UIViewController> {
    typealias Group = KaraokeFooterGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl18FooterElementsUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard #available(iOS 15.0, *), let root = target.viewIfLoaded else { return }
        KaraokeFooterButton.meter.measure { KaraokeFooterButton.attach(to: root) }
    }
}

@available(iOS 15.0, *)
enum KaraokeFooterButton {
    static let meter = PerfMeter("Karaoke][FooterButton")

    private static let button: UIButton = {
        var config: UIButton.Configuration
        if #available(iOS 26.0, *), KaraokeGlass.isEnabled {
            config = .glass()
        } else {
            config = .plain()
            config.background.backgroundColor = UIColor(white: 1, alpha: 0.15)
        }
        config.title = "karaoke_word_synced_button".localized
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            return attributes
        }
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        let button = UIButton(configuration: config)
        button.overrideUserInterfaceStyle = .dark
        button.addAction(UIAction { _ in KaraokeOverlayPresenter.present() }, for: .primaryActionTriggered)
        return button
    }()

    private static let observer = NotificationCenter.default.addObserver(
        forName: .eeveeKaraokeLyricsChanged, object: nil, queue: .main
    ) { _ in update() }

    private static weak var row: UIStackView?
    private static var lastOccupiedSignature = ""

    static func attach(to root: UIView) {
        _ = observer
        if row?.isDescendant(of: root) != true {
            row = root.eeveeFirst(UIStackView.self, where: { $0.arrangedSubviews.count >= 2 })
        }
        guard let row else { return }
        let rowFrame = row.convert(row.bounds, to: root)
        if button.superview !== root { root.addSubview(button) }
        else if root.subviews.last !== button { root.bringSubviewToFront(button) }
        let size = button.intrinsicContentSize
        // Centered on the footer row, unless the footer's own
        // content occupies the center — with a Bluetooth/AirPlay
        // device connected, Spotify shows the device name in this
        // band and the button used to sit on top of it. The device
        // display is not necessarily an arranged subview of the
        // stack row found above (device-verified 2026-12-15: the
        // button still covered the device name), so scan every
        // visible leaf view in the footer band, wherever it lives
        // in the hierarchy. Then take the widest free gap; if none
        // fits, sit above the row.
        var occupied: [CGRect] = []
        var occupiedNames: [String] = []
        func scan(_ view: UIView) {
            for sub in view.subviews {
                if sub === button || sub.isHidden || sub.alpha <= 0.01 { continue }
                let frame = sub.convert(sub.bounds, to: root)
                let inBand = frame.width > 0 && frame.height > 0
                    && frame.minY < rowFrame.maxY && frame.maxY > rowFrame.minY
                let visibleChildren = sub.subviews.filter { !$0.isHidden && $0.alpha > 0.01 }
                if inBand && (visibleChildren.isEmpty || sub is UILabel || sub is UIButton || sub is UIImageView) {
                    // Full-width containers are layout, not content.
                    if frame.width < root.bounds.width * 0.9 {
                        occupied.append(frame)
                        occupiedNames.append(String(describing: type(of: sub)))
                    }
                }
                scan(sub)
            }
        }
        scan(root)
        occupied.sort { $0.minX < $1.minX }
        let signature = occupied.map { "\(Int($0.minX))-\(Int($0.maxX))" }.joined(separator: ",")
        if signature != lastOccupiedSignature {
            lastOccupiedSignature = signature
            eeveeLog("[EeveeSpotify][Karaoke] Footer band occupied=%@ views=%@ row=%@",
                     signature, occupiedNames.joined(separator: ","),
                     NSCoder.string(for: rowFrame))
        }
        var gaps: [(x: CGFloat, width: CGFloat)] = []
        var cursor = root.bounds.minX + 8
        for frame in occupied {
            if frame.minX > cursor { gaps.append((cursor, frame.minX - cursor)) }
            cursor = max(cursor, frame.maxX)
        }
        if root.bounds.maxX - 8 > cursor {
            gaps.append((cursor, root.bounds.maxX - 8 - cursor))
        }
        let centerX = root.bounds.midX
        let fitting = gaps.filter { $0.width >= size.width + 8 }
        let frame: CGRect
        if let gap = fitting.first(where: { $0.x <= centerX && centerX <= $0.x + $0.width })
            ?? fitting.max(by: { $0.width < $1.width }) {
            let x = min(max(centerX - size.width / 2, gap.x + 4), gap.x + gap.width - size.width - 4)
            frame = CGRect(x: x, y: rowFrame.midY - size.height / 2, width: size.width, height: size.height)
        } else {
            frame = CGRect(
                x: centerX - size.width / 2,
                y: max(root.bounds.minY, rowFrame.minY - size.height - 8),
                width: size.width, height: size.height
            )
        }
        if button.frame != frame { button.frame = frame }
        update()
    }

    private static func update() {
        button.isHidden = !KaraokeOverlayPresenter.isAvailableForCurrentTrack()
    }
}

func activateKaraokeFooterButton() {
    guard #available(iOS 15.0, *), UserDefaults.customLyricsViewSourceAllowed else { return }
    let start = CFAbsoluteTimeGetCurrent()
    guard NSClassFromString(KaraokeFooterUnitHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Karaoke] Footer button skipped: footer unit missing")
        return
    }
    KaraokeFooterGroup().activate()
    eeveeLog("[EeveeSpotify][Karaoke] Footer button active (%.2f ms)", (CFAbsoluteTimeGetCurrent() - start) * 1000)
}
