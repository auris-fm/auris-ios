import Combine
import Foundation

struct DownloadReadinessUpdate {
    let percent: Int
    let isReady: Bool
}

/// The app's launch download, as the setup screens see it.
@MainActor
final class LiveDownloadReadinessSource {
    static let shared = LiveDownloadReadinessSource()

    /// What a step needs to know about the models download: how far along it is, and whether it is
    /// done. Subscribed while the step is open and cancelled with it.
    ///
    /// Delivers on the main thread: every subscriber here is `@MainActor`, so the source publishes
    /// on the main loop rather than making every consumer hop.
    var updates: AnyPublisher<DownloadReadinessUpdate, Never> {
        OnboardingDownloadStatus.shared.$percent
            .receive(on: RunLoop.main)
            .map { percent in
                DownloadReadinessUpdate(
                    percent: percent,
                    isReady: OnboardingDownloadStatus.shared.isReadyFromDisk()
                )
            }
            .eraseToAnyPublisher()
    }
}
