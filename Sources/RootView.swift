import SwiftUI
import UIKit

@MainActor
private final class RouteViewModelCache: ObservableObject {
    private let container: AppContainer
    private var albumViewModels: [String: AlbumViewModel] = [:]
    private var artistViewModels: [String: ArtistViewModel] = [:]
    private var folderViewModels: [String: FolderViewModel] = [:]
    private var queueViewModel: QueueViewModel?
    private var settingsViewModel: SettingsViewModel?
    private var favoritesViewModel: FavoritesViewModel?

    init(container: AppContainer) {
        self.container = container
    }

    func album(named name: String, artistName: String? = nil) -> AlbumViewModel {
        let key = albumCacheKey(name: name, artistName: artistName)
        if let vm = albumViewModels[key] {
            return vm
        }
        let vm = AlbumViewModel(
            name: name,
            artistName: artistName,
            libraryStore: container.libraryStore,
            playbackService: container.playbackService,
            lyricsRepository: container.lyricsRepository
        )
        albumViewModels[key] = vm
        return vm
    }

    private func albumCacheKey(name: String, artistName: String?) -> String {
        if let artistName {
            return "artist:\(artistName)|album:\(name)"
        }
        return "album:\(name)"
    }

    func artist(named name: String) -> ArtistViewModel {
        if let vm = artistViewModels[name] {
            return vm
        }
        let vm = ArtistViewModel(
            name: name,
            libraryStore: container.libraryStore,
            playbackService: container.playbackService,
            settingsStore: container.settingsStore,
            listeningHistoryRepository: container.listeningHistoryRepository,
            lyricsRepository: container.lyricsRepository
        )
        artistViewModels[name] = vm
        return vm
    }

    func folder(at path: String) -> FolderViewModel {
        if let vm = folderViewModels[path] {
            return vm
        }
        let vm = FolderViewModel(
            path: path,
            libraryStore: container.libraryStore,
            playbackService: container.playbackService,
            favoritesRepository: container.favoritesRepository,
            settingsStore: container.settingsStore
        )
        folderViewModels[path] = vm
        return vm
    }

    func queue() -> QueueViewModel {
        if let queueViewModel {
            return queueViewModel
        }
        let vm = QueueViewModel(
            playbackStore: container.playbackStore,
            playbackService: container.playbackService,
            lyricsRepository: container.lyricsRepository
        )
        queueViewModel = vm
        return vm
    }

    func settings() -> SettingsViewModel {
        if let settingsViewModel {
            return settingsViewModel
        }
        let vm = SettingsViewModel(
            settingsStore: container.settingsStore,
            preferencesRepository: container.preferencesRepository
        )
        settingsViewModel = vm
        return vm
    }

    func favorites() -> FavoritesViewModel {
        if let favoritesViewModel {
            return favoritesViewModel
        }
        let vm = FavoritesViewModel(
            libraryStore: container.libraryStore,
            playbackService: container.playbackService,
            settingsStore: container.settingsStore
        )
        favoritesViewModel = vm
        return vm
    }
}

private enum AppLaunchOptions {
    static var initialTab: AppTab {
        let arguments = ProcessInfo.processInfo.arguments
        guard let tabName = argument(after: "-medioInitialTab", in: arguments) else {
            return .home
        }

        switch tabName.lowercased() {
        case "library":
            return .library
        case "playground", "saved":
            return .playground
        case "search":
            return .search
        default:
            return .home
        }
    }

    static var initialRoute: SheetRoute? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let route = argument(after: "-medioInitialRoute", in: arguments) else { return nil }
        let normalizedRoute = route.lowercased()

        switch normalizedRoute {
        case "nowplaying", "now-playing":
            return .nowPlaying
        case "lyrics", "live-lyrics":
            return .nowPlayingLyrics
        case "queue":
            return .queue
        case "settings":
            return .settings
        case "favorites":
            return .favorites
        case "folder":
            guard let path = argument(after: "-medioInitialPath", in: arguments) else { return nil }
            return .folder(path: path)
        case "folderbrowser", "folder-browser":
            guard let path = argument(after: "-medioInitialPath", in: arguments) else { return nil }
            return .folderBrowser(path: path)
        default:
            if normalizedRoute.hasPrefix("folder:") {
                return .folder(path: String(route.dropFirst("folder:".count)))
            }
            if normalizedRoute.hasPrefix("folderbrowser:") {
                return .folderBrowser(path: String(route.dropFirst("folderbrowser:".count)))
            }
            if normalizedRoute.hasPrefix("fileabout:") {
                return .fileAbout(path: String(route.dropFirst("fileabout:".count)))
            }
            return nil
        }
    }

    static var shouldStartFirstPlayable: Bool {
        ProcessInfo.processInfo.arguments.contains("-medioStartFirstPlayable")
    }

    private static func argument(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag),
              arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }
}

// Playback history and system Now Playing describe the app, not individual windows.
@MainActor
private enum SharedPlaybackObservers {
    static let events = PlaybackEventsViewModel(
        playbackStore: AppContainer.shared.playbackStore,
        libraryStore: AppContainer.shared.libraryStore,
        notificationsService: AppContainer.shared.notificationsService,
        listeningHistoryRepository: AppContainer.shared.listeningHistoryRepository,
        settingsStore: AppContainer.shared.settingsStore)
}

// MARK: - RootView
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var router: AppRouter
    @StateObject private var container: AppContainer
    @StateObject private var batterySaver = BatterySaverService()
    @ObservedObject private var diagnostics = DiagnosticsCenter.shared

    // Tab-scoped view models
    @StateObject private var homeVM: HomeViewModel
    @StateObject private var libraryVM: LibraryViewModel
    @StateObject private var searchVM: SearchSongsViewModel
    @AppStorage("medio.performance.idleStems") private var idleStems = true
    @AppStorage("medio.miniPlayer.collapse") private var collapseMiniPlayer = true
    @StateObject private var playbackEventsVM: PlaybackEventsViewModel
    @StateObject private var nowPlayingSyncVM: NowPlayingSyncViewModel
    @State private var nowPlayingVM: NowPlayingViewModel
    @StateObject private var routeViewModelCache: RouteViewModelCache
    @State private var appliedLaunchRoute = false
    @State private var showsTabletQueue = false
    @State private var isLibraryUpdating = false
    @State private var isLocalLibraryLoading = false
    @State private var liveScanProgress: LibraryScanProgress?
    @State private var priorityCardAspectRatio: CGFloat?

    init() {
        AppRuntime.prepareUITestStateIfNeeded()
        let container = AppContainer.shared
        _router = StateObject(wrappedValue: AppRouter(initialTab: AppLaunchOptions.initialTab))
        _container = StateObject(wrappedValue: container)
        _homeVM = StateObject(wrappedValue: HomeViewModel(libraryStore: container.libraryStore, playbackService: container.playbackService, settingsStore: container.settingsStore))
        _libraryVM = StateObject(wrappedValue: LibraryViewModel(
            libraryStore: container.libraryStore,
            playbackService: container.playbackService,
            settingsStore: container.settingsStore
        ))
        _searchVM = StateObject(wrappedValue: SearchSongsViewModel(
            libraryStore: container.libraryStore,
            playbackService: container.playbackService,
            lyricsRepository: container.lyricsRepository,
            settingsStore: container.settingsStore
        ))
        _playbackEventsVM = StateObject(wrappedValue: SharedPlaybackObservers.events)
        _nowPlayingSyncVM = StateObject(wrappedValue: container.nowPlayingSync)
        _nowPlayingVM = State(initialValue: container.nowPlayingViewModel)
        _routeViewModelCache = StateObject(wrappedValue: RouteViewModelCache(container: container))
    }

    var body: some View {
        GeometryReader { proxy in
            rootContent(width: proxy.size.width)
                .environment(\.medioUsesCompactRootChrome, usesCompactRootChrome(for: proxy.size))
                .environment(\.medioRootContentWidth, proxy.size.width)
                .environment(\.medioPriorityCardAspectRatio, priorityCardAspectRatio)
                .onPreferenceChange(MedioPriorityCardAspectRatioPreferenceKey.self) { ratio in
                    guard ratio.isFinite, ratio > 0, ratio != priorityCardAspectRatio else { return }
                    priorityCardAspectRatio = ratio
                }
                .onPreferenceChange(LibraryUpdatingPreferenceKey.self) { isLibraryUpdating = $0 }
                .onReceive(container.libraryStore.$isLoading) { isLocalLibraryLoading = $0 }
                .onReceive(container.libraryStore.$loadingProgress) { liveScanProgress = $0 }
                .overlay(alignment: .top) {
                    if let service = container.playbackService as? AudioPlaybackService { VideoPreparationNotice(service: service) }
                }
                .modifier(LibraryLoadingPresentation(isLoading: showsLibraryUpdate, progress: isLocalLibraryLoading ? liveScanProgress : nil, isUpdating: container.libraryStore.hasLoadedSnapshot))
        }
    }

    private var showsLibraryUpdate: Bool {
        (isLibraryUpdating || isLocalLibraryLoading) && router.sheet == nil && router.fullScreenCover == nil
    }

    @ViewBuilder
    private var phoneTabs: some View {
        if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .phone {
            phoneTabContent
                .tabBarMinimizeBehavior(collapseMiniPlayer ? .onScrollDown : .never)
                .modifier(NativeTabAccessory(playbackStore: container.playbackStore, playbackService: container.playbackService))
        } else { phoneTabContent }
    }

    private var phoneTabContent: some View {
        TabView(selection: $router.selectedTab) {
            tabNavigation(for: .home) {
                tabContentWithMiniPlayer {
                    SourceHomeScreen(vm: homeVM)
                }
            }
                .tag(AppTab.home)
                .tabItem { Label("Home", systemImage: "house") }
            tabNavigation(for: .library) {
                tabContentWithMiniPlayer {
                    SourceLibraryScreen(vm: libraryVM)
                }
            }
                .tag(AppTab.library)
                .tabItem { Label("Library", systemImage: "books.vertical") }
            tabNavigation(for: .playground) {
                tabContentWithMiniPlayer {
                    SavedCollectionsScreen(library: container.libraryStore)
                }
            }
                .tag(AppTab.playground)
                .tabItem { Label("Saved", systemImage: "bookmark") }
            tabNavigation(for: .search) {
                tabContentWithMiniPlayer {
                    SourceSearchScreen(vm: searchVM)
                }
            }
                .tag(AppTab.search)
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
        }
    }

    private func rootContent(width: CGFloat) -> some View {
        adaptiveNavigation(width: width)
        .compatibleGlobalTapLogger(enabled: diagnostics.interactionEnabled) { point in
            let location = "x=\(Int(point.x)), y=\(Int(point.y))"
            let context = "tab:\(String(describing: router.selectedTab))"
            DiagnosticsCenter.recordInteraction("Tap | \(context) | \(location)")
        }
        .background {
            NativeHomeTabDropInteractionBridge { paths in
                Task { @MainActor in
                    await moveToHome(paths)
                }
            } onHomeTabReselected: {
                if router.selectedTab == .home {
                    router.reselectHomeTab()
                }
            }
        }
        .environmentObject(router)
        .environmentObject(container)
        .environmentObject(container.playbackStore)
        .environmentObject(batterySaver)
        // Covered root controls must not remain in VoiceOver or UI automation focus.
        .accessibilityHidden(router.sheet != nil || router.fullScreenCover != nil)
        .fullScreenCover(item: $router.fullScreenCover) { route in
            fullScreenCoverContent(for: route)
                .background(SystemSheetHost(presenter: container.systemUIPresenter))
                .environmentObject(router)
                .environmentObject(container)
                .environmentObject(container.playbackStore)
                .environmentObject(batterySaver)
        }
        .background(SystemSheetHost(
            presenter: container.systemUIPresenter,
            isActive: router.sheet == nil && router.fullScreenCover == nil
        ))
        .medioRoutePresentation(item: $router.sheet, onDismiss: {
            router.resetSheetStack()
        }) { route in
            CompatibleNavigationPathStack(path: $router.sheetPath) {
                sheetNavigationContent(for: route, isRoot: true)
                    .navigationBarTitleDisplayMode(.large)
            } destination: { destination in
                sheetNavigationContent(for: destination, isRoot: false)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .background(SystemSheetHost(
                presenter: container.systemUIPresenter,
                isActive: router.fullScreenCover == nil
            ))
            .environmentObject(router)
            .environmentObject(container)
            .environmentObject(container.playbackStore)
            .environmentObject(batterySaver)
            .interactiveDismissDisabled(router.canGoBackInSheet)
        }
        .task {
            let isForeground = UIApplication.shared.applicationState != .background
            ArtworkCache.shared.setActive(isForeground)
            SmartLibrarySearch.shared.setActive(isForeground)
            await SiriMusic.prepare()
            let launchScanUseCase = ScanLibraryUseCase(dataSource: container.mediaLibraryRepository)
            if container.libraryStore.loadedCachedSnapshotOnLaunch {
                Task(priority: .utility) {
                    guard !Task.isCancelled, UIApplication.shared.applicationState != .background else { return }
                    await container.libraryStore.refreshIfNeeded(scanUseCase: launchScanUseCase)
                }
            }
            container.remoteCommandsService.connect(playbackService: container.playbackService, playbackStore: container.playbackStore)
            nowPlayingSyncVM.syncNow()
            await applyLaunchRouteIfNeeded()
        }
        .onOpenURL { url in
            guard url.scheme == "medio", url.host == "lyrics" else { return }
            router.present(.nowPlayingLyrics)
        }
        .onReceive(ExternalSourceStore.shared.$revision.dropFirst()) { _ in
            for tab in [AppTab.home, .library, .search] { router.setPushPath([], for: tab) }
        }
        .onReceive(ExternalSourceStore.shared.$useDeviceLibrary.dropFirst()) { _ in
            for tab in [AppTab.home, .library, .search] { router.setPushPath([], for: tab) }
        }
        .background(IdleVocalPreparationHost(songs: container.libraryStore.librarySongs, playback: container.playbackStore,
                                            allowed: idleStems && scenePhase == .active && !batterySaver.effectiveSaver && container.playbackService is AudioPlaybackService))
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in IdleVocalPreparation.shared.activity() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            ArtworkCache.shared.setActive(false)
            SmartLibrarySearch.shared.setActive(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            ArtworkCache.shared.setActive(true)
            SmartLibrarySearch.shared.setActive(true)
            SmartLibrarySearch.shared.rebuild(songs: container.libraryStore.librarySongs, repository: container.lyricsRepository, refreshLyrics: false)
            Task(priority: .utility) {
                await container.libraryStore.refreshIfNeeded(scanUseCase: ScanLibraryUseCase(dataSource: container.mediaLibraryRepository), minimumInterval: 0)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { _ in IdleVocalPreparation.shared.activity() }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidChangeNotification)) { _ in IdleVocalPreparation.shared.activity() }
        .onReceive(container.playbackStore.$isPlaying.removeDuplicates()) { _ in IdleVocalPreparation.shared.activity() }
        .onReceive(PlayerLayoutStore.shared.$tiles.map { $0.contains { $0.control == .vocals || $0.control == .instruments } }.removeDuplicates()) { _ in IdleVocalPreparation.shared.activity() }
        .onReceive(container.playbackStore.$nowPlaying.map { $0?.id }.removeDuplicates()) { _ in IdleVocalPreparation.shared.activity() }
        .onReceive(NotificationCenter.default.publisher(for: .medioLyricsAvailabilityDidChange).receive(on: DispatchQueue.main)) { notification in
            if let path = notification.userInfo?["path"] as? String, RemoteMediaIdentity(path) != nil { return }
            SmartLibrarySearch.shared.rebuild(songs: container.libraryStore.librarySongs, repository: container.lyricsRepository)
        }
        .onReceive(container.playbackStore.$nowPlaying.removeDuplicates()) { updatedItem in
            guard let item = updatedItem, item.isVideo else { return }
            Task {
                let file = await FileMetadataReader.fileInfo(for: URL(fileURLWithPath: item.id))
                guard container.playbackStore.nowPlaying?.id == item.id, VideoFilePreferences.load(item.id).isMovie(durationMs: file.durationMs) else { return }
                if router.sheet == nil && router.fullScreenCover == nil { router.present(.nowPlaying) }
            }
        }
        .onReceive(container.libraryStore.$librarySongs) { songs in
            container.updateAutomaticLyrics(active: scenePhase == .active, songs: songs)
            SmartLibrarySearch.shared.rebuild(songs: songs, repository: container.lyricsRepository)
            for song in songs { MusicCategorizationStore.shared.registerArtist(song.author, path: song.id) }
            if scenePhase == .active && !batterySaver.backgroundActivityRestricted { MusicAnalysisCoordinator.shared.schedule(songs) }
        }
        .onReceive(MusicCategorizationStore.shared.$revision.dropFirst()) { _ in
            SmartLibrarySearch.shared.rebuild(songs: container.libraryStore.librarySongs, repository: container.lyricsRepository, refreshLyrics: false)
        }
        .onReceive(OnlineAccessStore.shared.$automaticLyricsEnabled.combineLatest(OnlineAccessStore.shared.$masterEnabled)) { _ in
            Task { @MainActor in await Task.yield(); container.updateAutomaticLyrics(active: scenePhase == .active) }
        }
        .onReceive(ExternalSourceStore.shared.$revision.combineLatest(ExternalSourceStore.shared.$useDeviceLibrary)) { _ in
            Task { @MainActor in await Task.yield(); container.updateAutomaticLyrics(active: scenePhase == .active) }
        }
        .onReceive(OnlineAccessStore.shared.$backgroundAnalysisEnabled.combineLatest(OnlineAccessStore.shared.$categoriesEnabled, OnlineAccessStore.shared.$artistImagesEnabled, OnlineAccessStore.shared.$masterEnabled)) { _ in
            Task { @MainActor in
                await Task.yield()
                if scenePhase == .active && !batterySaver.backgroundActivityRestricted { MusicAnalysisCoordinator.shared.schedule(container.libraryStore.librarySongs) }
            }
        }
        .onChange(of: batterySaver.backgroundActivityRestricted) { restricted in
            container.updateAutomaticLyrics(active: scenePhase == .active && !restricted)
            if restricted {
                MusicAnalysisCoordinator.shared.stop()
                IdleVocalPreparation.shared.cancel()
                container.audioSharing.stop()
            } else if scenePhase == .active {
                MusicAnalysisCoordinator.shared.schedule(container.libraryStore.librarySongs)
                SmartLibrarySearch.shared.rebuild(songs: container.libraryStore.librarySongs, repository: container.lyricsRepository)
            }
        }
        .onChange(of: scenePhase) { phase in
            container.updateAutomaticLyrics(active: phase == .active)
            if phase == .active && !batterySaver.backgroundActivityRestricted {
                MusicAnalysisCoordinator.shared.schedule(container.libraryStore.librarySongs)
                SmartLibrarySearch.shared.rebuild(songs: container.libraryStore.librarySongs, repository: container.lyricsRepository, refreshLyrics: false)
            } else if UIApplication.shared.applicationState == .background {
                MusicAnalysisCoordinator.shared.stop()
            }
            guard phase == .background, UIApplication.shared.applicationState == .background else { return }
            container.audioSharing.stop()
            Task {
                await container.settingsStore.flushPersistence()
                await playbackEventsVM.flushListeningHistory()
            }
        }
    }

    @ViewBuilder
    private func adaptiveNavigation(width: CGFloat) -> some View {
        if #available(iOS 16, *), UIDevice.current.userInterfaceIdiom == .pad, width >= 700, !dynamicTypeSize.isAccessibilitySize {
            NavigationSplitView {
                List {
                    sidebarTab("Home", icon: "house", tab: .home, key: "1")
                    sidebarTab("Library", icon: "books.vertical", tab: .library, key: "2")
                    sidebarTab("Saved", icon: "bookmark", tab: .playground, key: "3")
                    sidebarTab("Search", icon: "magnifyingglass", tab: .search, key: "f")
                    Section {
                        Button { router.push(.favorites) } label: { Label { Text("Favorites") } icon: { FavoriteSymbolView() } }
                        Button { router.present(.settings) } label: { Label("Settings", systemImage: "gearshape") }
                            .keyboardShortcut(",", modifiers: .command)
                        PlayerWindowButton()
                    }
                }
                .listStyle(.sidebar)
                .navigationTitle("Medio")
                .navigationSplitViewColumnWidth(min: 220, ideal: 248, max: 280)
                .accessibilityIdentifier("ipad_sidebar")
            } detail: {
                HStack(spacing: 0) {
                    tabNavigation(for: router.selectedTab) {
                        tabContentWithMiniPlayer {
                            selectedTabletScreen
                        }
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button { showsTabletQueue.toggle() } label: { Image(systemName: "sidebar.right") }
                                    .accessibilityLabel("Queue")
                                    .accessibilityIdentifier("ipad_queue_toggle")
                                    .keyboardShortcut("q", modifiers: [.command, .shift])
                            }
                        }
                    }
                    if showsTabletQueue && width >= 1050 {
                        Divider()
                        QueuePanel(vm: routeViewModelCache.queue(), embedded: true)
                            .frame(width: 320)
                            .background(Color(uiColor: .secondarySystemGroupedBackground))
                            .accessibilityIdentifier("ipad_queue_column")
                    }
                }
                .onChange(of: showsTabletQueue) { shown in
                    if shown && width < 1050 { router.present(.queue); showsTabletQueue = false }
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            phoneTabs
        }
    }

    private func sidebarTab(_ title: LocalizedStringKey, icon: String, tab: AppTab, key: KeyEquivalent) -> some View {
        Button { router.selectTab(tab) } label: {
            Label(title, systemImage: icon)
                .font(.system(.body, design: .rounded).weight(router.selectedTab == tab ? .semibold : .medium))
                .foregroundStyle(router.selectedTab == tab ? Color.accentColor : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 12)
                .background(router.selectedTab == tab ? Color.accentColor.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
        .buttonStyle(.plain)
        .accessibilityAddTraits(router.selectedTab == tab ? .isSelected : [])
        .keyboardShortcut(key, modifiers: .command)
    }

    @ViewBuilder private var selectedTabletScreen: some View {
        switch router.selectedTab {
        case .home: SourceHomeScreen(vm: homeVM)
        case .library: SourceLibraryScreen(vm: libraryVM)
        case .playground: SavedCollectionsScreen(library: container.libraryStore)
        case .search: SourceSearchScreen(vm: searchVM)
        }
    }

    private func usesCompactRootChrome(for size: CGSize) -> Bool {
        // Keyboard safe-area changes must not turn a modern player into compact chrome.
        // Window bounds remain stable while typing and still follow rotation and multitasking.
        let windowSize = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }?.bounds.size ?? size
        return min(windowSize.width, windowSize.height) <= 340 || max(windowSize.width, windowSize.height) <= 568
    }

    @MainActor
    private func applyLaunchRouteIfNeeded() async {
        guard !appliedLaunchRoute else { return }
        appliedLaunchRoute = true

        if AppLaunchOptions.shouldStartFirstPlayable,
           let firstPlayable = firstLaunchPlayableItem() {
            let queueItems = launchPlayableItems()
            await PlayMediaUseCase().execute(
                selected: firstPlayable,
                context: .explicit(files: queueItems),
                libraryStore: container.libraryStore,
                playbackService: container.playbackService
            )
            if AppRuntime.isUITesting && ProcessInfo.processInfo.arguments.contains("-medioUITestStartPaused") {
                await container.playbackService.pause()
            }
            nowPlayingSyncVM.syncNow()
        }

        guard let route = AppLaunchOptions.initialRoute else { return }
        switch route {
        case .settings:
            router.present(route)
        default:
            router.push(route)
        }
    }

    private func firstLaunchPlayableItem() -> FileInfo? {
        launchPlayableItems().first
    }

    private func launchPlayableItems() -> [FileInfo] {
        let songs = container.libraryStore.librarySongs
        let candidates = songs.isEmpty ? container.libraryStore.allItems : songs
        return candidates.filter { item in
            !item.isDirectory && FileMetadataReader.isSupportedMediaFile(
                url: URL(fileURLWithPath: item.id),
                typeIdentifier: item.typeIdentifier
            )
        }
    }

    private func moveToHome(_ paths: [String]) async {
        guard let documentsPath = AppFileRoot.documentsPath else { return }
        do {
            let result = try await FileMoveService().moveBatch(paths: paths, toFolder: documentsPath)
            guard !result.completed.isEmpty else {
                if let failure = result.failures.first {
                    AppLog.files.error("Dropped files could not be moved to Home: \(failure.message, privacy: .private)")
                }
                return
            }
            await container.libraryStore.refresh(
                scanUseCase: ScanLibraryUseCase(dataSource: container.mediaLibraryRepository)
            )
            router.selectTab(.home)
            router.setPushPath([], for: .home)
            if let failure = result.failures.first {
                AppLog.files.error("Some dropped files were not moved to Home: \(failure.message, privacy: .private)")
            }
        } catch {
            AppLog.files.error("Dropped files could not be moved to Home: \(error.localizedDescription, privacy: .private)")
        }
    }

    @ViewBuilder
    private func tabNavigation<Content: View>(
        for tab: AppTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        CompatibleNavigationPathStack(path: router.pushPathBinding(for: tab)) {
            content()
                .medioTopFade()
                .navigationBarTitleDisplayMode(.large)
        } destination: { destination in
            inTabNavigationContent(for: destination)
        }
    }

    private func importDroppedFile(_ fileURL: URL) async {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        guard let docsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        guard AppFilePathPolicy.isValidLeafName(fileURL.lastPathComponent) else { return }
        let scanUseCase = ScanLibraryUseCase(dataSource: container.mediaLibraryRepository)
        let destinationFolder = router.selectedTab == .library
            ? getBrowsingFolderPath().map { URL(fileURLWithPath: $0, isDirectory: true) } ?? docsURL
            : docsURL
        do {
            let policy = try AppFilePathPolicy.documents(fileManager: fileManager)
            let folder = try policy.validatedDirectory(destinationFolder)
            let destination = try policy.destination(in: folder, named: fileURL.lastPathComponent, isDirectory: false)
            try await AppFileMutationCoordinator.shared.copyReplacingItem(at: fileURL, to: destination)
            await container.libraryStore.refresh(scanUseCase: scanUseCase)
        } catch {
            AppLog.files.error("Dropped file import failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func getBrowsingFolderPath() -> String? {
        if case .folderBrowser(let path) = router.currentSheetRoute {
            return path
        }
        return nil
    }

    @ViewBuilder
    private func inTabNavigationContent(for route: SheetRoute) -> some View {
        rightSidePanelContent(for: route)
            .medioTopFade()
            .navigationBarTitleDisplayMode(.inline)
            .swipeDownToCloseWindow(isActive: {
                route != .nowPlaying && route != .nowPlayingLyrics && router.sheet == nil && router.pushPath.last == route
            }) {
                router.pop()
            }
    }

    @ViewBuilder
    private func sheetNavigationContent(for route: SheetRoute, isRoot: Bool) -> some View {
        if isRoot {
            if route == .nowPlaying || route == .nowPlayingLyrics {
                rightSidePanelContent(for: route)
            } else {
                rightSidePanelContent(for: route)
                    .medioTopFade()
                    .toolbar { sheetCloseToolbar }
            }
        } else if route == .nowPlaying || route == .nowPlayingLyrics {
            rightSidePanelContent(for: route)
        } else {
            rightSidePanelContent(for: route)
                .medioTopFade()
                .swipeDownToCloseWindow(isActive: {
                    router.sheetPath.last == route
                }) {
                    router.dismissSheet()
                }
        }
    }

    @ToolbarContentBuilder
    private var sheetCloseToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button {
                router.dismissSheet()
            } label: {
                Image(systemName: "xmark")
            }
            .accessibilityLabel("Close")
            .accessibilityIdentifier("sheet_close")
        }
    }

    @ViewBuilder
    private func folderPanel(for path: String) -> some View {
        if let reference = RemoteFolderReference(path) {
            ExternalServerBrowser(serverID: reference.serverID, albumTitle: reference.title, location: reference.location)
        } else if let serverID = HomeServerIdentity.id(path) {
            ExternalServerBrowser(serverID: serverID)
        } else if path.hasPrefix("medio://playlist/") {
            PlaylistPanel(library: container.libraryStore, id: path)
        } else {
            FolderPanel(vm: routeViewModelCache.folder(at: path), path: path)
        }
    }

    @ViewBuilder
    private func fullScreenCoverContent(for route: SheetRoute) -> some View {
        switch route {
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func rightSidePanelContent(for route: SheetRoute) -> some View {
        switch route {
        case .movieSubtitles(let path):
            MovieSubtitleSearch { track, language in
                var preferences = VideoFilePreferences.load(path)
                preferences.tracks.append(track); preferences.captionID = track.id
                preferences.subtitleLanguage = language; preferences.subtitleOffset = nil
                preferences.captionsDisabled = false; preferences.embeddedCaptionName = nil
                try await container.lyricsFileAssociationRepository.setAssociatedLyricsFile(track.url.path, forMediaPath: path)
                try preferences.save(path)
                if container.playbackStore.nowPlaying?.id == path {
                    nowPlayingVM.refreshLyrics()
                    if let service = container.playbackService as? AudioPlaybackService { try await service.applyVideoPreferences(path: path, preferences: preferences) }
                }
            }
        case .lrclibSearch(let path):
            LRCLIBSearchScreen(path: path, item: container.libraryStore.allItems.first { $0.id == path })
        case .externalServerSettings:
            ExternalServerSettingsScreen()
        case .deviceHome:
            HomeScreen(vm: homeVM)
        case .deviceMusicLibrary:
            LibraryScreen(vm: libraryVM)
        case .deviceSearch:
            SearchScreen(vm: searchVM)
        case .externalServer(let id):
            ExternalServerBrowser(serverID: id)
        case .externalSearch(let serverID):
            ExternalServerBrowser(serverID: serverID, initialKind: .songs)
        case .externalDirectory(let serverID, let location, let title):
            ExternalServerBrowser(serverID: serverID, albumTitle: title, location: location)
        case .externalAlbum(let serverID, let albumID, let title, let coverID, let artist):
            RemoteAlbumPanel(serverID: serverID, albumID: albumID, name: title, coverID: coverID, artist: artist, container: container)
        case .externalArtist(let serverID, let artistID, let title, let coverID):
            RemoteArtistPanel(serverID: serverID, artistID: artistID, name: title, coverID: coverID, container: container)
        case .saved:
            SavedCollectionsScreen(library: container.libraryStore)
        case .createPlaylist:
            CreatePlaylistPanel()
        case .nowPlaying, .nowPlayingLyrics:
            NowPlayingPanel(
                vm: nowPlayingVM,
                settingsStore: container.settingsStore,
                libraryStore: container.libraryStore,
                favoritesRepository: container.favoritesRepository,
                startWithLyrics: route == .nowPlayingLyrics
            )
        case .autoMix(let collectionID, let title, let paths):
            let lookup = Dictionary(container.libraryStore.librarySongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            AutoMixPanel(collectionID: collectionID, title: title, items: paths.compactMap { lookup[$0] })
        case .queue:
            panelWithMiniPlayer {
                QueuePanel(
                    vm: routeViewModelCache.queue()
                )
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("AutoMix", systemImage: "waveform.path") {
                            router.present(.autoMix(collectionID: "queue", title: String(localized: "Queue"), paths: container.playbackStore.queue.map(\.id)))
                        }.accessibilityIdentifier("queue_automix")
                    }
                }
            }
        case .settings:
            panelWithMiniPlayer {
                SettingsPanel(
                    vm: routeViewModelCache.settings(),
                    container: container
                )
            }
        case .settingsCategory(let category):
            panelWithMiniPlayer {
                SettingsPanel(vm: routeViewModelCache.settings(), container: container, category: category)
            }
        case .sharingEncryptionSetup:
            SharingEncryptionSetup(sharing: container.audioSharing)
        case .lyricsSettings:
            panelWithMiniPlayer {
                LyricsSettingsPanel(container: container)
            }
        case .crashReportManager:
            panelWithMiniPlayer {
                CrashReportManagerPanel(container: container)
            }
        case .favorites:
            panelWithMiniPlayer {
                FavoritesPanel(
                    vm: routeViewModelCache.favorites()
                )
            }
        case .favoritesAbout:
            panelWithMiniPlayer {
                FavoritesAboutPanel(libraryStore: container.libraryStore)
            }
        case .radio(let path):
            RadioPreparationView(path: path, container: container)
        case .fileAbout(let path):
            panelWithMiniPlayer {
                if let serverID = HomeServerIdentity.id(path) {
                    ServerAboutView(serverID: serverID)
                } else if let remote = RemoteMediaIdentity(path) {
                    RemoteSongInfo(identity: remote, item: container.playbackStore.queue.first { $0.id == path })
                } else {
                FileAboutPanel(
                    path: path,
                    item: container.libraryStore.allItems.first { $0.id == path }
                        ?? container.libraryStore.librarySongs.first { $0.id == path }
                        ?? container.libraryStore.homeItems.first { $0.id == path },
                    container: container,
                    nowPlayingVM: nowPlayingVM
                )
                }
            }
        case .priorityFolderAbout(let path):
            panelWithMiniPlayer {
                FileAboutPanel(
                    path: path,
                    item: container.libraryStore.allItems.first { $0.id == path }
                        ?? container.libraryStore.homeItems.first { $0.id == path },
                    container: container,
                    nowPlayingVM: nowPlayingVM,
                    titleOverride: String(localized: "About Priority Folder")
                )
            }
        case .prioritySlotAbout(let slot):
            panelWithMiniPlayer {
                PrioritySlotAboutPanel(slot: slot, settingsStore: container.settingsStore)
            }
        case .folder(let path):
            panelWithMiniPlayer {
                folderPanel(for: path)
            }
        case .priorityFolderPicker(let slot):
            panelWithMiniPlayer {
                PriorityFolderPickerPanel(slot: slot)
            }
        case .moveItem(let path):
            panelWithMiniPlayer {
                MoveItemPanel(paths: [path])
            }
        case .moveItems:
            panelWithMiniPlayer {
                MoveItemPanel(paths: router.moveItemPaths)
            }
        case .createFolder(let parentPath):
            panelWithMiniPlayer {
                CreateFolderScreen(parentPath: parentPath)
            }
        case .album(let name):
            panelWithMiniPlayer {
                AlbumPanel(
                    vm: routeViewModelCache.album(named: name),
                    name: name,
                    artistName: nil
                )
            }
        case .artistAlbum(let artistName, let albumName):
            panelWithMiniPlayer {
                AlbumPanel(
                    vm: routeViewModelCache.album(named: albumName, artistName: artistName),
                    name: albumName,
                    artistName: artistName
                )
            }
        case .albumAbout(let name):
            panelWithMiniPlayer {
                AlbumAboutPanel(
                    vm: routeViewModelCache.album(named: name),
                    name: name
                )
            }
        case .artistAlbumAbout(let artistName, let albumName):
            panelWithMiniPlayer {
                AlbumAboutPanel(
                    vm: routeViewModelCache.album(named: albumName, artistName: artistName),
                    name: albumName
                )
            }
        case .artist(let name):
            panelWithMiniPlayer {
                ArtistPanel(
                    vm: routeViewModelCache.artist(named: name),
                    name: name
                )
            }
        case .artistAbout(let name):
            panelWithMiniPlayer {
                ArtistAboutPanel(
                    vm: routeViewModelCache.artist(named: name),
                    name: name
                )
            }
        case .folderBrowser(path: let path):
            panelWithMiniPlayer {
                FolderBrowserScreen(path: path, router: router, container: container)
            }
        }
    }

    @ViewBuilder
    private func tabContentWithMiniPlayer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .phone {
            content()
        } else {
            MiniPlayerInsetHost(playbackStore: container.playbackStore, playbackService: container.playbackService, content: content)
        }
    }

    @ViewBuilder
    private func panelWithMiniPlayer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad && router.sheet != nil {
            content()
        } else if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .phone && router.sheet == nil {
            content()
        } else {
        MiniPlayerInsetHost(
            playbackStore: container.playbackStore,
            playbackService: container.playbackService,
            content: content
        )
        }
    }
}

private struct MiniPlayerInsetHost<Content: View>: View {
    @Environment(\.medioUsesCompactRootChrome) private var usesCompactRootChrome
    @ObservedObject var playbackStore: PlaybackStore
    let playbackService: PlaybackService
    let content: Content

    init(
        playbackStore: PlaybackStore,
        playbackService: PlaybackService,
        @ViewBuilder content: () -> Content
    ) {
        self.playbackStore = playbackStore
        self.playbackService = playbackService
        self.content = content()
    }

    var body: some View {
        content
            .compatibleTopScrollContentMargin(0)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                miniPlayerInset
            }
            .animation(.easeInOut(duration: 0.18), value: playbackStore.nowPlaying?.id)
    }

    @ViewBuilder
    private var miniPlayerInset: some View {
        if playbackStore.nowPlaying != nil {
            if usesCompactRootChrome {
                MiniPlayerBar(
                    playbackStore: playbackStore,
                    playbackService: playbackService
                )
                .frame(maxWidth: .infinity)
            } else {
                MiniPlayerBar(
                    playbackStore: playbackStore,
                    playbackService: playbackService
                )
                .frame(maxWidth: UIDevice.current.userInterfaceIdiom == .pad ? 1000 : .infinity)
                .padding(.horizontal, MedioLayoutMetrics.pageControlHorizontalInset)
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
                .padding(.bottom, 6)
            }
        }
    }
}

private struct SwipeDownToCloseWindowModifier: ViewModifier {
    let isActive: () -> Bool
    let canBegin: (CGPoint) -> Bool
    let onClose: () -> Void

    func body(content: Content) -> some View {
        content.background(TopAwareSwipeDownCloseBridge(isActive: isActive, canBegin: canBegin, onClose: onClose))
    }
}

private struct TopAwareSwipeDownCloseBridge: UIViewRepresentable {
    let isActive: () -> Bool
    let canBegin: (CGPoint) -> Bool
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isActive: isActive, canBegin: canBegin, onClose: onClose)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.hostView = view
        DispatchQueue.main.async {
            _ = context.coordinator.attachIfNeeded()
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.hostView = uiView
        context.coordinator.isActive = isActive
        context.coordinator.canBegin = canBegin
        context.coordinator.onClose = onClose
        if !context.coordinator.attachIfNeeded() {
            DispatchQueue.main.async {
                _ = context.coordinator.attachIfNeeded()
            }
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var hostView: UIView?
        private weak var attachedWindow: UIWindow?
        private var startedAtScrollableTop = false
        var isActive: () -> Bool
        var canBegin: (CGPoint) -> Bool
        var onClose: () -> Void

        private lazy var panGesture: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
            recognizer.minimumNumberOfTouches = 1
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        init(isActive: @escaping () -> Bool, canBegin: @escaping (CGPoint) -> Bool, onClose: @escaping () -> Void) {
            self.isActive = isActive
            self.canBegin = canBegin
            self.onClose = onClose
            super.init()
        }

        @discardableResult
        func attachIfNeeded() -> Bool {
            guard let window = hostView?.window else { return false }
            guard attachedWindow !== window else { return true }
            detach()
            attachedWindow = window
            window.addGestureRecognizer(panGesture)
            return true
        }

        func detach() {
            attachedWindow?.removeGestureRecognizer(panGesture)
            attachedWindow = nil
            startedAtScrollableTop = false
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === panGesture, let window = attachedWindow else { return true }
            guard isActive() else { return false }
            let velocity = panGesture.velocity(in: window)
            guard velocity.y > 0 else { return false }
            return abs(velocity.x) < max(90, abs(velocity.y) * 0.65)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let hostView, isActive() else { return false }
            let point = touch.location(in: hostView)
            return hostView.bounds.contains(point) && canBegin(point)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let window = attachedWindow else { return }
            switch recognizer.state {
            case .began:
                startedAtScrollableTop = isActive() && (scrollViewAtGestureStart(in: window, recognizer: recognizer)?.isScrolledToTopForDismiss ?? true)
            case .ended:
                defer { startedAtScrollableTop = false }
                guard startedAtScrollableTop else { return }
                let translation = recognizer.translation(in: window)
                let velocity = recognizer.velocity(in: window)
                let horizontalDistance = abs(translation.x)
                let isDownward = translation.y > 130 || velocity.y > 1450
                let isMostlyVertical = horizontalDistance < max(80, abs(translation.y) * 0.55)
                guard isDownward, isMostlyVertical else { return }
                onClose()
            case .cancelled, .failed:
                startedAtScrollableTop = false
            default:
                break
            }
        }

        private func scrollViewAtGestureStart(in window: UIWindow, recognizer: UIPanGestureRecognizer) -> UIScrollView? {
            let location = recognizer.location(in: window)
            return window.hitTest(location, with: nil)?.nearestSuperview(of: UIScrollView.self)
        }
    }
}

extension View {
    func swipeDownToCloseWindow(
        isActive: @escaping () -> Bool = { true },
        canBegin: @escaping (CGPoint) -> Bool = { _ in true },
        onClose: @escaping () -> Void
    ) -> some View {
        modifier(SwipeDownToCloseWindowModifier(isActive: isActive, canBegin: canBegin, onClose: onClose))
    }
}

private extension UIScrollView {
    var isScrolledToTopForDismiss: Bool {
        contentOffset.y <= -adjustedContentInset.top + 2
    }
}

private extension UIView {
    func nearestSuperview<T: UIView>(of type: T.Type) -> T? {
        var view: UIView? = self
        while let current = view {
            if let match = current as? T {
                return match
            }
            view = current.superview
        }
        return nil
    }
}

private extension View {
    @ViewBuilder
    func medioRoutePresentation<Content: View>(item: Binding<SheetRoute?>, onDismiss: @escaping () -> Void, @ViewBuilder content: @escaping (SheetRoute) -> Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            self.sheet(item: Binding(get: { item.wrappedValue == .nowPlaying ? nil : item.wrappedValue }, set: { item.wrappedValue = $0 }), onDismiss: onDismiss, content: content)
                .fullScreenCover(item: Binding(get: { item.wrappedValue == .nowPlaying ? item.wrappedValue : nil }, set: { item.wrappedValue = $0 }), onDismiss: onDismiss, content: content)
        } else {
            self.fullScreenCover(item: item, onDismiss: onDismiss, content: content)
        }
    }
}

@available(iOS 26, *)
private struct NativeTabPlayer: View {
    @AppStorage("medio.miniPlayer.showAlbumYear") private var showAlbumYear = false
    @ObservedObject var playbackStore: PlaybackStore
    let playbackService: PlaybackService
    @EnvironmentObject private var router: AppRouter
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var showsAlbumMetadata: Bool {
        showAlbumYear && placement != .inline && dynamicTypeSize <= .large
    }
    private var albumMetadata: String? {
        guard showsAlbumMetadata, let item = playbackStore.nowPlaying, !item.isVideo else { return nil }
        let metadata = [item.album, item.year].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return metadata.isEmpty ? nil : metadata
    }
    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 10) {
                Button { router.present(.nowPlaying) } label: {
                    HStack(spacing: 10) {
                        if let item = playbackStore.nowPlaying { SongArtworkView(path: item.id, size: 34, cornerRadius: 6) }
                        VStack(alignment: .leading, spacing: showsAlbumMetadata ? 0 : 1) {
                            Text(playbackStore.nowPlaying?.title ?? "").font((showsAlbumMetadata ? Font.footnote : .subheadline).weight(.semibold)).lineLimit(1)
                            if dynamicTypeSize < .xxxLarge, placement != .inline, playbackStore.nowPlaying?.isMoviePresentation != true, let artist = playbackStore.nowPlaying?.artist, !artist.isEmpty {
                                Text(artist).font(showsAlbumMetadata ? .caption2 : .caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if let albumMetadata {
                                Text(albumMetadata).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Now Playing")
                    .accessibilityIdentifier("mini_player_glass")
                    .accessibilityValue([playbackStore.nowPlaying?.title, playbackStore.nowPlaying?.artist, albumMetadata].compactMap { $0 }.joined(separator: ", "))
                Button {
                    Task { if playbackStore.playback.isPlaying { await playbackService.pause() } else { await playbackService.play() } }
                } label: {
                    Image(systemName: playbackStore.playback.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(playbackStore.playback.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            MiniPlaybackProgress(clock: playbackStore.clock).padding(.horizontal, 20)
        }
        .frame(height: 48)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .highPriorityGesture(DragGesture(minimumDistance: 26).onEnded { value in
            guard abs(value.translation.width) > max(54, abs(value.translation.height) * 1.35) else { return }
            Task {
                if value.translation.width < 0 { await playbackService.skipNext() }
                else { await playbackService.skipPrevious() }
            }
        })
    }
}

@available(iOS 26, *)
private struct NativeTabAccessory: ViewModifier {
    @ObservedObject var playbackStore: PlaybackStore
    let playbackService: PlaybackService
    func body(content: Content) -> some View {
        if playbackStore.nowPlaying != nil {
            content.tabViewBottomAccessory { NativeTabPlayer(playbackStore: playbackStore, playbackService: playbackService) }
        } else { content }
    }
}
