import Foundation
import UIKit

/// The opening's decision logic: whether the video (or, under reduce motion, the still
/// lockup) has to play, and what finishing it does. Owns the flow model it starts.
struct SetupOpeningModel {
    private let reduceMotion: Bool
    private(set) var flow: SetupFlowModel

    init(defaults: UserDefaults, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        self.flow = SetupFlowModel(defaults: defaults)
    }

    /// With the system's reduce-motion setting on, the still mark, name and slogan show
    /// instead of the video.
    var shouldPlayVideo: Bool {
        flow.shouldPlayOpening && !reduceMotion
    }

}
