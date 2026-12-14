import Foundation

enum KaraokeTextAlignment: String, Codable, CaseIterable {
    case leading
    case center
    case trailing

    var displayName: String {
        "karaoke_alignment_\(rawValue)".localized
    }
}

struct KaraokeOptions: Codable, Hashable {
    var textAlignment: KaraokeTextAlignment = .center
    var reversedDirection = false
    var enabled = true
    var blurIntensity: Double = 1.5
    /// Word-synced highlighting inside the line-based view: when
    /// the lyrics carry real syllable timing, the sung part of the
    /// active line takes the active-line color and the rest stays
    /// in the line color, so the current word is visible by color
    /// while lines still display as lines. Off renders the active
    /// line uniformly (line sync) even when word timing exists.
    /// Line-only sources have no staggered syllable timing, so
    /// they fall back to the uniform line either way.
    var wordSyncHighlight = true
    /// TTML duet display: the other singer's lines align to the
    /// opposite side, group lines stay centered.
    var duetAlignment = true
    /// Background vocals (x-bg) as a smaller sub-line.
    var backgroundVocals = true
    /// Section headings (Verse / Chorus / ...) from songPart.
    var songPartHeadings = true
    /// Per-line translation / transliteration under the line.
    var lineTranslation = true

    init(textAlignment: KaraokeTextAlignment = .center, reversedDirection: Bool = false, enabled: Bool = true, blurIntensity: Double = 1.5, wordSyncHighlight: Bool = true, duetAlignment: Bool = true, backgroundVocals: Bool = true, songPartHeadings: Bool = true, lineTranslation: Bool = true) {
        self.textAlignment = textAlignment
        self.reversedDirection = reversedDirection
        self.enabled = enabled
        self.blurIntensity = blurIntensity
        self.wordSyncHighlight = wordSyncHighlight
        self.duetAlignment = duetAlignment
        self.backgroundVocals = backgroundVocals
        self.songPartHeadings = songPartHeadings
        self.lineTranslation = lineTranslation
    }

    private enum CodingKeys: String, CodingKey {
        case textAlignment, reversedDirection, enabled, blurIntensity, wordSyncHighlight
        case duetAlignment, backgroundVocals, songPartHeadings, lineTranslation
    }

    // Settings saved before these fields existed must keep decoding.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        textAlignment = try container.decodeIfPresent(KaraokeTextAlignment.self, forKey: .textAlignment) ?? .center
        reversedDirection = try container.decodeIfPresent(Bool.self, forKey: .reversedDirection) ?? false
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        blurIntensity = try container.decodeIfPresent(Double.self, forKey: .blurIntensity) ?? 1.5
        wordSyncHighlight = try container.decodeIfPresent(Bool.self, forKey: .wordSyncHighlight) ?? true
        duetAlignment = try container.decodeIfPresent(Bool.self, forKey: .duetAlignment) ?? true
        backgroundVocals = try container.decodeIfPresent(Bool.self, forKey: .backgroundVocals) ?? true
        songPartHeadings = try container.decodeIfPresent(Bool.self, forKey: .songPartHeadings) ?? true
        lineTranslation = try container.decodeIfPresent(Bool.self, forKey: .lineTranslation) ?? true
    }
}
