import Foundation

struct LyricsLineDto {
    var content: String
    var offsetMs: Int?
    /// Syllable timing for this line, when the producing fetch had it
    /// — the same syllables the custom lyrics view shows, in the
    /// shared KaraokeSyllableDto form. Carried so the native response
    /// can serve them as LyricsLine syllables (real schema field 3);
    /// the conversion in LyricsDto.toSpotifyLyricsData re-validates
    /// them against the line's text before anything is emitted, so a
    /// line whose syllables do not provably tile its text simply
    /// serves without them.
    var syllables: [KaraokeSyllableDto]? = nil
}

extension LyricsLineDto: Codable {}
