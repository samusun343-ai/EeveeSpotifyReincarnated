import Foundation

struct GeniusHit: Decodable {
    /// Optional: a hit entry without a result must not fail the
    /// whole search response's decode — it is simply not a song the
    /// search can offer (full-sweep, 2026-12-09).
    var result: GeniusHitResult?
}