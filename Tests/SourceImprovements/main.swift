import Foundation

// Source-improvement wiring (source-capability audit §9): the ISRC
// plumbing on LyricsSearchQuery, lrc.red's duration-aware hit
// selection, and the newly decoded fields — PetitLyrics' isrc /
// duration, LiriQo's candidate duration / isrc and response
// metadata, Genius's translation_songs. The network repositories
// themselves are exercised by the (macOS) LyricsProviders suite;
// what can be proven on a host is that the models decode responses
// in the measured shapes and that the pure selection core ranks
// editions the way the audit measured. Fixture bodies below are
// synthetic responses in the shapes captured during the audit
// (work-source-audit/), reduced to the fields under test.

// MARK: - LyricsSearchQuery ISRC plumbing

let plainQuery = LyricsSearchQuery(title: "Song", primaryArtist: "Artist", spotifyTrackId: "0000000000000000000001")
precondition(plainQuery.isrc == nil, "a query without an ISRC resolution keeps nil")
let isrcQuery = LyricsSearchQuery(title: "Song", primaryArtist: "Artist", spotifyTrackId: "0000000000000000000001", isrc: "ZZABC2600001")
precondition(isrcQuery.isrc == "ZZABC2600001")
precondition(plainQuery != isrcQuery, "the ISRC is part of the query's identity")

// MARK: - lrc.red hit selection (audit LR-1/LR-2)

// A five-edition search page in the measured shape: normalized
// titles all tie, durations spread across editions.
let editionClasses = [2, 2, 2, 2, 2]
let editionDurations: [Double?] = [357.30, 63.50, 352.60, 146.30, 328.75]

// No query duration: the first full match wins, as before.
precondition(LrcRedHitSelection.bestIndex(classes: editionClasses, durations: editionDurations, durationSeconds: nil) == 0)
// With the playing track's duration, the closest edition wins —
// 355s is the full-length remaster (357.30), not the a cappella
// edit (63.50).
precondition(LrcRedHitSelection.bestIndex(classes: editionClasses, durations: editionDurations, durationSeconds: 355) == 0)
precondition(LrcRedHitSelection.bestIndex(classes: editionClasses, durations: editionDurations, durationSeconds: 353) == 2)
// Match class outranks duration: a title-only hit with the exact
// duration never beats a full match with a far one.
precondition(LrcRedHitSelection.bestIndex(classes: [2, 1], durations: [100, 355], durationSeconds: 355) == 0)
// A title-only class is used when nothing fuller matches.
precondition(LrcRedHitSelection.bestIndex(classes: [0, 1, 0], durations: [nil, nil, nil], durationSeconds: nil) == 1)
// No match at all: nil, and the caller treats that as a miss —
// there is no first-hit fallback. The five-hit all-zero shape is
// the measured empty-search answer (an instrumental track whose
// metadata resolution found nothing was served the first of these
// as its lyrics).
precondition(LrcRedHitSelection.bestIndex(classes: [0, 0], durations: [nil, nil], durationSeconds: 200) == nil)
precondition(LrcRedHitSelection.bestIndex(classes: [0, 0, 0, 0, 0], durations: [197, 181, 205, 190, 176], durationSeconds: 209) == nil)

// MARK: - Empty-query guard (card-missing investigation §5/§7-1)

// A query the metadata chain left empty-handed carries nothing a
// title/artist search may be issued with; whitespace is not
// metadata either (the issued search text was exactly one space).
let emptyQuery = LyricsSearchQuery(title: "", primaryArtist: "", spotifyTrackId: "0000000000000000000002")
precondition(!emptyQuery.hasSearchableMetadata)
let blankQuery = LyricsSearchQuery(title: " ", primaryArtist: "  ", spotifyTrackId: "0000000000000000000002")
precondition(!blankQuery.hasSearchableMetadata)
// One side is enough to search with; the both-blank case is the
// one that must never be issued.
precondition(LyricsSearchQuery(title: "Song", primaryArtist: "", spotifyTrackId: "0000000000000000000002").hasSearchableMetadata)
precondition(LyricsSearchQuery(title: "", primaryArtist: "Artist", spotifyTrackId: "0000000000000000000002").hasSearchableMetadata)
precondition(plainQuery.hasSearchableMetadata)
// Class members without a duration keep order among themselves.
precondition(LrcRedHitSelection.bestIndex(classes: [2, 2], durations: [nil, nil], durationSeconds: 200) == 0)

// The search response decodes, pagination token included.
let lrcRedPage1 = #"""
{"hits":[
 {"isrc":"ZZABC2600001","title":"Paper Moon Parade (Remastered 2026)","artist":"The Lamplighters","album":"Harbour Lights","duration":357.30},
 {"isrc":"ZZABC2600002","title":"Paper Moon Parade (Harbour Section / A Cappella Mix)","artist":"The Lamplighters","duration":63.50},
 {"isrc":"ZZABC2600003","title":"Paper Moon Parade (Live)","artist":"The Lamplighters","duration":352.60}],
 "next":"p99"}
"""#
let page1 = try! JSONDecoder().decode(LrcRedSearchResponse.self, from: Data(lrcRedPage1.utf8))
precondition(page1.hits?.count == 3 && page1.next == "p99")
precondition(page1.hits?[0].duration == 357.30 && page1.hits?[0].isrc == "ZZABC2600001")

// MARK: - PetitLyrics ISRC search response (audit PT-1/PT-2)

// A key_isrc answer in the measured shape (fictional song, ISRC
// ZZABC2600001): one song, wordsSynced available, the ISRC and
// duration (ms) riding in the record.
let petitIsrcResponse = #"""
<?xml version='1.0' encoding='UTF-8' ?><response><status>00000000</status><songs><name>プチリリ2 (android)(SDK)</name><date>2026-01-01 00:00:00</date><matchedCount>3</matchedCount><returnedCount>1</returnedCount><song><order>1</order><lyricsId>7000001</lyricsId><title>Paper Moon Parade</title><artistId>100001</artistId><artist>The Lamplighters</artist><album>Harbour Lights</album><jancode></jancode><isrc>ZZABC2600001</isrc><writer>A. Lamplighter</writer><composer>A. Lamplighter</composer><duration>197400</duration><jasracID>12345678</jasracID><nextone></nextone><cdc>C00000000000</cdc><lyricsType>0</lyricsType><availableLyricsType>3</availableLyricsType><prefferedLyricsType>0</prefferedLyricsType><lyricsData></lyricsData><postUserId>syncpower</postUserId><postUserName>PetitLyrics</postUserName><kashiMesse>0</kashiMesse><viewCount>3</viewCount><copyright>0</copyright><isOfficial>1</isOfficial><uploadDate>2026-01-02</uploadDate><releaseDate>2026-01-03</releaseDate></song></songs></response>
"""#
let petitResponse = try! XMLDecoder().decode(PetitResponse.self, from: Data(petitIsrcResponse.utf8))
precondition(petitResponse.songs.count == 1)
let petitSong = petitResponse.songs[0]
precondition(petitSong.lyricsId == 7000001)
precondition(petitSong.isrc == "ZZABC2600001", "the search hit's ISRC is decoded for key_isrc verification")
precondition(petitSong.duration == 197400, "the search hit's duration (ms) is decoded for verification")
precondition(petitSong.availableLyricsType == .wordsSynced)

// MARK: - LiriQo candidate fields (audit LQ-2)

// In the shape of the measured title-search answer: the metadata
// names the recording, and the candidates mix durations
// (197 / 0 / absent) and ISRC presence exactly as measured.
let liriQoResponse = #"""
{"metadata":{"title":"Paper Moon Parade","artist":"The Lamplighters","album":"Harbour Lights","duration":197,"isrc":"ZZABC2600001"},
 "count":3,
 "primary":{"provider":"apple_music_liriqo","syncLevel":"word","title":"Paper Moon Parade","artist":"The Lamplighters","duration":197,"isrc":"ZZABC2600001","plain":"line"},
 "tracks":[
  {"provider":"apple_music_liriqo","syncLevel":"word","title":"Paper Moon Parade","artist":"The Lamplighters","duration":197,"isrc":"ZZABC2600001","plain":"line"},
  {"provider":"qq_portato","syncLevel":"word","title":"Paper Moon Parade","artist":"The Lamplighters","duration":0,"plain":"line"},
  {"provider":"netease","syncLevel":"line","title":"Paper Moon Parade","artist":"The Lamplighters","duration":199,"lrc":"[00:01.00]line"}]}
"""#
let liriQo = try! JSONDecoder().decode(LiriQoLyricsResponse.self, from: Data(liriQoResponse.utf8))
precondition(liriQo.metadata?.isrc == "ZZABC2600001" && liriQo.metadata?.duration == 197)
precondition(liriQo.primary?.duration == 197 && liriQo.primary?.isrc == "ZZABC2600001")
precondition(liriQo.tracks?.count == 3)
precondition(liriQo.tracks?[1].duration == 0, "a 0 duration decodes as reported (rank treats it as unreported)")
precondition(liriQo.tracks?[2].duration == 199 && liriQo.tracks?[2].isrc == nil)

// MARK: - Genius translation_songs (audit GN-1)

// In the shape of the measured /songs answer for a Japanese
// original (fictional song): its edition links carry the
// romanization with language "romanization", state "complete".
let geniusSong = #"""
{"song":{"lyrics":{"plain":"line one\nline two"},"language":"ja",
 "title":"月明かり","artist_names":"星野夢幻 (Mugen Hoshino)",
 "translation_songs":[
  {"id":7000011,"language":"th","lyrics_state":"complete","title":"星野夢幻 (Mugen Hoshino) - 月明かり (แปลภาษาไทย)"},
  {"id":7000012,"language":"en","lyrics_state":"complete","title":"星野夢幻 (Mugen Hoshino) - 月明かり (English Translation)"},
  {"id":7000013,"language":"romanization","lyrics_state":"complete","title":"星野夢幻 (Mugen Hoshino) - 月明かり (Romanized)"}]}}
"""#
let geniusDecoder = JSONDecoder()
geniusDecoder.keyDecodingStrategy = .convertFromSnakeCase
let geniusResponse = try! geniusDecoder.decode(GeniusSongResponse.self, from: Data(geniusSong.utf8))
let links = geniusResponse.song.translationSongs ?? []
precondition(links.count == 3)
let romanizationLink = links.first { $0.language == "romanization" && $0.lyricsState == "complete" }
precondition(romanizationLink?.id == 7000013, "the romanized edition is reachable by link, not by search luck")

print("SourceImprovements: ISRC plumbing, lrc.red selection, and the newly decoded fields all check out")
