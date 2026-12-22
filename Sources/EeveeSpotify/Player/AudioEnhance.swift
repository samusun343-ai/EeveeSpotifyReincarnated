import Foundation
import EeveeSpotifyC

// audio enhancement on Spotify's sound, after the equalizer's bands and before its limiter: a fixed chain
// at one of four strengths, off by default. the chain is C (EeveeSpotifyC/AudioEnhance, see its README.md);
// this keeps the setting and hands it over at launch and whenever it changes. it only reaches sound playing
// on this device; another device through Connect plays without it.
struct AudioEnhanceOptions: Codable, Equatable {
    var enabled = false
    var strength = 2    // 1 weak, 2 medium, 3 strong, 4 extra strong

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, strength
    }

    // options saved before a field existed keep decoding.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        strength = min(4, max(1, try container.decodeIfPresent(Int.self, forKey: .strength) ?? 2))
    }
}

extension UserDefaults {
    @UserDefault(key: "eeveeAudioEnhanceOptions", defaultValue: AudioEnhanceOptions())
    static var audioEnhanceOptions
}

enum AudioEnhance {
    static func apply(_ options: AudioEnhanceOptions = UserDefaults.audioEnhanceOptions) {
        EeveeEqualizerSetEnhance(options.enabled, min(4, max(1, options.strength)))
    }

    static func activate() {
        apply()
    }
}
