import Foundation

struct LrclibSong: Decodable {
    /// The record's title, artist credit and duration, decoded so a
    /// returned record can be verified against the query before its
    /// lyrics are served (see LrclibLyricsRepository.getRecord).
    /// Optional only because a mirror that omits them must fail
    /// verification, not decoding: while `name` and `instrumental`
    /// were non-optional, one record omitting either failed the
    /// whole decode — and, in an /api/search response, every other
    /// record with it (full-sweep, 2026-12-09).
    var name: String?
    var artistName: String?
    var duration: Double?
    var plainLyrics: String?
    var syncedLyrics: String?
    /// Whether the record is an instrumental. Optional for the same
    /// reason as `name`: a record that omits it is treated as not
    /// known to be instrumental, and its (absent) lyrics fields
    /// decide the outcome exactly as an explicit false would.
    var instrumental: Bool?
    /// Whether the record carries per-word timings. They are not in
    /// `syncedLyrics` (always line-level LRC) but in the Lyricsfile
    /// below. Optional because older mirrors may not serve the fields.
    var hasWordSync: Bool?
    /// The record's Lyricsfile: a YAML document whose lines carry
    /// start/end times and per-word start times.
    var lyricsfile: String?
}