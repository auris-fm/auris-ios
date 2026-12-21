import Foundation

/// The clip the practice step plays: the file shipped inside the app bundle, and where to find it.
enum SetupPracticeClip {
    static let resourceName = "onboarding-practice"
    static let fileExtension = "mp3"

    static func url(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: resourceName, withExtension: fileExtension)
    }
}
