import Foundation

// Host test suite for OfficialPayloadWire (device report
// 2026-12-08): schema-independent wire inspection of the official
// lyrics payload. Fixtures are synthetic payloads in the real wire
// shapes:
// - SyllablePayload.bin: a constructed syllableSynced payload in
//   the shape of the old fork's composite entries — a channel-A
//   Lyrics message with syncType 2 (syllableSynced) and 233
//   syllables in its lines.
// - LineSyncedPayload.bin: a constructed color-lyrics/v2 response
//   body (syncType 1, no syllables, with the f17 duplicate-lines
//   quirk the real responses carry).

var failures = 0
func check(_ value: Bool, _ message: String) {
    if !value {
        failures += 1
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

func section(_ name: String) { print("-- \(name)") }

func fixture(_ name: String) -> Data {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent(name)
    return try! Data(contentsOf: url)
}

/// The payload of the root's first field (the lyrics data),
/// located with a minimal local scan so the splice test can prove
/// the data field survives byte-for-byte.
func firstFieldPayload(_ data: Data) -> Data? {
    var index = 0
    func varint() -> Int? {
        var result = 0
        var shift = 0
        while index < data.count {
            let byte = data[index]
            index += 1
            result |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }
    guard let tag = varint(), tag >> 3 == 1, tag & 7 == 2,
          let length = varint(), index + length <= data.count else { return nil }
    return data.subdata(in: index..<(index + length))
}

let syllablePayload = fixture("SyllablePayload.bin")
let linePayload = fixture("LineSyncedPayload.bin")

section("wire detection on synthetic payloads")
check(OfficialPayloadWire.syncType(in: syllablePayload) == 2,
      "the syllable payload's syncType should read 2 (syllableSynced), got \(String(describing: OfficialPayloadWire.syncType(in: syllablePayload)))")
check(OfficialPayloadWire.hasSyllables(in: syllablePayload),
      "the syllable payload should be detected as carrying syllables")
check(OfficialPayloadWire.syncType(in: linePayload) == 1,
      "the line-synced payload's syncType should read 1")
check(!OfficialPayloadWire.hasSyllables(in: linePayload),
      "the line-synced payload should not be detected as carrying syllables")
check(OfficialPayloadWire.syncType(in: Data()) == nil,
      "an empty buffer is uninspectable, not syncType 0")
check(!OfficialPayloadWire.hasSyllables(in: Data([0xFF, 0xFF, 0xFF])),
      "a malformed buffer reads as no syllables")

section("color splice preserves everything else byte-for-byte")
do {
    let newColors = Data([0x08, 0xAA, 0x01, 0x10, 0xBB, 0x02, 0x18, 0xCC, 0x03])
    for (name, payload) in [("syllable", syllablePayload), ("line", linePayload)] {
        let spliced = OfficialPayloadWire.splicingColors(payload, colorsData: newColors)
        check(firstFieldPayload(spliced) == firstFieldPayload(payload),
              "\(name): the data field (syncType, lines, syllables) must be byte-identical after the color splice")
        check(OfficialPayloadWire.syncType(in: spliced) == OfficialPayloadWire.syncType(in: payload),
              "\(name): syncType changed across the splice")
        check(OfficialPayloadWire.hasSyllables(in: spliced) == OfficialPayloadWire.hasSyllables(in: payload),
              "\(name): syllable detection changed across the splice")
        check(spliced.range(of: newColors) != nil,
              "\(name): the new colors are not in the spliced payload")
    }
    // A payload with no colors field gets one appended.
    let bare = Data([0x0A, 0x02, 0x08, 0x01]) // f1 { syncType 1 }, nothing else
    let colored = OfficialPayloadWire.splicingColors(bare, colorsData: newColors)
    check(colored.range(of: newColors) != nil && OfficialPayloadWire.syncType(in: colored) == 1,
          "a colors-less payload gains the colors field and keeps its data")
    // A malformed buffer is returned untouched.
    let junk = Data([0xFF, 0xFF, 0xFF])
    check(OfficialPayloadWire.splicingColors(junk, colorsData: newColors) == junk,
          "a malformed buffer must pass through untouched")
}

if failures > 0 {
    FileHandle.standardError.write(Data("\(failures) OfficialPayloadWire check(s) failed\n".utf8))
    exit(1)
}
print("OfficialPayloadWire: all checks passed")
