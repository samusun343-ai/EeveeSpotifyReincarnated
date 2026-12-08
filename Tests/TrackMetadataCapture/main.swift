import Foundation

// Host suite for TrackMetadataCapture: the captured now-playing
// metadata as one atomic unit, with ISRC provenance.
//
// The transitions pinned here are the wrong-track bug's: a provider
// response taught track A's capture its ISRC, track B's resolution
// then stored B's id/title/artist over the capture *without*
// clearing the ISRC slot, and B's next resolution adopted A's ISRC
// as B's own — an ISRC-first provider served A's lyrics under B's
// track ID (device log 2026-12-08: 4 wrong deliveries, all via
// metadata=captured). Every store below stands for one resolution
// step's write, in the order the device produced them.

let capture = TrackMetadataCapture()

let trackA = "AAAAAAAAAAAAAAAAAAAAAA"
let trackB = "BBBBBBBBBBBBBBBBBBBBBB"
let isrcA = "ZZABC2600001"
let isrcB = "ZZABC2600002"

// Track A resolves (statefulPlayer step: id/title/artist, no ISRC),
// then a provider response for A teaches the capture A's ISRC.
capture.store(trackId: trackA, title: "Song A", artist: "Artist A")
capture.learnIsrc(trackId: trackA, isrc: isrcA)
precondition(capture.isrc(for: trackA) == isrcA, "the learned ISRC is held for its own track")
precondition(capture.authoritativeIsrc(for: trackA) == nil,
             "a learned ISRC is never authoritative, so it cannot unlock saved entries")

// Track B resolves the same way. Its store must clear the ISRC
// slot: B's capture carries no ISRC, and nothing about A survives.
capture.store(trackId: trackB, title: "Song B", artist: "Artist B")
precondition(capture.metadata(for: trackB)?.title == "Song B")
precondition(capture.metadata(for: trackB)?.isrc == nil,
             "a store without an ISRC clears the slot — the previous track's ISRC must not ride along")
precondition(capture.isrc(for: trackB) == nil, "B has no ISRC until its own resolution supplies one")
precondition(capture.isrc(for: trackA) == nil, "the capture no longer belongs to A at all")

// A late learn for A (a slow provider response to A's query) must
// not touch B's capture.
capture.learnIsrc(trackId: trackA, isrc: isrcA)
precondition(capture.isrc(for: trackB) == nil, "learning is fenced to the capture's own track")

// B's own provider response may teach B's ISRC; it stays learned.
capture.learnIsrc(trackId: trackB, isrc: isrcB)
precondition(capture.isrc(for: trackB) == isrcB)
precondition(capture.authoritativeIsrc(for: trackB) == nil,
             "a learned ISRC may aim lookups but never serves or files ISRC-keyed entries")

// The Web API step stores its ISRC with the triple: authoritative.
capture.store(trackId: trackB, title: "Song B", artist: "Artist B", isrc: isrcB)
precondition(capture.authoritativeIsrc(for: trackB) == isrcB,
             "the Web API step's ISRC is the track's own and unlocks the ISRC identity")

// A provider claim that disagrees with the authoritative ISRC is
// about some other recording and is dropped, not stored.
capture.learnIsrc(trackId: trackB, isrc: isrcA)
precondition(capture.isrc(for: trackB) == isrcB,
             "a learned value never displaces an authoritative one")

// A store that carries metadata but no title/artist pair still
// answers the ISRC-only question, and only for its own track.
capture.store(trackId: trackA, title: nil, artist: nil, isrc: isrcA)
precondition(capture.metadata(for: trackA) == nil, "no title/artist pair, no metadata answer")
precondition(capture.isrc(for: trackA) == isrcA)
precondition(capture.snapshot(for: trackB) == nil)

// Clearing is fenced the same way: a fetch for the captured track
// keeps it, a fetch for any other track drops the whole unit.
capture.clear(unlessTrackId: trackA)
precondition(capture.isrc(for: trackA) == isrcA, "clearing for the captured track keeps it")
capture.clear(unlessTrackId: trackB)
precondition(capture.snapshot(for: trackA) == nil, "clearing for another track drops the whole capture")

print("TrackMetadataCapture: atomic stores, ISRC provenance, and fenced learning all check out")
