import Foundation
import PocketCastsDataModel

public class RecommendationHelper {
    public init() {}

    /// `discover/recommend_episodes` has no Auris route (cloud-api.md), so the
    /// server-backed suggestion feature is removed: there is always no
    /// recommended episode.
    public func recommendEpisode() async -> Episode? {
        nil
    }
}
