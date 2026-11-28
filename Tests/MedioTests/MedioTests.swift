import XCTest
@preconcurrency import VLCKit
import MediaPlayer
import Combine
import Intents
import UIKit
import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import WebKit
import SQLite3
import Security
import CryptoKit
import CoreImage
import Network
@testable import Medio

private struct StubLyricsRepository: LyricsRepository {
    let lyricsByPath: [String: String]

    func loadLyrics(forMediaPath path: String) async throws -> String? {
        lyricsByPath[path]
    }

    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {}
    func deleteLyrics(forMediaPath path: String) async throws {}
}

private enum MissingLyricsTestError: Error {
    case unavailable
}

private struct StubAudioSpeechDetector: AudioSpeechDetecting {
    let resultsByPath: [String: Result<Bool, Error>]

    func containsSpeech(in mediaURL: URL) async throws -> Bool {
        try resultsByPath[mediaURL.path, default: .failure(MissingLyricsTestError.unavailable)].get()
    }
}

private struct FailingAudioSpeechDetector: AudioSpeechDetecting {
    func containsSpeech(in mediaURL: URL) async throws -> Bool {
        throw MissingLyricsTestError.unavailable
    }
}

private struct StubMediaLibraryDataSource: MediaLibraryDataSource {
    let cachedItems: [FileInfo]?
    let scannedItems: [FileInfo]

    func loadCachedItems() -> [FileInfo]? {
        cachedItems
    }

    func scanAndCacheItems() async throws -> [FileInfo] {
        scannedItems
    }
}

private final class CountingMediaLibraryDataSource: MediaLibraryDataSource, @unchecked Sendable {
    let cachedItems: [FileInfo]?
    let scannedItems: [FileInfo]
    private(set) var scanCount = 0

    init(cachedItems: [FileInfo]?, scannedItems: [FileInfo]) {
        self.cachedItems = cachedItems
        self.scannedItems = scannedItems
    }

    func loadCachedItems() -> [FileInfo]? {
        cachedItems
    }

    func scanAndCacheItems() async throws -> [FileInfo] {
        scanCount += 1
        return scannedItems
    }
}

private struct ThrowingMediaLibraryDataSource: MediaLibraryDataSource {
    let error: Error

    func loadCachedItems() -> [FileInfo]? {
        nil
    }

    func scanAndCacheItems() async throws -> [FileInfo] {
        throw error
    }
}

private struct DelayedMediaLibraryDataSource: MediaLibraryDataSource {
    let delayNanoseconds: UInt64
    let scannedItems: [FileInfo]

    func loadCachedItems() -> [FileInfo]? { nil }

    func scanAndCacheItems() async throws -> [FileInfo] {
        try await Task.sleep(nanoseconds: delayNanoseconds)
        return scannedItems
    }
}

private actor StubListeningHistoryRepository: ListeningHistoryRepository {
    private var sessions: [ListeningSession]

    init(sessions: [ListeningSession]) {
        self.sessions = sessions
    }

    func loadSessions() async throws -> [ListeningSession] {
        sessions
    }

    func appendSession(_ session: ListeningSession) async throws {
        sessions.append(session)
    }

    func clearSessions() async throws {
        sessions.removeAll()
    }

    func storedSessions() -> [ListeningSession] {
        sessions
    }
}

@MainActor
private final class StubNotificationsService: NotificationsService {
    func requestAuthorization() async throws -> Bool { true }
    func scheduleLocal(title: String, body: String, after seconds: TimeInterval) async throws { }
    func cancelAll() async { }
}

private func makeTestImage() -> UIImage {
    UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
        UIColor.systemRed.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }
}

@MainActor
private final class ControlledArtworkLoader {
    private(set) var requests: [String] = []
    private var pending: [CheckedContinuation<UIImage?, Never>?] = []

    func load(_ path: String) async -> UIImage? {
        requests.append(path)
        return await withCheckedContinuation { pending.append($0) }
    }

    func complete(_ index: Int, image: UIImage?) {
        let continuation = pending[index]
        pending[index] = nil
        continuation?.resume(returning: image)
    }

    func completeAll() {
        for index in pending.indices { complete(index, image: nil) }
    }
}

@MainActor
final class ArtworkWorkSchedulingTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition())
    }

    func testInvalidatedDecodeCannotOverwriteNewArtwork() async throws {
        let loader = ControlledArtworkLoader()
        let cache = ArtworkCache { await loader.load($0) }
        defer { loader.completeAll() }
        let path = "/test/replaced.flac"
        XCTAssertNil(cache.image(for: path))
        try await waitUntil { loader.requests.count == 1 }
        cache.invalidate([path])
        XCTAssertNil(cache.image(for: path))
        try await waitUntil { loader.requests.count == 2 }

        let obsolete = makeTestImage(), replacement = makeTestImage()
        loader.complete(1, image: replacement)
        try await waitUntil { cache.image(for: path) === replacement }
        loader.complete(0, image: obsolete)
        try await waitUntil { cache.performanceSummary.contains("decoding: 0") }
        XCTAssertTrue(cache.image(for: path) === replacement)
        XCTAssertEqual(loader.requests.count, 2)
    }

    func testClearDiscardsOutstandingDecodeResults() async throws {
        let loader = ControlledArtworkLoader()
        let cache = ArtworkCache { await loader.load($0) }
        defer { loader.completeAll() }
        let path = "/test/cleared.flac"
        XCTAssertNil(cache.image(for: path))
        try await waitUntil { loader.requests.count == 1 }
        cache.clear()
        loader.complete(0, image: makeTestImage())
        try await waitUntil { cache.performanceSummary.contains("decoding: 0") }
        XCTAssertNil(cache.image(for: path), "Cleared requests cannot repopulate the cache")
        try await waitUntil { loader.requests.count == 2 }
    }

    func testSaverDropsQueuedPrefetchAndStillLoadsVisibleArtwork() async throws {
        let loader = ControlledArtworkLoader()
        let cache = ArtworkCache { await loader.load($0) }
        defer { loader.completeAll() }
        cache.preload(["/one", "/two", "/three", "/four"])
        try await waitUntil { loader.requests.count == 2 }
        cache.setLowPowerMode(true)
        loader.complete(0, image: nil)
        loader.complete(1, image: nil)
        try await waitUntil { cache.performanceSummary.contains("decoding: 0") }
        XCTAssertEqual(loader.requests.count, 2)
        XCTAssertNil(cache.image(for: "/visible"))
        try await waitUntil { loader.requests.count == 3 }
        XCTAssertEqual(loader.requests.last, "/visible")
    }

    func testInactiveCacheDoesNotStartMoreDecodes() async throws {
        let loader = ControlledArtworkLoader()
        let cache = ArtworkCache { await loader.load($0) }
        defer { loader.completeAll() }
        cache.preload(["/one", "/two", "/three"])
        try await waitUntil { loader.requests.count == 2 }
        cache.setActive(false)
        loader.completeAll()
        try await waitUntil { cache.performanceSummary.contains("decoding: 0") }
        XCTAssertNil(cache.image(for: "/visible"))
        cache.preload(["/four"])
        XCTAssertEqual(loader.requests.count, 2)
        cache.setActive(true)
        XCTAssertNil(cache.image(for: "/visible"))
        try await waitUntil { loader.requests.count == 3 }
    }
}

@MainActor
final class MissingLyricsScannerTests: XCTestCase {
    func testIncludePolicyListsEveryPlayableFileWithoutLyricsWithoutSpeechAnalysis() async throws {
        let withLyrics = FileInfo(id: "/music/with-lyrics.mp3", isDirectory: false, displayName: "With Lyrics", author: nil, album: nil)
        let missingMusic = FileInfo(id: "/music/instrumental.mp3", isDirectory: false, displayName: "Instrumental", author: nil, album: nil)
        let missingVideo = FileInfo(id: "/music/video.mp4", isDirectory: false, displayName: "Video", author: nil, album: nil)
        let scanner = MissingLyricsScanner(
            lyricsRepository: StubLyricsRepository(lyricsByPath: [withLyrics.id: "Lyrics"]),
            speechDetector: FailingAudioSpeechDetector()
        )

        let report = try await scanner.scan(
            songs: [withLyrics, missingMusic, missingVideo],
            speechlessMusicPolicy: .include
        )

        XCTAssertEqual(report.files.map(\.song.id), [missingMusic.id, missingVideo.id])
        XCTAssertEqual(report.files.map(\.speechAnalysis), [.notRequested, .notRequested])
        XCTAssertEqual(report.speechlessMusicExcludedCount, 0)
        XCTAssertEqual(report.speechAnalysisFailureCount, 0)
    }

    func testExcludePolicyRemovesSpeechlessMusicButKeepsVideos() async throws {
        let vocal = FileInfo(id: "/music/vocal.mp3", isDirectory: false, displayName: "Vocal", author: nil, album: nil)
        let instrumental = FileInfo(id: "/music/instrumental.m4a", isDirectory: false, displayName: "Instrumental", author: nil, album: nil)
        let video = FileInfo(id: "/music/video.mp4", isDirectory: false, displayName: "Video", author: nil, album: nil)
        let detector = StubAudioSpeechDetector(resultsByPath: [
            vocal.id: .success(true),
            instrumental.id: .success(false)
        ])
        let scanner = MissingLyricsScanner(
            lyricsRepository: StubLyricsRepository(lyricsByPath: [:]),
            speechDetector: detector
        )

        let report = try await scanner.scan(
            songs: [vocal, instrumental, video],
            speechlessMusicPolicy: .exclude
        )

        XCTAssertEqual(report.files.map(\.song.id), [vocal.id, video.id])
        XCTAssertEqual(report.files.map(\.speechAnalysis), [.speechDetected, .notRequested])
        XCTAssertEqual(report.speechlessMusicExcludedCount, 1)
        XCTAssertEqual(report.speechAnalysisFailureCount, 0)
    }

    func testExcludePolicyKeepsFilesWhenSpeechAnalysisFails() async throws {
        let song = FileInfo(id: "/music/unreadable.mp3", isDirectory: false, displayName: "Unreadable", author: nil, album: nil)
        let scanner = MissingLyricsScanner(
            lyricsRepository: StubLyricsRepository(lyricsByPath: [:]),
            speechDetector: FailingAudioSpeechDetector()
        )

        let report = try await scanner.scan(
            songs: [song],
            speechlessMusicPolicy: .exclude
        )

        XCTAssertEqual(report.files, [MissingLyricsFile(song: song, speechAnalysis: .analysisUnavailable)])
        XCTAssertEqual(report.speechlessMusicExcludedCount, 0)
        XCTAssertEqual(report.speechAnalysisFailureCount, 1)
    }
}

@MainActor
final class AppRouterTests: XCTestCase {
    func testSheetPresentationAndDismissal() {
        let router = AppRouter()
        XCTAssertNil(router.sheet)
        router.present(.settings)
        XCTAssertEqual(router.sheet, .settings)
        router.dismissSheet()
        XCTAssertNil(router.sheet)

        router.present(.folder(path: "/root"))
        router.present(.folder(path: "/root/child"))

        XCTAssertEqual(router.sheet, .folder(path: "/root"))
        XCTAssertEqual(router.sheetPath, [.folder(path: "/root/child")])
        XCTAssertEqual(router.currentSheetRoute, .folder(path: "/root/child"))

        router.dismissSheet()
        XCTAssertEqual(router.sheet, .folder(path: "/root"))
        XCTAssertTrue(router.sheetPath.isEmpty)

        router.dismissSheet()
        XCTAssertNil(router.sheet)
    }

    func testNowPlayingOpensAboveThePageAndKeepsItsNavigationPath() {
        let router = AppRouter()
        router.push(.folder(path: "/music"))
        router.push(.nowPlaying)
        XCTAssertEqual(router.pushPath, [.folder(path: "/music")])
        XCTAssertEqual(router.sheet, .nowPlaying)
        router.dismissSheet()
        XCTAssertNil(router.sheet)
        XCTAssertEqual(router.pushPath, [.folder(path: "/music")])
        router.pop()
        XCTAssertTrue(router.pushPath.isEmpty)
    }

    func testBrowsingTabsPreserveIndependentPathsAndEncryptionStaysInSettings() {
        let router = AppRouter()
        router.push(.folder(path: "/music"))
        router.selectTab(.library)
        router.push(.album(name: "Album"))
        router.present(.settings)
        router.present(.sharingEncryptionSetup)
        XCTAssertEqual(router.sheet, .settings)
        XCTAssertEqual(router.currentSheetRoute, .sharingEncryptionSetup)
        router.dismissSheet()
        XCTAssertEqual(router.currentSheetRoute, .settings)
        router.dismissSheet()
        XCTAssertEqual(router.pushPath, [.album(name: "Album")])
        router.selectTab(.home)
        XCTAssertEqual(router.pushPath, [.folder(path: "/music")])
    }

    func testPushAndPop() {
        let router = AppRouter()
        XCTAssertTrue(router.pushPath.isEmpty)
        router.push(.createFolder(parentPath: "/tmp"))
        XCTAssertTrue(router.pushPath.isEmpty)
        XCTAssertEqual(router.currentSheetRoute, .createFolder(parentPath: "/tmp"))
        router.dismissSheet()
        XCTAssertNil(router.currentSheetRoute)
    }

    func testReselectHomeTabResetsHomeStackAndRequestsScrollToTop() {
        let router = AppRouter()
        router.push(.createFolder(parentPath: "/tmp"))

        let initialScrollCount = router.homeScrollToTopCounter
        router.reselectHomeTab()

        XCTAssertTrue(router.pushPath.isEmpty)
        XCTAssertEqual(router.homeScrollToTopCounter, initialScrollCount + 1)
    }

    func testReselectHomeTabSelectsHomeWithoutScrollWhenOnAnotherTab() {
        let router = AppRouter()
        router.selectTab(.library)

        let initialScrollCount = router.homeScrollToTopCounter
        router.reselectHomeTab()

        XCTAssertEqual(router.selectedTab, .home)
        XCTAssertEqual(router.homeScrollToTopCounter, initialScrollCount)
    }
}

@MainActor
final class PlaybackAndViewModelTests: XCTestCase {
    private func settleMainActor(_ cycles: Int = 8) async {
        for _ in 0..<cycles {
            await Task.yield()
        }
    }

    private func waitForLyrics(in vm: NowPlayingViewModel, maxCycles: Int = 120) async {
        for _ in 0..<maxCycles {
            if !vm.lyricsLines.isEmpty { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testInMemoryPlaybackServiceSetsQueueAndPlays() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let items = [
            MediaItem(id: "a.mp3", title: "A", artist: "X", album: nil, isVideo: false),
            MediaItem(id: "b.mp3", title: "B", artist: "Y", album: nil, isVideo: false),
        ]

        await service.setQueue(items, startAt: 1)
        XCTAssertEqual(store.queue, items)
        XCTAssertEqual(store.nowPlaying?.id, "b.mp3")
        XCTAssertEqual(store.playback.queueIndex, 1)

        await service.play()
        XCTAssertTrue(store.playback.isPlaying)
    }

    func testAudioPlaybackServiceBuffersOnlySmallWindowForLargeQueue() async {
        let service = AudioPlaybackService()
        let items = (0..<3_000).map { index in
            MediaItem(
                id: "/tmp/medio-large-queue/song-\(index).mp3",
                title: "Song \(index)",
                artist: "Artist",
                album: "Album",
                isVideo: false
            )
        }
        var latestUpdate: PlaybackUpdate?
        let cancellable = service.playbackUpdates.sink { latestUpdate = $0 }

        await service.setQueue(items, startAt: 0)

        XCTAssertEqual(latestUpdate?.queue.count, 3_000)
        XCTAssertEqual(latestUpdate?.item?.id, items[0].id)
        XCTAssertLessThanOrEqual(service.bufferedPlayerItemCount, 3)
        XCTAssertLessThanOrEqual(service.mappedPlayerItemCount, 3)

        await service.skipNext()

        XCTAssertEqual(latestUpdate?.queue.count, 3_000)
        XCTAssertEqual(latestUpdate?.item?.id, items[1].id)
        XCTAssertLessThanOrEqual(service.bufferedPlayerItemCount, 3)
        XCTAssertLessThanOrEqual(service.mappedPlayerItemCount, 3)
        for _ in 0..<12 {
            await service.skipNext()
            XCTAssertLessThanOrEqual(service.mappedPlayerItemCount, 3,
                                     "Finished AVPlayerItems must not accumulate in the index map")
        }
        withExtendedLifetime(cancellable) {}
    }

    func testPlaybackUsesLowerFrequencyObservationInBackground() async throws {
        let service = AudioPlaybackService()
        let originalInterval = service.playbackObservationInterval
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await settleMainActor()
        XCTAssertEqual(service.playbackObservationInterval, 1)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await settleMainActor()
        XCTAssertEqual(service.playbackObservationInterval, originalInterval)
    }

    func testAudioPlaybackServiceCanToggleShuffleWithEmptyQueue() async {
        let service = AudioPlaybackService()
        var latestUpdate: PlaybackUpdate?
        let cancellable = service.playbackUpdates.sink { latestUpdate = $0 }

        await service.setQueue([], startAt: 0)
        await service.toggleShuffle()

        XCTAssertTrue(latestUpdate?.shuffleEnabled == true)
        XCTAssertTrue(latestUpdate?.queue.isEmpty == true)
        XCTAssertNil(latestUpdate?.item)
        withExtendedLifetime(cancellable) {}
    }

    func testAudioPlaybackServiceShufflePreservesDuplicateQueueEntry() async {
        let service = AudioPlaybackService()
        let items = [
            MediaItem(id: "/tmp/duplicate.mp3", title: "First", artist: nil, album: nil, isVideo: false),
            MediaItem(id: "/tmp/duplicate.mp3", title: "Second", artist: nil, album: nil, isVideo: false),
            MediaItem(id: "/tmp/other.mp3", title: "Other", artist: nil, album: nil, isVideo: false)
        ]
        var latestUpdate: PlaybackUpdate?
        let cancellable = service.playbackUpdates.sink { latestUpdate = $0 }

        await service.setQueue(items, startAt: 1)
        await service.toggleShuffle()

        XCTAssertEqual(latestUpdate?.item?.title, "Second")
        withExtendedLifetime(cancellable) {}
    }

    func testAudioPlaybackServiceReappliesShuffleWhenQueueIsReplaced() async {
        let service = AudioPlaybackService()
        var latestUpdate: PlaybackUpdate?
        let cancellable = service.playbackUpdates.sink { latestUpdate = $0 }
        await service.toggleShuffle()
        let items = (0..<8).map {
            MediaItem(id: "/tmp/\($0).mp3", title: "Song \($0)", artist: nil, album: nil, isVideo: false)
        }

        await service.setQueue(items, startAt: 6)

        XCTAssertTrue(latestUpdate?.shuffleEnabled == true)
        XCTAssertEqual(latestUpdate?.item?.id, items[6].id)
        XCTAssertEqual(Set(latestUpdate?.queue.map(\.id) ?? []), Set(items.map(\.id)))
        withExtendedLifetime(cancellable) {}
    }

    func testInMemoryPlaybackServiceSkipNextRestartsSameTrackInRepeatOne() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let items = [
            MediaItem(id: "a.mp3", title: "A", artist: "X", album: nil, isVideo: false),
            MediaItem(id: "b.mp3", title: "B", artist: "Y", album: nil, isVideo: false),
        ]

        await service.setQueue(items, startAt: 0)
        await service.cycleRepeatMode() // .off -> .one
        store.playback.positionMs = 42_000

        await service.skipNext()

        XCTAssertEqual(store.playback.queueIndex, 0)
        XCTAssertEqual(store.nowPlaying?.id, "a.mp3")
        XCTAssertEqual(store.playback.positionMs, 0)
    }

    func testListeningHistoryFlushPersistsActiveSession() async {
        let suiteName = "MedioTests.historyFlush.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let playbackStore = PlaybackStore()
        let history = StubListeningHistoryRepository(sessions: [])
        let settings = SettingsStore(defaults: defaults)
        let viewModel = PlaybackEventsViewModel(
            playbackStore: playbackStore,
            libraryStore: LibraryStore(),
            notificationsService: StubNotificationsService(),
            listeningHistoryRepository: history,
            settingsStore: settings
        )
        let item = MediaItem(id: "/music/background.mp3", title: "Background", artist: "Artist", album: "Album", isVideo: false)

        playbackStore.nowPlaying = item
        playbackStore.playback = PlaybackState(isPlaying: true, positionMs: 0, durationMs: 30_000)
        await settleMainActor()
        playbackStore.playback.positionMs = 2_500
        await settleMainActor()

        await viewModel.flushListeningHistory()

        let sessions = await history.storedSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.mediaID, item.id)
        XCTAssertEqual(sessions.first?.listenedMs, 2_500)
    }

    func testPlaybackStoreReportsQueueBoundariesForMiniPlayerSwipes() {
        let store = PlaybackStore()
        let items = [
            MediaItem(id: "a.mp3", title: "A", artist: "X", album: nil, isVideo: false),
            MediaItem(id: "b.mp3", title: "B", artist: "Y", album: nil, isVideo: false),
        ]
        store.queue = items
        store.nowPlaying = items[0]
        store.currentIndex = 0
        store.playback.queueIndex = 0

        XCTAssertFalse(store.canSkipToPreviousQueueItem)
        XCTAssertTrue(store.canSkipToNextQueueItem)

        store.nowPlaying = items[1]
        store.currentIndex = 1
        store.playback.queueIndex = 1

        XCTAssertTrue(store.canSkipToPreviousQueueItem)
        XCTAssertFalse(store.canSkipToNextQueueItem)
    }

    func testFavoritesViewModelPlayStartsPlayback() async {
        let libraryStore = LibraryStore()
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)

        let song = FileInfo(id: "/song1.mp3", isDirectory: false, displayName: "Song 1", author: "Artist", album: "Album")
        libraryStore.librarySongs = [song]
        libraryStore.favorites = [song.id]

        let vm = FavoritesViewModel(libraryStore: libraryStore, playbackService: playbackService)
        vm.syncFromStore()
        XCTAssertEqual(vm.filtered.count, 1)

        await vm.play(song)
        XCTAssertEqual(playbackStore.nowPlaying?.id, song.id)
        XCTAssertTrue(playbackStore.playback.isPlaying)
    }

    func testFavoritesViewModelUsesIndependentSortSettings() {
        let suiteName = "MedioTests.favoriteSort.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = SettingsStore(defaults: defaults)
        settings.favoritesSortBy = .name
        settings.favoritesSortAscending = true

        let libraryStore = LibraryStore()
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let zed = FileInfo(id: "/zed.mp3", isDirectory: false, displayName: "Zed", author: nil, album: nil)
        let alpha = FileInfo(id: "/alpha.mp3", isDirectory: false, displayName: "Alpha", author: nil, album: nil)
        libraryStore.librarySongs = [zed, alpha]
        libraryStore.favorites = [zed.id, alpha.id]

        let vm = FavoritesViewModel(
            libraryStore: libraryStore,
            playbackService: playbackService,
            settingsStore: settings
        )

        XCTAssertEqual(vm.filtered.map(\.displayName), ["Alpha", "Zed"])
        settings.favoritesSortAscending = false
        vm.recompute()
        XCTAssertEqual(vm.filtered.map(\.displayName), ["Zed", "Alpha"])
    }

    func testFavoritesDefaultsToNewestFavoriteFirst() {
        let suiteName = "MedioTests.favoriteAddedSort.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = SettingsStore(defaults: defaults)
        let libraryStore = LibraryStore()
        let playbackService = InMemoryPlaybackService(store: PlaybackStore())
        let older = FileInfo(id: "/older.mp3", isDirectory: false, displayName: "Older", author: nil, album: nil)
        let newer = FileInfo(id: "/newer.mp3", isDirectory: false, displayName: "Newer", author: nil, album: nil)
        libraryStore.librarySongs = [older, newer]
        libraryStore.favorites = [older.id, newer.id]
        libraryStore.favoriteAddedDates = [
            older.id: Date(timeIntervalSince1970: 100),
            newer.id: Date(timeIntervalSince1970: 200)
        ]

        let vm = FavoritesViewModel(
            libraryStore: libraryStore,
            playbackService: playbackService,
            settingsStore: settings
        )

        XCTAssertEqual(settings.favoritesSortBy, .dateAdded)
        XCTAssertFalse(settings.favoritesSortAscending)
        XCTAssertEqual(vm.filtered.map(\.id), [newer.id, older.id])
    }

    func testLastOpenedStoreTracksMedioFolderOpenDate() {
        let suiteName = "MedioTests.lastOpened.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let openedAt = Date(timeIntervalSince1970: 1_750_000_000)

        MedioLastOpenedStore.record("/tmp/Folder/../Folder", at: openedAt, defaults: defaults)

        let recordedAt = MedioLastOpenedStore.date(for: "/tmp/Folder", defaults: defaults)
        XCTAssertNotNil(recordedAt)
        XCTAssertEqual(
            recordedAt?.timeIntervalSince1970 ?? 0,
            openedAt.timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    func testDesktopPositionsPersistExactPointsPerFolder() {
        let suiteName = "MedioTests.desktopPositions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let firstPoint = CGPoint(x: 83.25, y: 211.75)
        let secondPoint = CGPoint(x: 276.5, y: 94.125)

        MedioDesktopPositionStore.set(
            ["/Documents/First.mp3": firstPoint],
            in: "/Documents",
            defaults: defaults
        )
        MedioDesktopPositionStore.set(
            ["/Documents/Folder/Second.mp3": secondPoint],
            in: "/Documents/Folder",
            defaults: defaults
        )

        XCTAssertEqual(
            MedioDesktopPositionStore.positions(in: "/Documents", defaults: defaults)["/Documents/First.mp3"],
            firstPoint
        )
        XCTAssertEqual(
            MedioDesktopPositionStore.positions(in: "/Documents/Folder", defaults: defaults)["/Documents/Folder/Second.mp3"],
            secondPoint
        )
        XCTAssertNil(
            MedioDesktopPositionStore.positions(in: "/Documents", defaults: defaults)["/Documents/Folder/Second.mp3"]
        )
    }

    func testDesktopPositionRemovalOnlyAffectsSourceFolder() {
        let suiteName = "MedioTests.desktopPositionRemoval.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let itemPath = "/Documents/Folder/Song.mp3"

        MedioDesktopPositionStore.set([itemPath: CGPoint(x: 40, y: 80)], in: "/Documents", defaults: defaults)
        MedioDesktopPositionStore.set([itemPath: CGPoint(x: 140, y: 180)], in: "/Documents/Folder", defaults: defaults)
        MedioDesktopPositionStore.remove(itemPaths: [itemPath], from: "/Documents/Folder", defaults: defaults)

        XCTAssertNotNil(MedioDesktopPositionStore.positions(in: "/Documents", defaults: defaults)[itemPath])
        XCTAssertNil(MedioDesktopPositionStore.positions(in: "/Documents/Folder", defaults: defaults)[itemPath])
    }

    func testQueueViewModelNativeReorderPreservesCurrentTrack() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let items = [
            MediaItem(id: "a.mp3", title: "A", artist: nil, album: nil, isVideo: false),
            MediaItem(id: "b.mp3", title: "B", artist: nil, album: nil, isVideo: false),
            MediaItem(id: "c.mp3", title: "C", artist: nil, album: nil, isVideo: false)
        ]
        await service.setQueue(items, startAt: 1)
        let vm = QueueViewModel(playbackStore: store, playbackService: service)

        await vm.move(from: IndexSet(integer: 0), to: 3)

        XCTAssertEqual(vm.queue.map(\.id), ["b.mp3", "c.mp3", "a.mp3"])
        XCTAssertEqual(vm.nowPlaying?.id, "b.mp3")
        XCTAssertEqual(vm.currentIndex, 0)
    }

    func testQueueDeletionPreservesOccurrencePositionAndPlayState() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let tracks = (0..<6).map { MediaItem(id: "\($0 % 3).mp3", title: "Occurrence \($0)", isVideo: false) }
        await service.setQueue(tracks, startAt: 4)
        await service.play()
        await service.seek(toMs: 42_000)
        let vm = QueueViewModel(playbackStore: store, playbackService: service)
        await vm.remove(at: IndexSet([0, 1]))
        XCTAssertEqual(vm.nowPlaying, tracks[4])
        XCTAssertEqual(vm.currentIndex, 2)
        XCTAssertEqual(store.playback.positionMs, 42_000)
        XCTAssertTrue(store.isPlaying)
        await vm.move(from: IndexSet(integer: 2), to: 0)
        XCTAssertEqual(vm.nowPlaying, tracks[4])
        XCTAssertEqual(vm.currentIndex, 0)
        XCTAssertEqual(store.playback.positionMs, 42_000)
        await service.pause()
        await vm.remove(at: IndexSet(integer: 3))
        XCTAssertFalse(store.isPlaying)
        XCTAssertEqual(store.playback.positionMs, 42_000)
    }

    func testRemovingCurrentQueueEntryChoosesNextSurvivorThenClears() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let tracks = (0..<6).map { MediaItem(id: "\($0).mp3", title: "\($0)", isVideo: false) }
        await service.setQueue(tracks, startAt: 3)
        await service.play()
        await service.seek(toMs: 42_000)
        let vm = QueueViewModel(playbackStore: store, playbackService: service)
        await vm.remove(at: IndexSet([0, 3, 4]))
        XCTAssertEqual(vm.nowPlaying, tracks[5])
        XCTAssertEqual(vm.currentIndex, 2)
        XCTAssertTrue(store.isPlaying)
        XCTAssertEqual(store.playback.positionMs, 0)
        await vm.remove(at: IndexSet(integersIn: 0..<3))
        XCTAssertTrue(vm.queue.isEmpty)
        XCTAssertNil(vm.nowPlaying)
        XCTAssertFalse(store.isPlaying)
    }

    func testAudioQueueEditRetainsAVPlayerItemAndDoesNotReshuffle() async throws {
        let service = AudioPlaybackService()
        var latest: PlaybackUpdate?
        let observation = service.playbackUpdates.sink { latest = $0 }
        let tracks = (0..<8).map { MediaItem(id: "/tmp/queue-edit-\($0).mp3", title: "\($0)", isVideo: false) }
        await service.setQueue(tracks, startAt: 4)
        let active = try XCTUnwrap(service.videoPlayer.currentItem)
        let edited = Array(tracks.dropFirst(2))
        await service.updateQueue(edited, currentIndex: 2, preservingCurrentItem: true)
        XCTAssertTrue(active === service.videoPlayer.currentItem)
        XCTAssertEqual(latest?.item, tracks[4])
        XCTAssertEqual(latest?.queueIndex, 2)
        await service.toggleShuffle()
        let shuffled = try XCTUnwrap(latest?.queue)
        let index = try XCTUnwrap(latest?.queueIndex)
        let shuffledActive = service.videoPlayer.currentItem
        await service.updateQueue(shuffled, currentIndex: index, preservingCurrentItem: true)
        XCTAssertEqual(latest?.queue, shuffled)
        XCTAssertTrue(latest?.shuffleEnabled == true)
        XCTAssertTrue(shuffledActive === service.videoPlayer.currentItem)
        await service.toggleShuffle()
        XCTAssertEqual(latest?.queue, edited, "Shuffle Off must retain the pre-shuffle order after edits")
        XCTAssertEqual(latest?.item, tracks[4])
        XCTAssertLessThanOrEqual(service.bufferedPlayerItemCount, 3)
        await service.updateQueue([], currentIndex: 0, preservingCurrentItem: false)
        XCTAssertNil(latest?.item)
        XCTAssertTrue(latest?.queue.isEmpty == true)
        XCTAssertFalse(latest?.isPlaying == true)
        withExtendedLifetime(observation) {}
    }

    func testPastQueueTracksExcludeCurrentAndUpcomingDuplicates() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let tracks = ["a", "b", "a", "c"].map { MediaItem(id: $0, title: $0, isVideo: false) }
        await service.setQueue(tracks, startAt: 2)
        XCTAssertEqual(store.pastQueueItemIDs, ["b"])
        await service.skipNext()
        XCTAssertEqual(store.pastQueueItemIDs, ["a", "b"])
    }

    func testNowPlayingViewModelReflectsStore() async {
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        await service.setQueue([MediaItem(id: "t.mp3", title: "T", artist: nil, album: nil, isVideo: false)], startAt: 0)

        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service)
        vm.syncFromStore()
        XCTAssertEqual(vm.item?.id, "t.mp3")
        XCTAssertFalse(vm.playback.isPlaying)

        await vm.playPause()
        vm.syncFromStore()
        XCTAssertTrue(vm.playback.isPlaying)
    }

    func testNowPlayingViewModelParsesSRTWithStartAndEndProgress() async {
        let store = PlaybackStore()
        let item = MediaItem(id: "srt.mp3", title: "SRT Song", artist: "Artist", album: nil, isVideo: false)
        store.queue = [item]
        store.currentIndex = 0
        store.nowPlaying = item
        store.playback = PlaybackState(
            isPlaying: true,
            positionMs: 2_000,
            durationMs: 6_000,
            repeatMode: .off,
            shuffleEnabled: false,
            queueIndex: 0
        )

        let lyrics = """
        1
        00:00:01,000 --> 00:00:03,000
        Line one

        2
        00:00:03,000 --> 00:00:05,000
        Line two
        """
        let repo = StubLyricsRepository(lyricsByPath: [item.id: lyrics])
        let service = InMemoryPlaybackService(store: store)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: repo)

        vm.syncFromStore()
        await waitForLyrics(in: vm)
        await settleMainActor()

        XCTAssertEqual(vm.lyricsLines, ["Line one", "Line two"])
        XCTAssertEqual(vm.timestampForLyricLine(0), 1_000)
        XCTAssertEqual(vm.activeLyricLineIndex, 0)
        XCTAssertEqual(Double(vm.lyricProgressForLine(0)), 0.5, accuracy: 0.08)

        store.playback.positionMs = 4_500
        await settleMainActor()

        XCTAssertEqual(vm.activeLyricLineIndex, 1)
        XCTAssertEqual(Double(vm.lyricProgressForLine(1)), 0.75, accuracy: 0.08)
    }

    func testNowPlayingViewModelParsesEditedSRTWithoutReliableCueNumbers() async {
        let store = PlaybackStore()
        let item = MediaItem(id: "edited-srt.mp3", title: "Edited SRT Song", artist: "Artist", album: nil, isVideo: false)
        store.queue = [item]
        store.currentIndex = 0
        store.nowPlaying = item
        store.playback = PlaybackState(
            isPlaying: true,
            positionMs: 27_000,
            durationMs: 40_000,
            repeatMode: .off,
            shuffleEnabled: false,
            queueIndex: 0
        )

        let lyrics = """
        5
        00:00:26,521 --> 00:00:31,740
        Evil is a relay spot when the one
        who's burned turns to pass the torch.
        00:00:31,740 --> 00:00:35,000 align:start position:0%
        Next line
        """
        let repo = StubLyricsRepository(lyricsByPath: [item.id: lyrics])
        let service = InMemoryPlaybackService(store: store)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: repo)

        vm.syncFromStore()
        await waitForLyrics(in: vm)
        await settleMainActor()

        XCTAssertEqual(vm.lyricsLines, [
            "Evil is a relay spot when the one who's burned turns to pass the torch.",
            "Next line",
        ])
        XCTAssertEqual(vm.timestampForLyricLine(0), 26_521)
        XCTAssertEqual(vm.timestampForLyricLine(1), 31_740)
        XCTAssertEqual(vm.activeLyricLineIndex, 0)

        store.playback.positionMs = 32_000
        await settleMainActor()

        XCTAssertEqual(vm.activeLyricLineIndex, 1)
    }

    func testNowPlayingViewModelParsesTTMLWithoutInferringOpenEndedProgress() async {
        let store = PlaybackStore()
        let item = MediaItem(id: "ttml.mp3", title: "TTML Song", artist: "Artist", album: nil, isVideo: false)
        store.queue = [item]
        store.currentIndex = 0
        store.nowPlaying = item
        store.playback = PlaybackState(
            isPlaying: true,
            positionMs: 1_500,
            durationMs: 7_000,
            repeatMode: .off,
            shuffleEnabled: false,
            queueIndex: 0
        )

        let lyrics = """
        <tt xmlns="http://www.w3.org/ns/ttml">
          <body>
            <div>
              <p begin="00:00:01.000" end="00:00:03.000">First line</p>
              <p begin="00:00:04.000">Second line</p>
            </div>
          </body>
        </tt>
        """
        let repo = StubLyricsRepository(lyricsByPath: [item.id: lyrics])
        let service = InMemoryPlaybackService(store: store)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: repo)

        vm.syncFromStore()
        await waitForLyrics(in: vm)
        await settleMainActor()

        XCTAssertEqual(vm.lyricsLines, ["First line", "Second line"])
        XCTAssertEqual(vm.timestampForLyricLine(1), 4_000)
        XCTAssertTrue(vm.lyricLineHasExplicitEnd(0))
        XCTAssertFalse(vm.lyricLineHasExplicitEnd(1))
        XCTAssertEqual(vm.activeLyricLineIndex, 0)
        XCTAssertEqual(Double(vm.lyricProgressForLine(0)), 0.25, accuracy: 0.08)

        XCTAssertEqual(vm.lyricVisibilityForLine(0), 1, accuracy: 0.01)
        store.playback.positionMs = 2_700
        await settleMainActor()
        XCTAssertEqual(vm.lyricVisibilityForLine(0), 1, accuracy: 0.01, "An ongoing cue stays clear until its short exit fade")
        store.playback.positionMs = 2_950
        await settleMainActor()
        XCTAssertGreaterThan(vm.lyricVisibilityForLine(0), 0)
        XCTAssertLessThan(vm.lyricVisibilityForLine(0), 0.4)
        store.playback.positionMs = 3_200
        await settleMainActor()
        XCTAssertEqual(vm.lyricVisibilityForLine(0), 0, "An ended cue must disappear from the single-line preview")

        store.playback.positionMs = 5_000
        await settleMainActor()

        XCTAssertEqual(vm.activeLyricLineIndex, 1)
        XCTAssertEqual(Double(vm.lyricProgressForLine(1)), 0, accuracy: 0.001)
    }

    func testNowPlayingViewModelParsesStartOnlyLRCWithNextTimestampProgressInference() async {
        let store = PlaybackStore()
        let item = MediaItem(id: "start-only.mp3", title: "Start Only Song", artist: "Artist", album: nil, isVideo: false)
        store.queue = [item]
        store.currentIndex = 0
        store.nowPlaying = item
        store.playback = PlaybackState(
            isPlaying: true,
            positionMs: 2_500,
            durationMs: 6_000,
            repeatMode: .off,
            shuffleEnabled: false,
            queueIndex: 0
        )

        let lyrics = """
        [00:01.000]First line
        [00:02.000]Second line
        [00:04.000]Third line
        """
        let repo = StubLyricsRepository(lyricsByPath: [item.id: lyrics])
        let service = InMemoryPlaybackService(store: store)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: repo)

        vm.syncFromStore()
        await waitForLyrics(in: vm)
        await settleMainActor()

        XCTAssertEqual(vm.lyricsLines, ["First line", "Second line", "Third line"])
        XCTAssertEqual(vm.timestampForLyricLine(0), 1_000)
        XCTAssertEqual(vm.timestampForLyricLine(1), 2_000)
        XCTAssertFalse(vm.lyricLineHasExplicitEnd(0))
        XCTAssertFalse(vm.lyricLineHasExplicitEnd(1))
        XCTAssertFalse(vm.lyricLineHasExplicitEnd(2))
        XCTAssertEqual(vm.activeLyricLineIndex, 1)
        XCTAssertEqual(Double(vm.lyricProgressForLine(1)), 0.25, accuracy: 0.08)

        store.playback.positionMs = 4_200
        await settleMainActor()

        XCTAssertEqual(vm.activeLyricLineIndex, 2)
        XCTAssertEqual(Double(vm.lyricProgressForLine(2)), 0, accuracy: 0.001)
    }

    func testNowPlayingViewModelStartsLongPauseAfterInferredLyricEnd() async {
        let store = PlaybackStore()
        let item = MediaItem(id: "pause.mp3", title: "Pause Song", artist: "Artist", album: nil, isVideo: false)
        store.queue = [item]
        store.currentIndex = 0
        store.nowPlaying = item
        store.playback = PlaybackState(
            isPlaying: true,
            positionMs: 12_000,
            durationMs: 60_000,
            repeatMode: .off,
            shuffleEnabled: false,
            queueIndex: 0
        )

        let lyrics = """
        [00:01.000]First line
        [00:12.000]Second line
        [00:32.000]Third line
        [00:45.000]Fourth line
        """
        let repo = StubLyricsRepository(lyricsByPath: [item.id: lyrics])
        let service = InMemoryPlaybackService(store: store)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: repo)

        vm.syncFromStore()
        await waitForLyrics(in: vm)
        await settleMainActor()

        XCTAssertEqual(vm.lyricsLines, ["First line", "⟪pause:7000⟫", "Second line", "⟪pause:16000⟫", "Third line", "⟪pause:9000⟫", "Fourth line"])
        XCTAssertEqual(vm.activeLyricLineIndex, 2)

        store.playback.positionMs = 17_000
        await settleMainActor()

        XCTAssertEqual(vm.activeLyricLineIndex, 3)
        XCTAssertEqual(Double(vm.lyricProgressForLine(3)), 0.0625, accuracy: 0.02)
    }

    func testNowPlayingViewModelDetectsUntimedLines() async {
        let store = PlaybackStore()
        let item = MediaItem(id: "mixed.mp3", title: "Mixed", artist: "Artist", album: nil, isVideo: false)
        store.queue = [item]
        store.currentIndex = 0
        store.nowPlaying = item
        store.playback = PlaybackState(
            isPlaying: true,
            positionMs: 1_500,
            durationMs: 5_000,
            repeatMode: .off,
            shuffleEnabled: false,
            queueIndex: 0
        )

        let lyrics = """
        Plain line without time
        [00:01.00]Timed line
        """
        let repo = StubLyricsRepository(lyricsByPath: [item.id: lyrics])
        let service = InMemoryPlaybackService(store: store)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: repo)

        vm.syncFromStore()
        await waitForLyrics(in: vm)
        await settleMainActor()

        XCTAssertEqual(vm.lyricsLines, ["Plain line without time", "Timed line"])
        XCTAssertNil(vm.timestampForLyricLine(0))
        XCTAssertEqual(vm.timestampForLyricLine(1), 1_000)
    }

    func testDesktopPositionsScaleWithCanvasSize() {
        let suiteName = "MedioTests.desktopScaling.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        MedioDesktopPositionStore.set(
            ["/Documents/Song.mp3": CGPoint(x: 330, y: 240)],
            in: "/Documents",
            canvasSize: CGSize(width: 390, height: 600),
            defaults: defaults
        )
        let restored = MedioDesktopPositionStore.positions(
            in: "/Documents",
            canvasSize: CGSize(width: 780, height: 900),
            defaults: defaults
        )["/Documents/Song.mp3"]

        let restoredPoint = try? XCTUnwrap(restored)
        XCTAssertEqual(restoredPoint?.x ?? 0, 660, accuracy: 0.001)
        XCTAssertEqual(restoredPoint?.y ?? 0, 360, accuracy: 0.001)
    }
}

@MainActor
final class LibraryAndFilteringTests: XCTestCase {
    private func makeCollectionStore() -> CollectionStore {
        CollectionStore(defaults: UserDefaults(suiteName: "MedioTests.emptyCollections." + UUID().uuidString)!)
    }
    func testInMemoryLibraryRepositoryProvidesFixtures() async throws {
        let repo = InMemoryLibraryRepository()
        let loaded = try await repo.loadLibrary()
        XCTAssertTrue(loaded.items.contains(where: { $0.displayName == "Example Folder" && $0.isDirectory }))
        XCTAssertEqual(loaded.songs.count, 2)
        XCTAssertEqual(loaded.albums.first?.name, "Example Album")
        XCTAssertEqual(loaded.artists.first?.name, "Example Artist")
    }

    func testHomeViewModelFiltersHomeItemsByQuery() {
        let suiteName = "MedioTests.homeFilter.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LibraryStore()
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        store.homeItems = [
            FileInfo(id: "/a", isDirectory: false, displayName: "Alpha", author: nil, album: nil),
            FileInfo(id: "/b", isDirectory: false, displayName: "Beta", author: nil, album: nil),
        ]
        let vm = HomeViewModel(collectionStore: makeCollectionStore(),
            libraryStore: store,
            playbackService: playbackService,
            settingsStore: SettingsStore(defaults: defaults)
        )
        XCTAssertEqual(vm.filteredItems.map(\.displayName), ["Alpha", "Beta"])

        vm.query = "alp"
        vm.recompute()
        XCTAssertEqual(vm.filteredItems.map(\.displayName), ["Alpha"])
    }

    func testHomeViewModelShowsFavoriteShadowFolderWhenPriorityDisabled() {
        let suiteName = "MedioTests.homePriorityDisabled.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = LibraryStore()
        let settings = SettingsStore(defaults: defaults)
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let song = FileInfo(id: "/music/song.mp3", isDirectory: false, displayName: "Song", author: nil, album: nil)
        store.homeItems = [
            FileInfo(id: "/music", isDirectory: true, displayName: "Music", author: nil, album: nil)
        ]
        store.librarySongs = [song]
        store.favorites = [song.id]
        settings.priorityFoldersCount = 0

        let vm = HomeViewModel(collectionStore: makeCollectionStore(), libraryStore: store, playbackService: playbackService, settingsStore: settings)
        XCTAssertTrue(vm.prioritySlots.isEmpty)
        XCTAssertEqual(vm.filteredItems.map(\.displayName), ["Music", "Favorites"])
    }

    func testHomeViewModelRestoresFavoritesWithLegacyHiddenPreference() {
        let suiteName = "MedioTests.homeFavoritesRemoved.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = LibraryStore()
        let settings = SettingsStore(defaults: defaults)
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let song = FileInfo(id: "/music/song.mp3", isDirectory: false, displayName: "Song", author: nil, album: nil)
        store.homeItems = [
            FileInfo(id: "/music", isDirectory: true, displayName: "Music", author: nil, album: nil)
        ]
        store.librarySongs = [song]
        store.favorites = [song.id]
        settings.priorityFoldersCount = 0
        settings.favoritesHomeFolderEnabled = false

        let vm = HomeViewModel(collectionStore: makeCollectionStore(), libraryStore: store, playbackService: playbackService, settingsStore: settings)

        XCTAssertEqual(vm.filteredItems.map(\.displayName), ["Music", "Favorites"])
        XCTAssertTrue(vm.filteredItems.contains { MedioShadowFolder.isFavorites($0.id) })
    }

    func testUnpinningFavoritesUnlocksPrimaryPrioritySlot() {
        let suiteName = "MedioTests.primaryPriority.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = LibraryStore()
        let settings = SettingsStore(defaults: defaults)
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let folder = FileInfo(id: "/music", isDirectory: true, displayName: "Music", author: nil, album: nil)
        store.homeItems = [folder]
        store.allItems = [folder]
        settings.favoritesPriorityFolderEnabled = false
        settings.priorityFoldersCount = 2
        settings.assignPriorityFolder(folder.id, to: -1)

        let vm = HomeViewModel(collectionStore: makeCollectionStore(), libraryStore: store, playbackService: playbackService, settingsStore: settings)

        guard case .folder(let primary, let storageSlot) = vm.prioritySlots.first?.content else {
            XCTFail("Priority 1 should become a normal folder.")
            return
        }
        XCTAssertEqual(primary.id, folder.id)
        XCTAssertEqual(storageSlot, -1)
    }

    func testHomeViewModelPinsFavoritesAndAssignedPriorityFolders() {
        let suiteName = "MedioTests.homePriorityPins.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = LibraryStore()
        let settings = SettingsStore(defaults: defaults)
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let folder = FileInfo(id: "/music", isDirectory: true, displayName: "Music", author: nil, album: nil)
        store.homeItems = [folder]
        store.allItems = [folder]
        settings.priorityFoldersCount = 2
        settings.assignPriorityFolder(folder.id, to: 0)

        let vm = HomeViewModel(collectionStore: makeCollectionStore(), libraryStore: store, playbackService: playbackService, settingsStore: settings)
        XCTAssertEqual(vm.prioritySlots.count, 2)
        if case .favorites = vm.prioritySlots[0].content {
            XCTAssertTrue(true)
        } else {
            XCTFail("First priority slot should be Favorites.")
        }
        if case .folder(let pinnedFolder, let slot) = vm.prioritySlots[1].content {
            XCTAssertEqual(pinnedFolder.id, folder.id)
            XCTAssertEqual(slot, 0)
        } else {
            XCTFail("Second priority slot should be the assigned folder.")
        }
        XCTAssertTrue(vm.filteredItems.isEmpty)
    }

    func testHomeViewModelResolvesPriorityDataWrapperToSingleChildFolder() {
        let suiteName = "MedioTests.homePriorityDataWrapper.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = LibraryStore()
        let settings = SettingsStore(defaults: defaults)
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let wrapper = FileInfo(id: "/tmp/Data", isDirectory: true, displayName: "Data", author: nil, album: nil)
        let actualFolder = FileInfo(id: "/tmp/Data/Music", isDirectory: true, displayName: "Music", author: nil, album: nil)
        store.homeItems = [wrapper]
        store.allItems = [wrapper, actualFolder]
        settings.priorityFoldersCount = 2
        settings.assignPriorityFolder(wrapper.id, to: 0)

        let vm = HomeViewModel(collectionStore: makeCollectionStore(), libraryStore: store, playbackService: playbackService, settingsStore: settings)

        XCTAssertEqual(vm.prioritySlots.count, 2)
        if case .folder(let folder, let slot) = vm.prioritySlots[1].content {
            XCTAssertEqual(folder.id, actualFolder.id)
            XCTAssertEqual(folder.displayName, actualFolder.displayName)
            XCTAssertEqual(slot, 0)
        } else {
            XCTFail("Second priority slot should resolve to the single child folder.")
        }
    }

    func testLibraryViewModelFiltersAlbumsAndArtists() async {
        let store = LibraryStore()
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let song = FileInfo(id: "/s.mp3", isDirectory: false, displayName: "Song", author: "Artist", album: "Album")
        store.albums = [ShadowAlbum(name: "Rock", songs: [song]), ShadowAlbum(name: "Jazz", songs: [song])]
        store.artists = [ShadowArtist(name: "Alice", songs: [song]), ShadowArtist(name: "Bob", songs: [song])]
        store.librarySongs = [song]

        let vm = LibraryViewModel(libraryStore: store, playbackService: playbackService)
        for _ in 0..<100 where vm.filteredAlbums.count != 2 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(vm.filteredAlbums.count, 2)
        XCTAssertEqual(vm.filteredArtists.count, 2)

        vm.query = "ja"
        vm.recompute()
        for _ in 0..<100 where vm.filteredAlbums.map(\.name) != ["Jazz"] {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(vm.filteredAlbums.map(\.name), ["Jazz"])
        XCTAssertTrue(vm.filteredArtists.isEmpty)
    }

    func testFileSortOrderingSupportsModifiedDateReleaseDateAndSize() {
        let olderLarge = FileInfo(
            id: "/older.mp3",
            isDirectory: false,
            displayName: "Older",
            author: nil,
            album: nil,
            contentCreationDate: Date(timeIntervalSince1970: 400),
            fileModificationDate: Date(timeIntervalSince1970: 100),
            fileSizeBytes: 2_000
        )
        let newerSmall = FileInfo(
            id: "/newer.mp3",
            isDirectory: false,
            displayName: "Newer",
            author: nil,
            album: nil,
            contentCreationDate: Date(timeIntervalSince1970: 300),
            fileModificationDate: Date(timeIntervalSince1970: 200),
            fileSizeBytes: 500
        )

        XCTAssertEqual(
            FileSortOrdering.sorted([olderLarge, newerSmall], by: .dateModified, ascending: false).map(\.id),
            [newerSmall.id, olderLarge.id]
        )
        XCTAssertEqual(
            FileSortOrdering.sorted([olderLarge, newerSmall], by: .releaseDate, ascending: false).map(\.id),
            [olderLarge.id, newerSmall.id]
        )
        XCTAssertEqual(
            FileSortOrdering.sorted([olderLarge, newerSmall], by: .size, ascending: false).map(\.id),
            [olderLarge.id, newerSmall.id]
        )
    }

    func testReleaseDateSortKeepsFoldersThenMediaThenOtherFiles() {
        let folder = FileInfo(
            id: "/folder",
            isDirectory: true,
            displayName: "Folder",
            author: nil,
            album: nil,
            contentCreationDate: Date(timeIntervalSince1970: 100)
        )
        let olderSong = FileInfo(
            id: "/older.mp3",
            isDirectory: false,
            displayName: "Older Song",
            author: nil,
            album: nil,
            contentCreationDate: Date(timeIntervalSince1970: 200)
        )
        let newerVideo = FileInfo(
            id: "/newer.mp4",
            isDirectory: false,
            displayName: "Newer Video",
            author: nil,
            album: nil,
            contentCreationDate: Date(timeIntervalSince1970: 300)
        )
        let document = FileInfo(
            id: "/document.txt",
            isDirectory: false,
            displayName: "Document",
            author: nil,
            album: nil,
            contentCreationDate: Date(timeIntervalSince1970: 400)
        )

        XCTAssertEqual(
            FileSortOrdering.sorted(
                [document, olderSong, folder, newerVideo],
                by: .releaseDate,
                ascending: false
            ).map(\.id),
            [folder.id, newerVideo.id, olderSong.id, document.id]
        )
    }

    func testLibraryViewModelUsesSharedSortSetting() async {
        let store = LibraryStore()
        let settings = SettingsStore()
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let small = FileInfo(
            id: "/small.mp3",
            isDirectory: false,
            displayName: "Small",
            author: "Artist",
            album: "Album",
            fileSizeBytes: 100
        )
        let large = FileInfo(
            id: "/large.mp3",
            isDirectory: false,
            displayName: "Large",
            author: "Artist",
            album: "Album",
            fileSizeBytes: 2_000
        )
        store.librarySongs = [small, large]
        settings.homeSortBy = .size
        settings.homeSortAscending = false

        let vm = LibraryViewModel(
            libraryStore: store,
            playbackService: playbackService,
            settingsStore: settings
        )
        for _ in 0..<100 where vm.filteredSongs.count != 2 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }

        XCTAssertEqual(vm.filteredSongs.map(\.id), [large.id, small.id])
    }

    func testSearchViewModelFindsArtistsAlbumsAndSongs() async {
        let store = LibraryStore()
        let playbackStore = PlaybackStore()
        let playbackService = InMemoryPlaybackService(store: playbackStore)
        let song = FileInfo(
            id: "/fiona/apple.mp3",
            isDirectory: false,
            displayName: "Criminal",
            author: "Fiona Apple",
            album: "Tidal"
        )
        store.artists = [
            ShadowArtist(name: "Fiona Apple", songs: [song]),
            ShadowArtist(name: "bar italia", songs: [])
        ]
        store.albums = [
            ShadowAlbum(name: "Tidal", songs: [song]),
            ShadowAlbum(name: "Tracey Denim", songs: [])
        ]
        store.librarySongs = [song]

        let vm = SearchSongsViewModel(libraryStore: store, playbackService: playbackService)
        vm.query = "fiona"
        vm.recompute()
        for _ in 0..<100 where vm.filteredSongs.isEmpty {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }

        XCTAssertEqual(vm.filteredArtists.map(\.name), ["Fiona Apple"])
        XCTAssertEqual(vm.filteredAlbums.map(\.name), ["Tidal"])
        XCTAssertEqual(vm.filteredSongs.map(\.displayName), ["Criminal"])
    }

    func testSandboxRelativeDisplayPathStartsAtSandboxRoot() {
        let sandboxRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let nestedPath = sandboxRoot.appendingPathComponent("Documents/Music/Album", isDirectory: true).path

        XCTAssertEqual(NSHomeDirectory().sandboxRelativeDisplayPath, "root/")
        XCTAssertEqual(nestedPath.sandboxRelativeDisplayPath, "root/Music/Album")
        XCTAssertEqual("/outside/the/sandbox".sandboxRelativeDisplayPath, "root/")
    }

    func testAlbumReleaseKindClassification() {
        XCTAssertEqual(AlbumReleaseKind.classify(trackCount: 1, totalDurationMs: 35 * 60 * 1000), .single)
        XCTAssertEqual(AlbumReleaseKind.classify(trackCount: 8, totalDurationMs: 24 * 60 * 1000), .single)
        XCTAssertEqual(AlbumReleaseKind.classify(trackCount: 4, totalDurationMs: 40 * 60 * 1000), .ep)
        XCTAssertEqual(AlbumReleaseKind.classify(trackCount: 9, totalDurationMs: 45 * 60 * 1000), .album)
    }

    func testAlbumTracksSortByDiscThenTrackNumberWithAlphabeticalFallback() {
        func song(_ name: String, path: String, track: String? = nil, disc: String? = nil) -> FileInfo {
            FileInfo(
                id: path,
                isDirectory: false,
                displayName: name,
                author: "Artist",
                album: "Album",
                trackNumber: track,
                discNumber: disc
            )
        }

        let shuffled = [
            song("Zeta Demo", path: "/album/zeta.mp3"),
            song("Second", path: "/album/second.mp3", track: "2", disc: "1"),
            song("Disc Two Opener", path: "/album/disc-two-opener.mp3", track: "1", disc: "2"),
            song("Alpha Demo", path: "/album/alpha.mp3"),
            song("Disc One Bonus", path: "/album/disc-one-bonus.mp3", disc: "1"),
            song("Opener", path: "/album/opener.mp3", track: "1", disc: "1"),
        ]

        let album = BuildLibraryIndexUseCase().execute(shuffled).albums.first

        XCTAssertEqual(album?.songs.map(\.displayName), [
            "Opener",
            "Second",
            "Disc One Bonus",
            "Disc Two Opener",
            "Alpha Demo",
            "Zeta Demo",
        ])
    }

    func testLibraryIndexBuildsThreeThousandRootSongs() {
        let songs = (0..<3_000).map { index in
            FileInfo(
                id: "/Documents/Song \(index).mp3",
                isDirectory: false,
                displayName: "Song \(index)",
                author: "Artist \(index % 100)",
                album: "Album \(index % 250)",
                durationMs: 180_000,
                fileModificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                fileSizeBytes: 4_000_000,
                typeIdentifier: "public.mp3"
            )
        }

        let index = BuildLibraryIndexUseCase().execute(songs)

        XCTAssertEqual(index.songs.count, 3_000)
        XCTAssertEqual(index.albums.count, 250)
        XCTAssertEqual(index.artists.count, 100)
    }

    func testAlbumTrackSectionsSeparateDiscsWhenDiscMetadataExists() {
        let discOne = FileInfo(
            id: "/album/one.mp3",
            isDirectory: false,
            displayName: "One",
            author: "Artist",
            album: "Album",
            trackNumber: "1",
            discNumber: "1"
        )
        let discTwo = FileInfo(
            id: "/album/two.mp3",
            isDirectory: false,
            displayName: "Two",
            author: "Artist",
            album: "Album",
            trackNumber: "1",
            discNumber: "2"
        )
        let other = FileInfo(id: "/album/other.mp3", isDirectory: false, displayName: "Other", author: "Artist", album: "Album")

        let sections = AlbumTrackOrdering.sections(for: [discTwo, other, discOne])

        XCTAssertEqual(sections.map(\.title), ["Disc 1", "Disc 2", "Other Tracks"])
        XCTAssertEqual(sections.map { $0.songs.map(\.displayName) }, [["One"], ["Two"], ["Other"]])
    }

    func testAlbumTrackSectionsUseTracksForOnlyKnownDisc() {
        let first = FileInfo(
            id: "/album/one.mp3",
            isDirectory: false,
            displayName: "One",
            author: "Artist",
            album: "Album",
            trackNumber: "1",
            discNumber: "1"
        )
        let second = FileInfo(
            id: "/album/two.mp3",
            isDirectory: false,
            displayName: "Two",
            author: "Artist",
            album: "Album",
            trackNumber: "2",
            discNumber: "1"
        )

        let sections = AlbumTrackOrdering.sections(for: [second, first])

        XCTAssertEqual(sections.map(\.title), ["Tracks"])
        XCTAssertEqual(sections.first?.songs.map(\.displayName), ["One", "Two"])
    }

    func testAlbumPlaybackQueueUsesAlbumTrackOrdering() {
        let first = FileInfo(
            id: "/album/first.mp3",
            isDirectory: false,
            displayName: "Zed First",
            author: "Artist",
            album: "Album",
            trackNumber: "1"
        )
        let second = FileInfo(
            id: "/album/second.mp3",
            isDirectory: false,
            displayName: "Alpha Second",
            author: "Artist",
            album: "Album",
            trackNumber: "2"
        )
        let store = LibraryStore()
        store.albums = [ShadowAlbum(name: "Album", songs: [second, first])]

        let built = BuildPlaybackQueueUseCase().execute(
            selected: second,
            context: .album(name: "Album"),
            libraryStore: store
        )

        XCTAssertEqual(built.queue.map(\.title), ["Zed First", "Alpha Second"])
        XCTAssertEqual(built.startIndex, 1)
    }

    func testFolderPlaybackExcludesSimilarlyNamedSiblingFolders() {
        let selected = FileInfo(id: "/music/Album/song.mp3", isDirectory: false, displayName: "Song", author: nil, album: nil)
        let nested = FileInfo(id: "/music/Album/Disc 2/song.mp3", isDirectory: false, displayName: "Disc 2", author: nil, album: nil)
        let sibling = FileInfo(id: "/music/Album Extras/song.mp3", isDirectory: false, displayName: "Extra", author: nil, album: nil)
        let store = LibraryStore()
        store.allItems = [sibling, selected, nested]

        for path in ["/music/Album", "/music/Album/", "/music/Other/../Album"] {
            let built = BuildPlaybackQueueUseCase().execute(selected: selected, context: .folder(path: path), libraryStore: store)
            XCTAssertEqual(built.queue.map(\.id), [selected.id, nested.id], path)
            XCTAssertEqual(built.startIndex, 0)
        }
    }

    func testStalePlaybackContextStillPlaysTheSelectedSong() {
        let selected = FileInfo(id: "/music/selected.mp3", isDirectory: false, displayName: "Selected", author: nil, album: nil)
        let unrelated = FileInfo(id: "/music/other.mp3", isDirectory: false, displayName: "Other", author: nil, album: nil)
        for files in [[], [unrelated]] {
            let built = BuildPlaybackQueueUseCase().execute(selected: selected, context: .explicit(files: files), libraryStore: LibraryStore())
            XCTAssertEqual(built.queue.map(\.id), [selected.id])
            XCTAssertEqual(built.startIndex, 0)
        }
    }

    func testVideoFormatsAreClassifiedAsSupportedVideoMedia() {
        let extensions = ["mp4", "mov", "mkv", "webm", "avi", "wmv", "vob", "mpg"]

        for ext in extensions {
            let path = "/library/video.\(ext)"
            let item = FileInfo(id: path, isDirectory: false, displayName: "Video", author: nil, album: nil)

            XCTAssertTrue(
                FileMetadataReader.isSupportedMediaFile(url: URL(fileURLWithPath: path), typeIdentifier: nil),
                "\(ext) should be indexed as media"
            )
            XCTAssertEqual(item.fileType, .video, "\(ext) should be classified as video")
        }
    }

    func testPlaybackQueueMarksVideoFormatsAsVideo() {
        let store = LibraryStore()
        let video = FileInfo(id: "/library/live.webm", isDirectory: false, displayName: "Live", author: "Artist", album: "Videos")
        let song = FileInfo(id: "/library/song.mp3", isDirectory: false, displayName: "Song", author: "Artist", album: "Album")
        store.librarySongs = [video, song]

        let built = BuildPlaybackQueueUseCase().execute(
            selected: video,
            context: .explicit(files: store.librarySongs),
            libraryStore: store
        )

        XCTAssertEqual(built.queue.map { $0.id }, [video.id, song.id])
        XCTAssertEqual(built.queue.first?.isVideo, true)
        XCTAssertEqual(built.queue.last?.isVideo, false)
    }

    func testSharedArtistsStayGroupedOnlyWhenTheyHaveTheSameSongs() {
        let first = FileInfo(id: "/music/paper.mp3", isDirectory: false, displayName: "Paper Planes", author: "Peter & Katya", album: "Duo")
        let second = FileInfo(id: "/music/tomodorio.mp3", isDirectory: false, displayName: "Tomodorio", author: "Peter & Katya", album: "Duo")
        let solo = FileInfo(id: "/music/solo.mp3", isDirectory: false, displayName: "Solo", author: "Peter", album: "Solo")

        let duoOnly = BuildLibraryIndexUseCase().execute([first, second])
        XCTAssertEqual(duoOnly.artists.map(\.name), ["Peter & Katya"])
        XCTAssertEqual(duoOnly.artists.first?.songs.map(\.displayName).sorted(), ["Paper Planes", "Tomodorio"])

        let withSolo = BuildLibraryIndexUseCase().execute([first, second, solo])
        XCTAssertEqual(withSolo.artists.map(\.name).sorted(), ["Katya", "Peter"])
        XCTAssertEqual(withSolo.artists.first(where: { $0.name == "Peter" })?.songs.count, 3)
        XCTAssertEqual(withSolo.artists.first(where: { $0.name == "Katya" })?.songs.count, 2)
    }

    func testFolderViewModelLoadsSongsUnderPath() {
        let store = LibraryStore()
        store.allItems = [
            FileInfo(id: "/root/folder", isDirectory: true, displayName: "Folder", author: nil, album: nil),
            FileInfo(id: "/root/folder/a.mp3", isDirectory: false, displayName: "A", author: nil, album: nil),
            FileInfo(id: "/root/other/b.mp3", isDirectory: false, displayName: "B", author: nil, album: nil),
        ]
        let playback = PlaybackStore()
        let service = InMemoryPlaybackService(store: playback)

        let vm = FolderViewModel(path: "/root/folder", libraryStore: store, playbackService: service)
        vm.load()
        XCTAssertEqual(vm.items.map(\.id), ["/root/folder/a.mp3"])
    }

    func testFolderViewModelUsesSharedSortSettingsForFilesAndFolders() {
        let suiteName = "MedioTests.folderSort.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = SettingsStore(defaults: defaults)
        settings.homeSortBy = .name
        settings.homeSortAscending = true

        let store = LibraryStore()
        store.allItems = [
            FileInfo(id: "/root/folder/Zed.mov", isDirectory: false, displayName: "Zed", author: nil, album: nil),
            FileInfo(id: "/root/folder/Alpha.txt", isDirectory: false, displayName: "Alpha", author: nil, album: nil),
            FileInfo(id: "/root/folder/Middle", isDirectory: true, displayName: "Middle", author: nil, album: nil)
        ]
        let playback = PlaybackStore()
        let service = InMemoryPlaybackService(store: playback)

        let vm = FolderViewModel(
            path: "/root/folder",
            libraryStore: store,
            playbackService: service,
            settingsStore: settings
        )

        XCTAssertEqual(vm.filtered.map(\.displayName), ["Alpha", "Middle", "Zed"])
        settings.homeSortAscending = false
        vm.recompute()
        XCTAssertEqual(vm.filtered.map(\.displayName), ["Zed", "Middle", "Alpha"])
    }

    func testHomeViewModelKeepsRootVideosAndGenericFilesVisible() {
        let store = LibraryStore()
        let video = FileInfo(id: "/root/clip.mov", isDirectory: false, displayName: "Clip", author: nil, album: nil)
        let document = FileInfo(id: "/root/notes.pdf", isDirectory: false, displayName: "Notes", author: nil, album: nil)
        store.homeItems = [video, document]
        let playback = PlaybackStore()
        let service = InMemoryPlaybackService(store: playback)

        let vm = HomeViewModel(collectionStore: makeCollectionStore(), libraryStore: store, playbackService: service)

        XCTAssertEqual(Set(vm.filteredItems.map(\.id)), Set([video.id, document.id]))
        XCTAssertEqual(video.fileType, .video)
        XCTAssertEqual(document.fileType, .unrecognized)
    }

    func testAlbumAndArtistViewModelsBuildQueuesInOrder() async {
        let store = LibraryStore()
        let s1 = FileInfo(id: "/a.mp3", isDirectory: false, displayName: "A", author: "Artist", album: "Album")
        let s2 = FileInfo(id: "/b.mp3", isDirectory: false, displayName: "B", author: "Artist", album: "Album")
        store.albums = [ShadowAlbum(name: "Album", songs: [s1, s2])]
        store.artists = [ShadowArtist(name: "Artist", songs: [s1, s2])]

        let playback = PlaybackStore()
        let service = InMemoryPlaybackService(store: playback)

        let albumVM = AlbumViewModel(name: "Album", libraryStore: store, playbackService: service)
        await albumVM.play(s2)
        XCTAssertEqual(playback.queue.map(\.title), ["A", "B"])
        XCTAssertEqual(playback.nowPlaying?.id, "/b.mp3")

        let artistVM = ArtistViewModel(name: "Artist", libraryStore: store, playbackService: service)
        await artistVM.play(s1)
        XCTAssertEqual(playback.nowPlaying?.id, "/a.mp3")
    }

    func testArtistScopedAlbumViewModelBuildsQueueFromThatArtistOnly() async {
        let store = LibraryStore()
        let artistAFirst = FileInfo(id: "/a/one.mp3", isDirectory: false, displayName: "A One", author: "Artist A", album: "Greatest Hits")
        let artistASecond = FileInfo(id: "/a/two.mp3", isDirectory: false, displayName: "A Two", author: "Artist A", album: "Greatest Hits")
        let artistB = FileInfo(id: "/b/one.mp3", isDirectory: false, displayName: "B One", author: "Artist B", album: "Greatest Hits")
        store.albums = [ShadowAlbum(name: "Greatest Hits", songs: [artistAFirst, artistASecond, artistB])]
        store.artists = [
            ShadowArtist(name: "Artist A", songs: [artistAFirst, artistASecond]),
            ShadowArtist(name: "Artist B", songs: [artistB])
        ]

        let playback = PlaybackStore()
        let service = InMemoryPlaybackService(store: playback)
        let vm = AlbumViewModel(
            name: "Greatest Hits",
            artistName: "Artist A",
            libraryStore: store,
            playbackService: service
        )

        XCTAssertEqual(vm.songs.map(\.id), [artistAFirst.id, artistASecond.id])

        await vm.play(artistASecond)

        XCTAssertEqual(playback.queue.map(\.id), [artistAFirst.id, artistASecond.id])
        XCTAssertEqual(playback.nowPlaying?.id, artistASecond.id)
    }

    func testArtistViewModelBuildsMostPlayedSongsFromListeningHistory() async {
        let store = LibraryStore()
        let s1 = FileInfo(id: "/a.mp3", isDirectory: false, displayName: "Alpha", author: "Artist", album: "Album")
        let s2 = FileInfo(id: "/b.mp3", isDirectory: false, displayName: "Beta", author: "Artist", album: "Album")
        let s3 = FileInfo(id: "/c.mp3", isDirectory: false, displayName: "Gamma", author: "Artist", album: "Album")
        store.artists = [ShadowArtist(name: "Artist", songs: [s1, s2, s3])]

        let sessions = [
            ListeningSession(
                id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
                mediaID: s1.id,
                title: s1.displayName,
                artist: s1.author,
                album: s1.album,
                genre: nil,
                year: nil,
                startedAt: Date(timeIntervalSince1970: 1_000),
                endedAt: Date(timeIntervalSince1970: 1_060),
                listenedMs: 60_000,
                durationMs: nil,
                completed: false
            ),
            ListeningSession(
                id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
                mediaID: s2.id,
                title: s2.displayName,
                artist: s2.author,
                album: s2.album,
                genre: nil,
                year: nil,
                startedAt: Date(timeIntervalSince1970: 1_100),
                endedAt: Date(timeIntervalSince1970: 1_220),
                listenedMs: 120_000,
                durationMs: nil,
                completed: false
            )
        ]

        let vm = ArtistViewModel(
            name: "Artist",
            libraryStore: store,
            playbackService: InMemoryPlaybackService(store: PlaybackStore()),
            listeningHistoryRepository: StubListeningHistoryRepository(sessions: sessions)
        )

        await vm.refreshListeningHistory()

        XCTAssertEqual(vm.mostPlayedSongs.map { $0.id }, [s2.id, s1.id])
        XCTAssertEqual(vm.filteredMostPlayedSongs.map { $0.id }, [s2.id, s1.id])
    }

    func testLibraryStoreLoadOnLaunchHidesUsersFolderAndMarkerFile() async {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            XCTFail("Missing documents directory.")
            return
        }

        let visibleFolder = FileInfo(
            id: documentsURL.appendingPathComponent("Albums", isDirectory: true).path,
            isDirectory: true,
            displayName: "Albums",
            author: nil,
            album: nil
        )
        let hiddenUsersFolder = FileInfo(
            id: documentsURL.appendingPathComponent("Users", isDirectory: true).path,
            isDirectory: true,
            displayName: "Users",
            author: nil,
            album: nil
        )
        let hiddenMarkerFile = FileInfo(
            id: documentsURL.appendingPathComponent("Add music files here.txt", isDirectory: false).path,
            isDirectory: false,
            displayName: "Add music files here.txt",
            author: nil,
            album: nil
        )
        let outsideDocuments = FileInfo(
            id: "/Users",
            isDirectory: true,
            displayName: "Users",
            author: nil,
            album: nil
        )

        let dataSource = StubMediaLibraryDataSource(
            cachedItems: nil,
            scannedItems: [visibleFolder, hiddenUsersFolder, hiddenMarkerFile, outsideDocuments]
        )
        let store = LibraryStore()
        await store.loadOnLaunch(
            dataSource: dataSource,
            scanUseCase: ScanLibraryUseCase(dataSource: dataSource)
        )

        XCTAssertEqual(store.homeItems.map(\.displayName), ["Albums"])
    }

    func testLibraryStoreLoadOnLaunchUsesCacheWithoutScanning() async {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            XCTFail("Missing documents directory.")
            return
        }

        let cachedSong = FileInfo(
            id: documentsURL.appendingPathComponent("Cached Song.mp3", isDirectory: false).path,
            isDirectory: false,
            displayName: "Cached Song",
            author: "Cached Artist",
            album: nil
        )
        let scannedSong = FileInfo(
            id: documentsURL.appendingPathComponent("Scanned Song.mp3", isDirectory: false).path,
            isDirectory: false,
            displayName: "Scanned Song",
            author: "Scanned Artist",
            album: nil
        )
        let dataSource = CountingMediaLibraryDataSource(
            cachedItems: [cachedSong],
            scannedItems: [scannedSong]
        )
        let store = LibraryStore()

        await store.loadOnLaunch(
            dataSource: dataSource,
            scanUseCase: ScanLibraryUseCase(dataSource: dataSource)
        )

        XCTAssertEqual(store.homeItems.map(\.displayName), ["Cached Song"])
        XCTAssertEqual(dataSource.scanCount, 0)
    }

    func testLibraryStoreRefreshRecordsStorageScanSummary() async {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            XCTFail("Missing documents directory.")
            return
        }

        let visibleFolder = FileInfo(
            id: documentsURL.appendingPathComponent("Albums", isDirectory: true).path,
            isDirectory: true,
            displayName: "Albums",
            author: nil,
            album: nil
        )
        let visibleSong = FileInfo(
            id: documentsURL.appendingPathComponent("Song.mp3", isDirectory: false).path,
            isDirectory: false,
            displayName: "Song",
            author: "Artist",
            album: "Album"
        )
        let outsideDocuments = FileInfo(
            id: "/tmp/Outside.mp3",
            isDirectory: false,
            displayName: "Outside",
            author: "Artist",
            album: "Album"
        )

        let dataSource = StubMediaLibraryDataSource(
            cachedItems: nil,
            scannedItems: [visibleFolder, visibleSong, outsideDocuments]
        )
        let store = LibraryStore()

        await store.refresh(scanUseCase: ScanLibraryUseCase(dataSource: dataSource))

        XCTAssertEqual(store.homeItems.map(\.displayName), ["Albums", "Song"])
        XCTAssertEqual(store.lastStorageScanSummary?.documentsPath, documentsURL.standardizedFileURL.path)
        XCTAssertEqual(store.lastStorageScanSummary?.scannedItemCount, 2)
        XCTAssertEqual(store.lastStorageScanSummary?.visibleHomeItemCount, 2)
        XCTAssertEqual(store.lastStorageScanSummary?.mediaItemCount, 1)
        XCTAssertNil(store.lastStorageScanError)
    }

    func testLibraryStoreRefreshRecordsStorageScanError() async {
        let dataSource = ThrowingMediaLibraryDataSource(
            error: NSError(domain: "MedioTests", code: 7, userInfo: [NSLocalizedDescriptionKey: "Scan failed."])
        )
        let store = LibraryStore()

        await store.refresh(scanUseCase: ScanLibraryUseCase(dataSource: dataSource))

        XCTAssertEqual(store.lastStorageScanError, "Scan failed.")
        XCTAssertNil(store.lastStorageScanSummary)
    }

    func testLibraryStoreDoesNotPublishAnOlderOverlappingRefresh() async throws {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            XCTFail("Missing documents directory.")
            return
        }
        let oldItem = FileInfo(
            id: documentsURL.appendingPathComponent("Old.txt").path,
            isDirectory: false,
            displayName: "Old",
            author: nil,
            album: nil
        )
        let newItem = FileInfo(
            id: documentsURL.appendingPathComponent("New.txt").path,
            isDirectory: false,
            displayName: "New",
            author: nil,
            album: nil
        )
        let store = LibraryStore()
        let slow = ScanLibraryUseCase(dataSource: DelayedMediaLibraryDataSource(
            delayNanoseconds: 120_000_000,
            scannedItems: [oldItem]
        ))
        let fast = ScanLibraryUseCase(dataSource: DelayedMediaLibraryDataSource(
            delayNanoseconds: 5_000_000,
            scannedItems: [newItem]
        ))

        let first = Task { await store.refresh(scanUseCase: slow) }
        try await Task.sleep(nanoseconds: 10_000_000)
        let second = Task { await store.refresh(scanUseCase: fast) }
        await first.value
        await second.value

        XCTAssertEqual(store.homeItems.map(\.displayName), ["New"])
        XCTAssertFalse(store.isLoading)
    }

    func testFilesystemScanIncludesTextFilesInDocuments() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("MedioTests.textScan.\(UUID().uuidString)", isDirectory: true)
        let documentsURL = root.appendingPathComponent("Documents", isDirectory: true)
        let cacheURL = root.appendingPathComponent("Caches/library.json", isDirectory: false)
        let textFile = documentsURL.appendingPathComponent("Visible.txt", isDirectory: false)
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        try Data("visible".utf8).write(to: textFile)

        let scanned = try await DefaultMediaLibraryRepository(
            fileManager: fileManager,
            documentsURL: documentsURL,
            cacheURL: cacheURL
        ).scanAndCacheItems()

        XCTAssertTrue(scanned.contains { $0.id == textFile.path && !$0.isDirectory })
    }

    func testCachedFileInfoPreservesMusicMetadataAndMigrationVersion() throws {
        let song = FileInfo(id: "/music/cached.flac", isDirectory: false, displayName: "Cached",
                            author: "Artist", album: "Album", durationMs: 42_000, genre: "Jazz", year: "2024",
                            albumArtist: "Album Artist", composer: "Composer", trackNumber: "2", discNumber: "1",
                            musicDetails: ["bpm": "120"], musicMetadataVersion: 1,
                            embeddedMetadataFields: ["genre", "bpm"])
        let bytes = try JSONEncoder().encode(song)
        XCTAssertEqual(try JSONDecoder().decode(FileInfo.self, from: bytes), song,
                       "Lost metadata versions force expensive extraction on every refresh")
        let legacy = Data(#"{"path":"/music/legacy.mp3","isDirectory":false,"displayName":"Legacy"}"#.utf8)
        let decoded = try JSONDecoder().decode(FileInfo.self, from: legacy)
        XCTAssertNil(decoded.musicMetadataVersion)
        XCTAssertNil(decoded.musicDetails)
    }

    func testFilesystemScanSkipsInternalTreesAndSymbolicLinkLoops() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.safeScan.\(UUID().uuidString)")
        let documents = root.appendingPathComponent("Documents")
        defer { try? fileManager.removeItem(at: root) }
        for folder in ["Lyrics", "Users", "Albums"] {
            let directory = documents.appendingPathComponent(folder)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: directory.appendingPathComponent("track.txt"))
        }
        try fileManager.createSymbolicLink(at: documents.appendingPathComponent("Albums/Loop"), withDestinationURL: documents)
        let repository = DefaultMediaLibraryRepository(documentsURL: documents, cacheURL: root.appendingPathComponent("cache.json"))
        let scanned = try await repository.scanAndCacheItems()
        XCTAssertEqual(Set(scanned.map(\.id)), Set([
            documents.appendingPathComponent("Albums").path,
            documents.appendingPathComponent("Albums/track.txt").path
        ]))
    }

    func testFilesystemScanIncludesNestedFilesInDocuments() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("MedioTests.nestedScan.\(UUID().uuidString)", isDirectory: true)
        let documentsURL = root.appendingPathComponent("Documents", isDirectory: true)
        let cacheURL = root.appendingPathComponent("Caches/library.json", isDirectory: false)
        let folder = documentsURL.appendingPathComponent("Nested", isDirectory: true)
        let nestedFile = folder.appendingPathComponent("Visible.txt", isDirectory: false)
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: nestedFile)

        let scanned = try await DefaultMediaLibraryRepository(
            fileManager: fileManager,
            documentsURL: documentsURL,
            cacheURL: cacheURL
        ).scanAndCacheItems()

        XCTAssertTrue(scanned.contains { $0.id == folder.path && $0.isDirectory })
        XCTAssertTrue(scanned.contains { $0.id == nestedFile.path && !$0.isDirectory })
    }

    func testCorruptLibraryCacheIsQuarantinedAndRebuilt() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("MedioTests.libraryCache.\(UUID().uuidString)", isDirectory: true)
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let cache = root.appendingPathComponent("Caches/medio-library-cache.v4.json", isDirectory: false)
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: documents, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: cache)
        let visible = documents.appendingPathComponent("Visible.txt")
        try Data("visible".utf8).write(to: visible)

        let repository = DefaultMediaLibraryRepository(
            fileManager: fileManager,
            documentsURL: documents,
            cacheURL: cache
        )
        XCTAssertNil(repository.loadCachedItems())
        XCTAssertFalse(fileManager.fileExists(atPath: cache.path))
        let quarantined = try fileManager.contentsOfDirectory(atPath: cache.deletingLastPathComponent().path)
        XCTAssertTrue(quarantined.contains { $0.hasPrefix("medio-library-cache.corrupt.") })

        let scanned = try await repository.scanAndCacheItems()
        XCTAssertTrue(scanned.contains { $0.id == visible.path })
        XCTAssertTrue(fileManager.fileExists(atPath: cache.path))
        XCTAssertEqual(repository.loadCachedItems()?.map(\.id), scanned.map(\.id))
    }
}

@MainActor
final class SettingsAndValidationTests: XCTestCase {
    func testDiagnosticsCollectorsDefaultOffAndOnlyRecordAfterOptIn() {
        let suiteName = "MedioTests.diagnostics.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let diagnostics = DiagnosticsCenter(defaults: defaults)
        XCTAssertFalse(diagnostics.storageEnabled)
        XCTAssertFalse(diagnostics.internetEnabled)
        XCTAssertFalse(diagnostics.interactionEnabled)

        diagnostics.appendInternet("ignored")
        XCTAssertTrue(diagnostics.internetEntries.isEmpty)

        diagnostics.internetEnabled = true
        diagnostics.appendInternet("recorded")

        let reloaded = DiagnosticsCenter(defaults: defaults)
        XCTAssertTrue(reloaded.internetEnabled)
        XCTAssertEqual(reloaded.internetEntries.map(\.message), ["recorded"])
        XCTAssertFalse(reloaded.storageEnabled)
        XCTAssertFalse(reloaded.interactionEnabled)
    }

    func testDiagnosticsMigrationDiscardsLegacyReportsButKeepsOptIn() throws {
        let suiteName = "MedioTests.legacyDiagnostics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyEntries = try JSONEncoder().encode([DiagnosticEntry(message: "Old diagnostic details")])
        let entryKeys = ["internet", "interaction", "performance"].map { "medio.diagnostics.\($0).entries" }
        for key in entryKeys {
            defaults.set(legacyEntries, forKey: key)
        }
        defaults.set("Old storage details", forKey: "medio.diagnostics.storage.report")
        defaults.set(true, forKey: "medio.diagnostics.internet.enabled")

        let diagnostics = DiagnosticsCenter(defaults: defaults)
        XCTAssertTrue(diagnostics.internetEnabled)
        XCTAssertTrue(diagnostics.internetEntries.isEmpty)
        XCTAssertTrue(diagnostics.interactionEntries.isEmpty)
        XCTAssertTrue(diagnostics.performanceEntries.isEmpty)
        XCTAssertTrue(diagnostics.storageReport.isEmpty)
        for key in entryKeys + ["medio.diagnostics.storage.report"] {
            XCTAssertNil(defaults.object(forKey: key))
        }
    }

    func testFileBrowserIconSizingClampsAndBuildsGridWidths() {
        XCTAssertEqual(FileBrowserIconSizing.clamped(20), 46)
        XCTAssertEqual(FileBrowserIconSizing.clamped(52), 52)
        XCTAssertEqual(FileBrowserIconSizing.clamped(100), 84)
        XCTAssertEqual(FileBrowserIconSizing.gridMinimum(for: 52), 60)
    }

    func testSelectingSortStartsAscendingThenTogglesDirection() {
        let suiteName = "MedioTests.sortSelection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let store = SettingsStore(defaults: defaults)
        store.homeSortBy = .dateModified
        store.homeSortAscending = false

        store.selectSort(.kind)
        XCTAssertEqual(store.homeSortBy, .kind)
        XCTAssertTrue(store.homeSortAscending)

        store.selectSort(.kind)
        XCTAssertFalse(store.homeSortAscending)

        store.selectSort(.size)
        XCTAssertEqual(store.homeSortBy, .size)
        XCTAssertTrue(store.homeSortAscending)
    }

    func testSettingsViewModelAutoSavesChangesToStore() {
        let store = SettingsStore()
        store.lyricsEnabled = true
        store.priorityFoldersCount = 4
        store.homeSortAscending = true
        store.appCanConnectToInternet = false
        store.medioReCappedEnabled = true

        let vm = SettingsViewModel(settingsStore: store)
        vm.lyricsEnabled = false
        vm.priorityFoldersCount = 7
        vm.homeSortAscending = false
        vm.appCanConnectToInternet = true
        vm.medioReCappedEnabled = false

        XCTAssertFalse(store.lyricsEnabled)
        XCTAssertEqual(store.priorityFoldersCount, 7)
        XCTAssertFalse(store.homeSortAscending)
        XCTAssertTrue(store.appCanConnectToInternet)
        XCTAssertFalse(store.medioReCappedEnabled)
    }

    func testVersionedSettingsRepositoryRoundTripsCompleteSnapshot() async throws {
        let suiteName = "MedioTests.settingsSnapshot.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var snapshot = SettingsSnapshot.defaults
        snapshot.accentColorRgba = 0x11223344
        snapshot.nowPlayingBackgroundModeRaw = 2
        snapshot.nowPlayingCustomBackgroundColorRgba = 0x55667788
        snapshot.nowPlayingAlbumColorIndex = 3
        snapshot.nowPlayingShowsTotalDuration = true
        snapshot.priorityFoldersCount = 4
        snapshot.homeSortByRaw = HomeSortBy.size.rawValue
        snapshot.homeSortAscending = false
        snapshot.lyricsEnabled = false
        snapshot.appCanConnectToInternet = true
        snapshot.medioReCappedEnabled = false
        snapshot.showUnknownArtists = false
        snapshot.showUnknownAlbums = false
        snapshot.priorityFolderPaths = ["medio://documents/Music", nil]
        snapshot.prioritySlotArtworkPaths = ["0": "medio://documents/Covers/music.jpg"]
        snapshot.prioritySlotImageOnlyKeys = ["0"]
        snapshot.favoritesHomeFolderEnabled = false
        snapshot.primaryPriorityFolderPath = "medio://documents/Primary"
        snapshot.favoritesSortByRaw = FavoritesSortBy.name.rawValue
        snapshot.favoritesSortAscending = true

        let repository = UserDefaultsPreferencesRepository(storage: SettingsDefaultsStorage(defaults))
        try await repository.saveSettings(snapshot)

        let reloadedSnapshot = try await repository.loadSettings()
        XCTAssertEqual(reloadedSnapshot, snapshot)
        XCTAssertNil(defaults.object(forKey: SettingsPersistence.legacyKey))
    }

    func testCorruptSettingsRecoverToDefaults() async throws {
        let suiteName = "MedioTests.settingsCorrupt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data("corrupt".utf8), forKey: SettingsPersistence.key)

        let repository = UserDefaultsPreferencesRepository(storage: SettingsDefaultsStorage(defaults))
        let recoveredSnapshot = try await repository.loadSettings()
        XCTAssertEqual(recoveredSnapshot, .defaults)
        XCTAssertNil(defaults.object(forKey: SettingsPersistence.key))
    }

    func testPriorityPresentationSwitchesPersistIndependently() {
        let suite = "MedioTests.priorityPresentation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertFalse(store.showsPriorityBackground(0))
        XCTAssertTrue(store.showsPriorityFolder(0))
        store.priorityBackgroundEnabled["0"] = true
        store.priorityFolderEnabled["0"] = false
        let restored = SettingsStore(defaults: defaults)
        XCTAssertTrue(restored.showsPriorityBackground(0))
        XCTAssertFalse(restored.showsPriorityFolder(0))
        restored.resetPrioritySlot(at: 0)
        XCTAssertFalse(restored.showsPriorityBackground(0))
        XCTAssertTrue(restored.showsPriorityFolder(0))
    }

    func testPriorityFolderSlotsPersistAndRemove() async {
        let suiteName = "MedioTests.prioritySlots.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = SettingsStore(defaults: defaults)
        store.assignPriorityFolder("/docs/Music", to: 0)
        store.assignPriorityFolder("/docs/Podcasts", to: 1)
        await store.flushPersistence()

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.priorityFolderPath(at: 0), "/docs/Music")
        XCTAssertEqual(reloaded.priorityFolderPath(at: 1), "/docs/Podcasts")

        reloaded.removePriorityFolder(at: 0)
        XCTAssertEqual(reloaded.priorityFoldersCount, 3)
        XCTAssertEqual(reloaded.priorityFolderPath(at: 0), "/docs/Podcasts")
    }

    func testPriorityImageOnlyAndPrimaryFolderSettingsPersist() async {
        let suiteName = "MedioTests.priorityImageOnly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let store = SettingsStore(defaults: defaults)
        store.favoritesHomeFolderEnabled = false
        store.priorityFoldersCount = 2
        store.assignPriorityFolder("/docs/Primary", to: -1)
        store.setPrioritySlotArtworkPath("/art/primary.jpg", at: -1)
        XCTAssertTrue(store.priorityBackgroundIsDimmed(at: -1))
        store.setPriorityBackgroundDimmed(false, at: -1)
        store.setPrioritySlotImageOnly(true, at: -1)
        XCTAssertFalse(store.showsPriorityFolder(-1))
        XCTAssertTrue(store.showsPriorityBackground(-1))
        await store.flushPersistence()

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.favoritesHomeFolderEnabled)
        XCTAssertEqual(reloaded.priorityFolderPath(at: -1), "/docs/Primary")
        XCTAssertEqual(reloaded.prioritySlotArtworkPath(at: -1), "/art/primary.jpg")
        XCTAssertTrue(reloaded.isPrioritySlotImageOnly(-1))
        XCTAssertFalse(reloaded.priorityBackgroundIsDimmed(at: -1))
        reloaded.setPrioritySlotImageOnly(false, at: -1)
        XCTAssertEqual(reloaded.priorityFolderPath(at: -1), "/docs/Primary")
        XCTAssertFalse(reloaded.isPrioritySlotImageOnly(-1))
        XCTAssertTrue(reloaded.showsPriorityFolder(-1))
        reloaded.priorityFolderEnabled["-1"] = false
        XCTAssertTrue(reloaded.isPrioritySlotImageOnly(-1), "The Folder toggle and context menu must agree")
    }

    func testMedioReCappedExporterWritesTextReports() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("MedioTests.medio-recapped.\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let songPath = documents
            .appendingPathComponent("Music", isDirectory: true)
            .appendingPathComponent("Midnight Run.mp3", isDirectory: false)
            .path
        let song = FileInfo(
            id: songPath,
            isDirectory: false,
            displayName: "Midnight Run",
            author: "Example Artist",
            album: "Night Drive",
            durationMs: 180_000,
            genre: "Synthpop",
            year: "2026"
        )
        let store = LibraryStore()
        store.librarySongs = [song]
        store.albums = [ShadowAlbum(name: "Night Drive", songs: [song])]
        store.artists = [ShadowArtist(name: "Example Artist", songs: [song])]
        store.favorites = [song.id]

        let session = ListeningSession(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            mediaID: song.id,
            title: song.displayName,
            artist: song.author,
            album: song.album,
            genre: song.genre,
            year: song.year,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_120),
            listenedMs: 120_000,
            durationMs: song.durationMs,
            completed: false
        )
        let exporter = MedioReCappedReportExporter(
            historyRepository: StubListeningHistoryRepository(sessions: [session]),
            outputRoot: tempRoot
        )

        let directory = try await exporter.export(
            libraryStore: store,
            generatedAt: Date(timeIntervalSince1970: 1_200)
        )
        let filenames = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))

        XCTAssertEqual(filenames, [
            "library-snapshot.txt",
            "raw-listening-log.txt",
            "summary.txt",
            "top-albums.txt",
            "top-artists.txt",
            "top-genres.txt",
            "top-songs.txt",
            "Medio ReCapped.png",
        ])

        let summary = try String(contentsOf: directory.appendingPathComponent("summary.txt"))
        XCTAssertTrue(summary.contains("Medio ReCapped"))
        XCTAssertTrue(summary.contains("Total listening time: 2m 0s"))
        XCTAssertTrue(summary.contains("Top song: Midnight Run - Example Artist"))

        let rawLog = try String(contentsOf: directory.appendingPathComponent("raw-listening-log.txt"))
        XCTAssertTrue(rawLog.contains("Genre: Synthpop"))
        XCTAssertTrue(rawLog.contains("Path: Music/Midnight Run.mp3"))
    }

    func testSQLiteListeningHistoryNormalizesTracksAndStoresEveryPlay() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MedioTests.sqlite-history.\(UUID().uuidString)", isDirectory: true)
        let databaseURL = tempRoot.appendingPathComponent("recapped.sqlite3")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let repository = SQLiteListeningHistoryRepository(
            databaseURL: databaseURL,
            legacyFileURL: tempRoot.appendingPathComponent("legacy.json")
        )
        let first = ListeningSession(
            id: UUID(),
            mediaID: "/music/repeat.mp3",
            title: "Repeat",
            artist: "One Artist",
            album: nil,
            genre: nil,
            year: nil,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_010),
            listenedMs: 10_000,
            durationMs: 180_000,
            completed: false
        )
        let skipped = ListeningSession(
            id: UUID(),
            mediaID: first.mediaID,
            title: first.title,
            artist: first.artist,
            album: nil,
            genre: nil,
            year: nil,
            startedAt: Date(timeIntervalSince1970: 2_000),
            endedAt: Date(timeIntervalSince1970: 2_000),
            listenedMs: 0,
            durationMs: first.durationMs,
            completed: false
        )

        try await repository.appendSession(first)
        try await repository.appendSession(skipped)

        let sessions = try await repository.loadSessions()
        XCTAssertEqual(sessions.map(\.listenedMs), [10_000, 0])
        XCTAssertEqual(try sqliteCount("tracks", at: databaseURL), 1)
        XCTAssertEqual(try sqliteCount("play_history", at: databaseURL), 2)
        XCTAssertEqual(try sqliteUserTables(at: databaseURL), ["play_history", "tracks"])
    }

    func testSQLiteListeningHistoryMigratesLegacyJSON() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MedioTests.sqlite-migration.\(UUID().uuidString)", isDirectory: true)
        let databaseURL = tempRoot.appendingPathComponent("recapped.sqlite3")
        let legacyURL = tempRoot.appendingPathComponent("medio-listening-history.v1.json")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let session = ListeningSession(
            id: UUID(),
            mediaID: "/music/legacy.mp3",
            title: "Legacy",
            artist: "Archive",
            album: "Old Album",
            genre: "Rock",
            year: "2025",
            startedAt: Date(timeIntervalSince1970: 3_000),
            endedAt: Date(timeIntervalSince1970: 3_090),
            listenedMs: 90_000,
            durationMs: 100_000,
            completed: true
        )
        try JSONEncoder().encode([session]).write(to: legacyURL)

        let repository = SQLiteListeningHistoryRepository(
            databaseURL: databaseURL,
            legacyFileURL: legacyURL
        )
        let migrated = try await repository.loadSessions()

        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated.first?.mediaID, session.mediaID)
        XCTAssertEqual(migrated.first?.listenedMs, session.listenedMs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testCreateFolderValidationRejectsEmptyName() async {
        let vm = CreateFolderViewModel(parentPath: "/tmp")
        vm.name = "   "
        await vm.create()
        XCTAssertEqual(vm.errorMessage, "Folder name cannot be empty.")
    }

    func testCreateFolderValidationRejectsPathComponents() async {
        let vm = CreateFolderViewModel(parentPath: "/tmp")
        for invalidName in ["..", ".", "../Outside", "Music/Live", "/Absolute"] {
            vm.name = invalidName
            await vm.create()
            XCTAssertNotNil(vm.errorMessage, "Expected \(invalidName) to be rejected")
        }
    }
}

private func sqliteCount(_ table: String, at databaseURL: URL) throws -> Int {
    var database: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "MedioTests.SQLite", code: 1)
    }
    defer { sqlite3_close(database) }

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT COUNT(*) FROM \(table);", -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw NSError(domain: "MedioTests.SQLite", code: 2)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw NSError(domain: "MedioTests.SQLite", code: 3)
    }
    return Int(sqlite3_column_int64(statement, 0))
}

private func sqliteUserTables(at databaseURL: URL) throws -> [String] {
    var database: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "MedioTests.SQLite", code: 4)
    }
    defer { sqlite3_close(database) }

    var statement: OpaquePointer?
    let sql = "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name;"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw NSError(domain: "MedioTests.SQLite", code: 5)
    }
    defer { sqlite3_finalize(statement) }

    var names: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        if let value = sqlite3_column_text(statement, 0) {
            names.append(String(cString: value))
        }
    }
    return names
}

final class FileMoveServiceTests: XCTestCase {
    func testPathPolicyRejectsTraversalAndSymlinkEscape() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.pathPolicy.\(UUID().uuidString)", isDirectory: true)
        let outside = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.pathPolicy.outside.\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fileManager.removeItem(at: root)
            try? fileManager.removeItem(at: outside)
        }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: true)
        let symlink = root.appendingPathComponent("Outside Link")
        try fileManager.createSymbolicLink(at: symlink, withDestinationURL: outside)

        let policy = AppFilePathPolicy(rootURL: root, fileManager: fileManager)
        XCTAssertThrowsError(try policy.destination(in: root, named: "../Outside", isDirectory: true))
        XCTAssertThrowsError(try policy.destination(in: root, named: "Music/Live", isDirectory: true))
        XCTAssertThrowsError(try policy.validatedDirectory(outside))
        XCTAssertThrowsError(try policy.validatedDirectory(symlink))
    }

    func testStableIdentitySurvivesDocumentsRootChange() throws {
        let firstRoot = URL(fileURLWithPath: "/old/container/Documents", isDirectory: true)
        let secondRoot = URL(fileURLWithPath: "/new/container/Documents", isDirectory: true)
        let identity = AppFilePathPolicy(rootURL: firstRoot).stableIdentity(
            for: firstRoot.appendingPathComponent("Albums/Song.mp3")
        )

        XCTAssertEqual(identity, "medio://documents/Albums/Song.mp3")
        XCTAssertEqual(
            AppFilePathPolicy(rootURL: secondRoot).url(forStableIdentity: identity)?.path,
            "/new/container/Documents/Albums/Song.mp3"
        )
    }

    func testFailedReplacementPreservesExistingDestination() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.atomicReplace.\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("Song.mp3")
        let missingSource = root.appendingPathComponent("Missing.mp3")
        try Data("existing".utf8).write(to: destination)

        do {
            try await AppFileMutationCoordinator.shared.copyReplacingItem(at: missingSource, to: destination)
            XCTFail("Expected replacement to fail")
        } catch {
            XCTAssertEqual(try String(contentsOf: destination), "existing")
        }
    }

    func testNativeDropLocationPrefersFolderUnderPointerAndFallsBackToCurrentFolder() {
        let frames = [
            "/Documents/Albums": CGRect(x: 20, y: 100, width: 300, height: 60),
            "/Documents/Albums/Live": CGRect(x: 40, y: 110, width: 120, height: 40)
        ]

        XCTAssertEqual(
            nativeDropDestination(
                at: CGPoint(x: 80, y: 130),
                folderFrames: frames,
                defaultPath: "/Documents"
            ),
            "/Documents/Albums/Live"
        )
        XCTAssertEqual(
            nativeDropDestination(
                at: CGPoint(x: 10, y: 10),
                folderFrames: frames,
                defaultPath: "/Documents"
            ),
            "/Documents"
        )
    }

    func testDropFallbackCanKeepCurrentFolderOrTargetHome() {
        XCTAssertEqual(
            nativeDropDefaultDestination(
                isInternalMove: true,
                defaultPath: "/Documents/Albums",
                internalMovePath: "/Documents/Albums"
            ),
            "/Documents/Albums"
        )
        XCTAssertEqual(
            nativeDropDefaultDestination(
                isInternalMove: false,
                defaultPath: "/Documents/Albums",
                internalMovePath: "/Documents"
            ),
            "/Documents/Albums"
        )
        XCTAssertEqual(
            nativeDropDefaultDestination(
                isInternalMove: true,
                defaultPath: "/Documents",
                internalMovePath: "/Documents"
            ),
            "/Documents"
        )
    }

    func testRootDropPayloadAcceptsAppleFilesFileURLs() {
        XCTAssertTrue(medioRootDropPayloadTypeIdentifiers.contains(UTType.fileURL.identifier))
        XCTAssertTrue(medioRootDropPayloadTypeIdentifiers.contains(medioInternalMovePayloadTypeIdentifier))
        XCTAssertTrue(medioInternalMovePayloadType.conforms(to: .json))
    }

    func testNativeProviderDropPipelineMovesFileIntoFolder() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("MedioDropPipeline.\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = root.appendingPathComponent("Source", isDirectory: true)
        let destinationFolder = root.appendingPathComponent("Destination", isDirectory: true)
        try fileManager.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let sourceFile = sourceFolder.appendingPathComponent("Dragged.txt")
        try Data("drop-content".utf8).write(to: sourceFile)
        let item = FileInfo(
            id: sourceFile.path,
            isDirectory: false,
            displayName: sourceFile.lastPathComponent,
            author: nil,
            album: nil
        )
        let provider = makeMoveItemProvider(items: [item])
        let moved = expectation(description: "Native provider moved into folder")
        let moveService = FileMoveService(fileManager: fileManager, rootURL: root)
        let destinationPath = destinationFolder.path

        XCTAssertTrue(loadMovePaths(from: [provider]) { paths in
            Task {
                do {
                    _ = try await moveService.move(
                        paths: paths,
                        toFolder: destinationPath
                    )
                } catch {
                    XCTFail("Drop pipeline failed: \(error)")
                }
                moved.fulfill()
            }
        })

        await fulfillment(of: [moved], timeout: 2)
        XCTAssertFalse(fileManager.fileExists(atPath: sourceFile.path))
        XCTAssertTrue(fileManager.fileExists(
            atPath: destinationFolder.appendingPathComponent("Dragged.txt").path
        ))
    }

    func testNativeDragProviderPreservesMetadataAndVendsFileContent() throws {
        let fileManager = FileManager.default
        let sourceFile = fileManager.temporaryDirectory
            .appendingPathComponent("MedioDrag.\(UUID().uuidString).mp3")
        try Data("drag-content".utf8).write(to: sourceFile)
        defer { try? fileManager.removeItem(at: sourceFile) }

        let item = FileInfo(
            id: sourceFile.path,
            isDirectory: false,
            displayName: "Test Song",
            author: "Test Artist",
            album: "Test Album",
            durationMs: 42_000,
            genre: "Test Genre"
        )
        let provider = makeMoveItemProvider(items: [item])

        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(medioInternalMovePayloadTypeIdentifier))
        let audioType = try XCTUnwrap(UTType(filenameExtension: "mp3"))
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(audioType.identifier))

        let metadataLoaded = expectation(description: "Internal drag metadata loaded")
        provider.loadDataRepresentation(forTypeIdentifier: medioInternalMovePayloadTypeIdentifier) { data, error in
            XCTAssertNil(error)
            do {
                let payload = try JSONDecoder().decode(MedioDragPayload.self, from: XCTUnwrap(data))
                XCTAssertEqual(payload, MedioDragPayload(items: [item]))
            } catch {
                XCTFail("Could not decode drag payload: \(error)")
            }
            metadataLoaded.fulfill()
        }

        let fileLoaded = expectation(description: "External file representation loaded")
        provider.loadFileRepresentation(forTypeIdentifier: audioType.identifier) { url, error in
            XCTAssertNil(error)
            do {
                let url = try XCTUnwrap(url)
                XCTAssertEqual(try String(contentsOf: url), "drag-content")
            } catch {
                XCTFail("Could not load dragged file: \(error)")
            }
            fileLoaded.fulfill()
        }

        wait(for: [metadataLoaded, fileLoaded], timeout: 2)
    }

    func testNativeDragProviderVendsFolders() throws {
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory
            .appendingPathComponent("MedioDragFolder.\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }

        let item = FileInfo(
            id: folder.path,
            isDirectory: true,
            displayName: "Dragged Folder",
            author: nil,
            album: nil
        )
        let provider = makeMoveItemProvider(items: [item])

        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(UTType.folder.identifier))
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(medioInternalMovePayloadTypeIdentifier))
    }

    func testMovingSongCreatesReferenceWithoutMovingAudio() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.fileMove.\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = root.appendingPathComponent("Source", isDirectory: true)
        let destinationFolder = root.appendingPathComponent("Destination", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        try fileManager.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        let sourceFile = sourceFolder.appendingPathComponent("Song.mp3", isDirectory: false)
        try Data("song".utf8).write(to: sourceFile)

        let moved = try await FileMoveService(fileManager: fileManager, rootURL: root).move(paths: [sourceFile.path], toFolder: destinationFolder.path)

        XCTAssertEqual(moved.map(\.lastPathComponent), ["Song.mp3"])
        XCTAssertTrue(fileManager.fileExists(atPath: sourceFile.path))
        XCTAssertFalse(fileManager.fileExists(atPath: destinationFolder.appendingPathComponent("Song.mp3").path))
        let references = await MainActor.run { CollectionStore.shared.references(in: destinationFolder.path) }
        XCTAssertEqual(references, [sourceFile.path])
        await MainActor.run { CollectionStore.shared.removeReferences([sourceFile.path], from: destinationFolder.path) }
    }

    func testMoveBatchReportsPartialFailurePerFile() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.moveBatch.\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        let validSource = root.appendingPathComponent("valid.txt")
        let missingSource = root.appendingPathComponent("missing.txt")
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("valid".utf8).write(to: validSource)
        defer { try? fileManager.removeItem(at: root) }

        let result = try await FileMoveService(fileManager: fileManager, rootURL: root).moveBatch(
            paths: [validSource.path, missingSource.path],
            toFolder: destination.path
        )

        XCTAssertEqual(result.completed.count, 1)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(result.failures.first?.source, missingSource)
    }

    func testImportFilesCopiesDroppedFileWithUniqueName() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.fileImport.\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = root.appendingPathComponent("External", isDirectory: true)
        let destinationFolder = root.appendingPathComponent("Destination", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        try fileManager.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        let sourceFile = sourceFolder.appendingPathComponent("Song.mp3", isDirectory: false)
        let existingDestinationFile = destinationFolder.appendingPathComponent("Song.mp3", isDirectory: false)
        try Data("incoming".utf8).write(to: sourceFile)
        try Data("existing".utf8).write(to: existingDestinationFile)

        let imported = try await FileMoveService(fileManager: fileManager, rootURL: root).importFiles(at: [sourceFile], toFolder: destinationFolder.path)

        XCTAssertEqual(imported.map(\.lastPathComponent), ["Song 2.mp3"])
        XCTAssertTrue(fileManager.fileExists(atPath: sourceFile.path))
        XCTAssertTrue(fileManager.fileExists(atPath: existingDestinationFile.path))
        XCTAssertEqual(
            try String(contentsOf: destinationFolder.appendingPathComponent("Song 2.mp3")),
            "incoming"
        )
    }

    func testMoveRejectsDestinationOutsideConfiguredRoot() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.moveRoot.\(UUID().uuidString)", isDirectory: true)
        let outside = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.moveOutside.\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fileManager.removeItem(at: root)
            try? fileManager.removeItem(at: outside)
        }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Song.mp3")
        try Data("song".utf8).write(to: source)

        let service = FileMoveService(fileManager: fileManager, rootURL: root)
        XCTAssertFalse(service.canMove(source.path, toFolder: outside.path))
        do {
            _ = try await service.move(paths: [source.path], toFolder: outside.path)
            XCTFail("Expected an outside destination to be rejected")
        } catch {
            XCTAssertEqual(error as? AppFilePolicyError, .outsideDocuments)
        }
        XCTAssertTrue(fileManager.fileExists(atPath: source.path))
    }

    func testImportDocumentsUseCaseCopiesPickedMediaIntoDocuments() async throws {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            XCTFail("Missing documents directory.")
            return
        }
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.documentImport.\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceFile = root.appendingPathComponent("Picked \(UUID().uuidString).mp3", isDirectory: false)
        try Data("picked".utf8).write(to: sourceFile)

        let imported = try await ImportDocumentsUseCase(fileManager: fileManager).execute(urls: [sourceFile])
        defer {
            for url in imported {
                try? fileManager.removeItem(at: url)
            }
        }

        XCTAssertEqual(imported.count, 1)
        XCTAssertTrue(imported[0].standardizedFileURL.path.hasPrefix(documentsURL.standardizedFileURL.path + "/"))
        XCTAssertEqual(imported[0].lastPathComponent, sourceFile.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: imported[0]), "picked")
    }

    func testImportDocumentsUseCaseCopiesIntoRequestedFolder() async throws {
        let fileManager = FileManager.default
        let sourceRoot = fileManager.temporaryDirectory
            .appendingPathComponent("MedioImportSource.\(UUID().uuidString)", isDirectory: true)
        let source = sourceRoot.appendingPathComponent("Nested Import.txt")
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let destination = documents.appendingPathComponent("Import Destination \(UUID().uuidString)", isDirectory: true)
        defer {
            try? fileManager.removeItem(at: sourceRoot)
            try? fileManager.removeItem(at: destination)
        }
        try fileManager.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        try Data("content".utf8).write(to: source)

        let imported = try await ImportDocumentsUseCase(fileManager: fileManager).execute(
            urls: [source],
            destinationDirectory: destination
        )

        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(imported.first?.deletingLastPathComponent().standardizedFileURL, destination.standardizedFileURL)
        XCTAssertTrue(fileManager.fileExists(atPath: imported[0].path))
    }

    func testImportDocumentsUseCaseImportsSameGenericFileAgainWithUniqueName() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("MedioTests.documentImport.\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceFile = root.appendingPathComponent("Note \(UUID().uuidString).txt", isDirectory: false)
        try Data("note".utf8).write(to: sourceFile)

        let useCase = ImportDocumentsUseCase(fileManager: fileManager)
        let firstImport = try await useCase.execute(urls: [sourceFile])
        let secondImport = try await useCase.execute(urls: [sourceFile])
        defer {
            for url in firstImport + secondImport {
                try? fileManager.removeItem(at: url)
            }
        }

        XCTAssertEqual(firstImport.count, 1)
        XCTAssertEqual(secondImport.count, 1)
        XCTAssertNotEqual(firstImport[0].path, secondImport[0].path)
        XCTAssertTrue(secondImport[0].lastPathComponent.hasPrefix(sourceFile.deletingPathExtension().lastPathComponent))
        XCTAssertEqual(try String(contentsOf: secondImport[0]), "note")
    }
}

final class LyricsAssociationPersistenceTests: XCTestCase {
    func testLyricsAssociationPersistsAcrossRepositoryReinit() async throws {
        let suiteName = "MedioTests.lyricsAssociations.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let storageURL = tempDir.appendingPathComponent("lyrics-associations.json", isDirectory: false)

        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let mediaPath = "/tmp/Library/My Song.mp3"
        let lyricsPath = "/tmp/Lyrics/My Song.lrc"

        let firstRepository = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: storageURL)
        try await firstRepository.setAssociatedLyricsFile(lyricsPath, forMediaPath: mediaPath)

        let reloadedRepository = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: storageURL)
        XCTAssertEqual(
            reloadedRepository.getAssociatedLyricsFile(forMediaPath: mediaPath),
            URL(fileURLWithPath: lyricsPath).standardizedFileURL.path
        )
    }

    func testLyricsAssociationUsesCanonicalMediaPathLookup() async throws {
        let suiteName = "MedioTests.lyricsAssociations.canonical.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let storageURL = tempDir.appendingPathComponent("lyrics-associations.json", isDirectory: false)

        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let canonicalMediaPath = "/tmp/Media/Song.mp3"
        let variantMediaPath = "/tmp/Media/../Media/Song.mp3"
        let lyricsPath = "/tmp/Lyrics/./Song.lrc"

        let repository = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: storageURL)
        try await repository.setAssociatedLyricsFile(lyricsPath, forMediaPath: variantMediaPath)

        XCTAssertEqual(
            repository.getAssociatedLyricsFile(forMediaPath: canonicalMediaPath),
            URL(fileURLWithPath: lyricsPath).standardizedFileURL.path
        )
    }
}

@MainActor
final class ArtistProfileRepositoryTests: XCTestCase {
    func testArtistPageLoadsSavedPortraitWhileOffline() async throws {
        let suite = "MedioTests.offlinePortrait.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let repository = UserDefaultsArtistProfileRepository(defaults: defaults, cacheDirectory: directory)
        repository.setImage(makeTestImage(), for: "Example Artist")
        let settings = SettingsStore(defaults: defaults)
        settings.appCanConnectToInternet = false
        let vm = ArtistViewModel(name: "Example Artist", libraryStore: LibraryStore(), playbackService: InMemoryPlaybackService(store: PlaybackStore()), settingsStore: settings, listeningHistoryRepository: StubListeningHistoryRepository(sessions: []), artistProfileRepository: repository)
        let deadline = Date().addingTimeInterval(2)
        while vm.artistImage == nil && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNotNil(vm.artistImage)
    }

    func testRepositoryLooksUpArtistImagesWithNormalizedNames() {
        let suiteName = "MedioTests.artistProfiles.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MedioTests.artistProfiles.\(UUID().uuidString)", isDirectory: true)
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheDirectory)
        }

        let repository = UserDefaultsArtistProfileRepository(defaults: defaults, cacheDirectory: cacheDirectory)
        repository.setImage(makeTestImage(), for: "  Björk  ")

        XCTAssertNotNil(repository.getImage(for: "bjork"))
        XCTAssertNotNil(repository.getImage(for: "BJÖRK"))
        XCTAssertEqual(repository.cachedImageCount(), 1)
    }

    func testRepositoryMigratesLegacyImageDictionaryToDisk() throws {
        let suiteName = "MedioTests.artistProfilesMigration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MedioTests.artistProfilesMigration.\(UUID().uuidString)", isDirectory: true)
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheDirectory)
        }
        let imageData = try XCTUnwrap(makeTestImage().pngData())
        defaults.set(try JSONEncoder().encode(["Legacy Artist": imageData]), forKey: "medio_artist_profiles")

        let repository = UserDefaultsArtistProfileRepository(defaults: defaults, cacheDirectory: cacheDirectory)

        XCTAssertNotNil(repository.getImage(for: "legacy artist"))
        XCTAssertEqual(repository.cachedImageCount(), 1)
        XCTAssertNil(defaults.object(forKey: "medio_artist_profiles"))
    }

    func testArtistIdentityPolicyRequiresMatchingArtistName() {
        XCTAssertTrue(ArtistIdentityPolicy.namesMatch("The Cure", candidateName: "Cure"))
        XCTAssertTrue(ArtistIdentityPolicy.namesMatch("Björk", candidateName: "Bjork"))
        XCTAssertFalse(ArtistIdentityPolicy.namesMatch("Queen", candidateName: "Queen Latifah"))
        XCTAssertFalse(ArtistIdentityPolicy.namesMatch("Tyler", candidateName: "Tyler, The Creator"))
    }

    func testArtistIdentityPolicyRequiresMusicArtistDescription() {
        XCTAssertTrue(ArtistIdentityPolicy.textLooksLikeMusicArtist("British rock band"))
        XCTAssertTrue(ArtistIdentityPolicy.textLooksLikeMusicArtist("American singer-songwriter and record producer"))
        XCTAssertFalse(ArtistIdentityPolicy.textLooksLikeMusicArtist("American actor and film director"))
        XCTAssertFalse(ArtistIdentityPolicy.textLooksLikeMusicArtist("American film producer"))
        XCTAssertFalse(ArtistIdentityPolicy.textLooksLikeMusicArtist("disbanded settlement in Ontario, Canada"))
        XCTAssertFalse(ArtistIdentityPolicy.textLooksLikeMusicArtist("city in Ontario, Canada"))
    }

    func testInternetAccessSettingPersistsAcrossStoreReinit() async {
        let suiteName = "MedioTests.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstStore = SettingsStore(defaults: defaults)
        firstStore.appCanConnectToInternet = true
        await firstStore.flushPersistence()

        let reloadedStore = SettingsStore(defaults: defaults)
        XCTAssertTrue(reloadedStore.appCanConnectToInternet)
    }

    func testMedioReCappedSettingPersistsAcrossStoreReinit() async {
        let suiteName = "MedioTests.settings.recapped.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstStore = SettingsStore(defaults: defaults)
        firstStore.medioReCappedEnabled = false
        await firstStore.flushPersistence()

        let reloadedStore = SettingsStore(defaults: defaults)
        XCTAssertFalse(reloadedStore.medioReCappedEnabled)
    }

    func testArtistImageLicensePolicyRejectsLicensesThatRequireAttribution() {
        XCTAssertFalse(ArtistImageLicensePolicy.allows(
            licenseText: "Creative Commons Attribution-Share Alike 4.0",
            licenseURL: "https://creativecommons.org/licenses/by-sa/4.0/",
            shortName: "CC BY-SA 4.0"
        ))
        XCTAssertFalse(ArtistImageLicensePolicy.allows(
            licenseText: "Creative Commons Attribution 2.0",
            licenseURL: "https://creativecommons.org/licenses/by/2.0/",
            shortName: "CC BY 2.0"
        ))
    }

    func testArtistImageLicensePolicyAllowsPublicDomainAndCC0() {
        XCTAssertTrue(ArtistImageLicensePolicy.allows(
            licenseText: "This work has been released into the public domain.",
            licenseURL: "https://creativecommons.org/publicdomain/mark/1.0/",
            shortName: "Public domain"
        ))
        XCTAssertTrue(ArtistImageLicensePolicy.allows(
            licenseText: "Creative Commons CC0 Waiver",
            licenseURL: "https://creativecommons.org/publicdomain/zero/1.0/",
            shortName: "CC0"
        ))
    }

    func testArtistImageLicensePolicyRejectsRestrictedLicenses() {
        XCTAssertFalse(ArtistImageLicensePolicy.allows(
            licenseText: "Creative Commons Attribution-NonCommercial 4.0",
            licenseURL: "https://creativecommons.org/licenses/by-nc/4.0/",
            shortName: "CC BY-NC 4.0"
        ))
        XCTAssertFalse(ArtistImageLicensePolicy.allows(
            licenseText: "Creative Commons Attribution-NoDerivatives 4.0",
            licenseURL: "https://creativecommons.org/licenses/by-nd/4.0/",
            shortName: "CC BY-ND 4.0"
        ))
        XCTAssertFalse(ArtistImageLicensePolicy.allows(
            licenseText: "Fair use promotional photo",
            shortName: "Fair use"
        ))
    }
}

final class LyricsFilenameExactMatcherTests: XCTestCase {
    func testMatchesTitleAndArtistWithStrictContent() {
        XCTAssertTrue(
            LyricsFilenameExactMatcher.matchesExactly(
                lyricsFilenameBase: "My Song - Drak",
                songTitle: "My Song",
                songArtist: "Drak"
            )
        )
    }

    func testRejectsNearMissAuthorMismatch() {
        XCTAssertFalse(
            LyricsFilenameExactMatcher.matchesExactly(
                lyricsFilenameBase: "My Song - Drake",
                songTitle: "My Song",
                songArtist: "Drak"
            )
        )

        XCTAssertFalse(
            LyricsFilenameExactMatcher.matchesExactly(
                lyricsFilenameBase: "My Song - Drak",
                songTitle: "My Song",
                songArtist: "Drake"
            )
        )
    }

    func testMatchesArtistTitleOrderToo() {
        XCTAssertTrue(
            LyricsFilenameExactMatcher.matchesExactly(
                lyricsFilenameBase: "Drak - My Song",
                songTitle: "My Song",
                songArtist: "Drak"
            )
        )
    }
}

final class PerformanceBaselineTests: XCTestCase {
    func testLibraryIndexClockAndMemoryBaseline() {
        let songs = (0..<3_000).map { index in
            FileInfo(
                id: "/performance/album-\(index / 12)/track-\(index).mp3",
                isDirectory: false,
                displayName: "Track \(index)",
                author: "Artist \(index % 80)",
                album: "Album \(index / 12)"
            )
        }

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let result = BuildLibraryIndexUseCase().execute(songs, useCache: false)
            XCTAssertEqual(result.songs.count, songs.count)
        }
    }

    func testIndexedSearchLatencyBaseline() {
        let songs = (0..<3_000).map { index in
            FileInfo(
                id: "/performance/search-\(index).mp3",
                isDirectory: false,
                displayName: "Midnight Track \(index)",
                author: "Artist \(index % 50)",
                album: "Collection \(index % 100)"
            )
        }
        _ = BuildLibraryIndexUseCase().execute(songs, useCache: false)

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let matches = songs.reduce(into: 0) { count, song in
                if LibrarySearchTextIndex.shared.fileMatches(id: song.id, query: "midnight") {
                    count += 1
                }
            }
            XCTAssertEqual(matches, songs.count)
        }
    }
}

final class AudioSpectrumAnalyzerTests: XCTestCase {
    private let sampleRate = 48_000.0

    private func tone(_ frequency: Double, amplitude: Double = 0.5) -> [Float] {
        (0..<AudioSpectrumAnalyzer.sampleCount).map {
            Float(amplitude * sin(2 * .pi * frequency * Double($0) / sampleRate))
        }
    }

    func testEachTonePeaksInItsOwnFrequencyBand() {
        let analyzer = AudioSpectrumAnalyzer()
        for (expectedBand, frequency) in [60.0, 160, 400, 1_000, 2_500, 6_300, 15_000].enumerated() {
            let levels = analyzer.levels(channels: [tone(frequency)], sampleRate: sampleRate)
            XCTAssertEqual(levels.count, 7)
            XCTAssertEqual(levels.indices.max(by: { levels[$0] < levels[$1] }), expectedBand, "\(frequency) Hz")
            XCTAssertGreaterThan(levels[expectedBand], 0.8)
        }
    }

    func testSimultaneousBassAndTrebleRemainSeparate() {
        let bass = tone(60)
        let treble = tone(15_000)
        let mixed = zip(bass, treble).map { $0 + $1 }
        let levels = AudioSpectrumAnalyzer().levels(channels: [mixed], sampleRate: sampleRate)
        XCTAssertGreaterThan(levels[0], 0.8)
        XCTAssertGreaterThan(levels[6], 0.8)
        XCTAssertLessThan(levels[3], 0.25)
    }

    func testSilenceAndAmplitude() {
        let analyzer = AudioSpectrumAnalyzer()
        let silence = [Float](repeating: 0, count: AudioSpectrumAnalyzer.sampleCount)
        XCTAssertEqual(analyzer.levels(channels: [silence], sampleRate: sampleRate), PlaybackAudioLevels.resting)
        let quiet = analyzer.levels(channels: [tone(1_000, amplitude: 0.01)], sampleRate: sampleRate)
        let loud = analyzer.levels(channels: [tone(1_000, amplitude: 0.5)], sampleRate: sampleRate)
        XCTAssertGreaterThan(loud[3], quiet[3] + 0.3)
    }

    func testOppositePhaseStereoDoesNotCancelSpectrum() {
        let samples = tone(1_000)
        let analyzer = AudioSpectrumAnalyzer()
        let mono = analyzer.levels(channels: [samples], sampleRate: sampleRate)
        let stereo = analyzer.levels(channels: [samples, samples.map { -$0 }], sampleRate: sampleRate)
        for index in mono.indices {
            XCTAssertEqual(mono[index], stereo[index], accuracy: 0.001)
        }
    }

    func testFileSpectrumFollowsSeekPositionAndStopsAtEnd() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeChangingTone(to: url)
        let reader = AudioSpectrumReader()
        let bass = await reader.levels(for: url.path, atMs: 200)
        let treble = await reader.levels(for: url.path, atMs: 1_200)
        let end = await reader.levels(for: url.path, atMs: 2_100)
        XCTAssertGreaterThan(bass[0], 0.8)
        XCTAssertLessThan(bass[6], 0.25)
        XCTAssertGreaterThan(treble[6], 0.8)
        XCTAssertLessThan(treble[0], 0.25)
        XCTAssertEqual(end, PlaybackAudioLevels.resting)
    }

    private func writeChangingTone(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate * 2)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) {
            let frequency = Double(index) < sampleRate ? 60.0 : 15_000.0
            samples[index] = Float(0.5 * sin(2 * .pi * frequency * Double(index) / sampleRate))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

@MainActor
final class SystemUIPresenterTests: XCTestCase {
    func testResultArrivesAfterDismissalAndNextPickerCanOpen() async throws {
        let presenter = SystemUIPresenter()
        let service = MedioPhotoPickingService(presenter: presenter)
        let first = Task { try await service.pickImage() }
        await Task.yield()
        XCTAssertNotNil(presenter.sheet)
        let data = Data([1, 2, 3])
        presenter.complete(.success(.image(data)))
        XCTAssertNil(presenter.sheet)
        presenter.didDismiss()
        let result = try await first.value
        XCTAssertEqual(result, data)

        let second = Task { try await service.pickImage() }
        await Task.yield()
        XCTAssertNotNil(presenter.sheet)
        presenter.dismiss()
        presenter.didDismiss()
        presenter.didDismiss() // SwiftUI must not resume a continuation twice.
        do {
            _ = try await second.value
            XCTFail("Dismissing the picker should cancel the request")
        } catch {
            XCTAssertTrue(error is SystemUIError)
        }
    }

    func testPhotoLoadingSurvivesDismissalUntilProviderCompletes() async throws {
        let presenter = SystemUIPresenter()
        let service = MedioPhotoPickingService(presenter: presenter)
        let request = Task { try await service.pickImage() }
        await Task.yield()
        presenter.beginLoadingSelection()
        presenter.didDismiss()
        // Let the queued cancellation fallback run while a photo is still loading.
        try await Task.sleep(nanoseconds: 50_000_000)
        presenter.complete(.success(.image(Data([4, 5, 6]))))
        let result = try await request.value
        XCTAssertEqual(result, Data([4, 5, 6]))
    }

    func testDocumentSelectionDeliveredJustAfterDismissalIsNotCancelled() async throws {
        let presenter = SystemUIPresenter()
        let service = MedioDocumentPickingService(presenter: presenter)
        let request = Task { try await service.pickFile(contentTypes: [.image], allowsMultipleSelection: false) }
        await Task.yield()
        let url = URL(fileURLWithPath: "/tmp/selected-cover.png")
        presenter.didDismiss()
        presenter.complete(.success(.documents([url])))
        let result = try await request.value
        XCTAssertEqual(result, [url])
        let next = Task { try await service.pickFile(contentTypes: [.image], allowsMultipleSelection: false) }
        await Task.yield()
        presenter.complete(.success(.documents([url])))
        presenter.didDismiss()
        let nextResult = try await next.value
        XCTAssertEqual(nextResult, [url], "The previous dismissal must not cancel a new request")
    }

    func testConcurrentPickerRequestIsRejectedWithoutLosingFirstRequest() async throws {
        let presenter = SystemUIPresenter()
        let service = MedioPhotoPickingService(presenter: presenter)
        let first = Task { try await service.pickImage() }
        await Task.yield()
        do {
            _ = try await service.pickImage()
            XCTFail("A second request should not overwrite the active continuation")
        } catch SystemUIError.presentationUnavailable {
            // Expected.
        }
        presenter.complete(.success(.image(Data([7]))))
        presenter.didDismiss()
        let result = try await first.value
        XCTAssertEqual(result, Data([7]))
    }
}

@MainActor
final class MediaArtworkRenderingTests: XCTestCase {
    @available(iOS 16.0, *)
    private func pixels<V: View>(of view: V, width: Int, height: Int) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.frame(width: CGFloat(width), height: CGFloat(height)))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    func testRectangularEmbeddedArtKeepsOriginalResolutionAndSharpSquareThumbnails() async throws {
        let cache = ArtworkCache.shared
        cache.setLowPowerMode(true)
        defer { cache.setLowPowerMode(false) }
        for size in [CGSize(width: 2048, height: 1024), CGSize(width: 1024, height: 2048)] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.red.setFill(); context.fill(CGRect(origin: .zero, size: size))
            }
            let png = try XCTUnwrap(image.pngData())
            var block = Data()
            func appendWord(_ number: UInt32) {
                var value = number.bigEndian
                withUnsafeBytes(of: &value) { block.append(contentsOf: $0) }
            }
            // A self-contained FLAC picture metadata fixture; no copyrighted media.
            appendWord(3); appendWord(9); block.append(Data("image/png".utf8)); appendWord(0)
            appendWord(UInt32(size.width)); appendWord(UInt32(size.height)); appendWord(24); appendWord(0)
            appendWord(UInt32(png.count)); block.append(png)
            var file = Data("fLaC".utf8)
            file.append(contentsOf: [0x86, UInt8((block.count >> 16) & 255), UInt8((block.count >> 8) & 255), UInt8(block.count & 255)])
            file.append(block)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
            try file.write(to: url)
            defer { try? FileManager.default.removeItem(at: url); cache.invalidate([url.path]) }
            let extracted = await ArtworkCache.extractArtwork(for: url.path)
            let original = try XCTUnwrap(extracted)
            XCTAssertEqual(original.size, size, "Album headers must receive the original pixels")
            var thumbnail = cache.image(for: url.path)
            let deadline = Date().addingTimeInterval(5)
            while thumbnail == nil && Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
                thumbnail = cache.image(for: url.path)
            }
            let preview = try XCTUnwrap(thumbnail)
            XCTAssertGreaterThanOrEqual(min(preview.size.width, preview.size.height), 512,
                "The cropped square needs enough pixels even when the source is rectangular")
            XCTAssertEqual(preview.size.width / preview.size.height, size.width / size.height, accuracy: 0.001)
        }
    }

    func testPortraitLandscapeAndSquareCoversKeepTheirProportions() throws {
        guard #available(iOS 16.0, *) else { throw XCTSkip("ImageRenderer requires iOS 16") }
        for size in [CGSize(width: 240, height: 120), CGSize(width: 120, height: 240), CGSize(width: 120, height: 120)] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.red.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            let bytes = try pixels(of: MediaCoverArtwork(image: image), width: 200, height: 200)
            var minX = 200, minY = 200, maxX = 0, maxY = 0
            for y in 0..<200 {
                for x in 0..<200 where bytes[(y * 200 + x) * 4 + 3] > 128 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            XCTAssertLessThan(minX, maxX)
            XCTAssertEqual(Double(maxX - minX + 1) / Double(maxY - minY + 1), Double(size.width / size.height), accuracy: 0.03)
        }
    }

    func testSmallCoversFillEveryCornerForPortraitAndLandscapeImages() throws {
        guard #available(iOS 16.0, *) else { throw XCTSkip("ImageRenderer requires iOS 16") }
        for size in [CGSize(width: 240, height: 80), CGSize(width: 80, height: 240)] {
            let image = UIGraphicsImageRenderer(size: size).image { context in
                UIColor.red.setFill(); context.fill(CGRect(origin: .zero, size: size))
            }
            let bytes = try pixels(of: MediaCoverArtwork(image: image, contentMode: .fill).clipped(), width: 100, height: 100)
            for (x, y) in [(1, 1), (98, 1), (1, 98), (98, 98)] {
                XCTAssertGreaterThan(bytes[(y * 100 + x) * 4], 240)
                XCTAssertGreaterThan(bytes[(y * 100 + x) * 4 + 3], 240)
            }
        }
    }

    func testPriorityCropMatchesAdaptiveCardAndNeverExposesEmptyEdges() {
        for compact in [false, true] {
            for width: CGFloat in [320, 390, 768, 1024] {
                let ratio = HomePriorityLayoutMetrics.cardAspectRatio(contentWidth: width, compact: compact)
                XCTAssertGreaterThan(ratio, 1)
                let viewport = CGSize(width: 300, height: 300 / ratio)
                for source in [CGSize(width: 90, height: 240), CGSize(width: 360, height: 90), CGSize(width: 100, height: 100)] {
                    for zoom: CGFloat in [1, 2, 5] {
                        let rect = CoverCropGeometry.imageRect(source: source, viewport: viewport, zoom: zoom,
                                                              offset: CGSize(width: 10_000, height: -10_000))
                        XCTAssertLessThanOrEqual(rect.minX, 0.001)
                        XCTAssertLessThanOrEqual(rect.minY, 0.001)
                        XCTAssertGreaterThanOrEqual(rect.maxX, viewport.width - 0.001)
                        XCTAssertGreaterThanOrEqual(rect.maxY, viewport.height - 0.001)
                        XCTAssertEqual(rect.width / rect.height, source.width / source.height, accuracy: 0.001)
                    }
                }
            }
        }
    }

    func testSevenSpectrumBarsAreMirroredAroundTheirCentre() throws {
        guard #available(iOS 16.0, *) else { throw XCTSkip("ImageRenderer requires iOS 16") }
        let view = NowPlayingAudioVisualizer(
            isPlaying: true, levels: [0.2, 0.4, 0.8, 1, 0.7, 0.5, 0.3],
            color: .red, size: CGSize(width: 140, height: 100)
        )
        let bytes = try pixels(of: view, width: 140, height: 100)
        func filled(_ x: Int, _ y: Int) -> Bool { bytes[(y * 140 + x) * 4 + 3] > 128 }
        var barCount = 0
        var previous = false
        for x in 0..<140 {
            let current = filled(x, 50)
            if current && !previous { barCount += 1 }
            previous = current
            for y in 0..<50 {
                XCTAssertEqual(filled(x, y), filled(x, 99 - y), "Bar must grow equally upward and downward")
            }
        }
        XCTAssertEqual(barCount, 7)
    }
}

@MainActor
final class BrowsingPreferencesRegressionTests: XCTestCase {
    func testFavoritesPreferencesPersistIndependentlyAndMigrateLegacySnapshots() async throws {
        let name = "MedioTests.favoriteFlags.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults)
        settings.favoritesHomeFolderEnabled = true
        settings.favoritesPriorityFolderEnabled = false
        await settings.flushPersistence()
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertTrue(reloaded.favoritesHomeFolderEnabled)
        XCTAssertFalse(reloaded.favoritesPriorityFolderEnabled)
        let encoded = try JSONEncoder().encode(SettingsSnapshot.fromStore(settings))
        var legacyValues = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyValues.removeValue(forKey: "favoritesPriorityFolderEnabled")
        legacyValues["favoritesHomeFolderEnabled"] = false
        let legacy = try JSONDecoder().decode(SettingsSnapshot.self, from: JSONSerialization.data(withJSONObject: legacyValues))
        XCTAssertFalse(legacy.favoritesPriorityFolderEnabled)
    }

    @available(iOS 16.0, *)
    func testNativeSortMenuTracksSelectionAndDirectionWithoutLosingViewIcon() {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "MedioTests.menu.\(UUID())")!)
        settings.selectSort(.name)
        func menu() -> UIMenu {
            BrowserOptionsMenu.sorts(HomeSortBy.menuCases, selected: settings.homeSortBy,
                ascending: settings.homeSortAscending, title: { $0.title }, select: settings.selectSort)
        }
        let selected = menu().children.compactMap { $0 as? UIAction }.filter { $0.state == .on }
        XCTAssertEqual(selected.count, 1)
        XCTAssertEqual(selected.first?.title, "Name")
        XCTAssertEqual(selected.first?.subtitle, "Ascending")
        settings.selectSort(.name)
        XCTAssertEqual(menu().children.compactMap { $0 as? UIAction }.first { $0.state == .on }?.subtitle, "Descending")
        let views = BrowserOptionsMenu.views(selected: .icons) { _ in }
        let icons = views.children.first as? UIAction
        XCTAssertEqual(icons?.state, .on)
        XCTAssertNotNil(icons?.image)
    }

    func testSingleInternetGateMigratesOldSwitchesAndKeepsUsageByProcess() {
        let name = "MedioTests.online.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["imageDownloads"], forKey: "medio.online.disabledFeatures")
        let store = OnlineAccessStore(defaults: defaults)
        XCTAssertTrue(OnlineFeature.allCases.allSatisfy { !store.allows($0) })
        store.masterEnabled = true
        XCTAssertTrue(OnlineFeature.allCases.filter { $0 != .albumInformation }.allSatisfy { store.allows($0) })
        XCTAssertFalse(store.allows(.albumInformation))
        XCTAssertNil(defaults.object(forKey: "medio.online.disabledFeatures"))
        store.record(bytes: 1234, for: .artistLookup)
        store.record(bytes: 4321, for: .imageMetadata)
        let restored = OnlineAccessStore(defaults: defaults)
        XCTAssertEqual(restored.transferredBytes[OnlineFeature.artistLookup.rawValue], 1234)
        XCTAssertEqual(restored.transferredBytes[OnlineFeature.imageMetadata.rawValue], 4321)
        XCTAssertFalse(restored.allows(.imageDownloads))
        restored.resetUsage()
        XCTAssertTrue(restored.transferredBytes.isEmpty)
        XCTAssertFalse(restored.allows(.imageDownloads))
    }
}

private final class ArtistRequestProbe: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recordedURLs: [URL] = []
    static func reset() { lock.lock(); defer { lock.unlock() }; recordedURLs = [] }
    static func urls() -> [URL] { lock.lock(); defer { lock.unlock() }; return recordedURLs }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock(); Self.recordedURLs.append(url); Self.lock.unlock()
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"artists\":[],\"search\":[],\"query\":{\"pages\":{}}}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class OnlineRequestGateTests: XCTestCase {
    func testDisabledFeaturesNeverStartNetworkRequests() async {
        let originalPermission = OnlineAccessStore.shared.masterEnabled
        let originalArtistPermission = OnlineAccessStore.shared.artistImagesEnabled
        OnlineAccessStore.shared.masterEnabled = true
        OnlineAccessStore.shared.artistImagesEnabled = true
        defer {
            OnlineAccessStore.shared.masterEnabled = originalPermission
            OnlineAccessStore.shared.artistImagesEnabled = originalArtistPermission
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtistRequestProbe.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); ArtistRequestProbe.reset() }
        ArtistRequestProbe.reset()
        let blocked = WikimediaPublicDomainArtistImageRepository(session: session, requestAllowed: { _ in false })
        _ = await blocked.fetchImage(for: "Test Artist")
        XCTAssertTrue(ArtistRequestProbe.urls().isEmpty)
        let selective = WikimediaPublicDomainArtistImageRepository(session: session, requestAllowed: { $0 == .artistLookup })
        _ = await selective.fetchImage(for: "Test Artist")
        XCTAssertFalse(ArtistRequestProbe.urls().isEmpty)
        XCTAssertTrue(ArtistRequestProbe.urls().allSatisfy { $0.host == "musicbrainz.org" })
        OnlineAccessStore.shared.masterEnabled = false
        ArtistRequestProbe.reset()
        do {
            _ = try await OnlineAccessStore.shared.data(for: URLRequest(url: URL(string: "https://musicbrainz.org/")!), feature: .artistLookup, using: session)
            XCTFail("The master switch must prevent even direct requests through the shared gate")
        } catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        XCTAssertTrue(ArtistRequestProbe.urls().isEmpty)
    }
}

final class LocalAudioSharingTests: XCTestCase {
    func testSafariByteRanges() {
        XCTAssertEqual(AudioByteRange.parse(nil, size: 100), AudioByteRange(start: 0, end: 99))
        XCTAssertEqual(AudioByteRange.parse("bytes=0-1", size: 100), AudioByteRange(start: 0, end: 1))
        XCTAssertEqual(AudioByteRange.parse("bytes=25-", size: 100), AudioByteRange(start: 25, end: 99))
        XCTAssertEqual(AudioByteRange.parse("bytes=-20", size: 100), AudioByteRange(start: 80, end: 99))
        XCTAssertEqual(AudioByteRange.parse("bytes=20-999", size: 100), AudioByteRange(start: 20, end: 99))
        for value in ["bytes=100-", "bytes=3-2", "bytes=-0", "bytes=0-1,4-5", "bytes=hello", "items=0-1", "bytes=99999999999999999999-"] {
            XCTAssertNil(AudioByteRange.parse(value, size: 100), value)
        }
        XCTAssertNil(AudioByteRange.parse(nil, size: 0))
    }

    func testRequestParserRejectsSmugglingAndOversizedBodies() {
        for header in ["GET / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2", "POST /join HTTP/1.1\r\nContent-Length: 513", "POST /join HTTP/1.1\r\nTransfer-Encoding: chunked", "POST /join HTTP/1.1\r\nContent-Length: -1", "POST /join HTTP/1.1\r\nContent-Length: nope", "bad"] {
            XCTAssertNil(LocalAudioHTTPRequest(header: Data(header.utf8)), header)
        }
        let request = LocalAudioHTTPRequest(header: Data("GET /state HTTP/1.1\r\nAuthorization: Bearer abc\r\nHost: localhost".utf8))
        XCTAssertEqual(request?.headers["authorization"], "Bearer abc")
        XCTAssertEqual(request?.contentLength, 0)
    }

    func testOnlyRegularFilesInsideDocumentsAreEligible() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let allowed = documents.appendingPathComponent("track.mp3")
        let outside = root.appendingPathComponent("secret.mp3")
        try Data([1, 2]).write(to: allowed)
        try Data([3, 4]).write(to: outside)
        let link = documents.appendingPathComponent("escape.mp3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertNotNil(SharedAudioTrack.validatedURL(path: allowed.path, documents: documents))
        XCTAssertNil(SharedAudioTrack.validatedURL(path: outside.path, documents: documents))
        XCTAssertNil(SharedAudioTrack.validatedURL(path: documents.path, documents: documents))
        XCTAssertNil(SharedAudioTrack.validatedURL(path: link.path, documents: documents))
    }

    func testLiveWindowAuthenticationRevocationAndNoFileDownload() async throws {
        let port = expectation(description: "Listener starts")
        let portBox = SharingTestPort()
        let server = LocalAudioHTTPServer(code: "123456", page: "receiver", restrictToWiFi: false) { event in
            if case .ready(let number) = event { portBox.set(number); port.fulfill() }
        }
        server.start()
        defer { server.stop() }
        await fulfillment(of: [port], timeout: 30)
        let base = try XCTUnwrap(portBox.get()).description
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func request(_ path: String, method: String = "GET", body: String? = nil, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(base)\(path)")!)
            request.httpMethod = method; request.httpBody = body.map { Data($0.utf8) }; request.timeoutInterval = 15
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await session.data(for: request)
            return (data, try XCTUnwrap(response as? HTTPURLResponse))
        }
        let root = try await request("/")
        XCTAssertEqual(root.0, Data("receiver".utf8))
        XCTAssertEqual(root.1.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let denied = try await request("/state")
        XCTAssertEqual(denied.1.statusCode, 403)
        let wrong = try await request("/join", method: "POST", body: "000000")
        XCTAssertEqual(wrong.1.statusCode, 403)
        let joined = try await request("/join", method: "POST", body: "123456")
        let token = try XCTUnwrap((JSONSerialization.jsonObject(with: joined.0) as? [String: String])?["token"])
        let auth = ["Authorization": "Bearer " + token]
        let file = try makeLiveTestWAV()
        defer { try? FileManager.default.removeItem(at: file) }
        let track = SharedAudioTrack(id: "first", url: file, mimeType: "audio/wav", size: 480044)
        server.update(track: track, state: SharedAudioState(track: "first", title: "A <title>", position: 12.5, playing: true))
        let state = try await request("/state", headers: auth)
        let movingPosition = try JSONDecoder().decode(SharedAudioState.self, from: state.0).position
        XCTAssertGreaterThanOrEqual(movingPosition, 12.5)
        XCTAssertLessThan(movingPosition, 15.5)
        let epoch = try JSONDecoder().decode(SharedAudioState.self, from: state.0).epoch
        let chunk = try await request("/live/first?at=12.5&epoch=\(epoch)", headers: auth)
        XCTAssertEqual(chunk.1.statusCode, 200)
        XCTAssertEqual(String(data: chunk.0.prefix(4), encoding: .utf8), "RIFF")
        XCTAssertEqual(chunk.0.count, 8044, "Only half a second of mono 8 kHz audio is returned")
        for path in ["/audio/first", "/live/first?at=0&epoch=\(epoch)", "/live/first?at=29&epoch=\(epoch)", "/live/first?at=nan&epoch=\(epoch)"] {
            let denied = try await request(path, headers: auth)
            XCTAssertTrue([404, 409].contains(denied.1.statusCode))
        }
        let ranged = try await request("/live/first?at=12.5&epoch=\(epoch)", headers: auth.merging(["Range": "bytes=0-"]) { a, _ in a })
        XCTAssertEqual(ranged.1.statusCode, 409)
        server.update(track: track, state: SharedAudioState(track: "first", position: 12.5, playing: false))
        let paused = try await request("/live/first?at=12.5&epoch=\(epoch)", headers: auth)
        XCTAssertEqual(paused.1.statusCode, 409)
        let traversal = try await request("/audio/..%2Fsecret?token=\(token)")
        XCTAssertEqual(traversal.1.statusCode, 404)
        server.update(track: nil, state: SharedAudioState())
        let revokedTrack = try await request("/audio/first", headers: auth)
        XCTAssertEqual(revokedTrack.1.statusCode, 404)
        server.stop()
        do { _ = try await request("/state", headers: auth); XCTFail("Stopped session must not respond") } catch { }
    }

    func testSevenLanguagesAreBundledAndHaveRealTranslations() throws {
        let expected = ["en": "Home", "cs": "Domů", "de": "Start", "fr": "Accueil", "fr-CA": "Accueil", "bg": "Начало", "sk": "Domov"]
        for (language, home) in expected {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            XCTAssertEqual(bundle.localizedString(forKey: "Home", value: nil, table: nil), home)
            for key in ["Settings", "Share Audio", "Ascending", "Descending", "App Language"] {
                let value = bundle.localizedString(forKey: key, value: "MISSING", table: nil)
                XCTAssertNotEqual(value, "MISSING", "\(language): \(key)")
                if language != "en" { XCTAssertNotEqual(value, key, "\(language): \(key)") }
            }
            XCTAssertNotEqual(bundle.localizedString(forKey: "NSLocalNetworkUsageDescription", value: "MISSING", table: "InfoPlist"), "MISSING")
        }
    }
}

private final class SharingTestPort: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    func set(_ value: UInt16) { lock.lock(); defer { lock.unlock() }; port = value }
    func get() -> UInt16? { lock.lock(); defer { lock.unlock() }; return port }
}

// Exercise the actual receiver JavaScript against the native HTTP server in WebKit.
// Autoplay policy is disabled only in this test; the production page requires Listen.
@MainActor
final class AudioSharingReceiverTests: XCTestCase {
    func testSharingAddressSupportsBothIPFamilies() {
        XCTAssertEqual(LocalAudioSharing.listenerURL(host: "192.168.1.2", port: 8080)?.absoluteString, "http://192.168.1.2:8080")
        XCTAssertEqual(LocalAudioSharing.listenerURL(host: "fd00::1234", port: 8080)?.absoluteString, "http://[fd00::1234]:8080")
    }

    func testBrowserReceivesAudioFollowsPauseAndStopsWithHost() async throws {
        let port = expectation(description: "Browser test server starts")
        let box = SharingTestPort()
        let server = LocalAudioHTTPServer(code: "654321", page: SharingReceiverPage.html, restrictToWiFi: false) { event in
            if case .ready(let value) = event { box.set(value); port.fulfill() }
        }
        server.start()
        defer { server.stop() }
        await fulfillment(of: [port], timeout: 30)
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let file = documents.appendingPathComponent("receiver-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        // Thirty seconds of silence leaves room for cold WebKit startup while
        // the host clock advances. PCM mono, 8 kHz / 16-bit; no external media.
        var wav = Data()
        func ascii(_ value: String) { wav.append(contentsOf: value.utf8) }
        func word(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) } }
        func dword(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) } }
        ascii("RIFF"); dword(480036); ascii("WAVEfmt "); dword(16); word(1); word(1)
        dword(8000); dword(16000); word(2); word(16); ascii("data"); dword(480000)
        wav.append(Data(repeating: 0, count: 480000)); try wav.write(to: file)
        let item = MediaItem(id: file.path, title: "Receiver <test>", artist: "Local", isVideo: false)
        let prepared = await SharedAudioTrack.prepare(item: item)
        let track = try XCTUnwrap(prepared)
        server.update(track: track, state: SharedAudioState(track: track.id, title: item.title, position: 0, playing: true))
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: configuration)
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow }
        window?.addSubview(web)
        defer { web.removeFromSuperview(); web.stopLoading() }
        let serverPort = try XCTUnwrap(box.get(), "Loopback listener did not become ready")
        let loaded = expectation(description: "Receiver page loads")
        let delegate = SharingNavigationDelegate(loaded: loaded)
        web.navigationDelegate = delegate
        web.load(URLRequest(url: URL(string: "http://127.0.0.1:\(serverPort)/#code=654321")!))
        await fulfillment(of: [loaded], timeout: 30)
        try await waitFor(web, expression: "location.hash === ''")
        try await waitFor(web, expression: "!document.getElementById('player').hidden && latest?.track !== null")
        try await evaluate(web, script: "document.getElementById('listen').click();true")
        try await waitFor(web, expression: "following && context.state === 'running' && sources.size > 0", timeout: 30)
        try await waitFor(web, expression: "document.getElementById('title').textContent === 'Receiver <test>' && !document.querySelector('#title test')")
        let hasNoScrubber = try await evaluate(web, script: "document.querySelectorAll('audio,input[type=range]').length === 0")
        XCTAssertTrue(hasNoScrubber)
        let nextTrack = SharedAudioTrack(id: UUID().uuidString, url: track.url, mimeType: track.mimeType, size: track.size)
        server.update(track: nextTrack, state: SharedAudioState(track: nextTrack.id, title: "Next song", position: 0, playing: true))
        try await waitFor(web, expression: "document.getElementById('title').textContent === 'Next song' && sources.size > 0 && document.getElementById('listen').hidden", timeout: 30)
        let pausedAt = Date()
        server.update(track: nextTrack, state: SharedAudioState(track: nextTrack.id, title: "Next song", position: 1, playing: false))
        try await waitFor(web, expression: "latest.playing === false && sources.size === 0 && document.getElementById('listen').hidden", timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(pausedAt), 1, "Host pause should be delivered by the pending state request")
        server.update(track: nextTrack, state: SharedAudioState(track: nextTrack.id, title: "Next song", position: 1, playing: true))
        try await waitFor(web, expression: "latest.playing && sources.size > 0")
        // Seek on the host invalidates the old epoch and schedules only the new timeline.
        server.update(track: nextTrack, state: SharedAudioState(track: nextTrack.id, title: "Next song", position: 15, playing: true))
        try await waitFor(web, expression: "latest.position >= 15 && nextStart >= 15 && sources.size > 0")
        server.stop()
        try await waitFor(web, expression: "document.getElementById('player').hidden", timeout: 20)
    }

    @discardableResult
    private func evaluate(_ web: WKWebView, script: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(script) { result, error in
                if let error { continuation.resume(throwing: NSError(domain: "ReceiverEvaluation", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(script): \(error)"])) }
                else { continuation.resume(returning: result as? Bool ?? false) }
            }
        }
    }

    private func waitFor(_ web: WKWebView, expression: String, timeout: TimeInterval = 15) async throws {
        print("Receiver check: \(expression)")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await evaluate(web, script: expression) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let diagnostic = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            web.evaluateJavaScript("JSON.stringify({status:document.getElementById('status').textContent,context:context?.state,following,sources:sources.size,latest,nextStart})") { result, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: result as? String ?? "No browser state") }
            }
        }
        throw NSError(domain: "AudioSharingReceiverTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Receiver condition timed out: \(expression). \(diagnostic)"])

    }
}

@MainActor
private final class SharingNavigationDelegate: NSObject, WKNavigationDelegate {
    let loaded: XCTestExpectation
    init(loaded: XCTestExpectation) { self.loaded = loaded }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
}

@MainActor
final class SharingSecurityTests: XCTestCase {
    func testCertificateIdentityTrustAndHostValidation() throws {
        let account = "MedioTests.tls.\(UUID().uuidString)"
        defer { removeRoot(account) }
        let first = try SharingTLSIdentity.make(host: "127.0.0.1", keychainAccount: account)
        let next = try SharingTLSIdentity.make(host: "192.168.1.10", keychainAccount: account)
        XCTAssertEqual(first.rootCertificate, next.rootCertificate, "Setup is reused across sharing sessions and Wi-Fi addresses")
        let root = try XCTUnwrap(SecCertificateCreateWithData(nil, first.rootCertificate as CFData))
        XCTAssertTrue(trust(first.certificate, root: root, host: "127.0.0.1"))
        XCTAssertFalse(trust(first.certificate, root: root, host: "192.168.1.10"))
        XCTAssertTrue(trust(next.certificate, root: root, host: "192.168.1.10"))
    }

    func testHTTPSRejectsUntrustedClientsAndServesWithPinnedRoot() async throws {
        let account = "MedioTests.tls.\(UUID().uuidString)"
        defer { removeRoot(account) }
        let identity = try SharingTLSIdentity.make(host: "127.0.0.1", keychainAccount: account)
        let ready = expectation(description: "TLS listener starts")
        let box = SharingTestPort()
        let server = LocalAudioHTTPServer(code: "123456", page: "encrypted receiver", restrictToWiFi: false, tlsIdentity: identity) { event in
            if case .ready(let port) = event { box.set(port); ready.fulfill() }
        }
        server.start()
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: 30)
        let url = URL(string: "https://127.0.0.1:\(try XCTUnwrap(box.get()))/")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let untrusted = URLSession(configuration: config)
        defer { untrusted.invalidateAndCancel() }
        do {
            _ = try await untrusted.data(from: url)
            XCTFail("Untrusted TLS certificates must be rejected")
        } catch {
            let error = error as NSError
            XCTAssertEqual(error.domain, NSURLErrorDomain)
            XCTAssertTrue([NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed].contains(error.code))
        }
        // ATS can reject a private CA before a URLSession delegate runs (notably iOS 18).
        // Exercise the real TLS server with explicit root + hostname verification instead,
        // without weakening the application's ATS settings or installing a system-wide CA.
        let port = try XCTUnwrap(box.get())
        let data = try await SharingTestTLSClient().get(port: port, root: identity.rootCertificate)
        let response = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"))
        XCTAssertTrue(response.hasSuffix("\r\n\r\nencrypted receiver"))
        do {
            _ = try await SharingTestTLSClient().get(port: port, root: identity.rootCertificate, host: "192.168.1.10")
            XCTFail("A trusted issuer must not allow an incorrect server address")
        } catch {
            guard case NWError.tls = error else { return XCTFail("Expected TLS rejection, got \(error)") }
        }
        let otherAccount = account + ".other"
        defer { removeRoot(otherAccount) }
        let otherIdentity = try SharingTLSIdentity.make(host: "127.0.0.1", keychainAccount: otherAccount)
        do {
            _ = try await SharingTestTLSClient().get(port: port, root: otherIdentity.rootCertificate)
            XCTFail("A matching address must not allow a different certificate authority")
        } catch {
            guard case NWError.tls = error else { return XCTFail("Expected TLS rejection, got \(error)") }
        }
    }

    func testPublicCertificateEndpointCannotExposeAudioOrJoin() async throws {
        let ready = expectation(description: "Certificate listener starts")
        let box = SharingTestPort()
        let server = LocalAudioHTTPServer(code: "123456", page: "must not be served", restrictToWiFi: false, certificateDownload: Data([1,2,3])) { event in
            if case .ready(let port) = event { box.set(port); ready.fulfill() }
        }
        server.start()
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: 30)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for path in ["/", "/state", "/audio/test", "/join"] {
            let (_, response) = try await session.data(from: URL(string: "http://127.0.0.1:\(try XCTUnwrap(box.get()))\(path)")!)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }
        let (data, response) = try await session.data(from: URL(string: "http://127.0.0.1:\(try XCTUnwrap(box.get()))/certificate.cer")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, Data([1,2,3]))
    }

    func testJoinQRCodeRoundTripsAndKeepsCodeOutOfRequestURL() throws {
        let url = URL(string: "https://192.168.1.42:4443/#code=123456")!
        let image = try XCTUnwrap(SharingQRCode.image(for: url))
        let input = try XCTUnwrap(CIImage(image: image)).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(), options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let result = try XCTUnwrap(detector.features(in: input).first as? CIQRCodeFeature)
        XCTAssertEqual(result.messageString, url.absoluteString)
        XCTAssertNil(url.query)
        XCTAssertEqual(url.fragment, "code=123456")
    }

    private func trust(_ leaf: SecCertificate, root: SecCertificate, host: String) -> Bool {
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([leaf, root] as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess,
              let trust else { return false }
        SecTrustSetAnchorCertificates(trust, [root] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil)
    }

    private func removeRoot(_ account: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Medio Local Audio TLS", kSecAttrAccount: account] as CFDictionary)
    }
}

/// All mutable state belongs to queue; each instance performs one bounded request.
private final class SharingTestTLSClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MedioTests.pinnedTLS")
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<Data, Error>?
    private var response = Data()

    func get(port: UInt16, root: Data, host: String = "127.0.0.1") async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.continuation = continuation
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { metadata, trust, complete in
                    var certificates: [Data] = []
                    XCTAssertTrue(sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
                        certificates.append(SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data)
                    })
                    XCTAssertEqual(certificates.count, 2, "Send one leaf and its issuing root, without a duplicate leaf")
                    XCTAssertEqual(Set(certificates).count, certificates.count)
                    let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                    guard let anchor = SecCertificateCreateWithData(nil, root as CFData),
                          SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
                          SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                          SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                        complete(false)
                        return
                    }
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, self.queue)
                let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                              using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
                self.connection = connection
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: Data("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8),
                                        completion: .contentProcessed { error in
                            if let error { self.finish(.failure(error)) }
                            else { self.receive() }
                        })
                    case .failed(let error), .waiting(let error): self.finish(.failure(error))
                    default: break
                    }
                }
                connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 15) { self.finish(.failure(URLError(.timedOut))) }
            }
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            if let data { self.response.append(data) }
            if let error { self.finish(.failure(error)) }
            else if complete { self.finish(.success(self.response)) }
            else { self.receive() }
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        continuation.resume(with: result)
    }
}

@MainActor
final class SharingAudioPreparationTests: XCTestCase {
    func testCompressionReducesPCMSizePreservesSourceAndCleansUpCopy() async throws {
        let source = try makeTone()
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try Data(contentsOf: source)
        let output = try await SharingAudioPreparation.makeAudioCopy(from: source, compact: true)
        var owner: SharedTemporaryAudio? = SharedTemporaryAudio(url: output)
        let asset = AVURLAsset(url: output)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(audio.count, 1)
        XCTAssertTrue(video.isEmpty)
        XCTAssertEqual(duration.seconds, 3, accuracy: 0.1)
        XCTAssertLessThan(try Data(contentsOf: output).count, original.count / 3)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(owner?.url, output)
        owner = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testVideoSharingExtractsOnlyAudioInBothQualityModes() async throws {
        let tone = try makeTone()
        let silentVideo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let source = documents.appendingPathComponent(UUID().uuidString + ".mov")
        defer { for url in [tone, silentVideo, source] { try? FileManager.default.removeItem(at: url) } }
        let writer = try AVAssetWriter(outputURL: silentVideo, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32ARGB, nil, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for second in 0..<3 {
            let deadline = Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(second), preferredTimescale: 600)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 3, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 3, preferredTimescale: 600))
        for (url, type) in [(tone, AVMediaType.audio), (silentVideo, AVMediaType.video)] {
            let sourceAsset = AVURLAsset(url: url)
            let tracks = try await sourceAsset.loadTracks(withMediaType: type)
            let track = try XCTUnwrap(tracks.first)
            let destination = try XCTUnwrap(composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try withExtendedLifetime(sourceAsset) {
                try destination.insertTimeRange(range, of: track, at: .zero)
            }
        }
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
        export.outputURL = source
        export.outputFileType = .mov
        await export.export()
        XCTAssertEqual(export.status, .completed)
        let original = try Data(contentsOf: source)
        let importedAudio = try await PlaybackTrackImport.copy(tone, kind: .audio)
        let captionsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
        try "1\n00:00:00,000 --> 00:00:02,000\nCC\n".write(to: captionsURL, atomically: true, encoding: .utf8)
        let importedCaptions = try await PlaybackTrackImport.copy(captionsURL, kind: .captions)
        defer { for url in [importedAudio.url, importedCaptions.url, captionsURL] { try? FileManager.default.removeItem(at: url) } }
        let videoItem = try await VideoPlaybackItem.item(path: source.path,
            preferences: VideoFilePreferences(tracks: [importedAudio, importedCaptions], audioID: importedAudio.id, captionID: importedCaptions.id))
        let audioTracks = try await videoItem.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertNotNil(videoItem.videoComposition)
        let generator = AVAssetImageGenerator(asset: videoItem.asset)
        generator.videoComposition = videoItem.videoComposition
        let captionedFrame = try generator.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil)
        var bytes = [UInt8](repeating: 0, count: captionedFrame.width * captionedFrame.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: captionedFrame.width, height: captionedFrame.height, bitsPerComponent: 8, bytesPerRow: captionedFrame.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(captionedFrame, in: CGRect(x: 0, y: 0, width: captionedFrame.width, height: captionedFrame.height))
        XCTAssertTrue(stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0] > 100 && bytes[$0 + 1] > 100 && bytes[$0 + 2] > 100 }, "Captioned frames must contain visible glyphs")
        let videoService = AudioPlaybackService()
        await videoService.setQueue([MediaItem(id: source.path, title: "Movie", isVideo: true)], startAt: 0)
        await videoService.seek(toMs: 1000)
        try await videoService.applyVideoPreferences(path: source.path, preferences: VideoFilePreferences(tracks: [importedAudio], audioID: importedAudio.id))
        XCTAssertEqual(videoService.videoPlayer.currentTime().seconds, 1, accuracy: 0.1)
        XCTAssertEqual(videoService.videoPlayer.rate, 0)
        XCTAssertEqual(videoService.bufferedPlayerItemCount, 1)
        XCTAssertEqual(try Data(contentsOf: source), original, "Alternate tracks must never rewrite the video")
        for compact in [false, true] {
            let prepared = await SharedAudioTrack.prepare(item: MediaItem(id: source.path, title: "Generated test video", isVideo: true), compact: compact)
            let shared = try XCTUnwrap(prepared)
            XCTAssertNotEqual(shared.url, source)
            XCTAssertEqual(shared.mimeType, "audio/mp4")
            let asset = AVURLAsset(url: shared.url)
            let videos = try await asset.loadTracks(withMediaType: .video)
            let audios = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertTrue(videos.isEmpty)
            XCTAssertEqual(audios.count, 1)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testCancelledPreparationDoesNotChangeSource() async throws {
        let source = try makeTone()
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try Data(contentsOf: source)
        let task = Task { try await SharingAudioPreparation.makeAudioCopy(from: source, compact: true) }
        task.cancel()
        do {
            let output = try await task.value
            try? FileManager.default.removeItem(at: output)
            XCTFail("Cancelled conversion must not publish an output")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    private func makeTone() throws -> URL {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 132_300))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
            for frame in 0..<Int(buffer.frameLength) { samples[frame] = Float(0.4 * sin(2 * .pi * 440 * Double(frame) / 44_100)) }
        }
        let file = try AVAudioFile(forWriting: source, settings: format.settings)
        try file.write(from: buffer)
        return source
    }
}


@MainActor
final class LibraryMaintenanceTests: XCTestCase {
    func testLivedInRefreshOrganizesLooseLyricsAndPreservesMedia() async throws {
        let fileManager = FileManager.default
        let documents = try XCTUnwrap(fileManager.urls(for: .documentDirectory, in: .userDomainMask).first)
        let name = "Maintenance-\(UUID().uuidString)"
        let folder = documents.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let song = folder.appendingPathComponent(name + ".mp3")
        let lyrics = folder.appendingPathComponent(name + ".lrc")
        let original = Data("local media fixture".utf8)
        try original.write(to: song)
        try Data("[00:00.00]Maintenance lyrics".utf8).write(to: lyrics)
        var managedURL: URL?
        defer {
            try? fileManager.removeItem(at: folder)
            if let managedURL { try? fileManager.removeItem(at: managedURL) }
        }
        let container = AppContainer()
        let result = try await container.refreshLivedInLibrary()
        let path = try XCTUnwrap(container.lyricsFileAssociationRepository.getAssociatedLyricsFile(forMediaPath: song.path))
        managedURL = URL(fileURLWithPath: path)
        try await container.lyricsFileAssociationRepository.removeAssociatedLyricsFile(forMediaPath: song.path)
        XCTAssertGreaterThanOrEqual(result.organizedLyrics, 1)
        XCTAssertGreaterThanOrEqual(result.retriedArtwork, 1)
        XCTAssertTrue(container.libraryStore.librarySongs.contains { $0.id == song.path })
        XCTAssertFalse(fileManager.fileExists(atPath: lyrics.path))
        XCTAssertTrue(fileManager.fileExists(atPath: path))
        XCTAssertEqual(try Data(contentsOf: song), original)
        XCTAssertNotNil(container.libraryStore.lastStorageScanSummary)
    }
}

final class MusicVoiceSearchTests: XCTestCase {
    private let songs = [
        FileInfo(id: "/library/Folder B/one.mp3", isDirectory: false, displayName: "Houdini", author: "Dua Lipa", album: "Radical Optimism", genre: "Pop", year: "2024"),
        FileInfo(id: "/library/Alternative/two.mp3", isDirectory: false, displayName: "Example", author: "Another Artist", album: "Old Album", genre: "Alternative", year: "1994"),
        FileInfo(id: "/library/Other/three.mp3", isDirectory: false, displayName: "Modern Alternative", author: "Someone", album: "New Album", genre: "Alternative", year: "2024")
    ]
    func testArtistAlbumAndFolderRequests() {
        XCTAssertEqual(MusicVoiceSearch.matches("Play Dua Lipa's album Radical Optimism", songs: songs).map(\.id), [songs[0].id])
        XCTAssertEqual(MusicVoiceSearch.matches("Folder B", songs: songs).map(\.id), [songs[0].id])
        XCTAssertEqual(MusicVoiceSearch.matches("Houdini", songs: songs).map(\.id), [songs[0].id])
    }
    func testDecadeAndGenreMustBothMatch() {
        XCTAssertEqual(MusicVoiceSearch.matches("Play some 90s alternative music", songs: songs).map(\.id), [songs[1].id])
        XCTAssertEqual(MusicVoiceSearch.matches("1990s alternative", songs: songs).map(\.id), [songs[1].id])
        XCTAssertTrue(MusicVoiceSearch.matches("80s alternative", songs: songs).isEmpty)
    }
    func testUnknownRequestsNeverPlayUnrelatedMusic() {
        XCTAssertTrue(MusicVoiceSearch.matches("A song I have not imported", songs: songs).isEmpty)
        XCTAssertTrue(MusicVoiceSearch.matches("play by in", songs: songs).isEmpty)
        XCTAssertEqual(MusicVoiceSearch.matches("favorites", songs: songs, favorites: [songs[2].id]).map(\.id), [songs[2].id])
    }
    func testLyricsIgnoreTimestampsPunctuationAndAccents() {
        XCTAssertEqual(MusicVoiceSearch.lyricText("[00:12.34]Café, hello!\n[00:15.00]world"), "cafe hello world")
    }
    func testSettingsSearchFindsSpecificOptionsAndBothProviders() {
        XCTAssertTrue(SettingsCategory.privacy.matches("MusicBrainz"))
        XCTAssertTrue(SettingsCategory.privacy.matches("Wikimedia"))
        XCTAssertTrue(SettingsCategory.sharing.matches("certificate"))
        XCTAssertTrue(SettingsCategory.storage.matches("clear cache"))
        XCTAssertFalse(SettingsCategory.home.matches("clear cache"))
    }
}

@available(iOS 16.0, *)
@MainActor
final class MusicVoicePlaybackTests: XCTestCase {
    func testStopPausesAndRewindsWithoutLosingQueue() async throws {
        let store = PlaybackStore()
        let player = InMemoryPlaybackService(store: store)
        let song = MediaItem(id: "/local/song.mp3", title: "Song", isVideo: false)
        await player.setQueue([song], startAt: 0)
        await player.play()
        await player.seek(toMs: 42_000)
        try await ControlMedioIntent.execute(.stop, player: player, store: store)
        XCTAssertFalse(store.playback.isPlaying)
        XCTAssertEqual(store.playback.positionMs, 0)
        XCTAssertEqual(store.queue, [song])
        try await ControlMedioIntent.execute(.resume, player: player, store: store)
        XCTAssertTrue(store.playback.isPlaying)
    }
    func testShuffleAndRepeatAreIdempotent() async throws {
        let store = PlaybackStore()
        let player = InMemoryPlaybackService(store: store)
        await player.setQueue([MediaItem(id: "/local/song.mp3", title: "Song", isVideo: false)], startAt: 0)
        for _ in 0..<2 { try await ControlMedioIntent.execute(.shuffleOn, player: player, store: store) }
        XCTAssertTrue(store.playback.shuffleEnabled)
        for _ in 0..<2 { try await ControlMedioIntent.execute(.repeatAll, player: player, store: store) }
        XCTAssertEqual(store.playback.repeatMode, .all)
        try await ControlMedioIntent.execute(.repeatOne, player: player, store: store)
        XCTAssertEqual(store.playback.repeatMode, .one)
        try await ControlMedioIntent.execute(.repeatOff, player: player, store: store)
        XCTAssertEqual(store.playback.repeatMode, .off)
    }
    func testEmptyPlayerReportsFailure() async {
        let store = PlaybackStore()
        do {
            try await ControlMedioIntent.execute(.resume, player: InMemoryPlaybackService(store: store), store: store)
            XCTFail("An empty player must not report success")
        } catch { XCTAssertTrue(error is SiriMusicError) }
        XCTAssertFalse(store.playback.isPlaying)
    }
}

@MainActor
final class MusicCategorizationTests: XCTestCase {
    func testProvenanceAndUserRemovalPreserveOtherSources() {
        var profile = MusicCategorization(details: [
            MusicDetail(field: .genre, value: "Rock", source: .embedded),
            MusicDetail(field: .genre, value: "Alternative", source: .online),
            MusicDetail(field: .genre, value: "My Genre", source: .user)
        ])
        XCTAssertEqual(profile.effective(.genre)?.source, .user)
        profile.replace(.user, with: [])
        XCTAssertEqual(profile.effective(.genre)?.value, "Rock")
        XCTAssertEqual(profile.details.count, 2)
        profile.replace(.online, with: [MusicDetail(field: .genre, value: "Pop", source: .online)])
        XCTAssertEqual(profile.effective(.genre)?.value, "Rock")
    }
    func testValidationRejectsInvalidScoresAndNormalizesISRC() throws {
        XCTAssertEqual(try MusicDetailField.isrc.validated("US-ABC-24-00001"), "USABC2400001")
        XCTAssertThrowsError(try MusicDetailField.isrc.validated("not-a-code"))
        XCTAssertThrowsError(try MusicDetailField.energy.validated("101"))
        XCTAssertThrowsError(try MusicDetailField.bpm.validated("NaN"))
        XCTAssertNil(try MusicDetailField.mood.validated("  "))
        XCTAssertEqual(MusicDetailField.metadataField(for: "id3/TSRC"), .isrc)
        XCTAssertEqual(MusicDetailField.metadataField(for: "id3/TBPM"), .bpm)
        XCTAssertEqual(MusicDetailField.metadataField(for: "id3/TKEY"), .key)
    }
    func testSidecarPersistenceAndMoveDoNotLoseSources() throws {
        let suite = "MedioTests.categories.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MusicCategorizationStore(defaults: defaults)
        let profile = MusicCategorization(details: [MusicDetail(field: .tags, value: "Night drive", source: .user)])
        try store.save(profile, path: "/example/folder/song.mp3")
        store.transfer(from: "/example/folder", to: "/example/renamed", copying: false)
        XCTAssertEqual(try store.load("/example/renamed/song.mp3"), profile)
        XCTAssertTrue(try store.load("/example/folder/song.mp3").details.isEmpty)
        store.transfer(from: "/example/renamed/song.mp3", to: "/example/copy.mp3", copying: true)
        XCTAssertEqual(try store.load("/example/copy.mp3"), profile)
        XCTAssertEqual(try store.load("/example/renamed/song.mp3"), profile)
    }
    func testRadioIgnoresUnknownFeaturesAndExcludesSeed() {
        let seed = FileInfo(id: "seed.mp3", isDirectory: false, displayName: "Seed")
        let similar = FileInfo(id: "similar.mp3", isDirectory: false, displayName: "Similar", genre: "Rock")
        let unrelated = FileInfo(id: "other.mp3", isDirectory: false, displayName: "Other", genre: "Jazz")
        let unknown = FileInfo(id: "unknown.mp3", isDirectory: false, displayName: "Unknown")
        let profile = MusicCategorization(details: [MusicDetail(field: .genre, value: "Rock", source: .embedded)])
        let ranked = SimilarMusicRadio.rank(seed: seed, seedProfile: profile, songs: [seed, similar, unrelated, unknown], profiles: [:])
        XCTAssertEqual(ranked.map(\.id), [similar.id])
        XCTAssertEqual(ranked.first?.reasons, ["Genres"])
    }
    func testSilenceHasNoInventedAudioFeatures() throws {
        XCTAssertTrue(try AudioMusicAnalysis.signalDetails([Double](repeating: 0, count: 44100), sampleRate: 11025).isEmpty)
        XCTAssertNil(AudioMusicAnalysis.tempo(onsets: [Double](repeating: 0, count: 400), rate: 40))
    }
    func testSteadyBeatTempo() {
        let pulse = (0..<800).map { $0 % 20 == 0 ? 1.0 : 0.0 }
        let result = AudioMusicAnalysis.tempo(onsets: pulse, rate: 40)
        XCTAssertEqual(result?.bpm ?? 0, 120, accuracy: 0.1)
        XCTAssertGreaterThan(result?.strength ?? 0, 0.9)
    }
    func testRecordingResponseKeepsOnlineAttribution() throws {
        let json = #"{"id":"8409ef61-9155-4ff9-bb67-311ad187bc61","title":"Test","isrcs":["USABC2400001"],"genres":[{"name":"rock"}],"tags":[{"name":"live"}],"artist-credit":[{"name":"Artist"}]}"#
        let recording = try JSONDecoder().decode(MusicBrainzRecording.self, from: Data(json.utf8))
        XCTAssertEqual(recording.details.count, 3)
        XCTAssertTrue(recording.details.allSatisfy { $0.source == .online })
        XCTAssertEqual(recording.artist, "Artist")
    }
    func testDisabledRecordingLookupMakesNoRequest() async {
        let original = OnlineAccessStore.shared.masterEnabled
        defer { OnlineAccessStore.shared.masterEnabled = original }
        OnlineAccessStore.shared.masterEnabled = false
        do {
            _ = try await RecordingCategoryLookup().details(id: "8409ef61-9155-4ff9-bb67-311ad187bc61")
            XCTFail("Disabled online access must reject requests")
        } catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
    }
}

@MainActor
final class SiriMediaRoutingTests: XCTestCase {
    private let songs = [
        FileInfo(id: "/music/a.mp3", isDirectory: false, displayName: "Song", author: "Artist A", album: "Album"),
        FileInfo(id: "/music/b.mp3", isDirectory: false, displayName: "Other", author: "Artist B", album: "Another Album")
    ]
    private func intent(artist: String? = nil) -> INPlayMediaIntent {
        let search = INMediaSearch(mediaType: artist == nil ? .music : .artist, sortOrder: .unknown,
            mediaName: nil, artistName: artist, albumName: nil, genreNames: nil, moodNames: nil,
            releaseDate: nil, reference: .unknown, mediaIdentifier: nil)
        return INPlayMediaIntent(mediaItems: nil, mediaContainer: nil, playShuffled: nil,
            playbackRepeatMode: .unknown, resumePlayback: nil, playbackQueueLocation: .now,
            playbackSpeed: nil, mediaSearch: search)
    }
    func testExplicitArtistAndGenericMusicResolve() {
        XCTAssertEqual(LegacyMediaQuery.matches(intent(artist: "Artist A"), songs: songs).map(\.id), [songs[0].id])
        XCTAssertEqual(Set(LegacyMediaQuery.matches(intent(), songs: songs).map(\.id)), Set(songs.map(\.id)))
        XCTAssertTrue(LegacyMediaQuery.matches(intent(artist: "Missing Artist"), songs: songs).isEmpty)
    }
    func testResolutionIdentifierSurvivesHandlerRoundTrip() {
        let original = intent(artist: "Artist A")
        let media = INMediaItem(identifier: LegacyMediaQuery(original).identifier, title: "Artist A", type: .musicStation, artwork: nil)
        let resolved = INPlayMediaIntent(mediaItems: [media], mediaContainer: nil, playShuffled: nil,
            playbackRepeatMode: .unknown, resumePlayback: nil, playbackQueueLocation: .now, playbackSpeed: nil, mediaSearch: nil)
        XCTAssertEqual(LegacyMediaQuery.matches(resolved, songs: songs).map(\.id), [songs[0].id])
    }
    func testSystemHandlerAndPackagedMediaRegistration() {
        XCTAssertTrue(MedioAppDelegate().application(UIApplication.shared, handlerFor: intent()) is MedioMediaIntentHandler)
        XCTAssertTrue((Bundle.main.object(forInfoDictionaryKey: "INIntentsSupported") as? [String])?.contains("INPlayMediaIntent") == true)
        XCTAssertTrue((Bundle.main.object(forInfoDictionaryKey: "INSupportedMediaCategories") as? [String])?.contains("INMediaCategoryMusic") == true)
    }
}

final class MusicAudioFileAnalysisTests: XCTestCase {
    func testAnalysisReadsAudioWithoutModifyingFile() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("medio-analysis-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: path) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 11025, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
        buffer.frameLength = 44100
        for index in 0..<44100 { buffer.floatChannelData![0][index] = Float(sin(2 * Double.pi * 440 * Double(index) / 11025) * 0.2) }
        do {
            let file = try AVAudioFile(forWriting: path, settings: format.settings)
            try file.write(from: buffer)
        }
        let before = try Data(contentsOf: path)
        let results = try await AudioMusicAnalysis.analyze(path: path.path)
        XCTAssertEqual(try Data(contentsOf: path), before)
        XCTAssertTrue(results.contains { $0.field == .energy && $0.source == .app })
        XCTAssertFalse(results.contains { $0.source == .online })
    }
}

private func makeLiveTestWAV() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    var data = Data()
    func word(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    func dword(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    data.append(contentsOf: "RIFF".utf8); dword(480036); data.append(contentsOf: "WAVEfmt ".utf8)
    dword(16); word(1); word(1); dword(8000); dword(16000); word(2); word(16)
    data.append(contentsOf: "data".utf8); dword(480000); data.append(Data(repeating: 0, count: 480000))
    try data.write(to: url); return url
}

final class LiveAudioWindowTests: XCTestCase {
    func testOnlyBoundedQuantizedLiveWindowIsAvailable() {
        for start in [5.0, 9.5, 10.0, 10.5] { XCTAssertTrue(LiveAudioWindow.allows(start: start, position: 10, playing: true)) }
        for start in [-1.0, 4.5, 11.0, 10.25, .nan, .infinity] { XCTAssertFalse(LiveAudioWindow.allows(start: start, position: 10, playing: true)) }
        XCTAssertFalse(LiveAudioWindow.allows(start: 10, position: 10, playing: false))
    }
}

@MainActor
final class RecordingLookupTests: XCTestCase {
    func testMatchingUsesDurationAlbumYearAndKeepsAmbiguousVersionsManual() throws {
        let data = Data(#"[{"id":"11111111-1111-1111-1111-111111111111","title":"Example Song","length":180000,"artist-credit":[{"name":"Example Artist"}],"first-release-date":"2020-01-01","releases":[{"id":"22222222-2222-2222-2222-222222222222","title":"Example Album","date":"2020"}]},{"id":"33333333-3333-3333-3333-333333333333","title":"Example Song","length":215000,"disambiguation":"live","artist-credit":[{"name":"Example Artist"}]}]"#.utf8)
        let recordings = try JSONDecoder().decode([MusicBrainzRecording].self, from: data)
        let song = FileInfo(id: "test", isDirectory: false, displayName: "Example Song", author: "Example Artist", album: "Example Album", durationMs: 181000, year: "2020")
        XCTAssertEqual(RecordingMatch.automatic(recordings, song: song, isrc: nil)?.id, recordings[0].id)
        XCTAssertEqual(RecordingMatch.automatic([recordings[0], recordings[0]], song: song, isrc: nil)?.id, recordings[0].id)
        var unknown = song; unknown.author = nil; unknown.durationMs = nil
        XCTAssertNil(RecordingMatch.automatic(recordings, song: unknown, isrc: nil))
    }

    func testAlbumGenresAndCompositionTagsAreFetchedAndAttributed() async throws {
        let permission = OnlineAccessStore.shared.masterEnabled
        OnlineAccessStore.shared.masterEnabled = true
        defer { OnlineAccessStore.shared.masterEnabled = permission }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let song = FileInfo(id: "test", isDirectory: false, displayName: "Example Song", author: "Example Artist", album: "Example Album", durationMs: 180000, year: "2020")
        let result = try await RecordingCategoryLookup(session: session).details(id: "11111111-1111-1111-1111-111111111111", song: song)
        XCTAssertTrue(result.lookupWarnings.isEmpty)
        XCTAssertEqual(result.details.first { $0.field == .genre }?.value, "alternative rock")
        XCTAssertTrue(result.details.first { $0.field == .genre }?.note?.contains("Album: Example Album") == true)
        XCTAssertTrue(result.details.first { $0.field == .tags }?.value.contains("melancholic") == true)
        XCTAssertTrue(result.details.first { $0.field == .tags }?.note?.contains("Composition:") == true)
        XCTAssertTrue(result.details.allSatisfy { $0.source == .online })
    }

    func testFileReleaseYearIsReadAndFileCreationYearIsNotUsedAsReleaseYear() async throws {
        let source = try makeLiveTestWAV()
        let target = source.deletingPathExtension().appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: target) }
        let plain = await FileMetadataReader.fileInfo(for: source)
        XCTAssertNil(plain.year)
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetAppleM4A))
        let date = AVMutableMetadataItem(); date.keySpace = .common; date.key = AVMetadataKey.commonKeyCreationDate as NSString; date.value = "2020-06-01" as NSString
        exporter.metadata = [date]; exporter.outputURL = target; exporter.outputFileType = .m4a
        await exporter.export()
        XCTAssertEqual(exporter.status, .completed)
        let tagged = await FileMetadataReader.fileInfo(for: target)
        XCTAssertEqual(tagged.year, "2020")
        XCTAssertTrue(tagged.embeddedMetadataFields?.contains("year") == true)
    }
}

private final class RecordingFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let json: String
        switch url.path {
        case "/ws/2/recording/11111111-1111-1111-1111-111111111111":
            json = #"{"id":"11111111-1111-1111-1111-111111111111","title":"Example Song","isrcs":["USABC2000001"],"genres":[],"tags":[],"relations":[{"work":{"id":"44444444-4444-4444-4444-444444444444","title":"Example Song"}}]}"#
        case "/ws/2/release":
            json = #"{"release-count":1,"releases":[{"id":"22222222-2222-2222-2222-222222222222","title":"Example Album","date":"2020","release-group":{"id":"33333333-3333-3333-3333-333333333333","title":"Example Album"}}]}"#
        case "/ws/2/release/22222222-2222-2222-2222-222222222222":
            json = #"{"id":"22222222-2222-2222-2222-222222222222","title":"Example Album","release-group":{"id":"33333333-3333-3333-3333-333333333333"}}"#
        case "/ws/2/release-group/33333333-3333-3333-3333-333333333333":
            json = #"{"id":"33333333-3333-3333-3333-333333333333","title":"Example Album","genres":[{"name":"alternative rock","count":4}],"tags":[{"name":"alternative rock","count":4}]}"#
        case "/ws/2/work/44444444-4444-4444-4444-444444444444":
            json = #"{"id":"44444444-4444-4444-4444-444444444444","title":"Example Song","tags":[{"name":"melancholic","count":1}]}"#
        default: client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class MusicPresentationRegressionTests: XCTestCase {
    func testAnalysisPermissionDisablesCategoriesAndPersistsIndependentArtistPermission() {
        let name = "MedioTests.analysis.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = OnlineAccessStore(defaults: defaults)
        store.masterEnabled = true
        XCTAssertFalse(store.allows(.artistLookup))
        XCTAssertFalse(store.allows(.recordingCategories))
        store.categoriesEnabled = true
        store.artistImagesEnabled = false
        XCTAssertFalse(store.allows(.artistLookup))
        XCTAssertFalse(store.allows(.imageMetadata))
        XCTAssertFalse(store.allows(.imageDownloads))
        XCTAssertTrue(store.allows(.recordingCategories))
        store.backgroundAnalysisEnabled = false
        XCTAssertFalse(store.categoriesEnabled)
        store.categoriesEnabled = true
        XCTAssertFalse(store.allows(.recordingCategories), "Analysis off must block category traffic even if a caller changes the category preference")
        let restored = OnlineAccessStore(defaults: defaults)
        restored.masterEnabled = true
        XCTAssertFalse(restored.allows(.recordingCategories))
        XCTAssertFalse(restored.allows(.artistLookup))
    }

    func testCommaHighlightHoldsAndStillFinishesAtEnd() {
        let text = "Hello, world"
        let before = LyricPunctuationTiming.progress(text: text, progress: 0.49, durationMs: 4000)
        let after = LyricPunctuationTiming.progress(text: text, progress: 0.51, durationMs: 4000)
        XCTAssertEqual(before, after, accuracy: 0.0001)
        XCTAssertEqual(LyricPunctuationTiming.progress(text: text, progress: 1, durationMs: 4000), 1)
        XCTAssertEqual(LyricPunctuationTiming.progress(text: "Hello world", progress: 0.5, durationMs: 4000), 0.5)
    }

    func testBrightArtworkKeepsWhiteTextReadable() {
        for color in [UIColor.white, .yellow, .cyan, .green, .red, .blue] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(ArtworkContrast.readable(color).getRed(&r, green: &g, blue: &b, alpha: &a))
            func linear(_ x: CGFloat) -> CGFloat { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
            let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
            XCTAssertGreaterThanOrEqual(1.05 / (luminance + 0.05), 7)
        }
    }
}

@MainActor
final class RadioPreparationRegressionTests: XCTestCase {
    func testAutomaticPreparationSavesAnalysisWithoutReplacingUserTagsOrAudio() async throws {
        let url = try makeLiveTestWAV()
        let original = try Data(contentsOf: url)
        let access = OnlineAccessStore.shared
        let permission = access.masterEnabled
        access.masterEnabled = false
        defer { access.masterEnabled = permission; try? FileManager.default.removeItem(at: url) }
        let song = await FileMetadataReader.fileInfo(for: url)
        let store = MusicCategorizationStore.shared
        try store.save(MusicCategorization(details: [MusicDetail(field: .tags, value: "Personal", source: .user)]), path: url.path)
        let result = try await MusicAnalysisCoordinator.shared.prepare(song)
        XCTAssertEqual(result.analysisFingerprint, AudioMusicAnalysis.fingerprint(song))
        XCTAssertEqual(result.effective(.tags)?.value, "Personal")
        XCTAssertEqual(try store.load(url.path), result)
        XCTAssertEqual(try Data(contentsOf: url), original)
        let cached = try await MusicAnalysisCoordinator.shared.prepare(song)
        XCTAssertEqual(cached, result)
    }

    func testRadioUsesOnlineGenresAlongsidePersonalGenres() {
        let seed = FileInfo(id: "seed.mp3", isDirectory: false, displayName: "Seed")
        let match = FileInfo(id: "match.mp3", isDirectory: false, displayName: "Match", genre: "indie pop")
        let profile = MusicCategorization(details: [
            MusicDetail(field: .genre, value: "indie pop", source: .online),
            MusicDetail(field: .genre, value: "movie", source: .user)
        ])
        XCTAssertEqual(SimilarMusicRadio.rank(seed: seed, seedProfile: profile, songs: [match], profiles: [:]).map(\.id), [match.id])
    }
}


@MainActor
final class CountryAndAlbumTests: XCTestCase {
    func testCountryAliasRetainsRawProviderValueAndUserOverride() throws {
        let suite = "MedioTests.countries.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ArtistCountryStore(defaults: defaults)
        store.set("IL", artist: "Test Artist", source: .online)
        XCTAssertEqual(store.details(for: "Test Artist").first?.value, CountryNaming.display("PS"))
        XCTAssertTrue(store.searchText(for: "Test Artist").contains("Palestine"))
        let raw = try XCTUnwrap(defaults.data(forKey: "medio.artist-country.v1.test artist"))
        XCTAssertTrue(String(decoding: raw, as: UTF8.self).contains("IL"))
        store.set("CZ", artist: "Test Artist", source: .user)
        XCTAssertEqual(store.details(for: "Test Artist").count, 2)
        XCTAssertTrue(store.searchText(for: "Test Artist").contains("Czechia"))
        XCTAssertFalse(store.searchText(for: "Test Artist").contains("Palestine"))
    }
    func testArtistCountryIsInheritedByEveryRegisteredSong() throws {
        let suite = "MedioTests.country-inheritance.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MusicCategorizationStore(defaults: defaults)
        let artist = "Country Fixture \(UUID())"
        ArtistCountryStore.shared.set("FR", artist: artist, source: .user)
        store.registerArtist(artist, path: "/a.mp3")
        store.registerArtist(artist, path: "/b.mp3")
        XCTAssertEqual(try store.load("/a.mp3").effective(.country)?.value, CountryNaming.display("FR"))
        XCTAssertEqual(try store.load("/b.mp3").effective(.country)?.value, CountryNaming.display("FR"))
    }
    func testSiriCountrySearchRestrictsQueue() {
        let first = FileInfo(id: "a.mp3", isDirectory: false, displayName: "First", author: "Artist A")
        let other = FileInfo(id: "b.mp3", isDirectory: false, displayName: "Second", author: "Artist B")
        let results = MusicVoiceSearch.matches("play music from Czechia", songs: [first, other], countries: [first.id: "Czechia CZ", other.id: "France FR"])
        XCTAssertEqual(results.map(\.id), [first.id])
    }
    func testAlbumPermissionIsOffByDefaultAndIndependentOfCategoryAnalysis() {
        let suite = "MedioTests.album-permission.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OnlineAccessStore(defaults: defaults)
        store.masterEnabled = true
        XCTAssertFalse(store.allows(.albumInformation))
        store.backgroundAnalysisEnabled = false
        store.albumInformationEnabled = true
        XCTAssertTrue(store.allows(.albumInformation))
        XCTAssertFalse(store.allows(.recordingCategories))
        store.masterEnabled = false
        XCTAssertFalse(store.allows(.albumInformation))
    }
    func testAlbumReleaseCountAndNestedCreditsComeFromSelectedRelease() throws {
        let json = #"{"id":"59211ea4-ffd2-4ad9-9a4e-941d3148024a","title":"Fixture","country":"FR","release-group":{"primary-type":"EP"},"artist-credit":[{"name":"Artist"}],"media":[{"track-count":3,"tracks":[{"recording":{"relations":[{"type":"vocal","artist":{"name":"Singer"}},{"type":"performance","work":{"relations":[{"type":"composer","artist":{"name":"Composer"}},{"type":"lyricist","artist":{"name":"Writer"}}]}}]}}]},{"track-count":2}]}"#
        let node = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let info = try AlbumOnlineInfo.parse(node)
        XCTAssertEqual(info.trackCount, 5)
        XCTAssertEqual(info.releaseType, "EP")
        XCTAssertTrue(info.credits.contains { $0.role == "Composers" && $0.names == ["Composer"] })
        XCTAssertTrue(info.credits.contains { $0.role == "Singers" && $0.names == ["Singer"] })
        XCTAssertTrue(info.credits.contains { $0.role == "Writers" && $0.names == ["Writer"] })
    }
}

@MainActor
final class ReloadAndDraftRegressionTests: XCTestCase {
    func testDraftIsDeferredAndMergesConcurrentAnalysis() throws {
        let suite = "MedioTests.drafts.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MusicCategorizationStore(defaults: defaults)
        let original = MusicCategorization(details: [MusicDetail(field: .genre, value: "rock", source: .online)])
        try store.save(original, path: "/song.mp3")
        var draft = original
        draft.replace(.online, with: [MusicDetail(field: .genre, value: "pop", source: .online)])
        XCTAssertEqual(try store.load("/song.mp3"), original)
        var background = original
        background.replace(.app, with: [MusicDetail(field: .bpm, value: "120", source: .app)])
        background.analysisFingerprint = "completed"
        try store.save(background, path: "/song.mp3")
        try store.commitDraft(draft, original: original, path: "/song.mp3")
        let saved = try store.load("/song.mp3")
        XCTAssertEqual(saved.effective(.genre)?.value, "pop")
        XCTAssertEqual(saved.effective(.bpm)?.value, "120")
        XCTAssertEqual(saved.analysisFingerprint, "completed")
    }
    func testRevertedAssignmentDoesNotEraseNewBackgroundData() throws {
        let suite = "MedioTests.undo.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MusicCategorizationStore(defaults: defaults)
        let original = MusicCategorization()
        let background = MusicCategorization(details: [MusicDetail(field: .energy, value: "40", source: .app)])
        try store.save(background, path: "/song.mp3")
        let revision = store.revision
        try store.commitDraft(original, original: original, path: "/song.mp3")
        XCTAssertEqual(try store.load("/song.mp3"), background)
        XCTAssertEqual(store.revision, revision)
    }
    func testMissingMetadataIsHiddenButRealNamesRemain() {
        for value in ["NA", "n/a", " Unknown Artist ", "", "Unknown Writer"] {
            XCTAssertNil(MetadataDisplayValue.meaningful(value))
        }
        XCTAssertEqual(MetadataDisplayValue.meaningful("Laufey"), "Laufey")
    }
    func testPerformanceCollectionIsOptInAndPersisted() {
        let suite = "MedioTests.performance.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let diagnostics = DiagnosticsCenter(defaults: defaults)
        diagnostics.recordPerformance("Ignored", elapsed: 1)
        XCTAssertTrue(diagnostics.performanceEntries.isEmpty)
        diagnostics.performanceEnabled = true
        diagnostics.recordPerformance("Test operation", elapsed: 2)
        XCTAssertTrue(diagnostics.performanceEntries[0].message.contains("Peak resident memory"))
        XCTAssertEqual(DiagnosticsCenter(defaults: defaults).performanceEntries.count, 1)
        diagnostics.clearPerformance()
        XCTAssertTrue(DiagnosticsCenter(defaults: defaults).performanceEntries.isEmpty)
    }
    func testArtworkPaletteRetainsSeparateCoverColors() async {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { context in
            for (index, color) in [UIColor.red, .blue, .green, .brown].enumerated() {
                color.setFill()
                context.fill(CGRect(x: index * 25, y: 0, width: 25, height: 100))
            }
        }
        let colors = await NowPlayingViewModel.extractBackgroundColors(from: image)
        XCTAssertGreaterThanOrEqual(colors.count, 3)
    }
}

@MainActor
final class MoviePreferencesTests: XCTestCase {
    func testPlaybackTrackPreferencesRemainCompatibleWithExistingFiles() throws {
        let legacy = Data("{\"tracks\":[],\"movieOverride\":true}".utf8)
        let old = try JSONDecoder().decode(VideoFilePreferences.self, from: legacy)
        XCTAssertTrue(old.isMovie(durationMs: 100))
        XCTAssertNil(old.captionsDisabled)
        var preferences = old
        preferences.embeddedAudioName = "Czech"
        preferences.embeddedCaptionName = "English"
        preferences.captionsDisabled = false
        let remote = URL(string: "https://example.invalid/audio.m4a")!
        preferences.tracks = [ImportedPlaybackTrack(name: "Commentary", storedPath: "", kind: .audio, sourceURL: remote)]
        let restored = try JSONDecoder().decode(VideoFilePreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(restored, preferences)
        XCTAssertEqual(restored.tracks.first?.url, remote)
    }
    func testMovieThresholdAndExplicitOverride() {
        XCTAssertFalse(VideoFilePreferences().isMovie(durationMs: 2_999_999))
        XCTAssertTrue(VideoFilePreferences().isMovie(durationMs: 3_000_000))
        XCTAssertTrue(VideoFilePreferences(movieOverride: true).isMovie(durationMs: 1000))
        XCTAssertFalse(VideoFilePreferences(movieOverride: false).isMovie(durationMs: 180_000_000))
    }
    func testLanguageChoicesHideReleaseDuplicates() {
        let choices = SubtitleChoice.languages([.init(id: 1, language: "en", downloads: 10), .init(id: 2, language: "en", downloads: 50), .init(id: 3, language: "cs", downloads: 2)])
        XCTAssertEqual(choices.count, 2)
        XCTAssertEqual(choices.first { $0.language == "en" }?.id, 2)
    }
    func testDialogueAlignmentRequiresConsistentDistinctPhrases() {
        let cues = [CaptionCue(start: 5, end: 7, text: "Where are you"), CaptionCue(start: 15, end: 18, text: "Over here now"), CaptionCue(start: 25, end: 28, text: "We should go")]
        let words = zip(["Where", "are", "you", "Over", "here", "now", "We", "should", "go"], [7.0, 7.5, 8, 17, 17.5, 18, 27, 27.5, 28]).map { SubtitleAlignment.Word(text: $0, time: $1) }
        XCTAssertEqual(SubtitleAlignment.offset(cues: cues, words: words), 2)
        XCTAssertNil(SubtitleAlignment.offset(cues: Array(cues.prefix(2)), words: words))
        XCTAssertNil(SubtitleAlignment.offset(cues: cues, words: [words[0]]))
        var inconsistent = words; inconsistent[6].time = 50
        XCTAssertNil(SubtitleAlignment.offset(cues: cues, words: inconsistent))
    }
    func testIndependentSkipDirectionsAndMediaTypes() {
        let suite = "MedioTests.jump.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for (movie, forward, interval) in [(true, true, 60), (true, false, 5), (false, true, 30), (false, false, 15)] {
            defaults.set(interval, forKey: PlaybackJumpPreferences.key(movie: movie, forward: forward))
            XCTAssertEqual(PlaybackJumpPreferences.seconds(movie: movie, forward: forward, defaults: defaults), interval)
        }
        XCTAssertEqual(PlaybackJumpPreferences.target(position: 2, duration: 100, seconds: 5, forward: false), 0)
        XCTAssertEqual(PlaybackJumpPreferences.target(position: 99, duration: 100, seconds: 60, forward: true), 100)
    }
    func testCaptionFormatsAndPauses() {
        let cues = CaptionCue.parse("WEBVTT\n\n00:00.000 --> 00:01.500 align:start\nHello\nWorld\n\n00:03.000 --> 00:04.000\nNext\n")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].text, "Hello\nWorld")
        XCTAssertEqual(cues[0].end, 1.5)
        XCTAssertEqual(cues[1].start, 3)
        XCTAssertEqual(CaptionCue.parse("[00:01.50]LRC line").first?.start, 1.5)
        XCTAssertTrue(CaptionCue.parse("1\n00:05,000 --> 00:02,000\nInvalid").isEmpty)
    }
}

@MainActor
final class OriginalVideoPlaybackTests: XCTestCase {
    func testImportedCaptionsCanSwitchBackAndTurnOffWithoutAddingDuplicates() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fullscreen", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let one = folder.appendingPathComponent("one.en.srt"), two = folder.appendingPathComponent("two.cs.srt")
        try "1\n00:00:00,000 --> 00:00:29,000\nEnglish\n".write(to: one, atomically: true, encoding: .utf8)
        try "1\n00:00:00,000 --> 00:00:29,000\nCzech\n".write(to: two, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        defer { window.isHidden = true }
        let playback = DirectVideoPlayback()
        playback.attach(controller.view, priority: 0)
        playback.install(url: source, identity: folder.path); playback.play()
        defer { playback.stop() }
        try await waitForVideo(playback)
        var preferences = VideoFilePreferences()
        preferences.tracks = [ImportedPlaybackTrack(name: "English", storedPath: "", kind: .captions, sourceURL: one), ImportedPlaybackTrack(name: "Czech", storedPath: "", kind: .captions, sourceURL: two)]
        preferences.captionID = preferences.tracks[0].id
        playback.apply(preferences)
        for _ in 0..<80 where (playback.decoder?.textTracks.count ?? 0) < 1 { try await Task.sleep(nanoseconds: 50_000_000) }
        for _ in 0..<40 where playback.decoder?.textTracks.contains(where: \.isSelected) != true { try await Task.sleep(nanoseconds: 50_000_000) }
        let first = try XCTUnwrap(playback.decoder?.textTracks.first(where: \.isSelected)?.trackId)
        preferences.captionID = preferences.tracks[1].id
        playback.apply(preferences)
        for _ in 0..<80 where (playback.decoder?.textTracks.count ?? 0) < 2 { try await Task.sleep(nanoseconds: 50_000_000) }
        for _ in 0..<40 where playback.decoder?.textTracks.first(where: \.isSelected)?.trackId == first { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(playback.decoder?.textTracks.count, 2)
        XCTAssertNotEqual(playback.decoder?.textTracks.first(where: \.isSelected)?.trackId, first)
        preferences.captionID = preferences.tracks[0].id
        playback.apply(preferences)
        for _ in 0..<40 where playback.decoder?.textTracks.first(where: \.isSelected)?.trackId != first { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(playback.decoder?.textTracks.first(where: \.isSelected)?.trackId, first)
        XCTAssertEqual(playback.decoder?.textTracks.count, 2)
        preferences.captionsDisabled = true; preferences.captionID = nil
        playback.apply(preferences)
        for _ in 0..<40 where playback.decoder?.textTracks.contains(where: \.isSelected) == true { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(playback.decoder?.textTracks.contains(where: \.isSelected) ?? true)
    }
    private func waitForVideo(_ playback: DirectVideoPlayback) async throws {
        for _ in 0..<160 {
            if (playback.decoder?.videoSize.width ?? 0) > 0 || playback.error != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(playback.error)
        XCTAssertGreaterThan(playback.decoder?.videoSize.width ?? 0, 0, "No decoded video for \(playback.sourceURL?.lastPathComponent ?? "unknown media")")
    }
    func testRemoteLegacyVideoStreamsOriginalWithoutPreparingCopy() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let ready = expectation(description: "Video fixture listening")
        let server = try DownloadHTTPFixture(bytes: Data(contentsOf: source), mime: "video/x-matroska")
        server.start { ready.fulfill() }; defer { server.stop() }
        await fulfillment(of: [ready], timeout: 15)
        let url = URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port()))/video.mkv")!
        let playback = DirectVideoPlayback()
        playback.install(url: url, identity: "network-fixture")
        let logger = VLCConsoleLogger(); logger.level = .debug
        playback.decoder?.libraryInstance.loggers = [logger]
        playback.play()
        defer { playback.stop() }
        try await waitForVideo(playback)
        XCTAssertEqual(playback.sourceURL, url, "Decode the original authenticated URL, not a cached conversion")
    }
    func testFullscreenMovesTheLiveDrawableWithoutReplacingIt() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        defer { window.isHidden = true }
        let inline = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let fullscreen = UIView(frame: controller.view.bounds)
        controller.view.addSubview(inline); controller.view.addSubview(fullscreen)
        let playback = DirectVideoPlayback()
        playback.attach(inline, priority: 0)
        playback.install(url: source, identity: source.path); playback.play()
        defer { playback.stop() }
        try await waitForVideo(playback)
        let drawable = try XCTUnwrap(playback.decoder?.drawable as? UIView)
        XCTAssertTrue(drawable.superview === inline)
        playback.attach(fullscreen, priority: 1)
        XCTAssertTrue(playback.decoder?.drawable as? UIView === drawable)
        XCTAssertTrue(drawable.superview === fullscreen)
        playback.attach(inline, priority: 0)
        XCTAssertTrue(drawable.superview === fullscreen, "Inline updates must not steal fullscreen output")
        XCTAssertEqual(drawable.bounds.size, fullscreen.bounds.size)
        drawable.layoutIfNeeded()
        for video in drawable.subviews { XCTAssertEqual(video.frame, drawable.bounds, "The decoder view must resize with the fullscreen drawable") }
        playback.detach(fullscreen)
        XCTAssertTrue(drawable.superview === inline)
        XCTAssertTrue(playback.decoder?.drawable as? UIView === drawable)
        XCTAssertGreaterThan(playback.decoder?.videoSize.width ?? 0, 0)
    }

    func testQueueUsesDirectVideoAndPauseStopsIt() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let service = AudioPlaybackService()
        await service.setQueue([MediaItem(id: source.path, title: "Movie", isVideo: true)], startAt: 0)
        await service.play()
        try await waitForVideo(service.directVideo)
        XCTAssertNil(service.videoPlayer.currentItem, "Unsupported containers must not become prepared AVPlayer items")
        await service.pause()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(service.directVideo.playing)
        await service.setQueue([], startAt: 0)
        XCTAssertNil(service.directVideo.identity)
    }
    func testAllContainerExtensionsDecodeOriginalAndKeepFileUnchanged() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        defer { window.isHidden = true }
        for ext in ["avi", "mkv", "flv", "wmv", "mpeg"] {
            // MPEG program streams may spend most of a one-second clip probing
            // timing. Keep actual rendered-video coverage with an eight-second
            // repetition of the same original MPEG-2/MP2 fixture.
            let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: ext == "mpeg" ? "long-sample" : "sample", withExtension: ext, subdirectory: "VideoFixtures"))
            let original = try Data(contentsOf: source)
            let playback = DirectVideoPlayback()
            playback.attach(controller.view, priority: 0)
            playback.install(url: source, identity: source.path); playback.play()
            try await waitForVideo(playback)
            XCTAssertEqual(playback.sourceURL, source)
            XCTAssertEqual(try Data(contentsOf: source), original)
            playback.stop()
        }
    }

}

@MainActor
final class CollectionLibraryTests: XCTestCase {
    private func withStore(_ body: (CollectionStore, UserDefaults) throws -> Void) rethrows {
        let suite = "Medio.CollectionTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(CollectionStore(defaults: defaults), defaults)
    }
    private func song(_ name: String) -> FileInfo {
        FileInfo(id: "/test/\(name).mp3", isDirectory: false, displayName: name, author: "Artist", album: "Album")
    }
    func testTemporaryRadioIsKeptOnlyAfterBookmarking() {
        withStore { store, defaults in
            let id = store.create(name: "Slow Radio", songs: [song("One")], tags: ["slow"], radio: true, temporary: true)
            XCTAssertTrue(CollectionStore(defaults: defaults).playlists.isEmpty)
            store.toggle(.folder(id, name: "Slow Radio"))
            let restored = CollectionStore(defaults: defaults)
            XCTAssertEqual(restored.playlists.first?.id, id)
            XCTAssertEqual(restored.playlists.first?.tags, ["slow"])
            XCTAssertEqual(restored.playlists.first?.temporary, false)
            XCTAssertEqual(restored.saved.first?.route, .folder(path: id))
        }
    }
    func testSameSongCanBeInMultiplePlaylistsWithoutDuplicates() {
        withStore { store, defaults in
            let track = song("Shared")
            let a = store.create(name: "A")
            let b = store.create(name: "B")
            store.add(paths: [track.id, track.id], to: a)
            store.add(paths: [track.id], to: b)
            let restored = CollectionStore(defaults: defaults)
            XCTAssertEqual(restored.songs(in: a, library: [track]), [track])
            XCTAssertEqual(restored.songs(in: b, library: [track]), [track])
        }
    }
    func testFolderOrderAndReferencesSurviveReload() {
        withStore { store, defaults in
            let a = song("A"), b = song("B"), c = song("C")
            store.add(paths: [a.id, b.id], to: "/folder")
            store.setOrder([b, a], in: "/folder")
            let restored = CollectionStore(defaults: defaults)
            XCTAssertEqual(restored.references(in: "/folder"), [a.id, b.id])
            XCTAssertEqual(restored.order([a, b, c], in: "/folder"), [b, a, c])
            restored.removeReferences([a.id], from: "/folder")
            XCTAssertEqual(CollectionStore(defaults: defaults).references(in: "/folder"), [b.id])
        }
    }
    func testPlaylistReorderAndMissingTracks() {
        withStore { store, defaults in
            let a = song("A"), b = song("B")
            let id = store.create(name: "Mix", songs: [a, b])
            var playlist = store.playlist(id)!
            playlist.paths.reverse()
            store.update(playlist)
            let restored = CollectionStore(defaults: defaults)
            XCTAssertEqual(restored.songs(in: id, library: [a, b]), [b, a])
            XCTAssertEqual(restored.songs(in: id, library: [a]), [a])
            XCTAssertEqual(restored.playlist(id)?.paths.count, 2)
        }
    }
    func testMovingParentFolderKeepsPlaylistReferencesAndBookmarks() {
        withStore { store, defaults in
            let track = song("A")
            let id = store.create(name: "Mix", songs: [track])
            store.add(paths: [track.id], to: "/favorites")
            store.toggle(.folder("/test", name: "Source"))
            store.relocate(from: "/test", to: "/relocated")
            let restored = CollectionStore(defaults: defaults)
            XCTAssertEqual(restored.playlist(id)?.paths, ["/relocated/A.mp3"])
            XCTAssertEqual(restored.references(in: "/favorites"), ["/relocated/A.mp3"])
            XCTAssertEqual(restored.saved.first?.route, .folder(path: "/relocated"))
        }
    }
    func testRenamingSavedPlaylistUpdatesBookmark() {
        withStore { store, defaults in
            let id = store.create(name: "Before")
            store.toggle(.folder(id, name: "Before"))
            var playlist = store.playlist(id)!
            playlist.name = "After"
            store.update(playlist)
            XCTAssertEqual(CollectionStore(defaults: defaults).saved.first?.name, "After")
        }
    }
    func testSavedIsOnlyInItsTabAndNeverInjectedIntoHome() {
        withStore { store, defaults in
            store.toggle(.artist("Example"))
            let library = LibraryStore()
            library.homeItems = [FileInfo(id: "/a", isDirectory: true, displayName: "A")]
            let settings = SettingsStore(defaults: defaults)
            let vm = HomeViewModel(collectionStore: store, libraryStore: library, playbackService: InMemoryPlaybackService(store: PlaybackStore()), settingsStore: settings)
            for ascending in [true, false] {
                settings.homeSortAscending = ascending
                vm.recompute()
                XCTAssertFalse(vm.filteredItems.contains { $0.id == CollectionStore.savedID })
            }
        }
    }
    func testClosingNowPlayingTwicePreservesFolder() {
        let router = AppRouter()
        router.present(.folder(path: "/folder"))
        router.present(.nowPlaying)
        router.dismissNowPlaying()
        router.dismissNowPlaying()
        XCTAssertEqual(router.currentSheetRoute, .folder(path: "/folder"))
        router.resetSheetStack()
        router.push(.folder(path: "/folder"))
        router.present(.nowPlaying)
        router.dismissNowPlaying()
        router.dismissNowPlaying()
        XCTAssertNil(router.sheet)
        XCTAssertEqual(router.pushPath, [.folder(path: "/folder")])
    }
}


@MainActor
final class PlaybackRenderingRegressionTests: XCTestCase {
    func testProgressAndSpectrumDoNotInvalidateLibraryObservers() {
        let store = PlaybackStore()
        store.playback = PlaybackState(isPlaying: true, durationMs: 180_000)
        var libraryInvalidations = 0
        var clockUpdates = 0
        var spectrumUpdates = 0
        let library = store.objectWillChange.sink { libraryInvalidations += 1 }
        let clock = store.clock.$value.dropFirst().sink { _ in clockUpdates += 1 }
        let spectrum = store.spectrum.$levels.dropFirst().sink { _ in spectrumUpdates += 1 }
        for tick in 1...100 {
            store.playback.positionMs = tick * 100
            store.audioLevels = Array(repeating: Double(tick) / 100, count: 7)
        }
        XCTAssertEqual(libraryInvalidations, 0, "Playback must not rebuild the library or navigation tree")
        XCTAssertEqual(clockUpdates, 100)
        XCTAssertEqual(spectrumUpdates, 100)
        store.playback.repeatMode = .all
        XCTAssertEqual(libraryInvalidations, 1, "Control changes must still reach ordinary playback views")
        withExtendedLifetime([library, clock, spectrum]) { }
    }

    func testRealAudioPlaybackUpdatesClockWithoutRedrawingLibrary() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441_000))
        buffer.frameLength = 441_000
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(buffer.frameLength) { samples[index] = Float(sin(Double(index) * 440 * 2 * .pi / 44_100)) * 0.02 }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let store = PlaybackStore()
        let player = AudioPlaybackService()
        store.connect(playbackService: player)
        await player.setQueue([MediaItem(id: url.path, title: "Rendering Test", isVideo: false)], startAt: 0)
        await player.play()
        for _ in 0..<40 where store.playback.positionMs < 100 { try await Task.sleep(nanoseconds: 100_000_000) }
        let initialPosition = store.playback.positionMs
        var invalidations = 0
        let observation = store.objectWillChange.sink { invalidations += 1 }
        try await Task.sleep(nanoseconds: 800_000_000)
        let finalPosition = store.playback.positionMs
        observation.cancel()
        await player.pause()
        XCTAssertGreaterThan(finalPosition, initialPosition, "Actual AVPlayer audio must advance")
        XCTAssertLessThanOrEqual(invalidations, 1, "Clock and spectrum ticks must stay isolated")
    }

    func testPlaylistDurationIncludesHoursAndUnknownLengths() {
        let tracks = [FileInfo(id: "one", isDirectory: false, displayName: "One", durationMs: 3_661_000), FileInfo(id: "two", isDirectory: false, displayName: "Two", durationMs: 59_000)]
        XCTAssertEqual(CollectionDuration.label(for: tracks), "2 songs · 1:02:00")
        XCTAssertTrue(CollectionDuration.label(for: [FileInfo(id: "unknown", isDirectory: false, displayName: "Unknown")]).contains("unknown"))
    }

    func testRecapPosterRendersShareablePortraitAndGenerationYear() throws {
        let date = ISO8601DateFormatter().date(from: "2026-09-25T12:00:00Z")!
        let poster = MedioRecapPoster(generatedAt: date, artists: ["Example Artist", "Second Artist", "Third Artist", "Fourth Artist", "Fifth Artist"], songs: ["Evening Drive", "Somewhere New", "A Very Long Song Title That Should Truncate", "Open Water", "Last Light"], minutes: 42679, genre: "Alternative Pop")
        let image = poster.render()
        XCTAssertEqual(image.size, CGSize(width: 600, height: 1020))
        XCTAssertEqual(image.scale, 2)
        let attachment = XCTAttachment(image: image)
        attachment.name = "Medio Recapped 2026"; attachment.lifetime = .keepAlways; add(attachment)
        let nextYear = MedioRecapPoster(generatedAt: ISO8601DateFormatter().date(from: "2027-09-25T12:00:00Z")!, artists: poster.artists, songs: poster.songs, minutes: poster.minutes, genre: poster.genre).render()
        XCTAssertNotEqual(image.pngData(), nextYear.pngData())
    }
}

@MainActor
final class VocalMixTests: XCTestCase {
    func testA12HardwareBoundaryIncludesIPadAndExcludesOlderDevices() {
        for machine in ["iPhone11,2", "iPhone11,8", "iPhone12,1", "iPhone18,1", "iPad8,1", "iPad11,1", "iPad13,4"] {
            XCTAssertTrue(VocalMixSupport.supports(machine: machine), machine)
        }
        for machine in ["iPhone10,6", "iPhone9,1", "iPad7,11", "iPad6,3", "iPod9,1", "unknown"] {
            XCTAssertFalse(VocalMixSupport.supports(machine: machine), machine)
        }
    }
    func testMixPreservesPositionQueueAndIndependentLevels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stems = VocalStems(directory: directory)
        let source = directory.appendingPathComponent("original.caf")
        let next = directory.appendingPathComponent("next.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441_000))
        pcm.frameLength = pcm.frameCapacity
        for c in 0..<2 { for i in 0..<Int(pcm.frameLength) { pcm.floatChannelData![c][i] = Float(sin(Double(i) * 440 * 2 * .pi / 44100)) * 0.02 } }
        for url in [source, next, stems.vocals, stems.music] { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: pcm) }
        let player = AudioPlaybackService()
        let store = PlaybackStore(); store.connect(playbackService: player)
        await player.setQueue([MediaItem(id: source.path, title: "Original", isVideo: false), MediaItem(id: next.path, title: "Next", isVideo: false)], startAt: 0)
        await player.seek(toMs: 3000)
        try await player.installVocalMix(path: source.path, stems: stems)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(player.hasVocalMix(path: source.path))
        XCTAssertEqual(player.videoPlayer.currentTime().seconds, 3, accuracy: 0.1)
        XCTAssertEqual(store.nowPlaying?.id, source.path)
        XCTAssertEqual(store.queue.count, 2)
        let tracks = try await player.videoPlayer.currentItem!.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        player.setVocalMix(path: source.path, vocals: 0.25, music: 0)
        let parameters = try XCTUnwrap(player.videoPlayer.currentItem?.audioMix?.inputParameters)
        XCTAssertEqual(parameters.count, 2)
        for (index, expected) in [Float(0.25), Float(0)].enumerated() {
            var start: Float = -1, end: Float = -1; var range = CMTimeRange.zero
            XCTAssertTrue(parameters[index].getVolumeRamp(for: .zero, startVolume: &start, endVolume: &end, timeRange: &range))
            XCTAssertEqual(start, expected, accuracy: 0.001)
        }
        let host = UIHostingController(rootView: VocalMixPanel(path: source.path, title: "Evening Drive", player: player))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host; window.makeKeyAndVisible()
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        let snapshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: snapshot); attachment.name = "Vocals and background music controls"; attachment.lifetime = .keepAlways; add(attachment)
        window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey()
        await player.skipNext()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(player.hasVocalMix(path: source.path))
        XCTAssertEqual(store.nowPlaying?.id, next.path)
        do { try await player.installVocalMix(path: source.path, stems: stems); XCTFail("Stale prepared song must not replace a different song") } catch { }
        await player.pause()
    }
}


@MainActor
final class ModularPlayerTests: XCTestCase {
    private func withPreferences(_ work: (UserDefaults) throws -> Void) rethrows {
        let suite = "MedioTests.playerLayout." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try work(defaults)
    }
    func testRequiredControlsSurviveRemovalAndMalformedSavedLayout() throws {
        try withPreferences { defaults in
            var malformed = PlayerTile(.artwork); malformed.width = 90; malformed.height = -1
            defaults.set(try JSONEncoder().encode([malformed, malformed]), forKey: "medio.player.layout.v1")
            let layout = PlayerLayoutStore(preferences: defaults)
            XCTAssertEqual(layout.tiles.map(\.control), [.artwork, .seek, .playPause])
            XCTAssertEqual(layout.tiles.first?.width, 4)
            XCTAssertEqual(layout.tiles.first?.height, 4)
            layout.remove(.seek); layout.remove(.playPause)
            XCTAssertTrue(layout.tiles.contains { $0.control == .seek })
            XCTAssertTrue(layout.tiles.contains { $0.control == .playPause })
        }
    }
    func testSwapAndAddedControlsPersistWithoutOverlap() {
        withPreferences { defaults in
            let layout = PlayerLayoutStore(preferences: defaults)
            layout.add(.vocals); layout.add(.instruments); layout.add(.skipForward); layout.add(.skipForward)
            layout.swap(PlayerControl.playPause.id, with: PlayerControl.artwork.id)
            layout.remove(.title)
            let restored = PlayerLayoutStore(preferences: defaults)
            XCTAssertEqual(restored.tiles, layout.tiles)
            XCTAssertEqual(restored.tiles.first?.control, .playPause)
            XCTAssertEqual(restored.tiles.filter { $0.control == .skipForward }.count, 1)
            var occupied = Set<Int>()
            for placement in PlayerLayoutStore.placements(restored.tiles) {
                XCTAssertLessThanOrEqual(placement.column + placement.tile.width, 4)
                for row in placement.row..<placement.row + placement.tile.height {
                    for column in placement.column..<placement.column + placement.tile.width {
                        XCTAssertTrue(occupied.insert(row * 4 + column).inserted, "Controls must never overlap")
                    }
                }
            }
        }
    }
    func testLegacySkipButtonPreferenceMigratesOnlyForNewLayout() {
        withPreferences { defaults in
            defaults.set(true, forKey: "medio.playback.showSkipButtons")
            let layout = PlayerLayoutStore(preferences: defaults)
            XCTAssertTrue(layout.tiles.contains { $0.control == .skipForward })
            layout.remove(.skipForward)
            XCTAssertFalse(PlayerLayoutStore(preferences: defaults).tiles.contains { $0.control == .skipForward })
        }
    }
    func testDesktopViewportOnlyBuildsNearbyFilesAndIncludesMovedItems() {
        let items = (0..<10_000).map { FileInfo(id: "track-\($0)", isDirectory: false, displayName: "Track \($0)") }
        var positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, CGPoint(x: 80, y: CGFloat($0) * 140 + 80)) })
        positions["track-9999"] = CGPoint(x: 220, y: 200)
        let index = DesktopViewportIndex(items: items, positions: positions)
        let firstScreen = index.items(in: 0...1000)
        XCTAssertLessThan(firstScreen.count, 20)
        XCTAssertTrue(firstScreen.contains { $0.id == "track-9999" }, "Pinned items must remain visible in their new location")
        XCTAssertTrue(index.items(in: 70000...71000).contains { $0.id == "track-500" })
        XCTAssertGreaterThan(index.maximumY, 1_000_000)
    }
    func testHugeHomeLibrarySortAndSearchPublishesLatestRequest() async throws {
        let suite = "MedioTests.largeHome." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = LibraryStore()
        library.homeItems = (0..<10_000).map { FileInfo(id: "/library/\($0).mp3", isDirectory: false, displayName: String(format: "Song %05d", $0)) }.reversed()
        let playback = InMemoryPlaybackService(store: PlaybackStore())
        let settings = SettingsStore(defaults: defaults)
        settings.homeSortBy = .name; settings.homeSortAscending = true
        let vm = HomeViewModel(collectionStore: CollectionStore(defaults: defaults), libraryStore: library, playbackService: playback, settingsStore: settings)
        // A large recompute returns to the run loop before its result is published.
        XCTAssertTrue(vm.filteredItems.isEmpty)
        vm.query = "Song 09999"; vm.recompute()
        vm.query = "Song 00001"; vm.recompute()
        for _ in 0..<100 where vm.filteredItems.map(\.displayName) != ["Song 00001"] { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(vm.filteredItems.map(\.displayName), ["Song 00001"])
        vm.query = ""; vm.recompute()
        for _ in 0..<100 where vm.filteredItems.count != 10_000 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(vm.filteredItems.count, 10_000)
        XCTAssertEqual(vm.filteredItems.first?.displayName, "Song 00000")
        XCTAssertEqual(vm.filteredItems.last?.displayName, "Song 09999")
    }
}

final class SmartLibrarySearchTests: XCTestCase {
    func testLocalizedPhrasesOnlyRecognizeActiveLanguage() {
        let czech = ["with lyrics": "s textem", "without lyrics": "bez textu", "slow": "pomalé"]
        let local = SmartLibrarySearch.parse("Alex G s textem", phrases: czech)
        XCTAssertEqual(local.filters, ["with lyrics"])
        XCTAssertEqual(local.text, "alex g")
        let foreign = SmartLibrarySearch.parse("Alex G with lyrics", phrases: czech)
        XCTAssertTrue(foreign.filters.isEmpty)
        XCTAssertEqual(foreign.text, "alex g with lyrics")
        XCTAssertTrue(SmartLibrarySearch.parse("slowdown", phrases: ["slow": "slow"]).filters.isEmpty)
    }
    func testTagsCombineWithTextAndRejectUnknownEstimates() {
        let song = FileInfo(id: "/test/song.mp3", isDirectory: false, displayName: "Night Drive", author: "Artist", album: "Album", genre: "Indie Rock", musicDetails: ["bpm": "72", "danceability": "80", "vocals": "instrumental"])
        let plan = SmartLibrarySearch.parse("indie danceable slow instrumental", phrases: Dictionary(uniqueKeysWithValues: SmartLibrarySearch.phrases.map { ($0, $0) }))
        XCTAssertTrue(SmartLibrarySearch.shared.matches(song, plan: plan))
        var unknown = song; unknown.musicDetails = nil
        XCTAssertFalse(SmartLibrarySearch.shared.matches(unknown, plan: plan))
        XCTAssertFalse(SmartLibrarySearch.shared.matches(song, plan: .init(text: "", filters: ["videos only"])))
    }
}

private struct SmartSearchLyricsFixture: LyricsSearchRepository {
    let texts: [String: String]
    func loadLyrics(forMediaPath path: String) async throws -> String? { texts[path] }
    func loadLyricsForSearch(forMediaPaths paths: [String]) async throws -> [String: String] { texts.filter { paths.contains($0.key) } }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws { }
    func deleteLyrics(forMediaPath path: String) async throws { }
}

private actor RecoveringSmartSearchLyricsFixture: LyricsSearchRepository {
    private var failing = false
    private(set) var searchCount = 0
    let path: String
    init(path: String) { self.path = path }
    func setFailing(_ value: Bool) { failing = value }
    func loadLyrics(forMediaPath path: String) async throws -> String? { "Lyrics" }
    func loadLyricsForSearch(forMediaPaths paths: [String]) async throws -> [String: String] {
        searchCount += 1
        if failing { throw MissingLyricsTestError.unavailable }
        return [path: "Lyrics"]
    }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws { }
    func deleteLyrics(forMediaPath path: String) async throws { }
}

extension SmartLibrarySearchTests {
    @MainActor func testTemporaryLyricsReadFailurePreservesSnapshotAndRetries() async {
        let song = FileInfo(id: "/smart-test/retry.mp3", isDirectory: false, displayName: "Retry")
        let index = SmartLibrarySearch()
        let repository = RecoveringSmartSearchLyricsFixture(path: song.id)
        let first = expectation(forNotification: .medioSmartSearchDidChange, object: index)
        index.rebuild(songs: [song], repository: repository)
        await fulfillment(of: [first], timeout: 3)
        XCTAssertTrue(index.matches(song, plan: .init(text: "", filters: ["with lyrics"])))

        await repository.setFailing(true)
        let failed = expectation(forNotification: .medioSmartSearchDidChange, object: index)
        index.rebuild(songs: [song], repository: repository)
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertTrue(index.matches(song, plan: .init(text: "", filters: ["with lyrics"])))

        await repository.setFailing(false)
        let recovered = expectation(forNotification: .medioSmartSearchDidChange, object: index)
        index.rebuild(songs: [song], repository: repository, refreshLyrics: false)
        await fulfillment(of: [recovered], timeout: 3)
        let count = await repository.searchCount
        XCTAssertEqual(count, 3, "Failed reads must remain pending for a later rebuild")
    }

    @MainActor func testInactiveSearchDefersWorkUntilReactivated() async throws {
        let song = FileInfo(id: "/smart-test/inactive.mp3", isDirectory: false, displayName: "Inactive")
        let index = SmartLibrarySearch()
        let repository = RecoveringSmartSearchLyricsFixture(path: song.id)
        index.setActive(false)
        index.rebuild(songs: [song], repository: repository)
        try await Task.sleep(nanoseconds: 450_000_000)
        let inactiveCount = await repository.searchCount
        XCTAssertEqual(inactiveCount, 0)
        index.setActive(true)
        let ready = expectation(forNotification: .medioSmartSearchDidChange, object: index)
        index.rebuild(songs: [song], repository: repository, refreshLyrics: false)
        await fulfillment(of: [ready], timeout: 3)
        let activeCount = await repository.searchCount
        XCTAssertEqual(activeCount, 1)
        XCTAssertTrue(index.matches(song, plan: .init(text: "", filters: ["with lyrics"])))
    }

    @MainActor func testLyricsFiltersUseIndexedAvailabilityAndTextTogether() async {
        let song = FileInfo(id: "/smart-test/lyrics.mp3", isDirectory: false, displayName: "Night", author: "Alex", album: "Album")
        let other = FileInfo(id: "/smart-test/none.mp3", isDirectory: false, displayName: "Day", author: "Alex", album: "Album")
        let index = SmartLibrarySearch()
        let ready = expectation(forNotification: .medioSmartSearchDidChange, object: index)
        let repository = SmartSearchLyricsFixture(texts: [song.id: "[00:00]Hello"])
        index.rebuild(songs: [song, other], repository: repository)
        // A tag update during initial indexing must not drop the pending lyrics scan.
        index.rebuild(songs: [song, other], repository: repository, refreshLyrics: false)
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertTrue(index.matches(song, plan: .init(text: "alex", filters: ["with lyrics"])))
        XCTAssertFalse(index.matches(other, plan: .init(text: "alex", filters: ["with lyrics"])))
        XCTAssertTrue(index.matches(other, plan: .init(text: "", filters: ["without lyrics"])))
        XCTAssertFalse(index.matches(song, plan: .init(text: "", filters: ["without lyrics"])))
    }
    @MainActor func testTypingWaitsBeforeFiltering() async {
        let library = LibraryStore()
        library.librarySongs = [FileInfo(id: "/a.mp3", isDirectory: false, displayName: "Alpha", author: nil, album: nil), FileInfo(id: "/b.mp3", isDirectory: false, displayName: "Beta", author: nil, album: nil)]
        let vm = LibraryViewModel(libraryStore: library, playbackService: InMemoryPlaybackService(store: PlaybackStore()))
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(vm.filteredSongs.count, 2)
        vm.query = "b"; vm.query = "be"; vm.query = "beta"
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(vm.filteredSongs.count, 2, "Typing must not trigger immediate filtering")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(vm.filteredSongs.map(\.displayName), ["Beta"])
    }
}

extension VocalMixTests {
    func testIdleCacheTrimmingKeepsTheActiveMixFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = ["a", "b", "c"].map { root.appendingPathComponent(String(repeating: $0, count: 64)) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("vocals.caf")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 300 * 1_048_576)
            try handle.close()
        }
        await VocalSeparator(directory: root).trimCache(keeping: folders[0], protected: [folders[1]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[1].path), "Preparing another song must not delete stems used by the player")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[2].path))
    }
}


extension VocalMixTests {
    func testChunkCheckpointSurvivesReloadAndRejectsTruncatedOrInvalidAudio() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let samples: [Float] = [0.2, -0.4, 0, 0.125, -0.5, 0.75]
        try VocalChunkCheckpoint.save(samples, to: url)
        XCTAssertEqual(VocalChunkCheckpoint.load(from: url, sampleCount: 6), samples)
        XCTAssertNil(VocalChunkCheckpoint.load(from: url, sampleCount: 8))
        try Data([0, 1, 2]).write(to: url)
        XCTAssertNil(VocalChunkCheckpoint.load(from: url, sampleCount: 6))
        XCTAssertThrowsError(try VocalChunkCheckpoint.save([.nan], to: url))
    }
    func testOnlyCompletedStemsAreReusableAndSourceChangesInvalidateCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        pcm.frameLength = pcm.frameCapacity
        for c in 0..<2 { for f in 0..<Int(pcm.frameLength) { pcm.floatChannelData![c][f] = 0 } }
        func writeAudio(_ url: URL) throws {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: pcm)
        }
        try writeAudio(source)
        let attributes = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let identity = "\(source.path)|\(attributes.fileSize ?? 0)|\(attributes.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(VocalSeparator.revision)"
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stems = VocalStems(directory: folder)
        try writeAudio(stems.vocals); try writeAudio(stems.music)
        let separator = VocalSeparator(directory: root)
        let incomplete = await separator.cachedStems(source: source)
        XCTAssertNil(incomplete, "An interrupted output must never be installed in the player")
        try Data().write(to: folder.appendingPathComponent("complete"))
        let cached = await separator.cachedStems(source: source)
        XCTAssertEqual(cached?.directory, folder)
        let prepared = try await separator.prepare(source: source) { _, _ in XCTFail("Cached stems require no decoding or model inference") }
        XCTAssertEqual(prepared.directory, folder)
        let player = AudioPlaybackService()
        await player.setQueue([MediaItem(id: source.path, title: "Cached", isVideo: false)], startAt: 0)
        let mix = VocalMixController()
        mix.vocalLevel = 0.3; mix.musicLevel = 0
        mix.restoreCached(path: source.path, player: player, separator: separator)
        for _ in 0..<80 where mix.preparedPath != source.path { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertTrue(player.hasVocalMix(path: source.path))
        XCTAssertEqual(mix.preparedPath, source.path)
        XCTAssertFalse(mix.preparing, "Reconnecting a saved mix must not start separation")
        let parameters = try XCTUnwrap(player.videoPlayer.currentItem?.audioMix?.inputParameters)
        for (index, expected) in [Float(0.3), Float(0)].enumerated() {
            var start: Float = -1, end: Float = -1; var range = CMTimeRange.zero
            XCTAssertTrue(parameters[index].getVolumeRamp(for: .zero, startVolume: &start, endVolume: &end, timeRange: &range))
            XCTAssertEqual(start, expected, accuracy: 0.001)
        }
        await player.pause()
        try Data([1, 2, 3, 4]).write(to: source)
        let changed = await separator.cachedStems(source: source)
        XCTAssertNil(changed)
    }
}


extension ModularPlayerTests {
    func testFreePlacementKeepsGapsAndResizedControlsAcrossReload() {
        withPreferences { defaults in
            let layout = PlayerLayoutStore(preferences: defaults)
            XCTAssertEqual(layout.tiles.first(where: { $0.control == .title })?.width, 3)
            XCTAssertTrue(layout.place(PlayerControl.lyrics.id, column: 3, row: 12))
            XCTAssertTrue(layout.resize(.seek, width: 2, height: 1))
            layout.add(.vocals)
            XCTAssertTrue(layout.resize(.vocals, width: 1, height: 2))
            layout.remove(.artwork)
            layout.finishEditing()
            let restored = PlayerLayoutStore(preferences: defaults)
            let lyricPosition = PlayerLayoutStore.placements(restored.tiles).first { $0.id == PlayerControl.lyrics.id }
            XCTAssertEqual(lyricPosition?.column, 3); XCTAssertEqual(lyricPosition?.row, 12)
            XCTAssertEqual(restored.tiles.first(where: { $0.control == .seek })?.width, 2)
            XCTAssertEqual(restored.tiles.first(where: { $0.control == .vocals })?.height, 2)
            XCTAssertEqual(restored.tiles.first(where: { $0.control == .title })?.row, 5, "Removal preserves empty cells instead of collapsing the layout")
            XCTAssertFalse(layout.place(PlayerControl.playPause.id, column: 3, row: 0))
            XCTAssertFalse(layout.resize(.seek, width: 1, height: 2))
        }
    }
    func testFreePlacementSwapsOccupiedCellsAndRejectsOverlappingMultipleControls() {
        withPreferences { defaults in
            let layout = PlayerLayoutStore(preferences: defaults)
            let initial = PlayerLayoutStore.placements(layout.tiles)
            let previous = initial.first { $0.tile.control == .previous }!
            let next = initial.first { $0.tile.control == .next }!
            XCTAssertTrue(layout.place(PlayerControl.previous.id, column: next.column, row: next.row))
            XCTAssertEqual(layout.tiles.first(where: { $0.control == .next })?.column, previous.column)
            XCTAssertEqual(layout.tiles.first(where: { $0.control == .next })?.row, previous.row)
            XCTAssertEqual(layout.tiles.first(where: { $0.control == .previous })?.column, next.column)
            XCTAssertEqual(layout.tiles.first(where: { $0.control == .previous })?.row, next.row)

            let occupied = PlayerLayoutStore.placements(layout.tiles)
            let shuffle = occupied.first { $0.tile.control == .shuffle }!
            let repeatMode = occupied.first { $0.tile.control == .repeatMode }!
            XCTAssertEqual(shuffle.row, repeatMode.row)
            XCTAssertEqual(shuffle.column + shuffle.tile.width, repeatMode.column,
                           "The two-wide play control must collide with both adjacent controls")
            let before = layout.tiles
            XCTAssertFalse(layout.place(PlayerControl.playPause.id, column: shuffle.column, row: shuffle.row))
            XCTAssertEqual(layout.tiles, before)
            for width in 2...4 { XCTAssertTrue(layout.resize(.volume, width: width, height: 1)) }
            XCTAssertTrue(layout.resize(.volume, width: 1, height: 2))
        }
    }
}


extension VocalMixTests {
    func testCurrentSongIsPreparedBeforeUpcomingSongsWithoutDuplicates() {
        XCTAssertEqual(VocalPreparationPlan.prioritizedPaths(current: "playing", queued: ["next", "playing", "next", "last"]), ["playing", "next", "last"])
        XCTAssertEqual(VocalPreparationPlan.prioritizedPaths(current: nil, queued: ["next", "next"]), ["next"])
    }
}


extension SmartLibrarySearchTests {
    func testUnplayedSongsMatchLyricsTagsAndFilenames() {
        let tagged = FileInfo(id: "/unplayed/001.mp3", isDirectory: false, displayName: "Night Drive", author: "Alex", album: "Blue")
        let named = FileInfo(id: "/unplayed/002.mp3", isDirectory: false, displayName: "Morning", author: "Sam", album: nil)
        let plain = FileInfo(id: "/unplayed/003.mp3", isDirectory: false, displayName: "Sunrise", author: nil, album: nil)
        let absent = FileInfo(id: "/unplayed/004.mp3", isDirectory: false, displayName: "Silent", author: nil, album: nil)
        let texts: [URL: String] = [
            URL(fileURLWithPath: "/lyrics/imported.lrc"): "[ti:Night Drive]\n[ar:Alex]\n[al:Blue]\n[00:01]Driving home",
            URL(fileURLWithPath: "/lyrics/Sam - Morning.lrc"): "[00:00]Good morning",
            URL(fileURLWithPath: "/lyrics/Sunrise.txt"): "Here comes the sun"
        ]
        let result = FileLyricsRepository().matchSearchLyrics(songs: [tagged, named, plain, absent], textsByURL: texts)
        XCTAssertEqual(Set(result.keys), Set([tagged.id, named.id, plain.id]))
        XCTAssertEqual(result[named.id], texts[URL(fileURLWithPath: "/lyrics/Sam - Morning.lrc")])
    }
}

extension ModularPlayerTests {
    func testQueueAndLiveLyricsCanBeAddedAndPersisted() {
        let suite = "player-lyrics-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let layout = PlayerLayoutStore(preferences: preferences)
        layout.remove(.queue); layout.add(.queue); layout.add(.lyricsPreview)
        let restored = PlayerLayoutStore(preferences: preferences)
        XCTAssertTrue(restored.tiles.contains { $0.control == .queue })
        let lyrics = restored.tiles.first { $0.control == .lyricsPreview }
        XCTAssertEqual(lyrics?.width, 4); XCTAssertEqual(lyrics?.height, 2)
    }
}


@MainActor final class PlayerOptionsRegressionTests: XCTestCase {
    func testAppleWidgetExposesOnlySelectedTransportControls() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "medio.widget.transport")
        defer { if let previous { defaults.set(previous, forKey: "medio.widget.transport") } else { defaults.removeObject(forKey: "medio.widget.transport") } }
        let remote = MedioRemoteCommandsService()
        defer { remote.disconnect() }
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let item = MediaItem(id: "/widget-current.mp3", title: "Current", isVideo: false)
        store.queue = [item, MediaItem(id: "/widget-next.mp3", title: "Next", isVideo: false)]
        store.nowPlaying = item
        store.playback = PlaybackState(durationMs: 180_000, queueIndex: 0)
        defaults.set("seconds", forKey: "medio.widget.transport")
        remote.connect(playbackService: service, playbackStore: store)
        let center = MPRemoteCommandCenter.shared()
        XCTAssertTrue(center.skipForwardCommand.isEnabled)
        XCTAssertTrue(center.skipBackwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertEqual(center.skipForwardCommand.preferredIntervals, [15])
        defaults.set("tracks", forKey: "medio.widget.transport")
        remote.connect(playbackService: service, playbackStore: store)
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        XCTAssertTrue(center.previousTrackCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
    }
    func testTranslatedLyricsCachePreservesLineIndicesAndLanguage() {
        let source = [UUID().uuidString, "Second line"]
        let key = LyricsTranslationState.cacheKey(lines: source, target: "de")
        defer {
            if let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("Medio/LyricsTranslations/" + key + ".json"))
            }
        }
        let state = LyricsTranslationState()
        XCTAssertFalse(state.load(key: key))
        state.lines = [0: "Erste Zeile", 1: "Zweite Zeile"]; state.save()
        let restored = LyricsTranslationState()
        XCTAssertTrue(restored.load(key: key))
        XCTAssertEqual(restored.lines[1], "Zweite Zeile")
        XCTAssertNotEqual(key, LyricsTranslationState.cacheKey(lines: source, target: "fr"))
        XCTAssertNotEqual(key, LyricsTranslationState.cacheKey(lines: ["Changed line"], target: "de"))
    }
}


extension PlayerOptionsRegressionTests {
    func testLyricsTranslationPreservesTimingIndicesAndSkipsSameLanguage() {
        let source = ["When the morning comes we will sing together", "⟪pause:2000⟫", "The sun is shining and the birds are singing", " "]
        let requests = LyricsTranslationState.translatableLines(source)
        XCTAssertEqual(requests.map(\.index), [0, 2])
        XCTAssertEqual(LyricsTranslationState.passthrough(lines: source, target: "en"), [0: source[0], 2: source[2]])
        XCTAssertNil(LyricsTranslationState.passthrough(lines: source, target: "de"))
    }
}


// Library state and refresh regression coverage. Safe to append to MedioTests.swift.
private enum LibraryRegressionSourceError: Error {
    case unreadable
}

private actor LibraryRegressionScanGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class LibraryRegressionDataSource: MediaLibraryDataSource, @unchecked Sendable {
    let cachedItems: [FileInfo]?
    let outcomes: [Result<[FileInfo], LibraryRegressionSourceError>]
    let scanGate: LibraryRegressionScanGate?
    let scanStarted: XCTestExpectation?
    let cacheGate: DispatchSemaphore?
    let cacheStarted: XCTestExpectation?
    private let lock = NSLock()
    private var scans = 0

    init(
        cachedItems: [FileInfo]? = nil,
        outcomes: [Result<[FileInfo], LibraryRegressionSourceError>],
        scanGate: LibraryRegressionScanGate? = nil,
        scanStarted: XCTestExpectation? = nil,
        cacheGate: DispatchSemaphore? = nil,
        cacheStarted: XCTestExpectation? = nil
    ) {
        precondition(!outcomes.isEmpty)
        self.cachedItems = cachedItems
        self.outcomes = outcomes
        self.scanGate = scanGate
        self.scanStarted = scanStarted
        self.cacheGate = cacheGate
        self.cacheStarted = cacheStarted
    }

    var scanCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scans
    }

    func loadCachedItems() -> [FileInfo]? {
        cacheStarted?.fulfill()
        cacheGate?.wait()
        return cachedItems
    }

    private func nextOutcome() -> Result<[FileInfo], LibraryRegressionSourceError> {
        lock.lock()
        defer { lock.unlock() }
        let index = min(scans, outcomes.count - 1)
        scans += 1
        return outcomes[index]
    }

    func scanAndCacheItems() async throws -> [FileInfo] {
        let outcome = nextOutcome()
        scanStarted?.fulfill()
        if let scanGate { await scanGate.wait() }
        return try outcome.get()
    }
}

@MainActor
final class LibraryRefreshStateRegressionTests: XCTestCase {
    private func song(_ title: String) throws -> FileInfo {
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        return FileInfo(
            id: documents.appendingPathComponent("Regression-\(title)-\(UUID().uuidString).mp3").path,
            isDirectory: false,
            displayName: title,
            author: "Regression Artist",
            album: "Regression Album"
        )
    }

    func testCachedEmptySnapshotWaitsForVerificationBeforeReportingEmpty() async {
        let source = LibraryRegressionDataSource(cachedItems: [], outcomes: [.success([])])
        let scan = ScanLibraryUseCase(dataSource: source)
        let store = LibraryStore()
        XCTAssertEqual(store.loadState, .loading)
        XCTAssertFalse(store.hasLoadedSnapshot)

        await store.loadOnLaunch(dataSource: source, scanUseCase: scan)

        XCTAssertEqual(source.scanCount, 0)
        XCTAssertTrue(store.hasLoadedSnapshot)
        XCTAssertTrue(store.loadedCachedSnapshotOnLaunch)
        XCTAssertEqual(store.loadState, .loading)
        XCTAssertFalse(store.isLoading)

        await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 3_600)

        XCTAssertEqual(source.scanCount, 1)
        XCTAssertEqual(store.loadState, .empty)
        XCTAssertFalse(store.loadedCachedSnapshotOnLaunch)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.loadingProgress)
    }

    func testFailedUpdateRetainsCachedRowsAndOffersFailureState() async throws {
        let cached = try song("Cached")
        let started = expectation(description: "Update started with cached rows available")
        let gate = LibraryRegressionScanGate()
        let source = LibraryRegressionDataSource(cachedItems: [cached], outcomes: [.failure(.unreadable)], scanGate: gate, scanStarted: started)
        let scan = ScanLibraryUseCase(dataSource: source)
        let store = LibraryStore()
        await store.loadOnLaunch(dataSource: source, scanUseCase: scan)
        let update = Task { await store.refresh(scanUseCase: scan) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(store.loadState, .updating)
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.homeItems.map(\.id), [cached.id])
        await gate.open()
        await update.value

        XCTAssertEqual(store.homeItems.map(\.id), [cached.id])
        XCTAssertEqual(store.librarySongs.map(\.id), [cached.id])
        XCTAssertTrue(store.hasLoadedSnapshot)
        XCTAssertEqual(store.loadState, .failed)
        XCTAssertNotNil(store.lastStorageScanError)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.loadingProgress)
    }

    func testConcurrentLifecycleRefreshesWaitForOneSharedScan() async throws {
        let fresh = try song("Fresh")
        let started = expectation(description: "Underlying scan started")
        let secondStarted = expectation(description: "Second lifecycle refresh started")
        let gate = LibraryRegressionScanGate()
        let source = LibraryRegressionDataSource(outcomes: [.success([fresh])], scanGate: gate, scanStarted: started)
        let scan = ScanLibraryUseCase(dataSource: source)
        let store = LibraryStore()
        let first = Task { await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 60) }
        await fulfillment(of: [started], timeout: 2)
        var secondFinished = false
        let second = Task {
            secondStarted.fulfill()
            await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 60)
            secondFinished = true
        }
        await fulfillment(of: [secondStarted], timeout: 2)
        XCTAssertFalse(secondFinished, "A coalesced caller must await completion, not return while data is still loading")
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(source.scanCount, 1)

        await gate.open()
        await first.value
        await second.value

        XCTAssertTrue(secondFinished)
        XCTAssertEqual(source.scanCount, 1)
        XCTAssertEqual(store.homeItems.map(\.id), [fresh.id])
        XCTAssertEqual(store.loadState, .ready)
        XCTAssertFalse(store.isLoading)
    }

    func testSuccessfulLifecycleRefreshIsThrottledButZeroIntervalForcesVerification() async throws {
        let fresh = try song("Fresh")
        let source = LibraryRegressionDataSource(outcomes: [.success([fresh])])
        let scan = ScanLibraryUseCase(dataSource: source)
        let store = LibraryStore()

        await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 3_600)
        await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 3_600)
        XCTAssertEqual(source.scanCount, 1)

        await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 0)
        XCTAssertEqual(source.scanCount, 2)
        XCTAssertEqual(store.loadState, .ready)
    }

    func testFailureBypassesRecentSuccessThrottleOnNextLifecycleRefresh() async throws {
        let fresh = try song("Recovered")
        let source = LibraryRegressionDataSource(outcomes: [.success([fresh]), .failure(.unreadable), .success([fresh])])
        let scan = ScanLibraryUseCase(dataSource: source)
        let store = LibraryStore()
        await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 3_600)
        await store.refresh(scanUseCase: scan)
        XCTAssertEqual(store.loadState, .failed)
        XCTAssertEqual(source.scanCount, 2)
        XCTAssertEqual(store.homeItems.map(\.id), [fresh.id])

        await store.refreshIfNeeded(scanUseCase: scan, minimumInterval: 3_600)

        XCTAssertEqual(source.scanCount, 3)
        XCTAssertEqual(store.loadState, .ready)
        XCTAssertNil(store.lastStorageScanError)
        XCTAssertFalse(store.isLoading)
    }

    func testDelayedLaunchCacheCannotOverwriteNewerRefresh() async throws {
        let cached = try song("Stale Cache")
        let fresh = try song("Current")
        let cacheStarted = expectation(description: "Cache read started")
        let cacheGate = DispatchSemaphore(value: 0)
        defer { cacheGate.signal() }
        let launchSource = LibraryRegressionDataSource(cachedItems: [cached], outcomes: [.success([cached])], cacheGate: cacheGate, cacheStarted: cacheStarted)
        let freshSource = LibraryRegressionDataSource(outcomes: [.success([fresh])])
        let store = LibraryStore()
        let launch = Task { await store.loadOnLaunch(dataSource: launchSource, scanUseCase: ScanLibraryUseCase(dataSource: launchSource)) }
        await fulfillment(of: [cacheStarted], timeout: 2)
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.loadState, .loading)
        XCTAssertFalse(store.hasLoadedSnapshot)

        await store.refresh(scanUseCase: ScanLibraryUseCase(dataSource: freshSource))
        cacheGate.signal()
        await launch.value

        XCTAssertEqual(store.homeItems.map(\.id), [fresh.id])
        XCTAssertEqual(store.librarySongs.map(\.id), [fresh.id])
        XCTAssertEqual(store.loadState, .ready)
        XCTAssertTrue(store.hasLoadedSnapshot)
        XCTAssertFalse(store.loadedCachedSnapshotOnLaunch)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.loadingProgress)
    }

    func testInitialScanFailureIsFailedRatherThanEmpty() async {
        let source = LibraryRegressionDataSource(outcomes: [.failure(.unreadable)])
        let store = LibraryStore()
        await store.loadOnLaunch(dataSource: source, scanUseCase: ScanLibraryUseCase(dataSource: source))

        XCTAssertEqual(store.loadState, .failed)
        XCTAssertFalse(store.hasLoadedSnapshot)
        XCTAssertTrue(store.homeItems.isEmpty)
        XCTAssertNotNil(store.lastStorageScanError)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.loadingProgress)
    }
}


@MainActor
final class NativeNowPlayingRegressionTests: XCTestCase {
    private var song: MediaItem {
        MediaItem(id: "/library/current.mp3", title: "Current Song", artist: "Artist", album: "Album", genre: "Jazz", isVideo: false)
    }

    private func snapshot(positionMs: Int = 10_000, playing: Bool = true, rate: Double = 1) -> NativeNowPlayingSnapshot {
        NativeNowPlayingSnapshot(item: song,
            playback: PlaybackState(isPlaying: playing, positionMs: positionMs, durationMs: 180_000, queueIndex: 0),
            queueCount: 2, playbackRate: rate)
    }

    func testNativeAudioMetadataContainsSystemClockAndZeroBasedQueue() {
        let playback = PlaybackState(isPlaying: true, positionMs: 13_250, durationMs: 180_000, queueIndex: 1)
        let info = NativeNowPlayingMetadata.makeInfo(item: song, playback: playback, queueCount: 3, playbackRate: 1.25)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Current Song")
        XCTAssertEqual(info[MPMediaItemPropertyArtist] as? String, "Artist")
        XCTAssertEqual(info[MPMediaItemPropertyAlbumTitle] as? String, "Album")
        XCTAssertEqual(info[MPMediaItemPropertyGenre] as? String, "Jazz")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyMediaType] as? UInt, MPNowPlayingInfoMediaType.audio.rawValue)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyIsLiveStream] as? Bool, false)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Double, 1)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.25)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 13.25)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 180)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 1)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, 3)
    }

    func testNativeVideoMetadataKeepsPauseAndUnknownDurationAccurate() {
        let video = MediaItem(id: "/library/movie.mp4", title: "Movie", isVideo: true)
        let info = NativeNowPlayingMetadata.makeInfo(item: video,
            playback: PlaybackState(positionMs: -500, durationMs: nil, queueIndex: 8), queueCount: 1)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyMediaType] as? UInt, MPNowPlayingInfoMediaType.video.rawValue)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0)
        XCTAssertNil(info[MPMediaItemPropertyPlaybackDuration], "Unknown duration must not make a local file appear to have zero length")
        XCTAssertNil(info[MPNowPlayingInfoPropertyPlaybackQueueIndex], "An invalid queue position must never reach system UI")
    }

    func testNativeMetadataClampsInvalidTimingAndRate() {
        let info = NativeNowPlayingMetadata.makeInfo(item: song,
            playback: PlaybackState(isPlaying: true, positionMs: 500_000, durationMs: 180_000),
            queueCount: 0, playbackRate: .nan)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 180)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertNil(info[MPNowPlayingInfoPropertyPlaybackQueueCount])
        let invalidDuration = NativeNowPlayingMetadata.makeInfo(item: song,
            playback: PlaybackState(durationMs: -1), queueCount: -1)
        XCTAssertNil(invalidDuration[MPMediaItemPropertyPlaybackDuration])
    }

    func testSmoothPlaybackUsesSystemClockAcrossOldFiveSecondBoundary() {
        let previous = snapshot(positionMs: 14_950)
        XCTAssertFalse(NativeNowPlayingUpdatePolicy.shouldPublish(previous: previous,
            current: snapshot(positionMs: 15_050), elapsed: 0.1))
        XCTAssertFalse(NativeNowPlayingUpdatePolicy.shouldPublish(previous: previous,
            current: snapshot(positionMs: 19_900), elapsed: 5), "Small timing jitter must not generate metadata traffic")
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: previous,
            current: snapshot(positionMs: 44_950), elapsed: 30), "Long playback still receives a bounded drift correction")
    }

    func testSeekWithinSameFiveSecondBucketPublishesImmediately() {
        let previous = snapshot(positionMs: 10_000)
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: previous,
            current: snapshot(positionMs: 12_000), elapsed: 0.1))
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: previous,
            current: snapshot(positionMs: 8_000), elapsed: 0.1))
        let paused = snapshot(positionMs: 10_000, playing: false, rate: 0)
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: paused,
            current: snapshot(positionMs: 10_001, playing: false, rate: 0), elapsed: 0.1), "Even short paused scrubs must reach the system")
    }

    func testRateChangesAndQueueEditsPublishWhileFastPlaybackDoesNotPoll() {
        let normal = snapshot()
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: normal,
            current: snapshot(rate: 2), elapsed: 0))
        XCTAssertFalse(NativeNowPlayingUpdatePolicy.shouldPublish(previous: snapshot(rate: 2),
            current: snapshot(positionMs: 10_200, rate: 2), elapsed: 0.1))
        let queueEdit = NativeNowPlayingSnapshot(item: song, playback: normal.playback, queueCount: 3)
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: normal, current: queueEdit, elapsed: 0))
        let cleared = NativeNowPlayingSnapshot(item: nil, playback: PlaybackState(), queueCount: 0)
        XCTAssertTrue(NativeNowPlayingUpdatePolicy.shouldPublish(previous: normal, current: cleared, elapsed: 0))
        XCTAssertFalse(NativeNowPlayingUpdatePolicy.shouldPublish(previous: cleared, current: cleared, elapsed: 40))
    }

    func testRemoteScrubbingRejectsNonfiniteAndOverflowPositions() {
        for value in [Double.nan, .infinity, -.infinity, -0.001, Double.greatestFiniteMagnitude, Double(Int.max)] {
            XCTAssertNil(NativeNowPlayingMetadata.seekPositionMs(seconds: value, durationMs: nil))
        }
        XCTAssertEqual(NativeNowPlayingMetadata.seekPositionMs(seconds: 1.25, durationMs: nil), 1_250)
        XCTAssertEqual(NativeNowPlayingMetadata.seekPositionMs(seconds: 42.5, durationMs: 30_000), 30_000)
        XCTAssertEqual(NativeNowPlayingMetadata.seekPositionMs(seconds: 0, durationMs: nil), 0)
        XCTAssertEqual(NativeNowPlayingMetadata.seekPositionMs(seconds: 1.25, durationMs: -1), 1_250)
    }

    func testRemoteAvailabilityFollowsContentSeekabilityAndQueueBoundary() {
        let empty = NativeRemoteCommandAvailability(item: nil, playback: PlaybackState(), queueCount: 0)
        XCTAssertFalse(empty.hasItem)
        XCTAssertFalse(empty.canSeek)
        XCTAssertFalse(empty.canSkipNext)
        let unknownDuration = NativeRemoteCommandAvailability(item: song, playback: PlaybackState(), queueCount: 1)
        XCTAssertTrue(unknownDuration.hasItem)
        XCTAssertFalse(unknownDuration.canSeek)
        XCTAssertFalse(unknownDuration.canSkipNext)
        var playback = PlaybackState(durationMs: 180_000, queueIndex: 0)
        let first = NativeRemoteCommandAvailability(item: song, playback: playback, queueCount: 2)
        XCTAssertTrue(first.canSeek)
        XCTAssertTrue(first.canSkipNext)
        playback.queueIndex = 1
        XCTAssertFalse(NativeRemoteCommandAvailability(item: song, playback: playback, queueCount: 2).canSkipNext)
        playback.repeatMode = .all
        XCTAssertTrue(NativeRemoteCommandAvailability(item: song, playback: playback, queueCount: 2).canSkipNext)
        playback.repeatMode = .off
        XCTAssertFalse(NativeRemoteCommandAvailability(item: song, playback: playback, queueCount: Int.min).canSkipNext)
    }
}


// Query state regression coverage. Safe to append to MedioTests.swift.

private enum SearchStateControlledLyricsError: Error { case unavailable }

private actor SearchStateControlledLyricsRepository: LyricsSearchRepository {
    private let started: XCTestExpectation
    private var pending: [CheckedContinuation<[String: String], Error>] = []

    init(started: XCTestExpectation) { self.started = started }
    func loadLyrics(forMediaPath path: String) async throws -> String? { nil }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {}
    func deleteLyrics(forMediaPath path: String) async throws {}

    func loadLyricsForSearch(forMediaPaths paths: [String]) async throws -> [String: String] {
        started.fulfill()
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }

    func finishAll(_ result: Result<[String: String], SearchStateControlledLyricsError>) {
        let requests = pending
        pending.removeAll()
        for request in requests {
            switch result {
            case .success(let value): request.resume(returning: value)
            case .failure(let error): request.resume(throwing: error)
            }
        }
    }
}

@MainActor
final class SearchLoadingStateRegressionTests: XCTestCase {
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let library: LibraryStore
        let songs: [FileInfo]
        let settings: SettingsStore
        let playback: InMemoryPlaybackService
    }

    private func makeFixture() throws -> Fixture {
        let suite = "MedioTests.searchLoadingState." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefix = "/library/query-state-" + UUID().uuidString
        let songs = [
            FileInfo(id: prefix + "/alpha.mp3", isDirectory: false, displayName: "Alpha", author: "Test Artist", album: "Test Album"),
            FileInfo(id: prefix + "/beta.mp3", isDirectory: false, displayName: "Beta", author: "Test Artist", album: "Test Album")
        ]
        let library = LibraryStore()
        library.allItems = songs
        library.homeItems = songs
        library.librarySongs = songs
        library.albums = [ShadowAlbum(name: "Test Album", songs: songs)]
        library.artists = [ShadowArtist(name: "Test Artist", songs: songs)]
        let settings = SettingsStore(defaults: defaults)
        settings.priorityFoldersCount = 0
        settings.homeSortBy = .name
        settings.homeSortAscending = true
        return Fixture(suite: suite, defaults: defaults, library: library, songs: songs, settings: settings, playback: InMemoryPlaybackService(store: PlaybackStore()))
    }

    private func waitForState(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
    }

    func testHomeMarksFilteringImmediatelyAndRestoresRowsAfterClearingUnmatchedQuery() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let vm = HomeViewModel(collectionStore: CollectionStore(defaults: fixture.defaults), libraryStore: fixture.library, playbackService: fixture.playback, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("populated home") { !vm.isFiltering && Set(vm.filteredItems.map(\.id)) == expected }

        vm.query = "unmatched-" + UUID().uuidString
        XCTAssertTrue(vm.isFiltering, "Loading must be visible synchronously, before the query debounce fires")
        XCTAssertEqual(Set(vm.filteredItems.map(\.id)), expected, "Keep existing rows while waiting for the new query")
        try await waitForState("settled unmatched home query") { !vm.isFiltering && vm.filteredItems.isEmpty }

        vm.query = ""
        XCTAssertTrue(vm.isFiltering, "Clearing an unmatched query must not show a false empty-library state")
        XCTAssertTrue(vm.filteredItems.isEmpty)
        try await waitForState("restored home rows") { !vm.isFiltering && Set(vm.filteredItems.map(\.id)) == expected }
        XCTAssertFalse(vm.isFiltering, "The loading state must settle after the final result")
    }

    func testLibraryMarksFilteringImmediatelyAndRestoresAllSectionsAfterClearingQuery() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let vm = LibraryViewModel(libraryStore: fixture.library, playbackService: fixture.playback, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("populated library") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }

        vm.query = "unmatched-" + UUID().uuidString
        XCTAssertTrue(vm.isFiltering)
        XCTAssertEqual(Set(vm.filteredSongs.map(\.id)), expected)
        try await waitForState("settled unmatched library query") {
            !vm.isFiltering && vm.filteredSongs.isEmpty && vm.filteredAlbums.isEmpty && vm.filteredArtists.isEmpty
        }

        vm.query = ""
        XCTAssertTrue(vm.isFiltering, "The debounce interval is still a pending search, not an empty library")
        try await waitForState("restored library sections") {
            !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected
                && vm.filteredAlbums.map(\.name) == ["Test Album"] && vm.filteredArtists.map(\.name) == ["Test Artist"]
        }
        XCTAssertFalse(vm.isFiltering)
    }

    func testSearchClearingUnmatchedQueryAndLyricsOnlyMatchBothSettle() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let lyrics = StubLyricsRepository(lyricsByPath: [fixture.songs[0].id: "[00:00.00]A luminous chorus appears"])
        let vm = SearchSongsViewModel(libraryStore: fixture.library, playbackService: fixture.playback, lyricsRepository: lyrics, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("populated search") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }

        vm.query = "unmatched-" + UUID().uuidString
        XCTAssertTrue(vm.isFiltering)
        XCTAssertEqual(Set(vm.filteredSongs.map(\.id)), expected)
        try await waitForState("settled unmatched search") {
            !vm.isFiltering && vm.filteredSongs.isEmpty && vm.filteredAlbums.isEmpty && vm.filteredArtists.isEmpty
        }

        vm.query = ""
        XCTAssertTrue(vm.isFiltering, "Clearing an unsuccessful query must immediately enter a pending state")
        try await waitForState("restored search rows") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }
        XCTAssertTrue(vm.lyricMatches.isEmpty)

        vm.query = "luminous"
        XCTAssertTrue(vm.isFiltering)
        try await waitForState("lyrics-only search and song filtering completion") {
            !vm.isFiltering && vm.filteredSongs.map(\.id) == [fixture.songs[0].id]
                && vm.lyricMatches[fixture.songs[0].id]?.query == "luminous"
        }

        vm.query = ""
        XCTAssertTrue(vm.isFiltering)
        try await waitForState("restored rows after lyrics-only search") {
            !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected && vm.lyricMatches.isEmpty
        }
        XCTAssertFalse(vm.isFiltering, "Metadata and lyric song filtering flags must both finish")
    }

    func testRapidSearchQueryChangesCannotLeaveFilteringStuck() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let vm = SearchSongsViewModel(libraryStore: fixture.library, playbackService: fixture.playback, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("initial search rows") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }

        vm.query = "alpha"
        XCTAssertTrue(vm.isFiltering)
        vm.query = "unmatched-" + UUID().uuidString
        XCTAssertTrue(vm.isFiltering)
        vm.query = ""
        XCTAssertTrue(vm.isFiltering)

        try await waitForState("latest query after rapid edits") {
            !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected
        }
        XCTAssertEqual(vm.query, "")
        XCTAssertFalse(vm.isFiltering)
    }
    func testSearchRemainsLoadingUntilDelayedLyricsMatchingFinishes() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let started = expectation(description: "Lyrics search started")
        started.assertForOverFulfill = false
        let repository = SearchStateControlledLyricsRepository(started: started)
        let vm = SearchSongsViewModel(libraryStore: fixture.library, playbackService: fixture.playback, lyricsRepository: repository, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("initial rows before delayed lyrics") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }

        vm.query = "luminous"
        XCTAssertTrue(vm.isFiltering)
        await fulfillment(of: [started], timeout: 2)
        try await waitForState("metadata search completing without a text match") { vm.filteredSongs.isEmpty }
        XCTAssertTrue(vm.isFiltering, "No Matching Files must wait for the outstanding lyrics search")

        await repository.finishAll(.success([fixture.songs[0].id: "[00:00.00]A luminous chorus appears"]))
        try await waitForState("delayed lyric match and aggregate loading completion") {
            !vm.isFiltering && vm.filteredSongs.map(\.id) == [fixture.songs[0].id]
                && vm.lyricMatches[fixture.songs[0].id]?.query == "luminous"
        }
    }

    func testCancelledOldLyricsCompletionCannotClearNewQueryPendingState() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let started = expectation(description: "Old lyrics search started")
        started.assertForOverFulfill = false
        let repository = SearchStateControlledLyricsRepository(started: started)
        let vm = SearchSongsViewModel(libraryStore: fixture.library, playbackService: fixture.playback, lyricsRepository: repository, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("initial rows before cancelled lyrics") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }
        vm.query = "abandoned-query"
        await fulfillment(of: [started], timeout: 2)
        try await waitForState("old query metadata clearing") { vm.filteredSongs.isEmpty }

        var falseEmptyTransitions = 0
        let observation = vm.$isFiltering.dropFirst().sink { filtering in
            if !filtering && vm.query.isEmpty && vm.filteredSongs.isEmpty { falseEmptyTransitions += 1 }
        }
        defer { observation.cancel() }
        vm.query = ""
        XCTAssertTrue(vm.isFiltering)
        await repository.finishAll(.success([:]))
        try await waitForState("latest query after the old lyric request finishes") {
            !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected
        }
        XCTAssertEqual(falseEmptyTransitions, 0, "Old request cancellation must not expose a false empty library during the new debounce window")
        XCTAssertTrue(vm.lyricMatches.isEmpty)
    }

    func testLyricsLoadFailureClearsAggregateFilteringState() async throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let started = expectation(description: "Failing lyrics search started")
        started.assertForOverFulfill = false
        let repository = SearchStateControlledLyricsRepository(started: started)
        let vm = SearchSongsViewModel(libraryStore: fixture.library, playbackService: fixture.playback, lyricsRepository: repository, settingsStore: fixture.settings)
        let expected = Set(fixture.songs.map(\.id))
        try await waitForState("initial rows before failed lyrics") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }
        vm.query = "unmatched-query"
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(vm.isFiltering)
        await repository.finishAll(.failure(.unavailable))
        try await waitForState("search settled after lyrics failure") { !vm.isFiltering && vm.filteredSongs.isEmpty }

        vm.query = ""
        XCTAssertTrue(vm.isFiltering)
        try await waitForState("restored rows after lyrics failure") { !vm.isFiltering && Set(vm.filteredSongs.map(\.id)) == expected }
    }

}

// Scope, ranking, and saved lyric-content search share the same contract across entry points.
private actor ScopedSearchLyricsFixture: LyricsSearchRepository {
    private var texts: [String: String]
    init(texts: [String: String] = [:]) { self.texts = texts }
    func loadLyrics(forMediaPath path: String) async throws -> String? { texts[path] }
    func loadLyricsForSearch(forMediaPaths paths: [String]) async throws -> [String: String] {
        let requested = Set(paths)
        return texts.filter { requested.contains($0.key) }
    }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws { texts[path] = lrc }
    func deleteLyrics(forMediaPath path: String) async throws { texts.removeValue(forKey: path) }
}

@MainActor
final class ScopedSearchRegressionTests: XCTestCase {
    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: @MainActor () -> Bool
    ) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Scoped search did not settle", file: file, line: line)
    }

    private func makeLibrary(_ songs: [FileInfo]) -> LibraryStore {
        let library = LibraryStore()
        library.librarySongs = songs
        library.albums = Dictionary(grouping: songs, by: { $0.album ?? "Unknown Album" })
            .map { ShadowAlbum(name: $0.key, songs: $0.value) }
        library.artists = Dictionary(grouping: songs, by: { $0.author ?? "Unknown Artist" })
            .map { ShadowArtist(name: $0.key, songs: $0.value) }
        return library
    }

    func testGlobalSearchRanksDirectTitlesAndOnlyPlaysVisibleSongScope() async throws {
        let indirect = FileInfo(id: "/scope/indirect.mp3", isDirectory: false, displayName: "Another Song", author: "Violet", album: "Collection")
        let direct = FileInfo(id: "/scope/direct.mp3", isDirectory: false, displayName: "Violet", author: "Other Artist", album: "Violet")
        let library = makeLibrary([indirect, direct])
        let playback = PlaybackStore()
        let vm = SearchSongsViewModel(libraryStore: library, playbackService: InMemoryPlaybackService(store: playback))
        vm.query = "violet"
        vm.recompute()
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.count == 2 }
        XCTAssertEqual(vm.visibleSongs.map(\.id), [direct.id, indirect.id])
        XCTAssertNil(vm.songMatchReason(direct))
        XCTAssertEqual(vm.songMatchReason(indirect), String(localized: "Artist") + ": Violet")
        XCTAssertEqual(vm.visibleAlbums.first?.name, "Violet")
        XCTAssertEqual(vm.albumMatchReason(ShadowAlbum(name: "Collection", songs: [indirect])), String(localized: "Includes matching songs"))

        vm.scope = .artists
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.isEmpty && !vm.visibleArtists.isEmpty }
        await vm.playSong(direct)
        XCTAssertTrue(playback.queue.isEmpty, "An artist-only search must not play hidden song matches")

        vm.scope = .songs
        vm.sort = .title
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.first?.id == indirect.id }
        await vm.playSong(direct)
        XCTAssertEqual(playback.queue.map(\.id), [indirect.id, direct.id])
        XCTAssertEqual(playback.nowPlaying?.id, direct.id)
    }

    func testExplicitFiltersKeepDirectCollectionNameMatchesWithIncompleteSongTags() {
        let slow = FileInfo(id: "/scope/collections/slow.mp3", isDirectory: false, displayName: "First Track", musicDetails: ["bpm": "72"])
        let fast = FileInfo(id: "/scope/collections/fast.mp3", isDirectory: false, displayName: "Night Drive", musicDetails: ["bpm": "120"])
        let plan = SmartLibrarySearch.shared.plan("Night Drive", filters: ["slow"])
        XCTAssertTrue(SearchMatch.album(ShadowAlbum(name: "Night Drive", songs: [slow]), plan: plan))
        XCTAssertTrue(SearchMatch.artist(ShadowArtist(name: "Night Drive", songs: [slow]), plan: plan))
        XCTAssertFalse(SearchMatch.album(ShadowAlbum(name: "Night Drive", songs: [fast]), plan: plan))
        XCTAssertFalse(SearchMatch.album(ShadowAlbum(name: "Other Album", songs: [slow, fast]), plan: plan), "An indirect title match and the filter must refer to the same song")
        XCTAssertFalse(SearchMatch.artist(ShadowArtist(name: "Other Artist", songs: [slow, fast]), plan: plan))
    }

    func testTypedFilterWordsRemainLiteralAcrossSearchAndCollections() async throws {
        let named = FileInfo(id: "/scope/literal/slow.mp3", isDirectory: false, displayName: "Slow", author: "Artist", album: "Slow")
        let lowTempo = FileInfo(id: "/scope/literal/tempo.mp3", isDirectory: false, displayName: "Night Drive", author: "Artist", album: "Collection", musicDetails: ["bpm": "72"])
        let library = makeLibrary([named, lowTempo])
        let playback = InMemoryPlaybackService(store: PlaybackStore())
        let global = SearchSongsViewModel(libraryStore: library, playbackService: playback)
        global.query = "slow"
        global.recompute()
        try await waitUntil { !global.isFiltering && global.visibleSongs.map(\.id) == [named.id] }
        XCTAssertTrue(global.selectedFilters.isEmpty)
        XCTAssertEqual(global.visibleAlbums.map(\.name), ["Slow"])
        let album = AlbumViewModel(name: "Slow", libraryStore: library, playbackService: playback)
        album.query = "slow"; album.recompute()
        XCTAssertEqual(album.filtered.map(\.id), [named.id])
        let artist = ArtistViewModel(name: "Artist", libraryStore: library, playbackService: playback, listeningHistoryRepository: StubListeningHistoryRepository(sessions: []))
        artist.query = "slow"; artist.recompute()
        XCTAssertEqual(artist.filtered.map(\.id), [named.id])
    }

    func testExplicitFiltersCombineWithTextAndLyricMatchesAndSurviveEmptyQuery() async throws {
        let direct = FileInfo(id: "/scope/explicit/direct.mp3", isDirectory: false, displayName: "Moon", musicDetails: ["bpm": "72"])
        let lyricOnly = FileInfo(id: "/scope/explicit/lyrics.mp3", isDirectory: false, displayName: "Another Song", musicDetails: ["bpm": "72"])
        let tooFast = FileInfo(id: "/scope/explicit/fast.mp3", isDirectory: false, displayName: "Moon Dance", musicDetails: ["bpm": "120"])
        let repository = ScopedSearchLyricsFixture(texts: [lyricOnly.id: "We follow the moon"])
        let vm = SearchSongsViewModel(libraryStore: makeLibrary([direct, lyricOnly, tooFast]), playbackService: InMemoryPlaybackService(store: PlaybackStore()), lyricsRepository: repository)
        vm.query = "moon"
        vm.toggleFilter("slow")
        try await waitUntil { !vm.isFiltering && Set(vm.visibleSongs.map(\.id)) == [direct.id, lyricOnly.id] }
        XCTAssertEqual(vm.query, "moon", "Selecting a metadata filter must retain the typed query")
        vm.scope = .songs
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.map(\.id) == [direct.id] }
        XCTAssertTrue(vm.lyricMatches.isEmpty)
        vm.query = ""; vm.recompute()
        try await waitUntil { !vm.isFiltering && Set(vm.visibleSongs.map(\.id)) == [direct.id, lyricOnly.id] }
        vm.clearFilters()
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.count == 3 }
        vm.toggleFilter("with lyrics"); vm.toggleFilter("without lyrics")
        XCTAssertEqual(vm.selectedFilters, ["without lyrics"])
        vm.toggleFilter("music only"); vm.toggleFilter("videos only")
        XCTAssertFalse(vm.selectedFilters.contains("music only"))
        XCTAssertTrue(vm.selectedFilters.contains("videos only"))
    }

    func testGlobalSongsScopeExcludesLyricOnlyMatchesAndClearsPreviousExcerpts() async throws {
        let direct = FileInfo(id: "/scope/excerpts/title.mp3", isDirectory: false, displayName: "Luminous")
        let lyricOnly = FileInfo(id: "/scope/excerpts/lyrics.mp3", isDirectory: false, displayName: "Other Song")
        let repository = ScopedSearchLyricsFixture(texts: [lyricOnly.id: "A luminous chorus"])
        let vm = SearchSongsViewModel(libraryStore: makeLibrary([direct, lyricOnly]), playbackService: InMemoryPlaybackService(store: PlaybackStore()), lyricsRepository: repository)
        vm.query = "luminous"; vm.recompute()
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.count == 2 && !vm.lyricMatches.isEmpty }
        vm.scope = .songs
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.map(\.id) == [direct.id] }
        XCTAssertTrue(vm.lyricMatches.isEmpty)
        vm.scope = .all
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.count == 2 && !vm.lyricMatches.isEmpty }
        vm.query = "other"
        XCTAssertTrue(vm.lyricMatches.isEmpty, "A pending new query must never retain an unrelated lyric excerpt")
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.map(\.id) == [lyricOnly.id] }
        XCTAssertTrue(vm.lyricMatches.isEmpty)
    }

    func testLyricsScopeTreatsSmartPhraseAsContentAndRefreshesNewAttachments() async throws {
        let titleOnly = FileInfo(id: "/scope/title-slow.mp3", isDirectory: false, displayName: "Slow")
        let lyricOnly = FileInfo(id: "/scope/content.mp3", isDirectory: false, displayName: "Different Song")
        let repository = ScopedSearchLyricsFixture()
        let vm = SearchSongsViewModel(libraryStore: makeLibrary([titleOnly, lyricOnly]), playbackService: InMemoryPlaybackService(store: PlaybackStore()), lyricsRepository: repository)
        vm.query = "slow"
        vm.scope = .lyrics
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.isEmpty }
        try await repository.saveLyrics("[00:01.00]Take it slow tonight", forMediaPath: lyricOnly.id)
        NotificationCenter.default.post(name: .medioLyricsAvailabilityDidChange, object: nil, userInfo: ["path": lyricOnly.id])
        try await waitUntil { !vm.isFiltering && vm.visibleSongs.map(\.id) == [lyricOnly.id] }
        XCTAssertEqual(vm.lyricMatches[lyricOnly.id]?.line, "Take it slow tonight")
        XCTAssertEqual(vm.songMatchReason(lyricOnly), String(localized: "Lyrics"))
        XCTAssertFalse(vm.visibleSongs.contains(where: { $0.id == titleOnly.id }), "Lyrics scope excludes title-only matches")
    }

    func testAlbumKeepsTrackOrderAndLyricsScopeDoesNotLeakIntoSongs() async throws {
        let first = FileInfo(id: "/scope/album/first.mp3", isDirectory: false, displayName: "Zulu", author: "Artist", album: "Album", trackNumber: "1")
        let second = FileInfo(id: "/scope/album/second.mp3", isDirectory: false, displayName: "Alpha", author: "Artist", album: "Album", trackNumber: "2")
        let repository = ScopedSearchLyricsFixture(texts: [first.id: "[00:01.00]Under a violet horizon"])
        let playback = PlaybackStore()
        let vm = AlbumViewModel(name: "Album", libraryStore: makeLibrary([second, first]), playbackService: InMemoryPlaybackService(store: playback), lyricsRepository: repository)
        XCTAssertEqual(vm.filtered.map(\.id), [first.id, second.id])
        vm.searchSort = .title
        XCTAssertEqual(vm.filtered.map(\.id), [second.id, first.id])
        vm.query = "violet horizon"
        vm.recompute()
        XCTAssertTrue(vm.filtered.isEmpty, "Songs searches metadata and does not silently search lyric content")
        vm.searchScope = .lyrics
        try await waitUntil { !vm.isSearchingLyrics && vm.filtered.map(\.id) == [first.id] }
        XCTAssertEqual(vm.lyricMatches[first.id]?.line, "Under a violet horizon")
        await vm.play(first)
        XCTAssertEqual(playback.queue.map(\.id), [first.id])
        vm.searchScope = .songs
        XCTAssertTrue(vm.filtered.isEmpty)
        XCTAssertTrue(vm.lyricMatches.isEmpty)
    }

    func testCollectionLyricsCacheRefreshesAfterBackgroundAttachment() async throws {
        let song = FileInfo(id: "/scope/album/attachment.mp3", isDirectory: false, displayName: "Song", author: "Artist", album: "Album")
        let repository = ScopedSearchLyricsFixture()
        let vm = AlbumViewModel(name: "Album", libraryStore: makeLibrary([song]), playbackService: InMemoryPlaybackService(store: PlaybackStore()), lyricsRepository: repository)
        vm.query = "newly attached"
        vm.searchScope = .lyrics
        try await waitUntil { !vm.isSearchingLyrics && vm.filtered.isEmpty }
        try await repository.saveLyrics("Newly attached lyrics", forMediaPath: song.id)
        NotificationCenter.default.post(name: .medioLyricsAvailabilityDidChange, object: nil, userInfo: ["path": song.id])
        try await waitUntil { !vm.isSearchingLyrics && vm.filtered.map(\.id) == [song.id] }
        XCTAssertEqual(vm.lyricMatches[song.id]?.line, "Newly attached lyrics")
    }

    func testArtistScopesHideUnrelatedSectionsAndExplainInheritedAlbumMatches() async throws {
        let first = FileInfo(id: "/scope/artist/one.mp3", isDirectory: false, displayName: "Violet", author: "Artist", album: "First Album")
        let second = FileInfo(id: "/scope/artist/two.mp3", isDirectory: false, displayName: "Other Song", author: "Artist", album: "Second Album")
        let repository = ScopedSearchLyricsFixture(texts: [second.id: "[00:02.00]A violet horizon"])
        let playback = PlaybackStore()
        let vm = ArtistViewModel(name: "Artist", libraryStore: makeLibrary([first, second]), playbackService: InMemoryPlaybackService(store: playback), listeningHistoryRepository: StubListeningHistoryRepository(sessions: []), lyricsRepository: repository)
        vm.query = "violet"
        vm.searchScope = .albums
        XCTAssertEqual(vm.filteredAlbums.map(\.name), ["First Album"])
        XCTAssertEqual(vm.albumMatchReason(try XCTUnwrap(vm.filteredAlbums.first)), String(localized: "Includes matching songs"))
        XCTAssertTrue(vm.filtered.isEmpty)
        XCTAssertTrue(vm.filteredMostPlayedSongs.isEmpty)
        await vm.play(first)
        XCTAssertTrue(playback.queue.isEmpty)

        vm.searchScope = .lyrics
        try await waitUntil { !vm.isSearchingLyrics && vm.filtered.map(\.id) == [second.id] }
        XCTAssertTrue(vm.discography.isEmpty)
        XCTAssertTrue(vm.filteredAlbums.isEmpty)
        XCTAssertTrue(vm.filteredMostPlayedSongs.isEmpty)
        XCTAssertEqual(vm.songMatchReason(second), String(localized: "Lyrics"))

        vm.searchScope = .songs
        XCTAssertEqual(vm.filtered.map(\.id), [first.id])
        XCTAssertTrue(vm.discography.isEmpty)
        XCTAssertTrue(vm.lyricMatches.isEmpty)
    }
}

private struct CachedSearchLyricsAssociations: LyricsFileAssociationRepository {
    let paths: [String: String]
    func getAssociatedLyricsFile(forMediaPath path: String) -> String? { paths[path] }
    func setAssociatedLyricsFile(_ lyricsPath: String, forMediaPath path: String) async throws {}
    func removeAssociatedLyricsFile(forMediaPath path: String) async throws {}
}

final class CachedAttachmentLyricsSearchTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cached-lyric-search-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func record(_ id: Int, text: String) -> LRCLIBRecord {
        LRCLIBRecord(id: id, trackName: nil, artistName: nil, albumName: nil, duration: nil, instrumental: false, plainLyrics: text, syncedLyrics: nil)
    }

    func testBatchSearchReadsOfflineServerAndInternetAttachmentsWithStableRemoteIDs() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = LRCLIBAttachmentStore(rootURL: folder.appendingPathComponent("Server"))
        let internet = LRCLIBAttachmentStore(rootURL: folder.appendingPathComponent("Internet"))
        let first = RemoteMediaIdentity(serverID: UUID(), songID: "cached", coverID: "original-cover")
        let changedCover = RemoteMediaIdentity(serverID: first.serverID, songID: first.songID, coverID: "new-cover")
        let second = RemoteMediaIdentity(serverID: first.serverID, songID: "internet-only")
        _ = try internet.save(record(1, text: "Internet fallback"), for: first.value)
        _ = try server.save(record(2, text: "Server lyrics take precedence"), for: first.value)
        _ = try internet.save(record(3, text: "Cached internet lyrics"), for: second.value)
        let songs = [first.value, changedCover.value, second.value].map {
            FileInfo(id: $0, isDirectory: false, displayName: UUID().uuidString, author: nil, album: nil)
        }
        let repository = FileLyricsRepository(internetAttachments: internet, serverAttachments: server)
        let result = try await repository.loadLyricsForSearch(for: songs)
        XCTAssertEqual(result[first.value], "Server lyrics take precedence")
        XCTAssertEqual(result[changedCover.value], "Server lyrics take precedence")
        XCTAssertEqual(result[second.value], "Cached internet lyrics")
    }

    func testLocalAndManagedLyricsRemainAheadOfDownloadedAssociationsInBatchSearch() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let internet = LRCLIBAttachmentStore(rootURL: folder.appendingPathComponent("Internet"))
        let server = LRCLIBAttachmentStore(rootURL: folder.appendingPathComponent("Server"))
        let remote = RemoteMediaIdentity(serverID: UUID(), songID: "managed-priority").value
        _ = try internet.save(record(1, text: "Downloaded fallback"), for: remote)
        let managedFolder = try LyricsManagedStorage.ensureLyricsDirectoryExists()
        let managed = managedFolder.appendingPathComponent(LyricsManagedStorage.safeName(forMediaPath: remote) + ".lrc")
        defer { try? FileManager.default.removeItem(at: managed) }
        try Data("Managed lyrics".utf8).write(to: managed)
        let downloaded = try XCTUnwrap(internet.lyricsURL(for: remote))
        let associatedPath = folder.appendingPathComponent("explicit.lrc")
        try Data("Explicit device lyrics".utf8).write(to: associatedPath)
        let explicit = RemoteMediaIdentity(serverID: UUID(), songID: "explicit-priority").value
        _ = try server.save(record(2, text: "Cached server fallback"), for: explicit)
        let repository = FileLyricsRepository(associationRepository: CachedSearchLyricsAssociations(paths: [remote: downloaded.path, explicit: associatedPath.path]), internetAttachments: internet, serverAttachments: server)
        let result = try await repository.loadLyricsForSearch(for: [remote, explicit].map {
            FileInfo(id: $0, isDirectory: false, displayName: UUID().uuidString, author: nil, album: nil)
        })
        XCTAssertEqual(result[remote], "Managed lyrics")
        XCTAssertEqual(result[explicit], "Explicit device lyrics")
    }

    func testLaterDeviceSidecarPrecedesCachedInternetLyricsInBatchSearch() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let internet = LRCLIBAttachmentStore(rootURL: folder.appendingPathComponent("Internet"))
        let server = LRCLIBAttachmentStore(rootURL: folder.appendingPathComponent("Server"))
        let media = folder.appendingPathComponent(UUID().uuidString + ".mp3")
        _ = try internet.save(record(1, text: "Cached internet fallback"), for: media.path)
        try Data("Later local sidecar".utf8).write(to: media.deletingPathExtension().appendingPathExtension("lrc"))
        let repository = FileLyricsRepository(internetAttachments: internet, serverAttachments: server)
        let result = try await repository.loadLyricsForSearch(forMediaPaths: [media.path])
        XCTAssertEqual(result[media.path], "Later local sidecar")
    }
}


final class SubtitleWebsiteTests: XCTestCase {
    func testDownloadedZipExtractsOnlySubtitles() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("zip")
        try Data(base64Encoded: "UEsDBBQAAAAIAAOoYV3xjtnWLwAAADcAAAAMAAAATW92aWUuZW4uc3J0M+QyMLACIUMdAwMDBV1dOwWogDFIgMu/KDM9My8xR6EktbhEISUzMSc/vTSVCwBQSwMEFAAAAAgAA6hhXeLWiA0IAAAABgAAAA0AAAB1bnJlbGF0ZWQudHh0y0zPyy9KBQBQSwECFAMUAAAACAADqGFd8Y7Z1i8AAAA3AAAADAAAAAAAAAAAAAAAgAEAAAAATW92aWUuZW4uc3J0UEsBAhQDFAAAAAgAA6hhXeLWiA0IAAAABgAAAA0AAAAAAAAAAAAAAIABWQAAAHVucmVsYXRlZC50eHRQSwUGAAAAAAIAAgB1AAAAjAAAAAAA")!.write(to: archive)
        defer { try? FileManager.default.removeItem(at: archive) }
        let files = try SubtitleWebsiteFiles.unpack(archive)
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].lastPathComponent, "Movie.en.srt")
        XCTAssertEqual(try CaptionCue.parse(CaptionCue.read(files[0])).first?.text, "Original test dialogue")
    }
    func testSubtitleArchiveRejectsTraversalAndInvalidData() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try Data(base64Encoded: "UEsDBBQAAAAAAAOoYV3xjtnWNwAAADcAAAANAAAALi4vZXNjYXBlLnNydDEKMDA6MDA6MDEsMDAwIC0tPiAwMDowMDowMywwMDAKT3JpZ2luYWwgdGVzdCBkaWFsb2d1ZQpQSwMEFAAAAAAAA6hhXeLWiA0GAAAABgAAAA0AAAB1bnJlbGF0ZWQudHh0aWdub3JlUEsBAhQDFAAAAAAAA6hhXfGO2dY3AAAANwAAAA0AAAAAAAAAAAAAAIABAAAAAC4uL2VzY2FwZS5zcnRQSwECFAMUAAAAAAADqGFd4taIDQYAAAAGAAAADQAAAAAAAAAAAAAAgAFiAAAAdW5yZWxhdGVkLnR4dFBLBQYAAAAAAgACAHYAAACTAAAAAAA=")!.write(to: archive)
        XCTAssertThrowsError(try SubtitleWebsiteFiles.unpack(archive))
        try Data("<html>not subtitles</html>".utf8).write(to: archive)
        XCTAssertThrowsError(try SubtitleWebsiteFiles.unpack(archive))
    }
}

final class AutomaticMovieSubtitleMatchTests: XCTestCase {
    func testTitleAndYearMustMatchBeforeAutomaticAssignment() {
        XCTAssertTrue(MovieSubtitleMatch.matchesTitle("1917 (2019)", original: "1917.2019.1080p.mkv"))
        XCTAssertTrue(MovieSubtitleMatch.matchesTitle("2001: A Space Odyssey (1968)", original: "2001: A Space Odyssey 1968.mkv"))
        XCTAssertTrue(MovieSubtitleMatch.matchesTitle("GoodFellas (1990)", original: "GoodFellas.1990.1080p.BluRay.mkv"))
        XCTAssertFalse(MovieSubtitleMatch.matchesTitle("GoodFellas (2026)", original: "GoodFellas.1990.1080p.mkv"))
        XCTAssertFalse(MovieSubtitleMatch.matchesTitle("Another Movie (1990)", original: "GoodFellas.1990.mkv"))
        XCTAssertLessThan(MovieSubtitleMatch.releaseScore("Show.S01E02.srt", original: "Show.S01E01.mkv"), 0)
        XCTAssertGreaterThan(MovieSubtitleMatch.releaseScore("Movie.1990.1080p.BluRay.srt", original: "Movie.1990.1080p.BluRay.mkv"), MovieSubtitleMatch.releaseScore("Movie.1990.Extended.srt", original: "Movie.1990.1080p.BluRay.mkv"))
    }
}

@MainActor
final class AutomaticMovieSubtitleLiveTests: XCTestCase {
    func testPublicWebsiteAutomaticallyAttachesMatchingMovieSubtitles() async throws {
        try await verifyAutomaticAttachment(explicitSearch: false)
    }
    func testSearchSubtitlesAutomaticallyDownloadsAndAssignsWithoutBrowsing() async throws {
        try await verifyAutomaticAttachment(explicitSearch: true)
    }
    private func verifyAutomaticAttachment(explicitSearch: Bool) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MEDIO_LIVE_SUBTITLE_TEST"] == "1", "Optional live-provider integration check")
        let originalPermission = OnlineAccessStore.shared.masterEnabled
        OnlineAccessStore.shared.masterEnabled = true
        defer { OnlineAccessStore.shared.masterEnabled = originalPermission }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mkv")
        try FileManager.default.copyItem(at: source, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var preferences = VideoFilePreferences(); preferences.movieOverride = true; preferences.subtitleLanguage = "en"
        try preferences.save(file.path)
        let container = AppContainer.shared
        let store = PlaybackStore()
        store.nowPlaying = MediaItem(id: file.path, title: "GoodFellas (1990)", isVideo: true, durationMs: 7_200_000)
        let content: AnyView
        if explicitSearch {
            content = AnyView(MovieSubtitleSearch(path: file.path, title: "GoodFellas (1990)", attached: { track, language in
                var saved = VideoFilePreferences.load(file.path)
                saved.tracks.append(track); saved.captionID = track.id; saved.subtitleLanguage = language
                try saved.save(file.path)
                try await container.lyricsFileAssociationRepository.setAssociatedLyricsFile(track.url.path, forMediaPath: file.path)
            }).environmentObject(AppRouter()))
        } else { content = AnyView(AutomaticMovieSubtitles(playback: store, container: container)) }
        let host = UIHostingController(rootView: content)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host; window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        XCTAssertNotNil(host.view.window)
        defer { window.isHidden = true }
        func website(_ view: UIView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { website($0) }.first
        }
        var lastPage = "No website loaded"
        var seenWeb = false, missingPolls = 0
        for _ in 0..<180 {
            if container.lyricsFileAssociationRepository.getAssociatedLyricsFile(forMediaPath: file.path) != nil { break }
            if let web = website(host.view) {
                seenWeb = true; missingPolls = 0
                lastPage = (web.title ?? "") + " " + (web.url?.absoluteString ?? "")
                let state = try? await web.evaluateJavaScript("JSON.stringify({query:document.querySelector('input[placeholder*=\"Search\"]')?.value,options:Array.from(document.querySelectorAll('[role=option]')).map(e=>e.textContent)})")
                lastPage += " " + (state as? String ?? "")
            } else if seenWeb {
                missingPolls += 1
                if missingPolls > 12 { break }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        let captionPath = container.lyricsFileAssociationRepository.getAssociatedLyricsFile(forMediaPath: file.path)
        defer {
            for track in VideoFilePreferences.load(file.path).tracks { try? FileManager.default.removeItem(at: track.url) }
        }
        try await container.lyricsFileAssociationRepository.removeAssociatedLyricsFile(forMediaPath: file.path)
        let caption = try XCTUnwrap(captionPath, "Automatic attachment did not finish. Last page: \(lastPage)")
        XCTAssertFalse(CaptionCue.parse(try CaptionCue.read(URL(fileURLWithPath: caption))).isEmpty)
    }
}

@MainActor
final class MovieAudioExcerptTests: XCTestCase {
    func testDecoderExtractsBoundedAudioFromMKVWithoutSecondCodecLibrary() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: output) }
        try await MovieAudioExcerpt.extract(path: source.path, start: 0, duration: 0.5, to: output)
        let audio = try AVAudioFile(forReading: output)
        XCTAssertEqual(audio.processingFormat.sampleRate, 16000)
        XCTAssertEqual(audio.processingFormat.channelCount, 1)
        XCTAssertGreaterThan(audio.length, 100)
        XCTAssertLessThanOrEqual(audio.length, 16000)
    }
}

final class CaptionLanguageRegressionTests: XCTestCase {
    func testSubtitleAutomaticSelectionValidatesLanguageTimingAndCompleteMovie() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let english = folder.appendingPathComponent("Movie.2003.en.srt")
        let french = folder.appendingPathComponent("Movie.2003.fr.srt")
        let partial = folder.appendingPathComponent("Movie.2003.CD1.en.srt")
        let invalid = folder.appendingPathComponent("Movie.2003.en.vtt")
        let line = "1\n00:00:01,000 --> 00:00:05,000\n"
        try (line + "This is the story of a family who lived together in a beautiful house by the river. They were happy to see each other again.").write(to: english, atomically: true, encoding: .utf8)
        try (line + "Ceci est une histoire qui se passe dans une petite maison au bord de la rivière. Les enfants sont heureux de revoir leurs amis.").write(to: french, atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(at: english, to: partial)
        try "not timed captions".write(to: invalid, atomically: true, encoding: .utf8)
        XCTAssertEqual(MovieSubtitleMatch.bestFile([french, english], original: "Movie.2003.mkv", language: "en"), english)
        XCTAssertNil(MovieSubtitleMatch.bestFile([french], original: "Movie.2003.mkv", language: "en"))
        XCTAssertNil(MovieSubtitleMatch.bestFile([partial], original: "Movie.2003.mkv", language: "en"))
        XCTAssertNil(MovieSubtitleMatch.bestFile([invalid], original: "Movie.2003.mkv", language: "en"))
        XCTAssertEqual(MovieSubtitleMatch.bestFile([partial], original: "Movie.2003.CD1.mkv", language: "en"), partial)
    }
    func testLanguageVariantsShareTheirPrimaryLanguage() {
        XCTAssertEqual(CaptionLanguagePreferences.primary("zh-Hant"), "zh")
        XCTAssertEqual(CaptionLanguagePreferences.primary("zh_Hans"), "zh")
        XCTAssertEqual(CaptionLanguagePreferences.primary("pt-BR"), "pt")
    }
}
