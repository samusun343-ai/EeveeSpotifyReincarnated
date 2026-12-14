import Foundation

/// Parses a TTML document of the shape lrc.red serves and LiriQo
/// embeds (Apple Music's TTML conventions included). Every `<p>` is
/// one lyric line; the parser keeps, per line, the lead text with
/// background vocals (`ttm:role="x-bg"`) separated out, the word /
/// syllable timings from nested `<span begin end>` elements with
/// their whitespace word boundaries, the singer (`ttm:agent`,
/// resolved against the head's agent registry), and the section
/// (`itunes:songPart` / `lrc:songPart` on the enclosing `<div>`).
/// The head's `<translations>` and `<transliterations>` are kept
/// per language, keyed by line key, and `<songwriters>` are
/// collected for the credits. Inline `x-translation` / `x-roman`
/// spans are captured per line instead of mixing into the lead.
///
/// Verified against real lrc.red documents (2026-12-14): agents
/// registered without names, `lrc:songPart`, decimal-second and
/// `m:ss.mmm` times, x-bg spans nested inside the line (and inside
/// transliteration texts), transliterations that duplicate the
/// body, and empty `<translations/>`.
class LyricsTTMLParser: NSObject, XMLParserDelegate {
    struct Line {
        var key: String?
        var text: String
        var beginMs: Int?
        var endMs: Int?
        var syllables: [KaraokeSyllableDto] = []
        var backgroundSyllables: [KaraokeSyllableDto] = []
        var agentId: String?
        var songPart: String?
        var inlineTranslation: String?
        var inlineTransliteration: String?
    }

    struct Agent {
        var type: String?
        var name: String?
    }

    private(set) var lines: [Line] = []
    private(set) var agents: [String: Agent] = [:]
    private(set) var songwriters: [String] = []
    /// Language code → line key → text, in document order.
    private(set) var translations: [(language: String?, byKey: [String: String])] = []
    private(set) var transliterations: [(language: String?, byKey: [String: String])] = []

    /// Compatibility view for the existing callers.
    var lineEntries: [(key: String?, text: String)] {
        lines.map { (key: $0.key, text: $0.text) }
    }

    // MARK: Selection

    /// The translation aligned to the given line keys in order, in
    /// the best-matching language — or nil unless a language covers
    /// EVERY key. Partial coverage is rejected outright: Spotify
    /// renders translation lines positionally against the body, so a
    /// gap would silently shift every line after it.
    func translation(matchingLineKeys keys: [String?],
                     preferredLanguages: [String] = Locale.preferredLanguages) -> LyricsTranslationDto? {
        guard let chosen = Self.choose(from: translations, keys: keys,
                                       preferredLanguages: preferredLanguages) else {
            return nil
        }
        return LyricsTranslationDto(languageCode: chosen.language ?? "und", lines: chosen.lines)
    }

    /// Per-line transliteration texts aligned to the given keys, in
    /// the best-matching language, or nil unless every key resolves.
    func transliteration(matchingLineKeys keys: [String?],
                         preferredLanguages: [String] = Locale.preferredLanguages) -> [String]? {
        Self.choose(from: transliterations, keys: keys,
                    preferredLanguages: preferredLanguages)?.lines
    }

    private static func choose(from sets: [(language: String?, byKey: [String: String])],
                               keys: [String?],
                               preferredLanguages: [String]) -> (language: String?, lines: [String])? {
        let complete = sets.compactMap { set -> (language: String?, lines: [String])? in
            var lines: [String] = []
            for key in keys {
                guard let key, let text = set.byKey[key] else { return nil }
                lines.append(text)
            }
            return (set.language, lines)
        }
        guard !complete.isEmpty else { return nil }
        // Exact language match first, then same primary subtag
        // (ja-Latn answers a ja preference and the reverse), then
        // document order.
        for preferred in preferredLanguages {
            if let hit = complete.first(where: {
                $0.language?.caseInsensitiveCompare(preferred) == .orderedSame
            }) { return hit }
        }
        for preferred in preferredLanguages {
            let primary = preferred.split(separator: "-").first.map(String.init)?.lowercased()
            if let hit = complete.first(where: {
                $0.language?.split(separator: "-").first.map(String.init)?.lowercased() == primary
            }) { return hit }
        }
        return complete.first
    }

    /// Karaoke lines for the custom view, with duet alignment
    /// resolved: the most frequent person agent is the lead side,
    /// other person agents are opposite-aligned, group agents are
    /// neither. Lines without syllable timing get word pieces that
    /// light up at the line start (line-sync fill), so a timed
    /// document always yields a complete custom view.
    func karaokeLines() -> [KaraokeLineDto] {
        var personCounts: [String: Int] = [:]
        for line in lines {
            guard let agentId = line.agentId, agents[agentId]?.type != "group" else { continue }
            personCounts[agentId, default: 0] += 1
        }
        let leadAgent = personCounts.max { $0.value < $1.value }?.key
        let hasMultipleSingers = personCounts.count > 1

        return lines.compactMap { line in
            guard let beginMs = line.beginMs else { return nil }
            let endMs = max(line.endMs ?? beginMs, beginMs)
            let syllables: [KaraokeSyllableDto]
            if line.syllables.isEmpty {
                syllables = line.text.split(whereSeparator: { $0.isWhitespace }).map {
                    KaraokeSyllableDto(text: String($0), startMs: beginMs, endMs: beginMs,
                                       isPartOfWord: false)
                }
            } else {
                syllables = line.syllables
            }
            guard !syllables.isEmpty else { return nil }
            let isGroup = line.agentId.map { agents[$0]?.type == "group" } ?? false
            return KaraokeLineDto(
                syllables: syllables,
                startMs: beginMs,
                endMs: max(endMs, syllables.last?.endMs ?? endMs),
                agentId: line.agentId,
                agentName: line.agentId.flatMap { agents[$0]?.name },
                isGroupAgent: isGroup ? true : nil,
                isOppositeAligned: hasMultipleSingers && !isGroup
                    && line.agentId != nil && line.agentId != leadAgent ? true : nil,
                backgroundSyllables: line.backgroundSyllables.isEmpty ? nil : line.backgroundSyllables,
                songPart: line.songPart,
                translation: line.key.flatMap { key in
                    Self.choose(from: translations, keys: [key],
                                preferredLanguages: Locale.preferredLanguages)?.lines.first
                } ?? line.inlineTranslation,
                transliteration: line.key.flatMap { key in
                    Self.choose(from: transliterations, keys: [key],
                                preferredLanguages: Locale.preferredLanguages)?.lines.first
                } ?? line.inlineTransliteration
            )
        }
    }

    var agentNames: [String: String] {
        agents.compactMapValues { $0.name }
    }

    // MARK: Time parsing

    /// TTML clock times as served: decimal seconds ("15.572"),
    /// "m:ss.mmm", "hh:mm:ss.mmm", and the offset forms "12.3s" /
    /// "123ms".
    static func parseTimeMs(_ value: String?) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
            return nil
        }
        if value.hasSuffix("ms"), let ms = Double(value.dropLast(2)) {
            return Int(ms.rounded())
        }
        if value.hasSuffix("s"), let seconds = Double(value.dropLast()) {
            return Int((seconds * 1000).rounded())
        }
        let parts = value.split(separator: ":").map(String.init)
        guard parts.count <= 3, let seconds = Double(parts.last ?? "") else { return nil }
        var total = seconds
        if parts.count >= 2 {
            guard let minutes = Double(parts[parts.count - 2]) else { return nil }
            total += minutes * 60
        }
        if parts.count == 3 {
            guard let hours = Double(parts[0]) else { return nil }
            total += hours * 3600
        }
        return Int((total * 1000).rounded())
    }

    // MARK: XMLParserDelegate

    private struct SpanContext {
        var role: String?
        var beginMs: Int?
        var endMs: Int?
        var text = ""
        var sawChildSpan = false
    }

    private var elementStack: [String] = []
    private var divStack: [(songPart: String?, agentId: String?)] = []

    private var currentLine: Line?
    private var spanStack: [SpanContext] = []
    private var pendingWordBoundary = false
    private var pendingBackgroundBoundary = false

    private var currentAgentId: String?
    private var insideAgentName = false
    private var agentNameText = ""

    private var insideSongwriter = false
    private var songwriterText = ""

    private var metadataKind: String? // "translations" or "transliterations"
    private var currentSetLanguage: String?
    private var currentSetByKey: [String: String] = [:]
    private var insideSetText = false
    private var currentSetKey: String?
    private var currentSetText = ""
    private var setTextSpanDepth = 0
    private var setTextInBackground = false

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        elementStack.append(elementName)
        switch elementName {
        case "ttm:agent":
            if currentLine == nil, metadataKind == nil {
                currentAgentId = attributeDict["xml:id"]
                if let id = currentAgentId {
                    agents[id] = Agent(type: attributeDict["type"], name: agents[id]?.name)
                }
            }
        case "ttm:name":
            if currentAgentId != nil {
                insideAgentName = true
                agentNameText = ""
            }
        case "songwriter":
            insideSongwriter = true
            songwriterText = ""
        case "translations", "transliterations":
            metadataKind = elementName
        case "translation", "transliteration":
            if metadataKind != nil {
                currentSetLanguage = attributeDict["xml:lang"]
                currentSetByKey = [:]
            }
        case "text":
            if metadataKind != nil, let key = attributeDict["for"] {
                insideSetText = true
                currentSetKey = key
                currentSetText = ""
                setTextSpanDepth = 0
                setTextInBackground = false
            }
        case "div":
            divStack.append((
                songPart: attributeDict["itunes:songPart"] ?? attributeDict["itunes:song-part"]
                    ?? attributeDict["lrc:songPart"] ?? attributeDict["songPart"],
                agentId: attributeDict["ttm:agent"]
            ))
        case "p":
            if metadataKind == nil {
                currentLine = Line(
                    key: attributeDict["lrc:key"] ?? attributeDict["itunes:key"]
                        ?? attributeDict["key"] ?? attributeDict["xml:id"],
                    text: "",
                    beginMs: Self.parseTimeMs(attributeDict["begin"]),
                    endMs: Self.parseTimeMs(attributeDict["end"]),
                    agentId: attributeDict["ttm:agent"] ?? divStack.last?.agentId,
                    songPart: divStack.last(where: { $0.songPart != nil })?.songPart
                )
                spanStack = []
                pendingWordBoundary = false
                pendingBackgroundBoundary = false
            }
        case "span":
            if insideSetText {
                setTextSpanDepth += 1
                if attributeDict["ttm:role"] == "x-bg" { setTextInBackground = true }
            } else if currentLine != nil {
                if !spanStack.isEmpty {
                    spanStack[spanStack.count - 1].sawChildSpan = true
                }
                spanStack.append(SpanContext(
                    role: attributeDict["ttm:role"],
                    beginMs: Self.parseTimeMs(attributeDict["begin"]),
                    endMs: Self.parseTimeMs(attributeDict["end"])
                ))
                if let agent = attributeDict["ttm:agent"], currentLine?.agentId == nil {
                    currentLine?.agentId = agent
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideAgentName {
            agentNameText += string
            return
        }
        if insideSongwriter {
            songwriterText += string
            return
        }
        if insideSetText {
            // Background vocals inside a translation/transliteration
            // text belong to the sub-line, not the lead text.
            if !setTextInBackground {
                currentSetText += string
            }
            return
        }
        guard currentLine != nil else { return }

        if spanStack.isEmpty {
            // Character data directly in the line: either untimed
            // lead text, or the whitespace between word spans that
            // carries the word boundary.
            if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !string.isEmpty {
                    pendingWordBoundary = true
                    if !currentLine!.text.isEmpty, !currentLine!.text.hasSuffix(" ") {
                        currentLine!.text += " "
                    }
                }
            } else {
                currentLine!.text += string
            }
            return
        }
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Whitespace between nested spans (inside an x-bg
            // wrapper, say) carries the word boundary just like
            // whitespace between top-level word spans.
            if spanStack.contains(where: { $0.role == "x-bg" }) {
                pendingBackgroundBoundary = true
            } else {
                pendingWordBoundary = true
            }
            return
        }
        spanStack[spanStack.count - 1].text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if !elementStack.isEmpty { elementStack.removeLast() }
        switch elementName {
        case "ttm:name":
            if insideAgentName, let id = currentAgentId {
                let name = agentNameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { agents[id]?.name = name }
            }
            insideAgentName = false
        case "ttm:agent":
            currentAgentId = nil
        case "songwriter":
            let name = songwriterText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { songwriters.append(name) }
            insideSongwriter = false
        case "translations", "transliterations":
            metadataKind = nil
        case "translation", "transliteration":
            if metadataKind == "translations" {
                translations.append((currentSetLanguage, currentSetByKey))
            } else if metadataKind == "transliterations" {
                transliterations.append((currentSetLanguage, currentSetByKey))
            }
            currentSetLanguage = nil
            currentSetByKey = [:]
        case "text":
            if insideSetText, let key = currentSetKey {
                currentSetByKey[key] = currentSetText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            insideSetText = false
            currentSetKey = nil
            currentSetText = ""
        case "span":
            if insideSetText {
                setTextSpanDepth = max(0, setTextSpanDepth - 1)
                if setTextSpanDepth == 0 { setTextInBackground = false }
            } else if currentLine != nil, let span = spanStack.popLast() {
                finishSpan(span)
            }
        case "div":
            if !divStack.isEmpty { divStack.removeLast() }
        case "p":
            if var line = currentLine {
                if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !line.syllables.isEmpty {
                    line.text = line.syllables.plainText
                }
                line.text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.syllables.isEmpty {
                    line.syllables[line.syllables.count - 1].isPartOfWord = false
                }
                if !line.backgroundSyllables.isEmpty {
                    line.backgroundSyllables[line.backgroundSyllables.count - 1].isPartOfWord = false
                }
                if !line.text.isEmpty || !line.backgroundSyllables.isEmpty {
                    lines.append(line)
                }
            }
            currentLine = nil
            spanStack = []
        default:
            break
        }
    }

    private func finishSpan(_ span: SpanContext) {
        guard currentLine != nil else { return }
        let inheritedRole = span.role
            ?? spanStack.last(where: { $0.role != nil })?.role
        let text = span.text.trimmingCharacters(in: .whitespacesAndNewlines)

        switch inheritedRole {
        case "x-translation":
            if !text.isEmpty { currentLine!.inlineTranslation = text }
            return
        case "x-roman":
            if !text.isEmpty { currentLine!.inlineTransliteration = text }
            return
        default:
            break
        }

        // A wrapper span (x-bg container, agent grouping) has no
        // timing of its own; its children already recorded theirs.
        // Its direct text, when timed children are absent, is kept
        // as one unit at the line's timing.
        guard !text.isEmpty else { return }
        let isBackground = inheritedRole == "x-bg"
        let beginMs = span.beginMs ?? currentLine!.beginMs ?? 0
        let endMs = max(span.endMs ?? currentLine!.endMs ?? beginMs, beginMs)
        let syllable = KaraokeSyllableDto(
            text: text, startMs: beginMs, endMs: endMs, isPartOfWord: true
        )

        if isBackground {
            if pendingBackgroundBoundary,
               !currentLine!.backgroundSyllables.isEmpty {
                currentLine!.backgroundSyllables[currentLine!.backgroundSyllables.count - 1]
                    .isPartOfWord = false
            }
            currentLine!.backgroundSyllables.append(syllable)
            pendingBackgroundBoundary = span.text.last?.isWhitespace == true
        } else {
            if pendingWordBoundary, !currentLine!.syllables.isEmpty {
                currentLine!.syllables[currentLine!.syllables.count - 1].isPartOfWord = false
            }
            currentLine!.syllables.append(syllable)
            pendingWordBoundary = span.text.last?.isWhitespace == true
            if !currentLine!.text.isEmpty, !currentLine!.text.hasSuffix(" "),
               currentLine!.syllables.count > 1,
               currentLine!.syllables[currentLine!.syllables.count - 2].isPartOfWord == false {
                currentLine!.text += " "
            }
            currentLine!.text += text
        }
    }
}
