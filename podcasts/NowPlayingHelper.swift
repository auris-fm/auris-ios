import Foundation
import MediaPlayer
import UIKit
import PocketCastsDataModel
import PocketCastsUtils

class NowPlayingHelper {
    class func updateNowPlayingInfo(for episode: BaseEpisode, currentChapters: Chapters, duration: TimeInterval, upTo: TimeInterval, playbackRate: Double?) {
        guard let currNowPlaying = MPNowPlayingInfoCenter.default().nowPlayingInfo else {
            setAllNowPlayingInfo(for: episode, currentChapters: currentChapters, duration: duration, upTo: upTo, playbackRate: playbackRate)
            return
        }

        let title = NowPlayingHelper.titleForNowPlayingInfo(episode: episode, currentChapters: currentChapters)
        // there's a lot of weird edge case bugs with Apple's now playing implementation, so this method gets called every time progress
        // is saved to the DB, currently every updatesPerSave seconds. it looks at what's in their at the moment, and if it's not the current episode
        // sets all the data, otherwise is just updates the progress
        let nowPlayingTitle = currNowPlaying[MPMediaItemPropertyTitle] as? String
        if title == nowPlayingTitle {
            let nowPlayingInfo = NowPlayingHelper.addUpToInformationToNowPlaying(currNowPlaying as [String: AnyObject], duration: duration, upTo: upTo, playbackRate: playbackRate)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        } else {
            setAllNowPlayingInfo(for: episode, currentChapters: currentChapters, duration: duration, upTo: upTo, playbackRate: playbackRate)
        }
    }

    class func setAllNowPlayingInfo(for episode: BaseEpisode, currentChapters: Chapters, duration: TimeInterval, upTo: TimeInterval, playbackRate: Double?) {
        let playingInfo = nowPlayingInfo(for: episode, currentChapters: currentChapters)
        var nowPlayingInfoWithProgress = NowPlayingHelper.addUpToInformationToNowPlaying(playingInfo, duration: duration, upTo: upTo, playbackRate: playbackRate)

        if let chapterArtwork = currentChapters.artwork {
            let artwork = MPMediaItemArtwork(boundsSize: chapterArtwork.size, requestHandler: { _ in chapterArtwork })
            nowPlayingInfoWithProgress[MPMediaItemPropertyArtwork] = artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfoWithProgress
            return
        }

        let size = ImageManager.sizeFor(imageSize: .page)
        // Only a USER episode has artwork that can be resolved without the network: a user
        // episode with no image of its own falls back to the bundled/derived default, and
        // `imageForEpisode` returns nil for it when nothing is cached. A podcast episode's
        // artwork is an HTTP fetch, and the lock-screen artwork is decorative — the downloaded
        // feed artwork arrives through `.episodeEmbeddedArtworkLoaded`, which re-runs this
        // path. Publishing the placeholder now keeps a launch with nothing to play offline.
        // A user episode whose artwork is only the server's solid-colour default would need an
        // HTTP fetch; that colour is rendered locally instead. Podcast artwork (the show image)
        // is real content, so it keeps the fetch — including when playback starts.
        if let userEpisode = episode as? UserEpisode {
            let remoteColor: Int? = userEpisode.imageColor > 0 ? Int(userEpisode.imageColor) : (userEpisode.urlForImage().isFileURL ? nil : 1)
            if let remoteColor {
                publishColorArtwork(color: AppTheme.userEpisodeColor(number: remoteColor), size: CGFloat(size), into: nowPlayingInfoWithProgress)
                return
            }
        }

        ImageManager.sharedManager.imageForEpisode(episode, size: .page) { image in
            let imageToUse = image ?? UIImage(named: "noartwork-page")!

            let artwork = MPMediaItemArtwork(boundsSize: CGSize(width: size, height: size), requestHandler: { _ -> UIImage in
                imageToUse
            })

            nowPlayingInfoWithProgress[MPMediaItemPropertyArtwork] = artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfoWithProgress
        }
    }

    private class func publishColorArtwork(color: UIColor, size: CGFloat, into nowPlayingInfo: [String: AnyObject]) {
        var nowPlayingInfo = nowPlayingInfo
        let imageToUse = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
        let artwork = MPMediaItemArtwork(boundsSize: CGSize(width: size, height: size), requestHandler: { _ in imageToUse })
        nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    /// Publishes the now-playing info for the episode restored at launch, resolving the
    /// artwork OFFLINE: a podcast episode gets the bundled placeholder, a user episode's
    /// colour default is rendered locally. Never a network fetch — nobody is playing yet.
    /// The first real playback publishes through `setAllNowPlayingInfo`, whose artwork
    /// resolution replaces this.
    class func publishRestoredNowPlayingInfo(for episode: BaseEpisode?) {
        guard let episode else {
            clearNowPlayingInfo()
            return
        }
        let info = nowPlayingInfo(for: episode, currentChapters: Chapters())
        let size = CGFloat(ImageManager.sizeFor(imageSize: .page))
        var artwork: MPMediaItemArtwork?
        if let userEpisode = episode as? UserEpisode {
            let colour = userEpisode.imageColor > 0 ? Int(userEpisode.imageColor) : (userEpisode.urlForImage().isFileURL ? nil : 1)
            if let colour {
                artwork = colourArtwork(color: AppTheme.userEpisodeColor(number: colour), size: size)
            }
        }
        publish(info, artwork: artwork ?? bundledPlaceholderArtwork(size: size))
    }

    private class func colourArtwork(color: UIColor, size: CGFloat) -> MPMediaItemArtwork {
        let imageToUse = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
        return MPMediaItemArtwork(boundsSize: CGSize(width: size, height: size), requestHandler: { _ in imageToUse })
    }

    private class func bundledPlaceholderArtwork(size: CGFloat) -> MPMediaItemArtwork {
        let imageToUse = UIImage(named: "noartwork-page")!
        return MPMediaItemArtwork(boundsSize: CGSize(width: size, height: size), requestHandler: { _ in imageToUse })
    }

    private class func publish(_ info: [String: AnyObject], artwork: MPMediaItemArtwork) {
        var nowPlayingInfo = info
        nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    class func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private class func titleForNowPlayingInfo(episode: BaseEpisode, currentChapters: Chapters) -> String {
        if !currentChapters.title.isEmpty, Settings.publishChapterTitlesEnabled() {
            return currentChapters.title
        }

        if let podcastEpisode = episode as? Episode, podcastEpisode.episodeNumber > 0 {
            let suffix = L10n.seasonEpisodeShorthand(seasonNumber: podcastEpisode.seasonNumber, episodeNumber: podcastEpisode.episodeNumber, shortFormat: true)
            return "\(episode.displayableTitle()) (\(suffix))"
        }

        return episode.displayableTitle()
    }

    private class func nowPlayingInfo(for episode: BaseEpisode, currentChapters: Chapters) -> [String: AnyObject] {
        var nowPlayingInfo = [String: AnyObject]()

        nowPlayingInfo[MPMediaItemPropertyMediaType] = NSNumber(value: MPMediaType.podcast.rawValue)
        let nowPlayingMediaType = PlaybackManager.shared.isCurrentEpisodeVideo() ? MPNowPlayingInfoMediaType.video.rawValue : MPNowPlayingInfoMediaType.audio.rawValue
        nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = NSNumber(value: nowPlayingMediaType)
        nowPlayingInfo[MPMediaItemPropertyAlbumTrackCount] = NSNumber(value: 1)
        nowPlayingInfo[MPMediaItemPropertyAlbumTrackNumber] = NSNumber(value: 1)
        nowPlayingInfo[MPMediaItemPropertyDiscCount] = NSNumber(value: 1)
        nowPlayingInfo[MPMediaItemPropertyDiscNumber] = NSNumber(value: 1)

        let episodeTitle = titleForNowPlayingInfo(episode: episode, currentChapters: currentChapters)
        if !episodeTitle.isEmpty {
            nowPlayingInfo[MPMediaItemPropertyTitle] = episodeTitle as NSString
        }

        // duration
        if episode.duration > 0 {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = NSNumber(value: episode.duration)
            nowPlayingInfo[MPMediaItemPropertyBookmarkTime] = NSNumber(value: episode.playedUpTo)
        }

        if let episode = episode as? Episode, let parentPodcast = episode.parentPodcast() {
            // some car stereo's do weird things with the % character, so here we replace it with pct to work around those bugs
            let safeCharacterPodcastTitle = parentPodcast.title?.replacingOccurrences(of: "%", with: "pct") ?? "Pocket Casts"

            nowPlayingInfo[MPMediaItemPropertyArtist] = safeCharacterPodcastTitle as NSString
            nowPlayingInfo[MPMediaItemPropertyComposer] = safeCharacterPodcastTitle as NSString

            // we purposely show the date here instead, but as with the above there's a car stereo bug we need to work around as well where we don't show the word "Wednesday" in the artist field
            // because on some car stereos that have embedded image databases, this comes up with a really grotesque image (more info: https://github.com/shiftyjelly/pocketcasts-ios/issues/3874)
            let publishedDate = DateFormatHelper.sharedHelper.tinyLocalizedFormat(episode.publishedDate).replacingOccurrences(of: "Wednesday", with: "Wed", options: .caseInsensitive)
            nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = publishedDate as NSString

            nowPlayingInfo[MPMediaItemPropertyPodcastTitle] = safeCharacterPodcastTitle as NSString

            // genre
            if let podcastCategory = parentPodcast.podcastCategory, !podcastCategory.isEmpty {
                nowPlayingInfo[MPMediaItemPropertyGenre] = podcastCategory as NSString
            } else {
                nowPlayingInfo[MPMediaItemPropertyGenre] = "Podcast" as NSString
            }
        } else {
            nowPlayingInfo[MPMediaItemPropertyArtist] = "PocketCasts" as NSString
            nowPlayingInfo[MPMediaItemPropertyComposer] = "PocketCasts" as NSString
            nowPlayingInfo[MPMediaItemPropertyGenre] = "Podcast" as NSString
        }

        return nowPlayingInfo
    }

    private class func addUpToInformationToNowPlaying(_ nowPlaying: [String: AnyObject], duration: TimeInterval, upTo: TimeInterval, playbackRate: Double?) -> [String: AnyObject] {
        var nowPlayingClone = nowPlaying

        nowPlayingClone[MPMediaItemPropertyPlaybackDuration] = NSNumber(value: duration)
        nowPlayingClone[MPNowPlayingInfoPropertyElapsedPlaybackTime] = NSNumber(value: upTo)
        if let playbackRate {
            nowPlayingClone[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: playbackRate)
            nowPlayingClone[MPNowPlayingInfoPropertyDefaultPlaybackRate] = NSNumber(value: playbackRate)
        } else {
            nowPlayingClone[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 0)
        }

        return nowPlayingClone
    }
}
