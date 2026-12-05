enum VersionHookTarget {
    case v90 // Spotify 9.0.x and earlier, apart from the pinned builds below
    case lastAvailableiOS15
    case v91 // Spotify 9.1.x, and 9.2.x up to 9.2.3
    case v924 // Spotify 9.2.4 and later
    case lastAvailableiOS14

    /// The 9.2.4 hook set is the 9.1 set with a handful of target names
    /// corrected for classes that were renamed or removed in 9.2.4 (see
    /// HookTargetNameHelper). Everywhere the tweak asks "is this the
    /// modern (9.1+) hook set" — premium bootstrap, group selection,
    /// feature gates — .v924 must answer exactly like .v91, or 9.2.4
    /// silently falls back to legacy behaviour.
    var isV91Family: Bool {
        self == .v91 || self == .v924
    }

    // Every release from 9.1 on uses the 9.1 hooks; a string match on "9.1"
    // sent 9.2.0 down the 9.0 path, which never activates Premium.
    // 9.2.4 and later get their own case so HookTargetNameHelper can hand
    // out the names that actually exist in those builds; like .v91 before
    // it, the newest case applies forward to unknown future releases.
    static func forSpotifyVersion(_ version: String) -> VersionHookTarget {
        switch version {
        case "9.0.48":
            return .lastAvailableiOS15
        case "8.9.8":
            return .lastAvailableiOS14
        default:
            break
        }

        // An unreadable version is far more likely a current build than a 9.0 one.
        let parts = version.split(separator: ".").map { Int($0) }
        guard parts.count >= 2, let major = parts[0], let minor = parts[1] else {
            return .v91
        }

        if major > 9 || (major == 9 && minor > 2) {
            return .v924
        }
        if major == 9 && minor == 2 {
            let patch = parts.count >= 3 ? (parts[2] ?? 0) : 0
            return patch >= 4 ? .v924 : .v91
        }
        if major == 9 && minor == 1 {
            return .v91
        }
        return .v90
    }
}
