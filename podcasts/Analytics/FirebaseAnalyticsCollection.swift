import Firebase

/// Firebase Analytics must never start collecting on its own: the app Info.plist
/// pins `FIREBASE_ANALYTICS_COLLECTION_ENABLED=false`, and this mirror applies the
/// app's own analytics opt-in state to Firebase (off at launch, flipped only when
/// the user opts in or out in Settings).
enum FirebaseAnalyticsCollection {
    /// Applies the app's analytics state to Firebase Analytics collection.
    /// - Parameters:
    ///   - optedOut: the app's saved analytics opt-out state.
    ///   - setter: Firebase's collection switch; injectable for tests.
    static func apply(optedOut: Bool, setter: (Bool) -> Void = { Firebase.Analytics.setAnalyticsCollectionEnabled($0) }) {
        setter(!optedOut)
    }
}
