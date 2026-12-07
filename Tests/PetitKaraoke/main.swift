import Foundation

// Host test suite for the PetitLyrics word-sync donor path
// (overnight analysis B, implemented 2026-12-08): the pure karaoke
// builder in PetitLyricsData+Karaoke.swift, exercised against the
// real wordsSynced response captured by B (56 lines, 527 words,
// re-shaped to JSON under the models' CodingKeys — see
// f2/generate_petit_fixture.py). The repository's publish step
// (KaraokeLyricsStore / download handoff) mirrors Spicy/LiriQo and
// is not host-compilable; it is covered by static cross-checking.

var failures = 0
func check(_ value: Bool, _ message: String) {
    if !value {
        failures += 1
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

func section(_ name: String) { print("-- \(name)") }

let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("PetitFixtures.json")
let fixtureData = try Data(contentsOf: fixtureURL)
let petit = try JSONDecoder().decode(PetitLyricsData.self, from: fixtureData)

section("real wordsSynced record builds karaoke")
let karaoke = petit.karaokeLyrics()
check(karaoke != nil, "the real record produced no karaoke DTO")
check(karaoke?.providerName == "PetitLyrics",
      "providerName must be PetitLyrics so cascade attribution matches LyricsSource.petit")
if let karaoke {
    // B's measured shape: 56 lines, 527 words. Five of the lines
    // are interlude breaks whose single word has an EMPTY
    // wordstring (chanum 0) — they carry no text and drop out,
    // leaving 51 karaoke lines and 522 syllables; a sixth break
    // line's word is a single space and stays.
    let syllableCount = karaoke.lines.reduce(0) { $0 + $1.syllables.count }
    check(syllableCount == 522, "syllable count should be 522 (527 words minus 5 empty break markers; got \(syllableCount))")
    check(karaoke.lines.count == 51, "karaoke lines should be 51 (got \(karaoke.lines.count))")

    // Every text line: the syllables' texts concatenate to the
    // line string, and their chanum sum equals the line's
    // character count (B verified both against the raw XML).
    let sourceLines = petit.lines.filter { !$0.linestring.isEmpty }
    check(sourceLines.count == 50, "the record should have 50 text lines (got \(sourceLines.count))")
    for (karaokeLine, sourceLine) in zip(karaoke.lines, sourceLines) {
        let joined = karaokeLine.syllables.map(\.text).joined()
        check(joined == sourceLine.linestring,
              "syllable texts do not concatenate to the line string: \(joined) != \(sourceLine.linestring)")
        let chanumSum = sourceLine.words.reduce(0) { $0 + ($1.chanum ?? 0) }
        check(chanumSum == sourceLine.linestring.count,
              "chanum sum \(chanumSum) != line length \(sourceLine.linestring.count)")
        check(karaokeLine.startMs == sourceLine.words.first?.starttime,
              "line start must be its first word's starttime")
        check(karaokeLine.endMs == sourceLine.words.last?.endtime,
              "line end must be its last word's endtime")
        check(zip(karaokeLine.syllables, karaokeLine.syllables.dropFirst())
                .allSatisfy { $0.1.startMs >= $0.0.startMs },
              "syllable starts must be non-decreasing within a line")
        check(karaokeLine.syllables.allSatisfy { $0.endMs >= $0.startMs && !$0.isPartOfWord },
              "every syllable is a whole word with end >= start")
    }
}

section("older shape (starttime only) stays line-only")
do {
    let legacy = PetitLyricsData(lines: [
        PetitLyricsLine(linestring: "テスト", words: [
            PetitLyricsWord(starttime: 100, endtime: nil, chanum: nil, wordstring: nil),
            PetitLyricsWord(starttime: 200, endtime: nil, chanum: nil, wordstring: nil),
        ]),
    ])
    check(legacy.karaokeLyrics() == nil,
          "a record without wordstring must not produce karaoke (no donor, as before)")
    // And it still decodes from JSON with the fields absent.
    let json = #"{"line":[{"linestring":"テスト","word":[{"starttime":100},{"starttime":200}]}]}"#
    let decoded = try JSONDecoder().decode(PetitLyricsData.self, from: Data(json.utf8))
    check(decoded.lines.first?.words.count == 2 && decoded.lines.first?.words.first?.endtime == nil,
          "starttime-only words must decode with nil donor fields")
} catch {
    check(false, "legacy decode threw: \(error)")
}

section("missing endtime falls back to the next word's start")
do {
    let data = PetitLyricsData(lines: [
        PetitLyricsLine(linestring: "あい", words: [
            PetitLyricsWord(starttime: 100, endtime: nil, chanum: 1, wordstring: "あ"),
            PetitLyricsWord(starttime: 350, endtime: 500, chanum: 1, wordstring: "い"),
        ]),
    ])
    let built = data.karaokeLyrics()
    check(built?.lines.first?.syllables.first?.endMs == 350,
          "a word without endtime ends at the next word's start")
    check(built?.lines.first?.syllables.last?.endMs == 500,
          "an explicit endtime is kept")
}

if failures > 0 {
    FileHandle.standardError.write(Data("\(failures) PetitKaraoke check(s) failed\n".utf8))
    exit(1)
}
print("PetitKaraoke: all checks passed")
