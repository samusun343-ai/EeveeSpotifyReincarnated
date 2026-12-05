import Foundation

// KaraokeLyricsStore writer attribution: a fetch claims the
// sets made while it runs with a writer token, so a cascade
// donor fetch's end-of-fetch restore can tell its own
// publications from a concurrent selected fetch's — the bare
// serial check (wasSet since a mark) cannot, and used to let
// the donor's restore overwrite the selected fetch's fresh
// entry with a stale prior one.

var failures = 0

func check(_ condition: Bool, _ label: String) {
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

func lyrics(_ text: String) -> KaraokeLyricsDto {
    KaraokeLyricsDto(
        lines: [KaraokeLineDto(
            syllables: [KaraokeSyllableDto(text: text, startMs: 0, endMs: 1000, isPartOfWord: false)],
            startMs: 0, endMs: 1000
        )],
        songWriters: [],
        providerCode: nil
    )
}

let store = KaraokeLyricsStore.shared
let track = "writerAttributionTrack"
store.remove(trackId: track)

// A donor fetch's own set is attributed to it.
let donorMark = store.mark()
store.pushWriter("donor-1")
store.set(trackId: track, lyrics: lyrics("donor"))
check(
    store.wasSet(trackId: track, since: donorMark, byWriter: "donor-1"),
    "the donor's own set is attributed to the donor"
)
store.popWriter()

// A selected fetch publishing afterwards (no writer token) is
// the latest set: the donor's restore condition must NOT fire —
// the entry is no longer the donor's to restore away.
store.set(trackId: track, lyrics: lyrics("selected"))
check(
    store.wasSet(trackId: track, since: donorMark),
    "the bare serial check still sees the sets"
)
check(
    !store.wasSet(trackId: track, since: donorMark, byWriter: "donor-1"),
    "a later unattributed set is not the donor's"
)
check(
    store.lyrics(forTrackId: track)?.lines.first?.plainText == "selected",
    "the selected fetch's entry stands"
)

// Writer tokens nest: an inner fetch's sets are its own, and
// popping restores the outer writer.
let outerMark = store.mark()
store.pushWriter("outer")
store.pushWriter("inner")
store.set(trackId: track, lyrics: lyrics("inner"))
check(
    store.wasSet(trackId: track, since: outerMark, byWriter: "inner"),
    "the inner writer owns its set"
)
store.popWriter()
store.set(trackId: track, lyrics: lyrics("outer"))
check(
    store.wasSet(trackId: track, since: outerMark, byWriter: "outer"),
    "popping restores the outer writer"
)
store.popWriter()

// A set before the mark never counts, whatever the writer.
store.pushWriter("donor-2")
let lateMark = store.mark()
check(
    !store.wasSet(trackId: track, since: lateMark, byWriter: "donor-2"),
    "a set before the mark does not count"
)
store.popWriter()

store.remove(trackId: track)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}

print("KaraokeLyricsStoreWriter: all checks passed")
