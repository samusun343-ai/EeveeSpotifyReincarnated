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
// genuine-base completion below decodes the genuine body into the
// shared model for the cascade's one completion engine, and
// re-assembles the response around the genuine fields for every slot
// the completion does not manage: fields Eevee does not model (colors
// live on the wrapper, outside the response) pass through untouched.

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

/// Reading one level's fields by number — the decode side of
/// the shell below, over a walked field list.
private extension Array where Element == ProtoField {
    func firstVarint(_ number: Int) -> UInt64? {
        first { $0.number == number }?.varintValue
    }

    func firstString(_ number: Int) -> String? {
        first { $0.number == number && $0.wireType == 2 }?.stringValue
    }

    func firstPayload(_ number: Int) -> Data? {
        first { $0.number == number && $0.wireType == 2 }?.payload
    }

    func payloads(_ number: Int) -> [Data] {
        filter { $0.number == number && $0.wireType == 2 }.map(\.payload)
    }

    func strings(_ number: Int) -> [String] {
        filter { $0.number == number && $0.wireType == 2 }.compactMap(\.stringValue)
    }
}

/// Whether a genuine LyricsWrapperResponse body carries lyrics:
/// its LyricsResponse (field 2) holds at least one line (field 2).
private func wrapperHasLyrics(_ data: Data) -> Bool {
    protoFields(data).payloads(2).contains {
        !protoFields($0).payloads(2).isEmpty
    }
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

/// One genuine V3 line message decoded into the shared model:
/// start/end, words and syncData become the V1 line's offset,
/// end, content and syllables — the same values the synthesis
/// (v3LineData) encodes back.
private func v3DecodedLine(_ payload: Data) -> LyricsLine {
    let fields = protoFields(payload)
    var line = LyricsLine()
    if let start = fields.firstVarint(1) {
        line.offsetMs = Int32(truncatingIfNeeded: Int64(bitPattern: start))
    }
    if let end = fields.firstVarint(2) {
        line.endTimeMs = Int64(bitPattern: end)
    }
    line.content = fields.firstString(3) ?? ""
    line.syllables = fields.payloads(4).map { syncData in
        let syncFields = protoFields(syncData)
        var syllable = LyricsLineSyllable()
        if let start = syncFields.firstVarint(1) {
            syllable.startTimeMs = Int64(bitPattern: start)
        }
        if let end = syncFields.firstVarint(2) {
            syllable.endTimeMs = Int64(bitPattern: end)
        }
        if let chars = syncFields.firstVarint(3) {
            syllable.numChars = Int64(bitPattern: chars)
        }
        return syllable
    }
    return line
}

/// A genuine V3 LyricsResponse decoded into the shared model
/// the cascade's completion works on (Lyrics), so a genuine
/// base is completed by the one engine and the one walk the
/// v2 route uses (applyLyricsCompletion / cascadeComplete)
/// instead of a byte-level second implementation. The mapping
/// is the synthesis' inverse: the sync type, lines and preview
/// lines carry over; the provider message becomes the model's
/// three provider strings; the response's one translation
/// (field 5) becomes its one alternative; the language message
/// becomes the language code; the cap status and the
/// translation language list (field 18) carry over. What the
/// model cannot hold — the language message's RTL flag, the
/// provider message's exact bytes — is not lost in the serve:
/// the completed response is re-assembled around the genuine
/// fields for every slot the completion does not manage (see
/// v3CompletedResponseData).
private func v3GenuineLyrics(from responseFields: [ProtoField]) -> Lyrics {
    var data = LyricsData()

    if let raw = responseFields.firstVarint(1) {
        data.syncType = LyricsSyncType(rawValue: Int(raw)) ?? .unsynced
    }
    data.lines = responseFields.payloads(2).map(v3DecodedLine)
    data.previewLines = responseFields.payloads(3).map(v3DecodedLine)

    if let providerPayload = responseFields.firstPayload(4) {
        let providerFields = protoFields(providerPayload)
        let name = providerFields.firstString(1) ?? ""
        data.providedBy = name
        data.provider = providerFields.firstString(3) ?? name
        data.providerLyricsID = providerFields.firstString(2) ?? ""
    }

    if let translationPayload = responseFields.firstPayload(5) {
        let translationFields = protoFields(translationPayload)
        var alternative = LyricsAlternative()
        if let languagePayload = translationFields.firstPayload(1) {
            let languageFields = protoFields(languagePayload)
            alternative.language = languageFields.firstString(1) ?? ""
            alternative.isRtlLanguage = (languageFields.firstVarint(2) ?? 0) != 0
        }
        alternative.lines = translationFields.strings(2)
        data.alternatives = [alternative]
    }

    if let languagePayload = responseFields.firstPayload(6) {
        data.language = protoFields(languagePayload).firstString(1) ?? ""
    }

    if let raw = responseFields.firstVarint(7) {
        data.capStatus = LyricsCapStatus(rawValue: Int(raw)) ?? .none
    }

    data.translationLanguages = responseFields.strings(18)

    var lyrics = Lyrics()
    lyrics.data = data
    return lyrics
}

/// The language of a genuine response's own translation
/// (field 5), read from the field itself.
private func v3GenuineTranslationLanguage(_ fields: [ProtoField]) -> String? {
    fields.firstPayload(5)
        .flatMap { protoFields($0).firstPayload(1) }
        .flatMap { protoFields($0).firstString(1) }
}

/// What completing a genuine V3 base produced: the completed
/// response body (nil when nothing was filled — the genuine
/// body stands exactly as sent) and the elements filled, for
/// the serve's log line.
private struct V3CompletedResponse {
    var data: Data?
    var filledElements: [String] = []
}

/// Re-assembles a genuine V3 LyricsResponse around a completed
/// base. Only the slots the completion manages are rebuilt
/// from the model — the sync type (field 1, where it changed),
/// the lines (field 2) and the translation the walk filled
/// (field 5, appended after the genuine body: a singular
/// message field decodes as its last occurrence, so the filled
/// translation wins over a genuine one in another language, as
/// an appended alternative does on the v2 route) — plus the
/// translation language list's completions (field 18, below).
/// Everything else — the preview lines, the provider message,
/// the lyrics' language (whose RTL flag the model cannot
/// hold), the cap status, and any field Eevee does not model —
/// is re-emitted byte for byte from the genuine body, in its
/// original position.
///
/// The language list is completed the way the byte-level
/// completion completed it: a list the genuine response
/// carries keeps its entries, with the selected language
/// appended when a translation fill lands and it is not
/// listed; a response with a translation but no list at all
/// gains the translation's own language — a fill that needs no
/// donor, and does not run when a translation fill just
/// appended the selected language (the list then exists).
private func v3CompletedResponseData(
    genuineFields: [ProtoField],
    completed: Lyrics,
    walkFilledElements: [String],
    selectedLanguage: String?
) -> V3CompletedResponse {
    let data = completed.data
    var filledElements = walkFilledElements
    var appended = Data()

    let translationFilled = walkFilledElements.contains(
        LyricsCompletion.Element.translation.rawValue
    )
    if translationFilled, let selectedLanguage,
       let alternative = data.alternatives.first(where: {
           $0.language == selectedLanguage
       }) {
        var message = Data()
        let language = v3LanguageData(
            code: alternative.language,
            isRtl: alternative.isRtlLanguage
        )
        if !language.isEmpty {
            message += protoFieldBytes(1, language)
        }
        for line in alternative.lines {
            message += protoFieldString(2, line)
        }
        appended += protoFieldBytes(5, message)
        if !genuineFields.strings(18).contains(selectedLanguage) {
            appended += protoFieldString(18, selectedLanguage)
        }
    }

    if !genuineFields.contains(where: { $0.number == 18 }),
       !translationFilled,
       let code = v3GenuineTranslationLanguage(genuineFields),
       !code.isEmpty {
        appended += protoFieldString(18, code)
        filledElements.append("languages")
    }

    // The sync type the completed response carries, where the
    // completion changed it: a genuine response may not carry
    // field 1 at all (the zero default); then the promoted
    // value is appended with the other appended fields — field
    // order does not matter to a protobuf reader.
    let genuineSyncRaw = genuineFields.firstVarint(1).map { Int($0) } ?? 0
    let completedSyncRaw = data.syncType.rawValue
    if !genuineFields.contains(where: { $0.number == 1 }),
       completedSyncRaw != genuineSyncRaw {
        appended += protoFieldVarint(1, UInt64(completedSyncRaw))
    }

    guard !filledElements.isEmpty else {
        return V3CompletedResponse(data: nil, filledElements: filledElements)
    }

    var result = Data()
    var linesEmitted = false
    for field in genuineFields {
        switch field.number {
        case 1:
            // The sync type: the completed value where the
            // completion changed it, the genuine field where
            // it did not (an absent field 1 is the appended
            // case above).
            if genuineSyncRaw != completedSyncRaw {
                result += protoFieldVarint(1, UInt64(completedSyncRaw))
            } else {
                result += field.raw
            }
        case 2:
            // The lines: the completed lines, emitted once, in
            // place of the first genuine line field.
            if !linesEmitted {
                linesEmitted = true
                for line in data.lines {
                    result += protoFieldBytes(2, v3LineData(
                        startMs: Int64(line.offsetMs),
                        endMs: line.endTimeMs,
                        words: line.content,
                        syllables: line.syllables
                    ))
                }
            }
        default:
            result += field.raw
        }
    }
    result += appended
    return V3CompletedResponse(data: result, filledElements: filledElements)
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
/// base, decoded into the shared model, completed by the cascade
/// walk from the entries below it, and re-assembled around its
/// own genuine fields (see v3GenuineLyrics /
/// v3CompletedResponseData) — a provider base cannot take its
/// place there, because the completion works on the genuine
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
    // genuine wrapper carries lines: the genuine response is
    // the base, decoded into the shared model and completed by
    // the one cascade walk (cascadeComplete) from every active
    // entry below it — the same walk, engine and fetch forms
    // the v2 route's serve runs, with the selected provider's
    // online answer taken through its full fetch (with no
    // genuine body to hand it: the v3 body does not parse as
    // V1 Lyrics) and any other provider's through a donor
    // fetch.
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
    let responseFields = protoFields(wrapperFields[responseIndex].payload)
    var base = v3GenuineLyrics(from: responseFields)
    let selectedSource = UserDefaults.lyricsSource

    // Donors are consulted only when the genuine response
    // lacks something they could fill; a response missing
    // only its translation language list is completed
    // without any provider traffic (v3CompletedResponseData).
    var walk = CascadeWalkRecord()
    if !LyricsCompletion.missingElements(
        in: lyricsCompletionBaseView(base),
        selectedLanguage: selectedLanguage,
        karaokeEnabled: UserDefaults.karaokeOptions.enabled
    ).isEmpty {
        walk = cascadeComplete(
            &base,
            entries: cascadeSettings.donors(below: .official),
            selectedLanguage: selectedLanguage,
            savedAnswer: { provider in
                extractTrackId(from: path).flatMap {
                    cascadeStoredAnswer(trackId: $0, provider: provider)
                }
            },
            onlineAnswer: { provider in
                if provider == selectedSource {
                    guard let donorData = try? getLyricsDataForCurrentTrack(
                        path, originalLyrics: nil
                    ) else { return nil }
                    return try? Lyrics(serializedBytes: donorData)
                }
                guard let trackId = extractTrackId(from: path) else { return nil }
                return try? loadCascadeDonorLyricsForTrackId(
                    trackId, source: provider
                )
            },
            officialAnswer: { nil }
        )
    }

    let outcome = v3CompletedResponseData(
        genuineFields: responseFields,
        completed: base,
        walkFilledElements: walk.filledElements,
        selectedLanguage: selectedLanguage
    )

    writeDebugLog(
        "[Lyrics][Cascade] v3 \(trackId): base=official(genuine), "
            + "donors=[\(walk.consultedDonors.joined(separator: ", "))], "
            + "filled=[\(outcome.filledElements.joined(separator: ", "))]"
    )

    if let completed = outcome.data {
        var wrapper = Data()
        for (index, field) in wrapperFields.enumerated() {
            wrapper += index == responseIndex
                ? protoFieldBytes(2, completed)
                : field.raw
        }
        return wrapper
    }

    return genuineData
}
