import XCTest

@testable import podcasts
@testable import PocketCastsDataModel
@testable import PocketCastsServer

class EndOfYearStoriesBuilderTests: XCTestCase {
    override func setUp() {
        // Do not sync for episodes
        Settings.setHasSyncedEpisodesForPlayback(true, year: 2023)

        // Pretend we're logged in — restored in a teardown block, so the network
        // guard's end-of-test leftover check (its own teardown block, registered
        // first and therefore run last) sees the host as this class found it.
        let previousEmail = ServerSettings.syncingEmail()
        ServerSettings.setSyncingEmail(email: "test@test.com")
        addTeardownBlock {
            ServerSettings.setSyncingEmail(email: previousEmail)
        }
    }

    func testReturnListeningTimeStoryIfBiggerThanZero() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.topPodcastsToReturn = [
            TopPodcast(podcast: Podcast.previewPodcast(),
                       numberOfPlayedEpisodes: 3,
                       totalPlayedTime: 3000)
        ]
        endOfYearManager.listeningTimeToReturn = 3000
        await builder.build()

        XCTAssertTrue(model.stories.contains(.listeningTime))
        XCTAssertEqual(model.data.listeningTime, 3000)
    }

    func testDontReturnListeningTimeStoryIfZero() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.listeningTimeToReturn = 0
        await builder.build()

        XCTAssertFalse(model.stories.contains(.listeningTime))
        XCTAssertEqual(model.data.listeningTime, 0)
    }

    func testReturnListenedCategories() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.listenedCategoriesToReturn = [
            ListenedCategory(numberOfPodcasts: 1, categoryTitle: "title", mostListenedPodcast: Podcast.previewPodcast(), totalPlayedTime: 500, numberOfEpisodes: 5)
        ]
        await builder.build()

        XCTAssertEqual(model.stories.first, EndOfYear2023Story.topCategories)
        XCTAssertEqual(model.data.listenedCategories.first?.numberOfPodcasts, 1)
        XCTAssertEqual(model.data.listenedCategories.first?.totalPlayedTime, 500)
        XCTAssertEqual(model.data.listenedCategories.first?.numberOfEpisodes, 5)
    }

    func testDontReturnListenedCategoriesIfEmpty() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.listenedCategoriesToReturn = []
        await builder.build()

        XCTAssertFalse(model.stories.contains(.topCategories))
        XCTAssertTrue(model.data.listenedCategories.isEmpty)
    }

    func testReturnListenedPodcastsAndEpisodes() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.topPodcastsToReturn = [
            TopPodcast(podcast: Podcast.previewPodcast(),
                       numberOfPlayedEpisodes: 3,
                       totalPlayedTime: 3000)
        ]
        endOfYearManager.listenedNumbersToReturn = ListenedNumbers(numberOfPodcasts: 3, numberOfEpisodes: 10)
        await builder.build()

        XCTAssertEqual(model.stories.first, EndOfYear2023Story.numberOfPodcastsAndEpisodesListened)
        XCTAssertEqual(model.data.listenedNumbers.numberOfPodcasts, 3)
        XCTAssertEqual(model.data.listenedNumbers.numberOfEpisodes, 10)
    }

    func testDontReturnListenedPodcastsAndEpisodes() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.listenedNumbersToReturn = ListenedNumbers(numberOfPodcasts: 0, numberOfEpisodes: 0)
        await builder.build()

        XCTAssertFalse(model.stories.contains(.numberOfPodcastsAndEpisodesListened))
        XCTAssertNil(model.data.listenedNumbers)
    }

    func testReturnTopOnePodcast() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.topPodcastsToReturn = [
            TopPodcast(podcast: Podcast.previewPodcast(),
                       numberOfPlayedEpisodes: 3,
                       totalPlayedTime: 3000)
        ]
        await builder.build()

        XCTAssertEqual(model.stories.first, EndOfYear2023Story.topOnePodcast)
        XCTAssertEqual(model.data.topPodcasts.count, 1)
        XCTAssertNotNil(model.data.topPodcasts.first?.podcast)
        XCTAssertEqual(model.data.topPodcasts.first?.numberOfPlayedEpisodes, 3)
        XCTAssertEqual(model.data.topPodcasts.first?.totalPlayedTime, 3000)
    }

    func testDontReturnTopOnePodcast() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.topPodcastsToReturn = []
        await builder.build()

        XCTAssertFalse(model.stories.contains(.topOnePodcast))
        XCTAssertEqual(model.data.topPodcasts.count, 0)
    }

    func testReturnTopFivePodcasts() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.topPodcastsToReturn = [
            TopPodcast(podcast: Podcast.previewPodcast(),
                       numberOfPlayedEpisodes: 3,
                       totalPlayedTime: 3000),
            TopPodcast(podcast: Podcast.previewPodcast(),
                       numberOfPlayedEpisodes: 10,
                       totalPlayedTime: 4000)
        ]
        await builder.build()

        XCTAssertEqual(model.stories[1], EndOfYear2023Story.topFivePodcasts)
        XCTAssertEqual(model.data.topPodcasts.count, 2)
    }

    func testReturnLongestEpisode() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        let episode = EpisodeMock()
        endOfYearManager.longestEpisodeToReturn = episode
        await builder.build()

        XCTAssertEqual(model.stories.first, EndOfYear2023Story.longestEpisode)
        XCTAssertNotNil(model.data.longestEpisode)
        XCTAssertNotNil(model.data.longestEpisodePodcast)
    }

    func testDontReturnLongestEpisode() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.longestEpisodeToReturn = nil
        await builder.build()

        XCTAssertFalse(model.stories.contains(.longestEpisode))
        XCTAssertNil(model.data.longestEpisode)
        XCTAssertNil(model.data.longestEpisodePodcast)
    }

    func testReturnYearOverYearListeningTime() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.yearOverYearToReturn = YearOverYearListeningTime(
            totalPlayedTimeThisYear: 153,
            totalPlayedTimeLastYear: 100
        )

        await builder.build()

        XCTAssertTrue(model.stories.contains(.yearOverYearListeningTime))
        XCTAssertEqual(endOfYearManager.yearOverYearToReturn?.percentage, 53.0)
        XCTAssertNotNil(model.data.yearOverYearListeningTime)
    }

    func testReturnCompletionRate() async {
        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        endOfYearManager.episodesStartedAndCompleted = EpisodesStartedAndCompleted(
            started: 10,
            completed: 5
        )

        await builder.build()

        XCTAssertTrue(model.stories.contains(.completionRate))
        XCTAssertEqual(endOfYearManager.episodesStartedAndCompleted?.percentage, 0.5)
        XCTAssertNotNil(model.data.episodesStartedAndCompleted)
    }

    /// `history/*` has no Auris route (sync plan): there is no server
    /// listening history to sync, so the stories build from local data.
    func testBuildsFromLocalDataWithoutSyncing() async throws {
        let key = String(format: Constants.UserDefaults.hasSyncedEpisodesForPlayback, 2023)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        let endOfYearManager = EndOfYearManagerMock()
        let dataManager = DataManagerMock(endOfYearManager: endOfYearManager)
        let model = EndOfYear2023StoriesModel()
        let builder = EndOfYearStoriesBuilder(dataManager: dataManager, model: model)

        await builder.build()

        // Building must not touch the sync bookkeeping: there is nothing to sync.
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key))
    }
}

private class EpisodeMock: Episode {
    override func parentPodcast(dataManager: DataManager) -> Podcast? {
        return Podcast.previewPodcast()
    }
}
