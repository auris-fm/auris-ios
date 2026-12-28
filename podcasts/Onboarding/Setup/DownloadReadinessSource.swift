import Combine
import Foundation

/// What a step needs to know about the models download: how far along it is, and whether it is
/// done. Subscribed while the step is open and cancelled with it.
///
/// `updates` must deliver on the main thread: every subscriber here is `@MainActor`, so a source
/// that publishes elsewhere says so in its own queue rather than making every consumer hop.
@MainActor
protocol DownloadReadinessSource {
    var updates: AnyPublisher<DownloadReadinessUpdate, Never> { get }
}

struct DownloadReadinessUpdate {
    let percent: Int
    let isReady: Bool
}

/// The app's launch download, as the setup screens see it.
@MainActor
final class LiveDownloadReadinessSource: DownloadReadinessSource {
    static let shared = LiveDownloadReadinessSource()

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
