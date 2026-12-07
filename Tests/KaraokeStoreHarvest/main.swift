import Foundation

// Host test suite for the KaraokeLyricsStore per-provider set record
// (audit B-3): the cascade harvests word sync by reading the store
// after its fetch returns, and parallel fetches used to overwrite
// each other's payloads between parse and read, losing the earlier
// source's word sync to an attribution mismatch.
//
// Host substitute: the notification name lives in a hook file
// (KaraokeFooterButton.x.swift) that the host cannot compile; the
// store only posts it, so the name itself is all this suite needs.

extension Notification.Name {
    static let eeveeKaraokeLyricsChanged = Notification.Name("EeveeKaraokeLyricsChanged")
}

var failures = 0
func check(_ value: Bool, _ message: String) {
    if !value {
        failures += 1
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

func payload(providerName: String?, marker: String) -> KaraokeLyricsDto {
    KaraokeLyricsDto(
        lines: [KaraokeLineDto(
            syllables: [KaraokeSyllableDto(text: marker, startMs: 100, endMs: 400, isPartOfWord: false)],
            startMs: 100, endMs: 400
        )],
        songWriters: [],
        providerCode: nil,
        providerName: providerName
    )
}

let store = KaraokeLyricsStore.shared
let track = "harvest-track"

// MARK: - Interleaved parallel sets: each provider reads back its own

do {
    let mark = store.mark()
    // Fetch A (lrc.red) parses and sets; before A's harvest read,
    // fetch B (LiriQo) parses and sets, overwriting the cache.
    store.set(trackId: track, lyrics: payload(providerName: "lrc.red", marker: "fromA"))
    store.set(trackId: track, lyrics: payload(providerName: "LiriQo", marker: "fromB"))

    check(store.lyrics(forTrackId: track)?.lines.first?.plainText == "fromB",
          "the cache itself still holds the latest writer (single-source behaviour unchanged)")
    let a = store.lyrics(forTrackId: track, providerKey: "lrc.red", since: mark)
    check(a?.lines.first?.plainText == "fromA",
          "B-3: provider A harvests its own payload despite B's later set")
    let b = store.lyrics(forTrackId: track, providerKey: "liriqo", since: mark)
    check(b?.lines.first?.plainText == "fromB",
          "B-3: provider B harvests its own payload")
    check(store.lyrics(forTrackId: track, providerKey: "lrclib", since: mark) == nil,
          "B-3: a provider that set nothing in the window harvests nothing")
    check(store.lyrics(forTrackId: track, providerKey: "lrc.red", since: store.mark()) == nil,
          "B-3: sets from before the mark are not harvested")
}

// MARK: - Spicy's nil providerName files under its display-name key

do {
    store.clear()
    let mark = store.mark()
    store.set(trackId: track, lyrics: payload(providerName: nil, marker: "spicy"))
    let spicy = store.lyrics(forTrackId: track, providerKey: "spicylyrics", since: mark)
    check(spicy?.lines.first?.plainText == "spicy",
          "B-3: a nil providerName is attributed to SpicyLyrics")
}

// MARK: - The latest set by the same provider wins within its record

do {
    store.clear()
    let mark = store.mark()
    store.set(trackId: track, lyrics: payload(providerName: "LRCLIB", marker: "old"))
    store.set(trackId: track, lyrics: payload(providerName: "LRCLIB", marker: "new"))
    check(store.lyrics(forTrackId: track, providerKey: "lrclib", since: mark)?.lines.first?.plainText == "new",
          "B-3: a provider's own later set supersedes its earlier one")
}

// MARK: - Removal drops the attribution record too

do {
    store.clear()
    let mark = store.mark()
    store.set(trackId: track, lyrics: payload(providerName: "lrc.red", marker: "gone"))
    store.remove(trackId: track)
    check(store.lyrics(forTrackId: track, providerKey: "lrc.red", since: mark) == nil,
          "B-3: a removed track leaves no harvestable record")
}

// MARK: - The mark/settle contract the single-source path relies on

do {
    store.clear()
    store.set(trackId: track, lyrics: payload(providerName: "lrc.red", marker: "kept"))
    let mark = store.mark()
    store.settle(trackId: track, since: mark)
    check(store.lyrics(forTrackId: track) == nil,
          "settle still drops an entry no fetch in the window produced")
    store.set(trackId: track, lyrics: payload(providerName: "lrc.red", marker: "fresh"))
    let mark2 = store.mark()
    store.set(trackId: track, lyrics: payload(providerName: "lrc.red", marker: "fresher"))
    store.settle(trackId: track, since: mark2)
    check(store.lyrics(forTrackId: track)?.lines.first?.plainText == "fresher",
          "settle keeps an entry a fetch in the window produced")
    store.clear()
}

if failures > 0 {
    FileHandle.standardError.write(Data("\(failures) KaraokeStoreHarvest check(s) failed\n".utf8))
    exit(1)
}
print("KaraokeStoreHarvest: all checks passed")
