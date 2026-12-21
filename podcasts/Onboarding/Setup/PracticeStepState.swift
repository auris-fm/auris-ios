import Foundation

/// The practice step's one model, held where both the view and the player bridge read and write it.
///
/// A value type copied into three places (the view, the bridge, the download observer) loses writes;
/// this carries the single copy, so a finished download and a confirmed command can't overwrite each
/// other.
@MainActor
final class PracticeStepState: ObservableObject {
    @Published var model: SetupPracticeModel

    init(model: SetupPracticeModel) {
        self.model = model
    }
}
