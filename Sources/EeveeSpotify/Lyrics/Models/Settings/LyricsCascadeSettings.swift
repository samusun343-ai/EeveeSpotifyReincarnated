import Foundation

/// One source the lyrics cascade can consult: Spotify's own
/// lyrics, or one of the providers. Spotify's lyrics are a member
/// of the cascade's list like any other source — they can be
/// disabled and moved down the order, and they take part only
/// where the user places them: there is no default order, and
/// until the user stores an arrangement of their own the only
/// source switched on is the selected one (see
/// `LyricsCascadeSettings.unconfiguredArrangement`). (The fork's
/// earlier design fixed Spotify's response as an immovable
/// layer 0; the user replaced that policy on 2026-12-03 with a
/// fully user-ordered list, and abolished the derived default
/// order the same day, see design.md §11.)
enum LyricsCascadeSource: String, Codable, CaseIterable, Hashable {
    case official
    case spicylyrics
    case lrclib
    case lrcRed
    case liriQo
    case genius
    case petit

    /// The provider this entry consults; nil for Spotify's own
    /// lyrics, whose answer is the genuine response itself rather
    /// than a fetch.
    var provider: LyricsSource? {
        switch self {
        case .official: return nil
        case .spicylyrics: return .spicylyrics
        case .lrclib: return .lrclib
        case .lrcRed: return .lrcRed
        case .liriQo: return .liriQo
        case .genius: return .genius
        case .petit: return .petit
        }
    }

    /// The cascade entry for a provider; the non-replacing
    /// "source" (Spotify, `LyricsSource.notReplaced`) has no entry
    /// of its own — Spotify's own lyrics are `.official`.
    static func entry(for provider: LyricsSource) -> LyricsCascadeSource? {
        switch provider {
        case .spicylyrics: return .spicylyrics
        case .lrclib: return .lrclib
        case .lrcRed: return .lrcRed
        case .liriQo: return .liriQo
        case .genius: return .genius
        case .petit: return .petit
        case .notReplaced: return nil
        }
    }
}

/// The lyrics cascade's user-facing configuration: whether it
/// runs at all, the order its sources are consulted in, and which
/// of them are switched off. The order is over every cascade
/// source (Spotify's own lyrics included); a disabled source
/// keeps its place in the order, so re-enabling it restores the
/// arrangement the user left. Until the user stores an
/// arrangement of their own, the effective value is
/// `unconfiguredArrangement(selectedSource:)` (see the
/// UserDefaults accessor) — the selected source alone — and the
/// cascade does not run at all; the memberwise defaults here are
/// the plain order's raw material.
///
/// With the cascade off, no completion happens at all: the
/// selected provider's answer replaces Spotify's exactly as the
/// pre-cascade chain served it, and the settings below have no
/// effect.
struct LyricsCascadeSettings: Codable, Equatable {
    var enabled: Bool = true
    var order: [LyricsCascadeSource] = LyricsCascadeSource.allCases
    var disabledSources: Set<LyricsCascadeSource> = []

    /// The stored order with every known source exactly once:
    /// duplicates dropped, and any source the stored value
    /// predates appended in its default relative place. The
    /// cascade and the settings list both work on this form, so a
    /// source added by a later version joins the arrangement
    /// instead of invalidating it.
    var normalizedOrder: [LyricsCascadeSource] {
        var seen = Set<LyricsCascadeSource>()
        var result = order.filter { seen.insert($0).inserted }
        for source in LyricsCascadeSource.allCases where !seen.contains(source) {
            result.append(source)
        }
        return result
    }

    /// The sources the cascade actually consults, in order: the
    /// normalized order minus the disabled ones.
    var activeOrder: [LyricsCascadeSource] {
        normalizedOrder.filter { !disabledSources.contains($0) }
    }

    /// The entries below a base in consultation order. Completion
    /// only ever mines entries below the base: an entry above it
    /// was already consulted for the base itself and yielded
    /// nothing the base could be built from.
    func donors(below base: LyricsCascadeSource) -> [LyricsCascadeSource] {
        let active = activeOrder
        guard let index = active.firstIndex(of: base) else { return [] }
        return Array(active.dropFirst(index + 1))
    }

    /// The arrangement in effect until the user stores their own:
    /// there is no default order. The selected source is the only
    /// source switched on — every other source, Spotify's own
    /// lyrics included, is off — so an unconfigured cascade has
    /// no donors at all, and the serve does not run it: the
    /// selected source serves alone, exactly as the pre-cascade
    /// chain did. Spotify's lyrics have no special place; they
    /// take part only where the user places them in a stored
    /// arrangement. (An earlier form derived a full default order
    /// — selected source, then Spotify's lyrics, then the rest —
    /// and ran the cascade on it for users who had never opened
    /// the settings; the user abolished that on 2026-12-03: an
    /// order the user never made must not change what serves.)
    /// The list's order here is the settings screen's display
    /// order — the selected source first, the rest in their plain
    /// order — and once the user changes anything in the cascade
    /// settings, their stored arrangement is used as-is.
    static func unconfiguredArrangement(selectedSource: LyricsSource) -> LyricsCascadeSettings {
        var settings = LyricsCascadeSettings()
        settings.disabledSources = Set(LyricsCascadeSource.allCases)
        if let selected = LyricsCascadeSource.entry(for: selectedSource) {
            settings.order = [selected]
                + LyricsCascadeSource.allCases.filter { $0 != selected }
            settings.disabledSources.remove(selected)
        }
        return settings
    }

    /// Brings a stored arrangement in line with a newly selected
    /// source, under the definition that the selected source is
    /// the cascade's top source: the selected entry moves to the
    /// top of the order and is switched on if it was off, and
    /// every other entry keeps its place and state. Without this,
    /// a stored arrangement outlives the selection it was made
    /// under — a source the user just switched to could sit
    /// disabled in the stored order and never be consulted at
    /// all. Returns whether anything changed.
    @discardableResult
    mutating func reconcile(withSelectedSource selectedSource: LyricsSource) -> Bool {
        guard let selected = LyricsCascadeSource.entry(for: selectedSource) else {
            return false
        }
        let before = (order, disabledSources)
        order.removeAll { $0 == selected }
        order.insert(selected, at: 0)
        disabledSources.remove(selected)
        return (order, disabledSources) != before
    }

    /// Moves the sources at `offsets` to `destination`, with the
    /// settings list's drag semantics (the same index arithmetic
    /// as SwiftUI's `move(fromOffsets:toOffset:)`), over the
    /// normalized order so what the list shows is what is stored.
    mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        var newOrder = normalizedOrder
        let moving = offsets.sorted().map { newOrder[$0] }
        for index in offsets.sorted(by: >) {
            newOrder.remove(at: index)
        }
        let insertion = destination - offsets.filter { $0 < destination }.count
        newOrder.insert(contentsOf: moving, at: insertion)
        order = newOrder
    }
}
