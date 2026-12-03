import Foundation

extension UserDefaults {
    private static let lyricsCascadeSettingsKey = "lyricsCascadeSettings"

    /// The stored cascade configuration, or — until the user
    /// changes anything in the cascade settings — the default
    /// arrangement for the currently selected source (see
    /// `LyricsCascadeSettings.defaultArrangement`).
    static var lyricsCascadeSettings: LyricsCascadeSettings {
        get {
            if let data = container.data(forKey: lyricsCascadeSettingsKey),
               let value = try? JSONDecoder().decode(LyricsCascadeSettings.self, from: data) {
                return value
            }

            return LyricsCascadeSettings.defaultArrangement(selectedSource: lyricsSource)
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                container.set(data, forKey: lyricsCascadeSettingsKey)
            }
        }
    }

    /// Reconciles a STORED arrangement with the currently
    /// selected source after the selection changes (see
    /// `LyricsCascadeSettings.reconcile`). An arrangement that
    /// was never stored needs nothing: the getter derives the
    /// default from the current selection on every read.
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
