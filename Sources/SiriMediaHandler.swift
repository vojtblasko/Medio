import UIKit
import Intents
import MediaPlayer
import CarPlay

@MainActor
final class MedioAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .carTemplateApplication {
            configuration.sceneClass = CPTemplateApplicationScene.self
            configuration.delegateClass = MedioCarPlaySceneDelegate.self
        }
        return configuration
    }
    private let mediaHandler = MedioMediaIntentHandler()
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        intent is INPlayMediaIntent ? mediaHandler : nil
    }
}

/// Standard Siri media routing is separate from App Shortcuts and iOS 27 audio schemas.
@MainActor
final class MedioMediaIntentHandler: NSObject, @preconcurrency INPlayMediaIntentHandling {
    func resolveMediaItems(for intent: INPlayMediaIntent) async -> [INPlayMediaMediaItemResolutionResult] {
        await SiriMusic.prepare()
        let songs = LegacyMediaQuery.matches(intent, songs: SiriMusic.container.libraryStore.librarySongs)
        guard !songs.isEmpty else { return [.unsupported()] }
        let query = LegacyMediaQuery(intent)
        let identifier = query.identifier
        let title = [query.artist, query.album, query.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let item = INMediaItem(identifier: identifier, title: title.isEmpty ? "Medio Library" : title, type: .musicStation, artwork: nil)
        return [.success(with: item)]
    }
    func confirm(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
        await SiriMusic.prepare()
        let available = !LegacyMediaQuery.matches(intent, songs: SiriMusic.container.libraryStore.librarySongs).isEmpty
        return INPlayMediaIntentResponse(code: available ? .ready : .failure, userActivity: nil)
    }
    func handle(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
        await SiriMusic.prepare()
        let container = SiriMusic.container
        do {
            guard intent.playbackSpeed == nil || intent.playbackSpeed == 1 else {
                return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
            }
            if intent.resumePlayback == true, container.playbackStore.nowPlaying != nil {
                await container.playbackService.play()
            } else {
                let songs = LegacyMediaQuery.matches(intent, songs: container.libraryStore.librarySongs)
                guard let first = songs.first else { throw SiriMusicError.noMatches }
                if intent.playbackQueueLocation == .next || intent.playbackQueueLocation == .later {
                    let queue = BuildPlaybackQueueUseCase().execute(selected: first, context: .explicit(files: songs), libraryStore: container.libraryStore).queue
                    await QueueUseCases.PlayNextUseCase.insert(queue, atEnd: intent.playbackQueueLocation == .later,
                        store: container.playbackStore, service: container.playbackService)
                } else {
                    try await SiriMusic.play(songs)
                }
            }
            if let shuffle = intent.playShuffled, shuffle != container.playbackStore.playback.shuffleEnabled {
                await container.playbackService.toggleShuffle()
            }
            if intent.playbackRepeatMode != .unknown {
                let modes: [RepeatMode] = [.off, .one, .all]
                let wanted: RepeatMode = intent.playbackRepeatMode == .one ? .one : intent.playbackRepeatMode == .all ? .all : .off
                let current = modes.firstIndex(of: container.playbackStore.playback.repeatMode) ?? 0
                let target = modes.firstIndex(of: wanted) ?? 0
                for _ in 0..<((target - current + 3) % 3) { await container.playbackService.cycleRepeatMode() }
            }
            let response = INPlayMediaIntentResponse(code: .success, userActivity: nil)
            response.nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo
            return response
        } catch { return INPlayMediaIntentResponse(code: .failure, userActivity: nil) }
    }
}

struct LegacyMediaQuery: Codable {
    var title: String?
    var artist: String?
    var album: String?
    var genres: [String]?
    var mediaID: String?
    var unsupported = false
    init(_ intent: INPlayMediaIntent) {
        if let id = intent.mediaItems?.first?.identifier, id.hasPrefix("medio://siri-query/"),
           let data = Data(base64Encoded: String(id.dropFirst("medio://siri-query/".count))),
           let decoded = try? JSONDecoder().decode(Self.self, from: data) { self = decoded; return }
        let search = intent.mediaSearch
        title = search?.mediaName
        artist = search?.artistName
        album = search?.albumName
        genres = search?.genreNames
        mediaID = search?.mediaIdentifier ?? intent.mediaItems?.first?.identifier
        if let type = search?.mediaType {
            unsupported = ![INMediaItemType.unknown, .music, .song, .artist, .album, .genre, .playlist, .musicStation].contains(type)
        }
        if title == nil, artist == nil, album == nil, genres == nil, mediaID == nil {
            title = intent.mediaContainer?.title ?? intent.mediaItems?.first?.title
        }
    }
    var identifier: String { "medio://siri-query/" + ((try? JSONEncoder().encode(self)) ?? Data()).base64EncodedString() }
    @MainActor static func matches(_ intent: INPlayMediaIntent, songs: [FileInfo]) -> [FileInfo] {
        let query = Self(intent)
        guard !query.unsupported else { return [] }
        if let id = query.mediaID {
            return songs.filter { PersistedMediaPath.encode($0.id) == id || $0.id == id }
        }
        func matches(_ actual: String?, _ expected: String?) -> Bool {
            guard let expected, !expected.isEmpty else { return true }
            guard let actual else { return false }
            return MusicVoiceSearch.normalized(actual) == MusicVoiceSearch.normalized(expected)
        }
        return AlbumTrackOrdering.sorted(songs.filter { song in
            guard matches(song.author, query.artist), matches(song.album, query.album) else { return false }
            if let genres = query.genres, !genres.isEmpty,
               !genres.contains(where: { genre in song.genre?.localizedStandardContains(genre) == true }) { return false }
            guard let title = query.title, !title.isEmpty else { return true }
            let country = ArtistCountryStore.shared.searchText(for: song.author)
            if !country.isEmpty, !MusicVoiceSearch.matches(title, songs: [song], countries: [song.id: country]).isEmpty { return true }
            return [song.displayName, song.author, song.album, URL(fileURLWithPath: song.id).deletingLastPathComponent().lastPathComponent]
                .compactMap { $0 }.contains { matches($0, title) }
        })
    }
}
