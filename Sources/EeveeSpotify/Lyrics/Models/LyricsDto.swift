import Foundation

struct LyricsDto {
    var lines: [LyricsLineDto]
    var timeSynced: Bool
    var romanization: LyricsRomanizationStatus
    var translation: LyricsTranslationDto?
    var providerCredit: String? = nil
    /// The ISRC of the recording these lyrics actually came from, when
    /// the producing stage resolved one *and* verified the match
    /// (currently the lrc.red stage of the combined source: its search
    /// hit must match the query on normalized title/artist — an
    /// unverified first-hit fallback never sets this). The offline
    /// cache files the entry under this identity so duplicate track
    /// IDs of the same recording share it (LyricsIdentity). It is
    /// provenance, not display data, and is never adopted from another
    /// track's metadata.
    var resolvedIsrc: String? = nil

    /// Returns a copy with every line's timestamp shifted by `offsetMs`
    /// (clamped at zero), applying the user's timing correction for the
    /// native lyrics view. The karaoke overlay compensates on the
    /// playback-position side instead (see KaraokeLyricsView), so DTOs
    /// handed to it — directly or via `KaraokeLyricsDto.lineSynced` —
    /// must stay unshifted.
    func applyingTimingOffset(_ offsetMs: Int) -> LyricsDto {
        guard offsetMs != 0 else { return self }

        var copy = self
        copy.lines = lines.map { line in
            var line = line
            if let offset = line.offsetMs {
                line.offsetMs = max(0, offset + offsetMs)
            }
            return line
        }
        return copy
    }

    func toSpotifyLyricsData(source: String) -> LyricsData {
        var lyricsData = LyricsData.with {
            // Real response schema field 1 is a 3-value syncType enum;
            // .lineSynced (1) encodes exactly like the old Bool `true`.
            $0.syncType = timeSynced ? .lineSynced : .unsynced
            // Eevee serves complete lyrics, never a capped preview, so
            // the truthful cap status is .uncapped. The client's
            // internal v3 lyrics model likewise stores a capStatus, and
            // the NPV lyrics surfaces are fed from that model — leaving
            // it at the .none default reports Eevee-served lyrics as of
            // unknown capping state.
            $0.capStatus = .uncapped
            $0.provider = providerCredit ?? source
            $0.providedBy = "\(providerCredit ?? source) (EeveeSpotify)"
        }
        
        let shouldRomanize = UserDefaults.lyricsOptions.romanization && romanization == .canBeRomanized
        let japanese = shouldRomanize && LyricsRomanization.prefersJapaneseReadings(lines.lazy.map(\.content))
        
        if lines.isEmpty {
            lyricsData.lines = [
                LyricsLine.with {
                    $0.content = "song_is_instrumental".localized
                },
                LyricsLine.with {
                    $0.content = "let_the_music_play".localized
                },
                LyricsLine.with {
                    $0.content = ""
                }
            ]
        }
        else {
            let sortedLines = lines.sorted {
                ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0)
            }
            lyricsData.lines = sortedLines.enumerated().map { index, line in
                let startMs = line.offsetMs ?? 0
                // Spotify's native lyrics block needs a per-line end time
                // (endTimeMs, schema field 4) to highlight and seek.
                // Derive it exactly like the karaoke side does
                // (KaraokeLyricsDto.lineSynced): the next line's start —
                // searching the full sorted list, so a trailing empty
                // end-marker line still terminates the previous line —
                // or start + 4s for the final line.
                var endTimeMs: Int64 = 0
                if timeSynced {
                    let nextStartMs = sortedLines[(index + 1)...]
                        .first { ($0.offsetMs ?? 0) > startMs }
                        .map { $0.offsetMs ?? 0 }
                    endTimeMs = Int64(nextStartMs ?? startMs + 4000)
                }
                return LyricsLine.with {
                    $0.content = shouldRomanize
                        ? LyricsRomanization.romanizeLine(line.content, japanese: japanese)
                        : line.content
                    $0.offsetMs = Int32(startMs)
                    $0.endTimeMs = endTimeMs
                }
            }
        }
        
        if !lines.isEmpty {
            // Real schema field 17 is `previewLines`: the short preview
            // the NPV lyrics card shows (the card element has dedicated
            // snippet states). Official responses carry the opening
            // lines there; mirror that with the first lines of the
            // lyrics actually served above.
            lyricsData.previewLines = Array(lyricsData.lines.prefix(4))
        }

        if let translation = translation {
            // Real schema field 9 is `alternatives` (repeated): the
            // client reads a translation as an alternative-language
            // version of the lyrics. The wire layout is unchanged from
            // the previous singular `translation` modelling.
            lyricsData.alternatives = [
                LyricsAlternative.with {
                    $0.language = translation.languageCode
                    $0.lines = translation.lines
                }
            ]
        }

        ensureCardGateAlternative(&lyricsData)

        return lyricsData
    }

    /// Spotify's own key for the user's selected lyrics translation
    /// language (owned by PersistentSelectedTranslationLanguageState,
    /// which reads it from the standard UserDefaults domain). Absent
    /// when the user has never picked a translation language.
    private static let selectedTranslationLanguageKey =
        "com.spotify.lyrics.selectedTranslationLanguage"

    // The empty-selection seed and the
    // `enable_lyrics_multilanguage_npv` RemoteFlags force that used
    // to live here were rolled back on fix/lyrics-card-npv-card.
    // Both targeted the fullscreen publisher chain (bindFn/receive):
    // the NPV scroll card (LyricsCardElement) is vended by
    // LyricsCardElementServiceImpl from lyrics-repository entries
    // and never passes through that binder, and the NPV flag force
    // switched the lyrics view publisher into multilanguage mode,
    // destabilising the custom lyrics view. The alternatives
    // guarantee below is kept: it only shapes the substituted DTO
    // and stays inert for the scroll card (its display conversion
    // discards alternatives).

    /// One-time cleanup of the value the rolled-back seed left on
    /// device: it stored an empty string under this key, a value
    /// Spotify itself never writes (a real selection is a language
    /// code, and deselection is key absence — only the seed could
    /// produce ""). If the stored value is exactly "", remove the
    /// key so the device returns to the genuine unselected state.
    /// Any other value is left untouched; once removed, later
    /// launches find nothing and this is a no-op.
    static func removeSeededEmptyTranslationLanguageSelection() {
        let defaults = UserDefaults.standard

        guard defaults.string(forKey: selectedTranslationLanguageKey) == ""
        else { return }

        defaults.removeObject(forKey: selectedTranslationLanguageKey)
        writeDebugLog(
            "[Lyrics] Removed empty translation language selection "
                + "left behind by the rolled-back seed"
        )
    }

    /// The native lyrics card is gated on `alternatives`: once the
    /// binder takes its snapshot path (which requires a translation
    /// language selection to exist), it only
    /// forwards the lyrics entry to the card when one element's
    /// `language` equals the selected language. A substituted
    /// response without a matching element is silently dropped by
    /// that check, which is why replaced lyrics rendered in Eevee's
    /// own views but the native card never appeared. Guarantee a
    /// matching element. The element carries the matching language
    /// only, with no lines — it exists purely to satisfy the gate,
    /// which compares only the language. It previously carried a
    /// copy of the track's own lines, shaped like a genuine
    /// translation entry; because the gate element was the only
    /// element under the selected-language key for tracks without a
    /// translation, the client's translation rendering picked it up
    /// and showed the original lyrics as their own "translation".
    /// Genuine
    /// translation elements (built above from `translation`) are
    /// unaffected: when one already carries the target language,
    /// the contains check below adds nothing.
    ///
    /// The client's read of the stored selection is itself gated by
    /// a Bool in the state class: on a device where that gate is off,
    /// the effective key is empty even though a selection is stored.
    /// So when a selection is stored, guarantee BOTH the stored
    /// language and the empty language are present — the gate passes
    /// if either matches, and the settings action's lookup only ever
    /// picks the element matching its own key, so the extra element
    /// stays inert. Elements already present (e.g. from a genuine
    /// translation) are never duplicated.
    private func ensureCardGateAlternative(_ lyricsData: inout LyricsData) {
        let storedLanguage = UserDefaults.standard.string(
            forKey: Self.selectedTranslationLanguageKey
        )

        var targetLanguages = [""]
        if let storedLanguage, storedLanguage != "" {
            targetLanguages.insert(storedLanguage, at: 0)
        }

        for language in targetLanguages {
            guard !lyricsData.alternatives.contains(
                where: { $0.language == language }
            ) else { continue }

            lyricsData.alternatives.append(
                LyricsAlternative.with {
                    $0.language = language
                    $0.lines = []
                }
            )
        }
    }
}

// Codable for the offline lyrics cache (LyricsOfflineCache.swift).
extension LyricsDto: Codable {}
