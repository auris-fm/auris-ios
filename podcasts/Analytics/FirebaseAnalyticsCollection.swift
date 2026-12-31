import Firebase

/// Firebase Analytics must never start collecting on its own: the app Info.plist
/// pins `FIREBASE_ANALYTICS_COLLECTION_ENABLED=false`, and this mirror applies the
/// app's own analytics opt-in state to Firebase (off at launch, flipped only when
/// the user opts in or out in Settings).
enum FirebaseAnalyticsCollection {
    /// Applies the app's analytics state to Firebase Analytics collection.
    ///
    /// A no-op when Firebase was never configured (stub `GoogleService-Info.plist`):
    /// `configureFirebase()` skips `FirebaseApp.configure()` there, so the calls from
    /// the opt-in/opt-out paths have no default app to talk to. Firebase would only
    /// log in that case, but there is nothing to switch off.
    /// - Parameters:
    ///   - optedOut: the app's saved analytics opt-out state.
    ///   - isConfigured: whether a default Firebase app exists; injectable for tests.
    ///   - setter: Firebase's collection switch; injectable for tests.
    static func apply(optedOut: Bool,
                      isConfigured: () -> Bool = { FirebaseApp.app() != nil },
                      setter: (Bool) -> Void = { Firebase.Analytics.setAnalyticsCollectionEnabled($0) }) {
        guard isConfigured() else { return }
        setter(!optedOut)
    }
}
