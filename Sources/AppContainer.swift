import SwiftUI

protocol LibraryRepository: Sendable {}

/// Dependency container for the SwiftUI app.
@MainActor
final class AppContainer: ObservableObject {
    static let shared = AppContainer()
    let libraryStore: LibraryStore
    let playbackStore: PlaybackStore
    let settingsStore: SettingsStore

    let mediaLibraryRepository: MediaLibraryRepository
    let libraryRepository: LibraryRepository
    let preferencesRepository: PreferencesRepository
    let favoritesRepository: FavoritesRepository
    let listeningHistoryRepository: ListeningHistoryRepository
    let lyricsRepository: LyricsRepository
    let lyricsFileAssociationRepository: LyricsFileAssociationRepository
    let visualMetadataOverridesRepository: VisualMetadataOverridesRepository
    let customSongColorsRepository: CustomSongColorsRepository
    let audioSharing: LocalAudioSharing
    let playbackService: PlaybackService

    let systemUIPresenter: SystemUIPresenter
    let photoPickingService: PhotoPickingService
    let documentPickingService: DocumentPickingService
    let nowPlayingService: NowPlayingService
    // Foreground windows and Siri share one publisher for the system playback UI.
    lazy var nowPlayingSync = NowPlayingSyncViewModel(playbackStore: playbackStore, nowPlayingService: nowPlayingService)
    lazy var lrclibAttachments = LRCLIBAttachmentService(repository: lyricsRepository, associations: lyricsFileAssociationRepository)
    lazy var automaticLyrics = AutomaticLyricsPreparation(service: lrclibAttachments)
    func updateAutomaticLyrics(active: Bool, songs: [FileInfo]? = nil) {
        let sources = ExternalSourceStore.shared
        let allowed = active && OnlineAccessStore.shared.masterEnabled && OnlineAccessStore.shared.automaticLyricsEnabled && !MediaBackgroundPolicy.isRestricted
        let connections = sources.activeServers.compactMap { try? sources.connection($0.id) }
        automaticLyrics.update(local: sources.useDeviceLibrary ? (songs ?? libraryStore.librarySongs) : [], connections: connections, enabled: allowed)
    }
    lazy var nowPlayingViewModel = NowPlayingViewModel(playbackStore: playbackStore, playbackService: playbackService, lyricsRepository: lyricsRepository, internetLyrics: lrclibAttachments)
    let remoteCommandsService: RemoteCommandsService
    let notificationsService: NotificationsService
    let startupCoordinator: AppStartupCoordinator
    init() {
        AppRuntime.prepareUITestStateIfNeeded()
        let preferencesRepository = UserDefaultsPreferencesRepository()
        self.preferencesRepository = preferencesRepository
        settingsStore = SettingsStore(preferencesRepository: preferencesRepository)
        libraryStore = LibraryStore()
        playbackStore = PlaybackStore()
        systemUIPresenter = SystemUIPresenter()

        favoritesRepository = AppRuntime.isUITesting
            ? InMemoryFavoritesRepository()
            : UserDefaultsFavoritesRepository()
        listeningHistoryRepository = SQLiteListeningHistoryRepository()
        lyricsFileAssociationRepository = UserDefaultsLyricsFileAssociationRepository()
        lyricsRepository = FileLyricsRepository(associationRepository: lyricsFileAssociationRepository)
        visualMetadataOverridesRepository = UserDefaultsVisualMetadataOverridesRepository.shared
        customSongColorsRepository = UserDefaultsCustomSongColorsRepository.shared
        let deviceLibrary = libraryStore
        playbackService = AppRuntime.isUITesting
            && !ProcessInfo.processInfo.arguments.contains("-medioUITestStems")
            && !ProcessInfo.processInfo.arguments.contains("-medioUITestRealPlayback")
            ? InMemoryPlaybackService(store: playbackStore)
            : AudioPlaybackService(deviceSongs: { deviceLibrary.librarySongs })
        playbackStore.connect(playbackService: playbackService)
        audioSharing = LocalAudioSharing(playbackStore: playbackStore)

        let repository: MediaLibraryRepository = AppRuntime.isUITesting
            ? UITestMediaLibraryRepository()
            : DefaultMediaLibraryRepository()
        mediaLibraryRepository = repository
        libraryRepository = repository

        photoPickingService = MedioPhotoPickingService(presenter: systemUIPresenter)
        documentPickingService = MedioDocumentPickingService(presenter: systemUIPresenter)
        nowPlayingService = MedioNowPlayingService(player: (playbackService as? PlaybackVideoProviding)?.videoPlayer)
        remoteCommandsService = MedioRemoteCommandsService()
        notificationsService = MedioNotificationsService()
        startupCoordinator = AppStartupCoordinator()
    }

    struct MaintenanceResult {
        let organizedLyrics: Int
        let retriedArtwork: Int
    }

    private func checkLibraryRefresh() throws {
        if let message = libraryStore.lastStorageScanError {
            throw NSError(domain: "LibraryMaintenance", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private var maintenanceTask: Task<MaintenanceResult, Error>?

    /// Shared by pull-to-refresh and Settings. Coalesces overlapping requests.
    func refreshLivedInLibrary(
        progress: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> MaintenanceResult {
        if let maintenanceTask { return try await maintenanceTask.value }
        let task = Task { @MainActor in
            let scan = ScanLibraryUseCase(dataSource: mediaLibraryRepository)
            progress(String(localized: "Refreshing library snapshot..."))
            ArtworkCache.shared.clear()
            await libraryStore.refresh(scanUseCase: scan)
            try checkLibraryRefresh()
            progress(String(localized: "Organizing loose lyrics files..."))
            let service = LyricsOrganizationService(associationRepository: lyricsFileAssociationRepository)
            let organized = try await service.organize { processed, total in
                progress(total == 0 ? String(localized: "No loose lyrics files found.")
                    : String(localized: "Organizing loose lyrics files \(processed)/\(total)..."))
            }
            if organized > 0 {
                progress(String(localized: "Refreshing snapshot after lyrics organization..."))
                await libraryStore.refresh(scanUseCase: scan)
                try checkLibraryRefresh()
            }
            ArtworkCache.shared.clear()
            let songIDs = libraryStore.librarySongs.map(\.id)
            ArtworkCache.shared.retry(songIDs)
            return MaintenanceResult(organizedLyrics: organized, retriedArtwork: songIDs.count)
        }
        maintenanceTask = task
        defer { maintenanceTask = nil }
        return try await task.value
    }

    private var reloadTask: Task<String, Error>?
    func reloadAllData(progress: @escaping @MainActor (String) -> Void) async throws -> String {
        if let reloadTask { return try await reloadTask.value }
        let task = Task { @MainActor in
            let started = Date()
            let coordinator = MusicAnalysisCoordinator.shared
            await coordinator.suspend()
            defer {
                coordinator.resume()
                DiagnosticsCenter.shared.recordPerformance("Reload Data", elapsed: Date().timeIntervalSince(started))
            }
            coordinator.retryFailures()
            await ArtistProfileImageLoader.shared.retryFailures()
            _ = try await refreshLivedInLibrary(progress: progress)
            let songs = libraryStore.librarySongs.filter { $0.fileType == .music }
            var failures = 0
            var albums = Set<String>()
            var artists = Set<String>()
            for (index, song) in songs.enumerated() {
                try Task.checkCancellation()
                progress(String(localized: "Processing music") + " \(index + 1)/\(songs.count)")
                do { _ = try await lyricsRepository.loadLyrics(forMediaPath: song.id) } catch { failures += 1 }
                if OnlineAccessStore.shared.backgroundAnalysisEnabled {
                    do { _ = try await coordinator.prepare(song) } catch { failures += 1 }
                }
                let artist = song.albumArtist ?? song.author ?? ""
                if let album = MetadataDisplayValue.meaningful(song.album),
                   OnlineAccessStore.shared.allows(.albumInformation),
                   albums.insert(artist + "|" + album).inserted,
                   AlbumInformationStore.shared.load(album: album, artist: artist) == nil {
                    do {
                        let choices = try await AlbumInformationLookup().search(album: album, artist: artist)
                        if choices.count == 1 {
                            let info = try await AlbumInformationLookup().details(id: choices[0].id)
                            try AlbumInformationStore.shared.save(info, album: album, artist: artist)
                        }
                    } catch { failures += 1 }
                }
                if OnlineAccessStore.shared.allows(.artistLookup), artists.insert(artist).inserted {
                    _ = await ArtistProfileImageLoader.shared.image(for: artist, canFetchOnline: true)
                }
                await Task.yield()
            }
            return String(localized: "Reload complete") + " · \(songs.count) " + String(localized: "songs processed") + " · \(failures) " + String(localized: "operations failed")
        }
        reloadTask = task
        defer { reloadTask = nil }
        return try await task.value
    }

}
