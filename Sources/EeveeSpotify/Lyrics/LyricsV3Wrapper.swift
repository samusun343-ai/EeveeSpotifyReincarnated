import Foundation

// Synthesis and completion of Com_Spotify_Colorlyrics_V3_LyricsWrapperResponse
// bodies for /color-lyrics/v3/track/ requests — the route the NPV lyrics
// card consumes on current Spotify whenever its dynamic-colors predicate
// holds. Spotify answers 404 there for tracks without official lyrics, and
// the card path never sees the /color-lyrics/v2 response the rest of Eevee
// replaces.
//
// The wire layout below was determined from the Spotify binaries
// (9.2.4 primary, 9.2.2 control — identical): each message's generated
// decodeMessage jump table (field number → case → decoder slot and
// struct offset) and traverse (visitor slot + field number), read in
// work-followup/schema-evidence.md:
//
//   LyricsWrapperResponse { 2: LyricsResponse lyrics }
//   LyricsResponse {
//     1: syncType (enum: 0 unsynced, 1 lineSynced, 2 richSynced),
//     2: lines, 3: previewLines (repeated LyricsLine),
//     4: provider (Provider), 5: translation (Translation),
//     6: language (Language), 7: capStatus (enum),
//     18: translationLanguages (repeated string) }
//   LyricsLine  { 1: startTimeMs, 2: endTimeMs, 3: words,
//                 4: syncData (repeated SyncData) }
//   SyncData    { 1: startTimeMs, 2: endTimeMs, 3: numChars }
//   Provider    { 1: name, 2: lyricsID, 3: displayName }
//   Translation { 1: language (Language), 2: lines (repeated string) }
//   Language    { 1: code, 2: isRtl (bool) }
//
// An earlier reading of this schema put the provider at field 6; that
// was the field's position in the metadata's declaration order, not
// its number — field 6 is the lyrics' language, and a Provider written
// there decodes as a Language (its name read as a language code, its
// ID dropped as a wire-type mismatch). The provider is field 4.
//
// Hand-encoded on purpose: the wrapper is a thin envelope, and explicit
// encoding keeps the layout auditable against the binary's schema. The
// genuine-base completion below works on the genuine body at the byte
// level for the same reason the v2 cascade parses its base: fields
// Eevee does not model (colors live on the wrapper, outside the
// response) must pass through untouched.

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

/// One field of a protobuf body, walked by hand in the same spirit
/// as the encoding above. `payload` is the field's value with the
/// key removed (for varints, the varint bytes themselves); `raw` is
/// the whole field as it appeared, key included, so unmodelled
/// fields can be re-emitted byte for byte.
private struct ProtoField {
    let number: Int
    let wireType: Int
    let payload: Data
    let raw: Data

    var varintValue: UInt64? {
        guard wireType == 0 else { return nil }
        var result: UInt64 = 0
        var shift: UInt64 = 0
        for byte in payload {
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    var stringValue: String? {
        guard wireType == 2 else { return nil }
        return String(bytes: payload, encoding: .utf8)
    }
}

/// The fields of one level of a protobuf body, in wire order.
/// Malformed input yields whatever was walked up to the defect.
private func protoFields(_ data: Data) -> [ProtoField] {
    var fields: [ProtoField] = []
    var index = data.startIndex

    func readVarint() -> (value: UInt64, bytes: Data)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var bytes = Data()

        while index < data.endIndex {
            let byte = data[index]
            bytes.append(byte)
            index = data.index(after: index)
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return (result, bytes) }
            shift += 7
            if shift > 63 { return nil }
        }

        return nil
    }

    while index < data.endIndex {
        let fieldStart = index
        guard let key = readVarint() else { return fields }
        let number = Int(key.value >> 3)

        switch key.value & 0x7 {
        case 0: // varint
            guard let value = readVarint() else { return fields }
            fields.append(ProtoField(
                number: number, wireType: 0, payload: value.bytes,
                raw: data[fieldStart..<index]
            ))
        case 2: // length-delimited
            guard let length = readVarint(),
                  let end = data.index(index, offsetBy: Int(length.value), limitedBy: data.endIndex)
            else { return fields }

            fields.append(ProtoField(
                number: number, wireType: 2, payload: data[index..<end],
                raw: data[fieldStart..<end]
            ))
            index = end
        case 5: // 32-bit
            guard let end = data.index(index, offsetBy: 4, limitedBy: data.endIndex) else { return fields }
            fields.append(ProtoField(
                number: number, wireType: 5, payload: data[index..<end],
                raw: data[fieldStart..<end]
            ))
            index = end
        case 1: // 64-bit
            guard let end = data.index(index, offsetBy: 8, limitedBy: data.endIndex) else { return fields }
            fields.append(ProtoField(
                number: number, wireType: 1, payload: data[index..<end],
                raw: data[fieldStart..<end]
            ))
            index = end
        default:
            return fields
        }
    }

    return fields
}

/// The length-delimited payloads of one field at one level of a
/// protobuf body.
private func protoLengthDelimitedPayloads(_ data: Data, field: Int) -> [Data] {
    protoFields(data).filter { $0.number == field && $0.wireType == 2 }.map(\.payload)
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

// MARK: - Synthesis (no genuine lyrics)

/// One V3 LyricsLine message for a V1 line, syncData included: the
/// V1 syllable spans (LyricsLine field 3) are the same spans in V3
/// numbering (SyncData field 4 of the line).
private func v3LineData(
    startMs: Int64, endMs: Int64, words: String,
    syllables: [LyricsLineSyllable]
) -> Data {
    var message = Data()
    message += protoFieldVarint(1, UInt64(bitPattern: startMs))
    message += protoFieldVarint(2, UInt64(bitPattern: endMs))
    message += protoFieldString(3, words)
    for syllable in syllables {
        var syncData = Data()
        syncData += protoFieldVarint(1, UInt64(bitPattern: syllable.startTimeMs))
        syncData += protoFieldVarint(2, UInt64(bitPattern: syllable.endTimeMs))
        syncData += protoFieldVarint(3, UInt64(bitPattern: syllable.numChars))
        message += protoFieldBytes(4, syncData)
    }
    return message
}

private func v3LanguageData(code: String, isRtl: Bool) -> Data {
    var message = Data()
    if !code.isEmpty {
        message += protoFieldString(1, code)
    }
    if isRtl {
        message += protoFieldVarint(2, 1)
    }
    return message
}

/// The translation a synthesized V3 response carries, if any: the
/// V3 response has a single translation slot — the language the
/// user selected in Spotify's own translation UI, the same signal
/// the v2 cascade fills by. With no stored selection, a lone
/// non-empty alternative is unambiguous and is served; several are
/// not, and none is served rather than a wrong one.
private func v3TranslationSource(in data: LyricsData) -> LyricsAlternative? {
    let nonEmpty = data.alternatives.filter { !$0.lines.isEmpty }
    guard !nonEmpty.isEmpty else { return nil }

    if let selected = UserDefaults.standard.string(
        forKey: LyricsDto.selectedTranslationLanguageKey
    ), !selected.isEmpty,
       let alternative = nonEmpty.first(where: { $0.language == selected }) {
        return alternative
    }

    return nonEmpty.count == 1 ? nonEmpty[0] : nil
}

/// Re-encodes Eevee's V1 lyrics payload as a V3 LyricsWrapperResponse,
/// in the genuine schema above: line timing maps 1:1, syllable spans
/// become syncData, and the slots the old hand-written layout could
/// not carry (preview lines, the translation, the lyrics' language,
/// the cap status, the translation language list) are filled from
/// the same V1 values the v2 response serves.
func lyricsWrapperData(from lyrics: Lyrics) -> Data {
    let data = lyrics.data

    var lines = Data()
    var previewLines = Data()
    for (index, line) in data.lines.enumerated() {
        let message = v3LineData(
            startMs: Int64(line.offsetMs),
            endMs: line.endTimeMs,
            words: line.content,
            syllables: line.syllables
        )
        lines += protoFieldBytes(2, message)
        if index < data.previewLines.count {
            previewLines += protoFieldBytes(3, message)
        }
    }

    var provider = Data()
    let providerName = data.providedBy.isEmpty ? data.provider : data.providedBy
    if !providerName.isEmpty {
        provider += protoFieldString(1, providerName)
    }
    if !data.providerLyricsID.isEmpty {
        provider += protoFieldString(2, data.providerLyricsID)
    }
    if !data.provider.isEmpty, data.provider != providerName {
        provider += protoFieldString(3, data.provider)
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
    response += previewLines
    if !provider.isEmpty {
        response += protoFieldBytes(4, provider)
    }
    if let translation = v3TranslationSource(in: data) {
        var message = Data()
        let language = v3LanguageData(code: translation.language, isRtl: translation.isRtlLanguage)
        if !language.isEmpty {
            message += protoFieldBytes(1, language)
        }
        for line in translation.lines {
            message += protoFieldString(2, line)
        }
        response += protoFieldBytes(5, message)
    }
    if !data.language.isEmpty {
        response += protoFieldBytes(6, v3LanguageData(code: data.language, isRtl: false))
    }
    if data.capStatus != .none {
        response += protoFieldVarint(7, UInt64(data.capStatus.rawValue))
    }
    let languages = !data.translationLanguages.isEmpty
        ? data.translationLanguages
        : data.alternatives.filter { !$0.lines.isEmpty }.map(\.language)
    for language in languages {
        response += protoFieldString(18, language)
    }

    return protoFieldBytes(2, response)
}

// MARK: - Genuine-base completion

/// A genuine V3 LyricsResponse's lines, as the completion reads
/// them: where each line sits in the response's field list, its
/// start and text, and whether it already carries syncData.
private struct V3GenuineLine {
    let fieldIndex: Int
    let startMs: Int
    let text: String
    let hasSyncData: Bool
}

private func v3GenuineLines(_ fields: [ProtoField]) -> [V3GenuineLine] {
    fields.enumerated().compactMap { fieldIndex, field in
        guard field.number == 2, field.wireType == 2 else { return nil }
        let lineFields = protoFields(field.payload)
        return V3GenuineLine(
            fieldIndex: fieldIndex,
            startMs: lineFields.first { $0.number == 1 }?.varintValue
                .map { Int(Int64(bitPattern: $0)) } ?? 0,
            text: lineFields.first { $0.number == 3 }?.stringValue ?? "",
            hasSyncData: lineFields.contains { $0.number == 4 }
        )
    }
}

/// Whether the genuine response lacks a translation in the
/// selected language (the only lack a donor can fill at field 5).
/// The v2 route's meaning, applied at the byte level: a
/// translation in some OTHER language does not count — what is
/// missing is a field-5 translation whose language is the
/// selected one and which carries at least one line. (An earlier
/// reading counted any field 5 at all as present, so a response
/// translated into a different language never had its selected
/// language filled.)
private func v3TranslationMissing(_ fields: [ProtoField], selectedLanguage: String?) -> Bool {
    guard let selectedLanguage, !selectedLanguage.isEmpty else { return false }

    for field in fields where field.number == 5 && field.wireType == 2 {
        let translationFields = protoFields(field.payload)
        guard let languageField = translationFields.first(where: {
                  $0.number == 1 && $0.wireType == 2
              }),
              let code = protoFields(languageField.payload)
                  .first(where: { $0.number == 1 })?.stringValue,
              code == selectedLanguage else {
            continue
        }
        if translationFields.contains(where: { $0.number == 2 && $0.wireType == 2 }) {
            return false
        }
    }

    return true
}

/// Whether any genuine line lacks syncData the donors could fill:
/// an unsynced response has no real line starts to anchor spans
/// to, so at the point this test runs — before any timing fill —
/// it is not filled, as on the v2 route. (The completion below
/// re-tests the lack against the response as its timing fill
/// leaves it: lines the fill timed can then take syncData.)
/// Only while karaoke is enabled: transplanted syncData makes
/// the client render karaoke-style highlighting regardless of
/// Eevee's karaoke setting, so with karaoke off nothing counts
/// as missing, no donor is fetched, and no syncType upgrade
/// happens.
private func v3SyllablesMissing(_ fields: [ProtoField], lines: [V3GenuineLine]) -> Bool {
    guard UserDefaults.karaokeOptions.enabled else { return false }
    let syncType = fields.first { $0.number == 1 }?.varintValue ?? 0
    return syncType != 0 && lines.contains { !$0.hasSyncData }
}

/// Whether the genuine response lacks line timing the donors
/// could fill: an unsynced response (syncType 0, or the field
/// absent) times no line, as on the v2 route.
private func v3TimingMissing(_ fields: [ProtoField], lines: [V3GenuineLine]) -> Bool {
    guard !lines.isEmpty else { return false }
    return (fields.first { $0.number == 1 }?.varintValue ?? 0) == 0
}

/// What one genuine-base completion did, for the serve's log
/// line: the completed body (nil when nothing was filled), the
/// donors actually consulted, and the elements they filled.
private struct V3CompletionOutcome {
    var data: Data?
    var consultedDonors: [String] = []
    var filledElements: [String] = []
}

/// Completes a genuine V3 LyricsResponse at the byte level, in the
/// cascade's direction: the genuine response is the base, donors
/// only fill what it lacks — line timing for an unsynced response
/// (field 1/2 of a line, under the completion's coverage gate),
/// the translation in the user's selected language (field 5,
/// with the language list at field 18) and syllable timing
/// (syncData, field 4 of a line), each under the same proofs the
/// v2 cascade's fills require (LyricsCompletion /
/// LyricsGenuineAlignment). The elements are attempted per donor
/// in the completion's dependency order, re-testing the lacks
/// against the response as each fill leaves it — an unsynced
/// base's lines can take syncData once the timing fill has timed
/// them. Everything else in the body — fields Eevee does not
/// model — is re-emitted byte for byte. The outcome's data is
/// nil when nothing was filled.
private func completedV3ResponseData(
    _ response: Data,
    donors: [(label: String, fetch: () -> Lyrics?)],
    selectedLanguage: String?
) -> V3CompletionOutcome {
    var outcome = V3CompletionOutcome()
    let fields = protoFields(response)
    let genuineLines = v3GenuineLines(fields)
    guard !genuineLines.isEmpty else { return outcome }

    let syncType = fields.first { $0.number == 1 }?.varintValue ?? 0
    // Each genuine line's start, as the completion reads it: an
    // unsynced response times no line, whatever the fields carry.
    // Tracked across the fills, like the v2 fill tracks its
    // base's starts — a line the timing fill just timed anchors
    // the syllable fill that follows it in the same pass.
    var lineStarts: [Int?] = genuineLines.map {
        syncType == 0 ? nil : $0.startMs
    }
    var timingMissing = v3TimingMissing(fields, lines: genuineLines)
    var translationMissing = v3TranslationMissing(fields, selectedLanguage: selectedLanguage)
    // The language list can be completed without any donor: when a
    // translation is present but field 18 is absent, its language
    // is readable from the translation itself.
    var languagesMissing = !fields.contains { $0.number == 18 }
        && fields.contains { $0.number == 5 }

    var filledLinePayloads: [Int: Data] = [:]
    // The field indices of lines that gained syncData in this
    // completion (a timing-rebuilt payload alone does not count).
    var syncFilledFieldIndices: Set<Int> = []
    var appendedFields = Data()
    var filledAny = false

    // The syllable lack, against the response as it currently
    // stands: karaoke on, some line timed (originally or by the
    // timing fill), and some line still without syncData.
    func syllablesMissingNow() -> Bool {
        guard UserDefaults.karaokeOptions.enabled else { return false }
        guard lineStarts.contains(where: { $0 != nil }) else { return false }
        return genuineLines.indices.contains {
            !genuineLines[$0].hasSyncData
                && !syncFilledFieldIndices.contains(genuineLines[$0].fieldIndex)
        }
    }

    guard timingMissing || translationMissing || syllablesMissingNow() || languagesMissing else {
        return outcome
    }

    for donorSource in donors {
        if !timingMissing && !translationMissing && !syllablesMissingNow() { break }
        outcome.consultedDonors.append(donorSource.label)
        guard let donor = donorSource.fetch() else { continue }
        let donorData = donor.data
        guard !donorData.lines.isEmpty else { continue }

        let baseLines = genuineLines.map { (startMs: $0.startMs, text: $0.text) }
        let donorLines = donorData.lines.map { (startMs: Int($0.offsetMs), text: $0.content) }

        if timingMissing {
            // Line timing: the donor's starts transplant onto
            // the unsynced response's lines under the coverage
            // gate (LyricsCompletion.lineTimingFill), exactly as
            // on the v2 route. A filled line's payload is rebuilt
            // with the filled start/end in place of fields 1/2 —
            // the end derived over the response as now timed,
            // the next later start above this one or start + 4s,
            // as the v1 fill derives it — and every other field
            // of the line re-emits byte for byte.
            let timingFill = LyricsCompletion.lineTimingFill(
                base: zip(lineStarts, genuineLines).map {
                    (startMs: $0.0, text: $0.1.text)
                },
                donor: donorData.lines.map {
                    (
                        startMs: donorData.syncType == .unsynced ? nil : Int($0.offsetMs),
                        text: $0.content
                    )
                }
            )

            if !timingFill.isEmpty {
                for (index, startMs) in timingFill {
                    lineStarts[index] = startMs
                }
                for (index, startMs) in timingFill {
                    let genuineLine = genuineLines[index]
                    let nextStart = lineStarts[(index + 1)...]
                        .compactMap { $0 }
                        .first { $0 > startMs }
                    let endMs = nextStart ?? startMs + 4000
                    var payload = protoFieldVarint(1, UInt64(bitPattern: Int64(startMs)))
                    payload += protoFieldVarint(2, UInt64(bitPattern: Int64(endMs)))
                    for field in protoFields(fields[genuineLine.fieldIndex].payload)
                    where field.number != 1 && field.number != 2 {
                        payload += field.raw
                    }
                    filledLinePayloads[genuineLine.fieldIndex] = payload
                }
                filledAny = true
                if !outcome.filledElements.contains("lineTiming") {
                    outcome.filledElements.append("lineTiming")
                }
                if LyricsCompletion.allTextLinesTimed(
                    zip(lineStarts, genuineLines).map {
                        (startMs: $0.0, text: $0.1.text)
                    }
                ) {
                    timingMissing = false
                }
            }
        }

        if translationMissing, let selectedLanguage,
           let alternative = donorData.alternatives.first(where: {
               $0.language == selectedLanguage && !$0.lines.isEmpty
           }),
           let alternativeLines = donorAlternativeLines(
               alternative,
               donorLineTexts: donorData.lines.map(\.content)
           ),
           let filledLines = LyricsCompletion.translationFill(
               base: baseLines,
               donor: donorLines,
               alternativeLines: alternativeLines
           ) {
            var message = Data()
            let language = v3LanguageData(
                code: alternative.language,
                isRtl: alternative.isRtlLanguage
            )
            if !language.isEmpty {
                message += protoFieldBytes(1, language)
            }
            for line in filledLines {
                message += protoFieldString(2, line)
            }
            // A genuine translation in another language may
            // already occupy field 5; the filled one is appended
            // after it, and a singular message field decodes as
            // its last occurrence — the selected language wins,
            // as an appended alternative does on the v2 route.
            appendedFields += protoFieldBytes(5, message)
            let listedLanguages = fields
                .filter { $0.number == 18 }
                .compactMap(\.stringValue)
            if !listedLanguages.contains(selectedLanguage) {
                appendedFields += protoFieldString(18, selectedLanguage)
            }
            languagesMissing = false
            translationMissing = false
            filledAny = true
            outcome.filledElements.append("translation")
        }

        if syllablesMissingNow() {
            // The pairing runs over the timed lines only — an
            // untimed line has nothing to anchor spans to — which
            // after a timing fill in this same pass includes the
            // lines the fill just timed, as on the v2 route.
            let timedIndices = lineStarts.indices.filter { lineStarts[$0] != nil }
            let pairingBase = timedIndices.map {
                (startMs: lineStarts[$0]!, text: genuineLines[$0].text)
            }
            var filledSyncData = false

            for pairing in LyricsGenuineAlignment.syllablePairings(
                base: pairingBase,
                donor: donorLines
            ) {
                let genuineLine = genuineLines[timedIndices[pairing.baseIndex]]
                let donorSyllables = donorData.lines[pairing.donorIndex].syllables

                guard !genuineLine.hasSyncData,
                      !syncFilledFieldIndices.contains(genuineLine.fieldIndex),
                      !donorSyllables.isEmpty else {
                    continue
                }

                // The line's payload as it currently stands: a
                // line the timing fill rebuilt keeps its filled
                // start/end, and the syncData appends to that.
                var payload = filledLinePayloads[genuineLine.fieldIndex]
                    ?? fields[genuineLine.fieldIndex].payload
                for syllable in donorSyllables {
                    var syncData = Data()
                    syncData += protoFieldVarint(
                        1, UInt64(bitPattern: syllable.startTimeMs + Int64(pairing.shiftMs))
                    )
                    syncData += protoFieldVarint(
                        2, UInt64(bitPattern: syllable.endTimeMs + Int64(pairing.shiftMs))
                    )
                    syncData += protoFieldVarint(3, UInt64(bitPattern: syllable.numChars))
                    payload += protoFieldBytes(4, syncData)
                }
                filledLinePayloads[genuineLine.fieldIndex] = payload
                syncFilledFieldIndices.insert(genuineLine.fieldIndex)
                filledAny = true
                filledSyncData = true
            }

            if filledSyncData,
               !outcome.filledElements.contains("syllables") {
                outcome.filledElements.append("syllables")
            }
        }
    }

    if languagesMissing,
       let translationField = fields.first(where: { $0.number == 5 }),
       let languageField = protoFields(translationField.payload).first(where: { $0.number == 1 }),
       let codeField = protoFields(languageField.payload).first(where: { $0.number == 1 }),
       let code = codeField.stringValue, !code.isEmpty {
        appendedFields += protoFieldString(18, code)
        filledAny = true
        outcome.filledElements.append("languages")
    }

    guard filledAny else { return outcome }

    // The syncType the completed response carries: a response
    // that gained syncData is rich-synced, whatever its lines
    // were timed as before; an unsynced response whose text
    // lines all carry a start after the timing fill is
    // line-synced. Anything else keeps the genuine value. An
    // unsynced response may not carry field 1 at all (the zero
    // default); then the promoted value is appended with the
    // other appended fields — field order does not matter to a
    // protobuf reader.
    var targetSyncType = syncType
    if !syncFilledFieldIndices.isEmpty {
        targetSyncType = 2
    } else if syncType == 0,
              LyricsCompletion.allTextLinesTimed(
                  zip(lineStarts, genuineLines).map {
                      (startMs: $0.0, text: $0.1.text)
                  }
              ) {
        targetSyncType = 1
    }
    let syncTypeIndex = fields.firstIndex(where: { $0.number == 1 })
    if targetSyncType != syncType, syncTypeIndex == nil {
        appendedFields += protoFieldVarint(1, targetSyncType)
    }

    var result = Data()
    for (index, field) in fields.enumerated() {
        if let payload = filledLinePayloads[index] {
            result += protoFieldBytes(2, payload)
        } else if targetSyncType != syncType && index == syncTypeIndex {
            result += protoFieldVarint(1, targetSyncType)
        } else {
            result += field.raw
        }
    }
    result += appendedFields
    outcome.data = result
    return outcome
}

/// The donor layers for a genuine V3 base, in the cascade's
/// configured order: the entries below the base — Spotify's own
/// lyrics, on the one path this function serves — in the user's
/// order (LyricsCascadeSettings), each consulted the same way as
/// on the v2 route — a provider's stored answer first, then
/// online (the selected provider through
/// getLyricsDataForCurrentTrack, any other provider through a
/// donor fetch). The layers are lazy and labeled: each closure
/// fetches its layer only when the completion loop reaches it,
/// and the loop stops reaching once nothing fillable is missing
/// — the same cutoff shape as v2, where a saved answer that
/// fills the lack means the online fetch never runs. The label
/// names the layer for the serve's log line.
///
/// The serve's own pass takes the layers with `includeOnline`
/// false — stored answers only, nothing that waits on the
/// network; the background pass (see
/// eeveeLyricsWrapperDataUnsharedImpl) takes the full list and
/// re-runs the completion over the genuine response, exactly as
/// the single-pass serve ran it.
private func v3DonorLyrics(_ path: String, includeOnline: Bool = true) -> [(label: String, fetch: () -> Lyrics?)] {
    let selectedSource = UserDefaults.lyricsSource
    var donors: [(label: String, fetch: () -> Lyrics?)] = []

    for entry in UserDefaults.lyricsCascadeSettings.donors(below: .official) {
        guard let provider = entry.provider else { continue }

        donors.append((label: "\(entry.rawValue)(saved)", fetch: {
            guard let trackId = extractTrackId(from: path),
                  let savedEntry = cascadeSavedEntry(trackId: trackId, source: provider)
            else { return nil }
            return savedDisplayLyrics(savedEntry)
        }))
        if includeOnline {
            donors.append((label: "\(entry.rawValue)(online)", fetch: {
                if provider == selectedSource {
                    guard let donorData = try? getLyricsDataForCurrentTrack(path, originalLyrics: nil)
                    else { return nil }
                    return try? Lyrics(serializedBytes: donorData)
                }
                guard let trackId = extractTrackId(from: path) else { return nil }
                return try? loadCascadeDonorLyricsForTrackId(trackId, source: provider)
            }))
        }
    }

    return donors
}

/// Lyrics hook entry point for v3 requests. The cascade's
/// settings mean the same here as on the v2 route (design.md
/// §11): the first active entry in the user's order is the base,
/// the entries below it only fill what the base lacks, and with
/// the cascade off the legacy chain runs — the selected provider
/// replaces Spotify's lyrics, and Spotify's stand only when the
/// chain throws.
///
/// The one path this entry point can serve directly is a genuine
/// base: when Spotify's own lyrics are the first active entry and
/// the genuine wrapper carries lines, the genuine response is the
/// base and is completed at the byte level from the entries below
/// it (see completedV3ResponseData) — a provider base cannot take
/// its place there, because the completion works on the genuine
/// body itself. Every other arrangement is answered by the same
/// per-task v1 flow the v2 route produces (eeveeLyricsData),
/// re-encoded as a wrapper: no genuine lyrics (this route answers
/// 404 for tracks without official lyrics), the cascade off,
/// Spotify's own lyrics switched off, or a provider ranked above
/// Spotify's own lyrics. The v1 flow cannot consult the genuine
/// body (it does not parse as V1 Lyrics), so when Spotify's
/// lyrics would have been the base in the v2 walk but are
/// outranked or switched off here, the flow finds no genuine
/// answer to stand on: if a provider answers, it is the base; if
/// nothing answers, the flow throws and the hook serves the
/// genuine buffer — Spotify's lyrics stand, uncompleted, rather
/// than a wrong base being served.
/// The shared entry point the hooks call: one computation per
/// task (LyricsTaskState.forWrapperTask), so the genuine-base
/// completion and its donor fetches — the selected provider's
/// full fetch among them — never run twice for the same request
/// when both delegates and the callbacks ask, as they do on the
/// v2 route.
func eeveeLyricsWrapperData(_ path: String, genuineData: Data, task: URLSessionTask) throws -> Data {
    try LyricsTaskState.forWrapperTask(task).result {
        try eeveeLyricsWrapperDataUnshared(path, genuineData: genuineData, task: task)
    }
}

/// The v3 route under the session memo (LyricsServeMemo), keyed
/// apart from the v1 route's payloads (lyricsServeKey): a serve of
/// this track under the current settings already ran — or a fetch
/// for it finished late on the v1 side and the v1 flow this route
/// delegates to would find its payload — so replay the recorded
/// wrapper instead of running the completion and its donor
/// fetches again. An official-base completion is the expensive
/// case this exists for: its donors' online answers are never
/// saved, so without the memo every reopen re-fetched them all.
private func eeveeLyricsWrapperDataUnshared(_ path: String, genuineData: Data, task: URLSessionTask) throws -> Data {
    guard let trackId = extractTrackId(from: path) else {
        return try eeveeLyricsWrapperDataUnsharedImpl(path, genuineData: genuineData, task: task)
    }
    let fingerprint = lyricsServeFingerprint(forTrackId: trackId)
    let memoKey = lyricsServeKey(route: "v3", trackId: trackId)
    if let memoized = LyricsServeMemo.shared.data(forKey: memoKey, fingerprint: fingerprint) {
        writeDebugLog("[Lyrics][Cascade] v3 \(trackId): serve memo hit — the chain did not re-run")
        return memoized
    }
    let data = try eeveeLyricsWrapperDataUnsharedImpl(path, genuineData: genuineData, task: task)
    LyricsServeMemo.shared.store(data, forKey: memoKey, fingerprint: fingerprint)
    return data
}

private func eeveeLyricsWrapperDataUnsharedImpl(_ path: String, genuineData: Data, task: URLSessionTask) throws -> Data {
    let cascadeSettings = UserDefaults.lyricsCascadeSettings
    let trackId = extractTrackId(from: path) ?? "unknown"
    let genuineHasLyrics = wrapperHasLyrics(genuineData)

    // With the lyrics source set to Spotify itself ("not
    // replaced"), nothing replaces or completes Spotify's answer
    // on this route either — the same gate the v2 route's serve
    // applies. The genuine wrapper stands exactly as sent.
    guard UserDefaults.lyricsSource.isReplacingLyrics else {
        writeDebugLog("[Lyrics][Cascade] v3 \(trackId): route=genuine (the source does not replace lyrics)")
        return genuineData
    }

    // The v1 flow's answer to this request, re-encoded as a
    // wrapper. The route taken is logged; the flow's own cascade
    // serve logs its base, donors and fills as on the v2 route.
    func v1FlowAnswer(reason: String) throws -> Data {
        writeDebugLog("[Lyrics][Cascade] v3 \(trackId): route=v1 flow (\(reason))")
        let v1Data = try eeveeLyricsData(
            path,
            originalLyrics: nil,
            spotifyHasOwnLyrics: genuineHasLyrics,
            task: task
        )
        let lyrics = try Lyrics(serializedBytes: v1Data)
        return lyricsWrapperData(from: lyrics)
    }

    guard genuineHasLyrics else {
        return try v1FlowAnswer(reason: "no genuine lyrics")
    }

    // No stored arrangement, no cascade on this route either:
    // there is no default order to consult, and the v1 flow's
    // pre-cascade chain serves the selected source alone, as on
    // the v2 route.
    guard UserDefaults.hasStoredLyricsCascadeSettings else {
        return try v1FlowAnswer(reason: "no cascade arrangement stored")
    }

    guard cascadeSettings.enabled else {
        return try v1FlowAnswer(reason: "cascade off")
    }

    guard cascadeSettings.activeOrder.first == .official else {
        return try v1FlowAnswer(
            reason: cascadeSettings.activeOrder.contains(.official)
                ? "a provider is ranked above Spotify's lyrics"
                : "Spotify's lyrics are switched off"
        )
    }

    // Spotify's own lyrics are the first active entry and the
    // genuine wrapper carries lines: the genuine response is the
    // base, completed at the byte level from every active entry
    // below it.
    let wrapperFields = protoFields(genuineData)

    guard let responseIndex = wrapperFields.firstIndex(where: {
        $0.number == 2 && $0.wireType == 2
    }) else {
        writeDebugLog("[Lyrics][Cascade] v3 \(trackId): base=official(genuine), donors=[], filled=[]")
        return genuineData
    }

    let selectedLanguage = UserDefaults.standard.string(
        forKey: LyricsDto.selectedTranslationLanguageKey
    )
    let response = wrapperFields[responseIndex].payload

    // The genuine wrapper with a completed response body in
    // place of the genuine one; every other field re-emits
    // byte for byte.
    func wrap(_ completed: Data) -> Data {
        var wrapper = Data()
        for (index, field) in wrapperFields.enumerated() {
            wrapper += index == responseIndex
                ? protoFieldBytes(2, completed)
                : field.raw
        }
        return wrapper
    }

    // Donors are consulted only when the genuine response
    // lacks something they could fill; a response missing
    // only its translation language list is completed
    // without any provider traffic.
    let responseFields = protoFields(response)
    let genuineLines = v3GenuineLines(responseFields)
    let needsDonors = v3TimingMissing(responseFields, lines: genuineLines)
        || v3TranslationMissing(
            responseFields, selectedLanguage: selectedLanguage
        ) || v3SyllablesMissing(responseFields, lines: genuineLines)

    // The serve's own pass, as on the v2 route: the genuine
    // base completed by the stored donor answers only — an
    // online donor's fetch (a bounded wait of tens of seconds,
    // for the selected provider the full selected fetch) no
    // longer sits in this response. When an online donor could
    // still fill something, the completion continues in the
    // background below.
    let outcome = completedV3ResponseData(
        response,
        donors: needsDonors ? v3DonorLyrics(path, includeOnline: false) : [],
        selectedLanguage: selectedLanguage
    )

    writeDebugLog(
        "[Lyrics][Cascade] v3 \(trackId): base=official(genuine), "
            + "donors=[\(outcome.consultedDonors.joined(separator: ", "))], "
            + "filled=[\(outcome.filledElements.joined(separator: ", "))]"
    )

    // Whether the locally completed body still lacks something
    // an online donor could fill, and whether any donor below
    // the base has an online layer at all.
    func stillLacks(_ body: Data) -> Bool {
        let bodyFields = protoFields(body)
        let bodyLines = v3GenuineLines(bodyFields)
        return v3TimingMissing(bodyFields, lines: bodyLines)
            || v3TranslationMissing(bodyFields, selectedLanguage: selectedLanguage)
            || v3SyllablesMissing(bodyFields, lines: bodyLines)
    }
    let onlineCompletionPending = needsDonors
        && stillLacks(outcome.data ?? response)
        && cascadeSettings.donors(below: .official).contains { $0.provider != nil }

    if onlineCompletionPending, let realTrackId = extractTrackId(from: path) {
        // The full completion, off the response path: every
        // donor layer (stored, then online) over the genuine
        // response, on the background completion's queue — the
        // walk this serve used to run inline. The entry point
        // records this serve's wrapper — the provisional one —
        // in the session memo under the same key and fingerprint
        // the background pass finishes under; the completed
        // wrapper replaces it there, so the track's next request
        // serves the completed form. If the fingerprint has
        // moved on by then, the settings changed under the
        // walk and the result is dropped instead. (Without a
        // track ID there is no memo entry to finish, and the
        // entry point does not record one either.)
        let fingerprint = lyricsServeFingerprint(forTrackId: realTrackId)
        let memoKey = lyricsServeKey(route: "v3", trackId: realTrackId)
        let scheduled = CascadeBackgroundCompletion.shared.begin(
            key: memoKey + "|" + fingerprint
        ) {
            let fullOutcome = completedV3ResponseData(
                response,
                donors: v3DonorLyrics(path, includeOnline: true),
                selectedLanguage: selectedLanguage
            )
            guard lyricsServeFingerprint(forTrackId: realTrackId) == fingerprint else {
                writeDebugLog("[Lyrics][Cascade] v3 \(realTrackId): background completion dropped — the settings changed under it")
                return
            }
            if let completed = fullOutcome.data {
                LyricsServeMemo.shared.store(
                    wrap(completed), forKey: memoKey, fingerprint: fingerprint
                )
            }
            writeDebugLog(
                "[Lyrics][Cascade] v3 \(realTrackId): background completion finished, "
                    + "filled=[\(fullOutcome.filledElements.joined(separator: ", "))]; "
                    + "the completed payload waits in the serve memo"
            )
        }
        if scheduled {
            writeDebugLog("[Lyrics][Cascade] v3 \(trackId): online completion continues in the background")
        }
    }

    if let completed = outcome.data {
        return wrap(completed)
    }

    return genuineData
}
