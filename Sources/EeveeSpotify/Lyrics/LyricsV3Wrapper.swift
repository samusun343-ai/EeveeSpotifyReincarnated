import Foundation

// Synthesis of Com_Spotify_Colorlyrics_V3_LyricsWrapperResponse bodies for
// /color-lyrics/v3/track/ requests — the route the NPV lyrics card consumes
// on current Spotify whenever its dynamic-colors predicate holds. Spotify
// answers 404 there for tracks without official lyrics, and the card path
// never sees the /color-lyrics/v2 response the rest of Eevee replaces.
//
// The wire layout below was read from the 9.2.2 binary (generated decode
// traversal + nominal descriptors; eevee-work/lyrics-card-v3route.md):
//
//   LyricsWrapperResponse { 2: LyricsResponse lyrics }
//   LyricsResponse        { 1: syncType, 2: lines, 6: provider }
//   LyricsLine            { 1: startTimeMs, 2: endTimeMs, 3: words }
//   Provider              { 1: name, 2: lyricsID }
//
// Hand-encoded on purpose: the wrapper is a thin envelope, and explicit
// encoding keeps the layout auditable against the binary's schema. Fields
// left out (colors, preview lines, translations) take proto defaults on
// the client — its V3 conversion (0x1052674bc) is a mechanical mapper with
// no presence validation, so an absent field cannot reject the body.

private func protoVarint(_ value: UInt64) -> Data {
    var v = value
    var out = Data()
    repeat {
        var byte = UInt8(v & 0x7f)
        v >>= 7
        if v != 0 { byte |= 0x80 }
        out.append(byte)
    } while v != 0
    return out
}

private func protoFieldVarint(_ field: Int, _ value: UInt64) -> Data {
    protoVarint(UInt64(field) << 3) + protoVarint(value)
}

private func protoFieldBytes(_ field: Int, _ payload: Data) -> Data {
    protoVarint((UInt64(field) << 3) | 2) + protoVarint(UInt64(payload.count)) + payload
}

private func protoFieldString(_ field: Int, _ string: String) -> Data {
    protoFieldBytes(field, Data(string.utf8))
}

/// Re-encodes Eevee's V1 lyrics payload as a V3 LyricsWrapperResponse.
/// Line timing maps 1:1; only the field numbering differs (V1 LyricsLine
/// carries words at field 2 and endTimeMs at field 4, V3 carries endTimeMs
/// at field 2 and words at field 3).
func lyricsWrapperData(from lyrics: Lyrics) -> Data {
    let data = lyrics.data

    var lines = Data()
    for line in data.lines {
        var message = Data()
        message += protoFieldVarint(1, UInt64(bitPattern: Int64(line.offsetMs)))
        message += protoFieldVarint(2, UInt64(bitPattern: line.endTimeMs))
        message += protoFieldString(3, line.content)
        lines += protoFieldBytes(2, message)
    }

    var provider = Data()
    let providerName = data.providedBy.isEmpty ? data.provider : data.providedBy
    if !providerName.isEmpty {
        provider += protoFieldString(1, providerName)
    }
    if !data.providerLyricsID.isEmpty {
        provider += protoFieldString(2, data.providerLyricsID)
    }

    var response = Data()
    let syncType: Int
    switch data.syncType {
    case .unsynced: syncType = 0
    case .lineSynced: syncType = 1
    case .syllableSynced: syncType = 2
    case .UNRECOGNIZED(let value): syncType = value
    }
    if syncType != 0 {
        response += protoFieldVarint(1, UInt64(syncType))
    }
    response += lines
    if !provider.isEmpty {
        response += protoFieldBytes(6, provider)
    }

    return protoFieldBytes(2, response)
}

/// The length-delimited payloads of one field at one level of a
/// protobuf body, walked by hand in the same spirit as the encoding
/// above. Malformed input yields whatever was walked up to the
/// defect.
private func protoLengthDelimitedPayloads(_ data: Data, field: Int) -> [Data] {
    var payloads: [Data] = []
    var index = data.startIndex

    func readVarint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0

        while index < data.endIndex {
            let byte = data[index]
            index = data.index(after: index)
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }

        return nil
    }

    while index < data.endIndex {
        guard let key = readVarint() else { return payloads }

        switch key & 0x7 {
        case 0: // varint
            guard readVarint() != nil else { return payloads }
        case 2: // length-delimited
            guard let length = readVarint(),
                  let end = data.index(index, offsetBy: Int(length), limitedBy: data.endIndex)
            else { return payloads }

            if Int(key >> 3) == field {
                payloads.append(data[index..<end])
            }
            index = end
        case 5: // 32-bit
            guard let end = data.index(index, offsetBy: 4, limitedBy: data.endIndex) else { return payloads }
            index = end
        case 1: // 64-bit
            guard let end = data.index(index, offsetBy: 8, limitedBy: data.endIndex) else { return payloads }
            index = end
        default:
            return payloads
        }
    }

    return payloads
}

/// Whether a genuine LyricsWrapperResponse body carries lyrics:
/// its LyricsResponse (field 2) holds at least one line (field 2).
private func wrapperHasLyrics(_ data: Data) -> Bool {
    for response in protoLengthDelimitedPayloads(data, field: 2) {
        if !protoLengthDelimitedPayloads(response, field: 2).isEmpty {
            return true
        }
    }

    return false
}

/// Lyrics hook entry point for v3 requests. Spotify's own answer is
/// the base on this route too: when the genuine wrapper carries
/// lines it is served unchanged. The verified V3 layout has no slot
/// a cascade fill could use — no alternatives field is modeled, and
/// the lines' syncData field numbers are unverified — so completion
/// stops at the base here; the v2 route is where donors fill. When
/// the genuine answer carries no lyrics (this route answers 404 for
/// tracks without official lyrics), the answer is the same per-task
/// v1 flow the v2 route produces (eeveeLyricsData), re-encoded as a
/// wrapper, with the parsed fact — no genuine lyrics — stated
/// explicitly.
func eeveeLyricsWrapperData(_ path: String, genuineData: Data, task: URLSessionTask) throws -> Data {
    if wrapperHasLyrics(genuineData) {
        return genuineData
    }

    let v1Data = try eeveeLyricsData(path, originalLyrics: nil, spotifyHasOwnLyrics: false, task: task)
    let lyrics = try Lyrics(serializedBytes: v1Data)
    return lyricsWrapperData(from: lyrics)
}
