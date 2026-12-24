import Foundation

enum SharedConstants {
    enum GroupUserDefaults {
        /// The app group of whichever variant this build is: one lookup, from the build
        /// setting baked into each bundle's Info.plist (arch/ios.md, build variants).
        public static var groupContainerId: String {
            // Every bundle that links SharedConstants must carry the key, so a missing one is a
            // build mistake that must not ship quietly: it would cut the bundle off from the app
            // group (and, with a silent fallback, from everything shared through it).
            guard let group = Bundle.main.object(forInfoDictionaryKey: "AurisAppGroup") as? String, !group.isEmpty else {
                preconditionFailure("AurisAppGroup missing from this bundle's Info.plist")
            }
            return group
        }
        public static let upNextItems = "upNextItems"
        public static let upNextItemsCount = "upNextItemsCount"
        public static let siriSearchItems = "siriSearchItems"
        public static let topFilterName = "topFilterTitle"
        public static let topFilterItems = "topFilterItems"
        public static let isPlaying = "isPlaying"

        public static var defaults: UserDefaults {
            UserDefaults(suiteName: groupContainerId) ?? .standard
        }
    }

    enum PlaybackEffects {
        public static let maximumPlaybackSpeed = 3.0
        public static let minimumPlaybackSpeed = 0.5
        public static let maximumHlsPlaybackSpeed = 2.0
    }
}
