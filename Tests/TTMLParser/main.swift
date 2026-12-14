import Foundation

func check(_ value: Bool, _ message: String) {
    if !value { fatalError(message) }
}

// Synthetic document in the shape real lrc.red / Apple Music TTML
// takes (verified 2026-12-14): agents with and without names,
// lrc:songPart, decimal and m:ss.mmm times, x-bg nested in the
// line, translations/transliterations keyed by line.
let ttml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:lrc="http://lrc.red/lyric-ttml-internal" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" lrc:timing="Word" xml:lang="en"><head><metadata><ttm:agent type="person" xml:id="v1"><ttm:name>Alpha</ttm:name></ttm:agent><ttm:agent type="person" xml:id="v2"/><ttm:agent type="group" xml:id="v3"/><translations><translation xml:lang="fr"><text for="L1">Bonjour monde</text><text for="L2">Au revoir</text><text for="L3">Ensemble</text></translation><translation xml:lang="ja"><text for="L1">こんにちは世界</text><text for="L2">さようなら</text><text for="L3">一緒に</text></translation></translations><transliterations><transliteration xml:lang="ja-Latn"><text for="L1">konnichiwa sekai</text><text for="L2">sayounara</text><text for="L3">issho ni</text></transliteration></transliterations><songwriters><songwriter>Writer One</songwriter><songwriter>Writer Two</songwriter></songwriters></metadata></head><body><div begin="1.000" end="9.000" lrc:songPart="Verse" ttm:agent="v1"><p begin="1.000" end="3.000" lrc:key="L1" ttm:agent="v1"><span begin="1.000" end="1.500">Hel</span><span begin="1.500" end="2.000">lo</span> <span begin="2.000" end="3.000">world</span> <span ttm:role="x-bg"><span begin="2.500" end="2.800">(echo</span> <span begin="2.800" end="3.100">echo)</span></span></p><p begin="0:03.500" end="0:05.500" lrc:key="L2" ttm:agent="v2"><span begin="0:03.500" end="0:04.500">Good</span> <span begin="0:04.500" end="0:05.500">bye</span></p></div><div begin="6.000" end="9.000" itunes:songPart="Chorus"><p begin="6.000" end="9.000" lrc:key="L3" ttm:agent="v3"><span begin="6.000" end="7.000">To</span><span begin="7.000" end="9.000">gether</span></p></div></body></tt>
"""

let parser = LyricsTTMLParser()
let xml = XMLParser(data: Data(ttml.utf8))
xml.delegate = parser
check(xml.parse(), "synthetic TTML did not parse")
check(parser.lines.count == 3, "expected 3 lines, got \(parser.lines.count)")

let first = parser.lines[0]
check(first.text == "Hello world", "lead text wrong (x-bg mixed in?): \(first.text)")
check(first.syllables.map(\.text) == ["Hel", "lo", "world"],
      "lead syllables wrong: \(first.syllables.map(\.text))")
check(first.syllables[0].isPartOfWord && !first.syllables[1].isPartOfWord,
      "word boundaries lost: \(first.syllables.map(\.isPartOfWord))")
check(first.backgroundSyllables.map(\.text) == ["(echo", "echo)"],
      "background syllables wrong: \(first.backgroundSyllables.map(\.text))")
check(first.backgroundSyllables.first?.startMs == 2500, "background timing wrong")
check(first.songPart == "Verse", "songPart wrong: \(String(describing: first.songPart))")
check(parser.lines[1].beginMs == 3500, "m:ss.mmm time wrong: \(String(describing: parser.lines[1].beginMs))")
check(parser.lines[2].songPart == "Chorus", "itunes:songPart wrong")
check(parser.songwriters == ["Writer One", "Writer Two"], "songwriters wrong: \(parser.songwriters)")
check(parser.agentNames == ["v1": "Alpha"], "agent names wrong: \(parser.agentNames)")

let keys = parser.lines.map(\.key)
let japanese = parser.translation(matchingLineKeys: keys, preferredLanguages: ["ja-JP", "en"])
check(japanese?.languageCode == "ja", "translation language selection wrong: \(String(describing: japanese?.languageCode))")
check(japanese?.lines.first == "こんにちは世界", "translation lines wrong")
let french = parser.translation(matchingLineKeys: keys, preferredLanguages: ["de"])
check(french?.languageCode == "fr", "fallback should keep document order")
check(parser.transliteration(matchingLineKeys: keys, preferredLanguages: ["ja"])?.first == "konnichiwa sekai",
      "transliteration selection wrong")

let karaoke = parser.karaokeLines()
check(karaoke.count == 3, "karaoke lines wrong: \(karaoke.count)")
check(karaoke[0].isOppositeAligned != true, "lead singer must not be opposite")
check(karaoke[1].isOppositeAligned == true, "second singer must be opposite-aligned")
check(karaoke[2].isGroupAgent == true && karaoke[2].isOppositeAligned != true,
      "group line must be group, not opposite")
check(karaoke[0].agentName == "Alpha", "agent name not carried")
check(karaoke[0].backgroundSyllables?.count == 2, "background not carried")
check(karaoke[0].translation != nil, "line translation not carried")

// Old offline saves (no TTML fields) still decode.
let oldJSON = #"{"lines":[{"syllables":[{"text":"Hi","startMs":0,"endMs":100,"isPartOfWord":false}],"startMs":0,"endMs":100}],"songWriters":[]}"#
let decoded = try JSONDecoder().decode(KaraokeLyricsDto.self, from: Data(oldJSON.utf8))
check(decoded.lines.first?.agentId == nil, "old save should decode with nil metadata")

print("TTML parser tests passed")
