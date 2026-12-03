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
}
