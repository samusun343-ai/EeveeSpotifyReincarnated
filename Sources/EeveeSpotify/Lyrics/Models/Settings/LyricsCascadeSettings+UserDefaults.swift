import Foundation

extension UserDefaults {
    private static let lyricsCascadeSettingsKey = "lyricsCascadeSettings"

    /// The stored cascade configuration, or — until the user
    /// changes anything in the cascade settings — the
    /// unconfigured arrangement for the currently selected source
    /// (see `LyricsCascadeSettings.unconfiguredArrangement`):
    /// the selected source alone, everything else switched off.
    static var lyricsCascadeSettings: LyricsCascadeSettings {
        get {
            if let data = container.data(forKey: lyricsCascadeSettingsKey),
               let value = try? JSONDecoder().decode(LyricsCascadeSettings.self, from: data) {
                return value
            }

            return LyricsCascadeSettings.unconfiguredArrangement(selectedSource: lyricsSource)
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                container.set(data, forKey: lyricsCascadeSettingsKey)
            }
        }
    }

    /// Whether the user has stored a cascade arrangement of
    /// their own. The serve runs the cascade only then: until an
    /// arrangement exists, there is no order to consult sources
    /// in — no default order stands in for one — and the
    /// pre-cascade chain serves the selected source alone.
    static var hasStoredLyricsCascadeSettings: Bool {
        container.data(forKey: lyricsCascadeSettingsKey) != nil
    }

    /// Reconciles a STORED arrangement with the currently
    /// selected source after the selection changes (see
    /// `LyricsCascadeSettings.reconcile`). An arrangement that
    /// was never stored needs nothing: the getter derives the
    /// unconfigured arrangement from the current selection on
    /// every read.
    static func reconcileStoredLyricsCascadeArrangement() {
        guard let data = container.data(forKey: lyricsCascadeSettingsKey),
              var stored = try? JSONDecoder().decode(LyricsCascadeSettings.self, from: data)
        else { return }

        if stored.reconcile(withSelectedSource: lyricsSource) {
            lyricsCascadeSettings = stored
            writeDebugLog("[Lyrics] cascade arrangement followed the source change: the selected source is at the top and enabled")
        }
    }
}
