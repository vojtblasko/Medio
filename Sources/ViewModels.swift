import Foundation
@preconcurrency import Combine
import AVFoundation
import UniformTypeIdentifiers
import UIKit

enum PlaybackContext {
    case explicit(files: [FileInfo])
    case folder(path: String)
    case album(name: String)
    case artist(name: String)
}

protocol FavoritesRepository: Sendable {
    func loadFavorites() async throws -> Set<String>
    func loadFavoriteAddedDates() async throws -> [String: Date]
    func setFavorite(_ path: String, isFavorite: Bool) async throws -> Set<String>
}

extension FavoritesRepository {
    func loadFavoriteAddedDates() async throws -> [String: Date] { [:] }
}

struct VisualMetadataOverride: Codable, Hashable {
    var title: String?
    var artist: String?
    var album: String?
    var genre: String?
    var year: String?
    var coverArtworkPath: String?
    var folderColorRgba: UInt32?

    var isEmpty: Bool {
        title == nil
            && artist == nil
            && album == nil
            && genre == nil
            && year == nil
            && coverArtworkPath == nil
            && folderColorRgba == nil
    }
}

protocol VisualMetadataOverridesRepository {
    func loadOverride(forMediaPath path: String) -> VisualMetadataOverride?
    func saveOverride(_ override: VisualMetadataOverride, forMediaPath path: String)
}

final class UserDefaultsVisualMetadataOverridesRepository: VisualMetadataOverridesRepository, @unchecked Sendable {
    static let shared = UserDefaultsVisualMetadataOverridesRepository()
    private let key = "medio_visual_metadata_overrides_v1"
    private let defaults: UserDefaults
    private let cacheLock = NSLock()
    private var cachedOverrides: [String: VisualMetadataOverride]?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadOverride(forMediaPath path: String) -> VisualMetadataOverride? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let all = loadAllLocked()
        return PersistedMediaPath.lookupKeys(for: path).compactMap { all[$0] }.first
    }

    func saveOverride(_ override: VisualMetadataOverride, forMediaPath path: String) {
        cacheLock.lock()
        var all = loadAllLocked()
        let storageKey = PersistedMediaPath.encode(path)
        let previous = PersistedMediaPath.lookupKeys(for: path).compactMap { all[$0] }.first
        if previous == override || (previous == nil && override.isEmpty) { cacheLock.unlock(); return }
        for legacyKey in PersistedMediaPath.lookupKeys(for: path) where legacyKey != storageKey {
            all.removeValue(forKey: legacyKey)
        }
        if override.isEmpty {
            all.removeValue(forKey: storageKey)
        } else {
            all[storageKey] = override
        }
        do {
            let data = try JSONEncoder().encode(all)
            defaults.set(data, forKey: key)
            cachedOverrides = all
        } catch {
            AppLog.persistence.error("Visual metadata overrides could not be encoded: \(error.localizedDescription, privacy: .private)")
        }
        cacheLock.unlock()
        NotificationCenter.default.post(name: .medioVisualMetadataOverridesDidChange, object: self, userInfo: ["path": path])
    }

    private func loadAllLocked() -> [String: VisualMetadataOverride] {
        if let cachedOverrides { return cachedOverrides }
        guard let data = defaults.data(forKey: key) else {
            cachedOverrides = [:]
            return [:]
        }
        do {
            let decoded = try JSONDecoder().decode([String: VisualMetadataOverride].self, from: data)
            cachedOverrides = decoded
            return decoded
        } catch {
            AppLog.persistence.error("Visual metadata overrides were corrupt and have been reset: \(error.localizedDescription, privacy: .private)")
            defaults.removeObject(forKey: key)
            cachedOverrides = [:]
            return [:]
        }
    }
}

enum VisualArtworkOverrideStore {
    static func saveArtwork(_ data: Data) throws -> String {
        guard let image = UIImage(data: data) else {
            throw NSError(domain: "VisualArtworkOverrideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Choose a valid image.")])
        }
        let prepared = prepare(image)
        guard let output = prepared.jpegData(compressionQuality: 0.88) else {
            throw NSError(domain: "VisualArtworkOverrideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "Could not save image.")])
        }
        let folder = try artworkFolder()
        let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
        try output.write(to: url, options: .atomic)
        return url.path
    }

    static func image(at path: String?) -> UIImage? {
        guard let path else { return nil }
        return UIImage(contentsOfFile: path)
    }

    private static func artworkFolder() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let folder = base.appendingPathComponent("Medio/Artwork Overrides", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func prepare(_ image: UIImage) -> UIImage {
        let maxSide: CGFloat = 900
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}

protocol CustomSongColorsRepository {
    func loadColors(forMediaPath path: String) -> [UIColor]?
    func saveColors(_ colors: [UIColor], forMediaPath path: String)
}

final class UserDefaultsCustomSongColorsRepository: CustomSongColorsRepository, @unchecked Sendable {
    static let shared = UserDefaultsCustomSongColorsRepository()
    private let key = "medio_custom_song_colors_v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadColors(forMediaPath path: String) -> [UIColor]? {
        let all = loadAll()
        guard let tokens = PersistedMediaPath.lookupKeys(for: path).compactMap({ all[$0] }).first else { return nil }
        return tokens.map { UIColor(hexRGBA: $0) }
    }

    func saveColors(_ colors: [UIColor], forMediaPath path: String) {
        var all = loadAll()
        let storageKey = PersistedMediaPath.encode(path)
        for legacyKey in PersistedMediaPath.lookupKeys(for: path) where legacyKey != storageKey {
            all.removeValue(forKey: legacyKey)
        }
        all[storageKey] = colors.map(\.rgbaToken)
        do {
            let data = try JSONEncoder().encode(all)
            defaults.set(data, forKey: key)
        } catch {
            AppLog.persistence.error("Custom song colors could not be encoded: \(error.localizedDescription, privacy: .private)")
        }
        NotificationCenter.default.post(name: .medioCustomSongColorsDidChange, object: self, userInfo: ["path": path])
    }

    private func loadAll() -> [String: [UInt32]] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        do {
            return try JSONDecoder().decode([String: [UInt32]].self, from: data)
        } catch {
            AppLog.persistence.error("Custom song colors were corrupt and have been reset: \(error.localizedDescription, privacy: .private)")
            defaults.removeObject(forKey: key)
            return [:]
        }
    }
}

extension UIColor {
    convenience init(hexRGBA: UInt32) {
        let red = CGFloat((hexRGBA >> 24) & 0xFF) / 255.0
        let green = CGFloat((hexRGBA >> 16) & 0xFF) / 255.0
        let blue = CGFloat((hexRGBA >> 8) & 0xFF) / 255.0
        let alpha = CGFloat(hexRGBA & 0xFF) / 255.0
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }

    var rgbaToken: UInt32 {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (UInt32(red * 255) << 24) | (UInt32(green * 255) << 16) | (UInt32(blue * 255) << 8) | UInt32(alpha * 255)
    }
}

// MARK: - Private extensions

extension String {
    var medioSearchNormalized: String {
        trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    fileprivate var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum SearchContentScope: String, CaseIterable, Identifiable, Sendable {
    case all, songs, albums, artists, lyrics
    var id: Self { self }
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .songs: String(localized: "Songs")
        case .albums: String(localized: "Albums")
        case .artists: String(localized: "Artists")
        case .lyrics: String(localized: "Lyrics")
        }
    }
    var symbol: String {
        switch self { case .all: "magnifyingglass"; case .songs: "music.note"; case .albums: "square.stack"; case .artists: "person.2"; case .lyrics: "quote.bubble" }
    }
}

enum SearchResultSort: String, CaseIterable, Identifiable, Sendable {
    case relevance, title
    var id: Self { self }
    var title: String { self == .relevance ? String(localized: "Relevance") : String(localized: "Title") }
    var symbol: String { self == .relevance ? "sparkle.magnifyingglass" : "textformat.abc" }
}

private enum SearchResultOrdering {
    static func score(_ name: String, query: String) -> Int {
        let name = name.medioSearchNormalized
        guard !query.isEmpty else { return 0 }
        if name == query { return 1000 }
        if name.hasPrefix(query) { return 900 }
        if name.contains(query) { return 800 }
        if query.split(whereSeparator: \.isWhitespace).allSatisfy({ name.contains($0) }) { return 700 }
        return 0
    }
    static func songScore(_ song: FileInfo, query: String, lyricMatch: Bool) -> Int {
        max(score(song.displayName, query: query),
            score(song.author ?? "", query: query) / 2,
            score(song.album ?? "", query: query) / 3,
            lyricMatch ? 600 : 0)
    }
    static func songs(_ songs: [FileInfo], query: String, sort: SearchResultSort, matches: [String: LyricSearchMatch]) -> [FileInfo] {
        if sort == .relevance && query.isEmpty { return songs }
        return songs.sorted {
            if sort == .relevance, !query.isEmpty {
                let lhs = songScore($0, query: query, lyricMatch: matches[$0.id] != nil)
                let rhs = songScore($1, query: query, lyricMatch: matches[$1.id] != nil)
                if lhs != rhs { return lhs > rhs }
            }
            let names = $0.displayName.localizedStandardCompare($1.displayName)
            return names == .orderedSame ? $0.id < $1.id : names == .orderedAscending
        }
    }
    static func collections<T>(_ values: [T], query: String, sort: SearchResultSort, name: (T) -> String, songs: (T) -> [FileInfo]) -> [T] {
        if sort == .relevance && query.isEmpty { return values }
        return values.sorted {
            if sort == .relevance, !query.isEmpty {
                let a = score(name($0), query: query), b = score(name($1), query: query)
                if a != b { return a > b }
            }
            return name($0).localizedStandardCompare(name($1)) == .orderedAscending
        }
    }
}

enum SearchMatch {
    static func file(_ item: FileInfo, query: String) -> Bool {
        file(item, plan: SmartLibrarySearch.shared.plan(query))
    }

    static func file(_ item: FileInfo, plan: SmartLibrarySearch.Plan) -> Bool {
        guard !Task.isCancelled else { return false }
        guard !plan.text.isEmpty || !plan.filters.isEmpty else { return true }
        return SmartLibrarySearch.shared.matches(item, plan: plan)
    }

    static func album(_ album: ShadowAlbum, query: String) -> Bool {
        self.album(album, plan: SmartLibrarySearch.shared.plan(query))
    }

    static func album(_ album: ShadowAlbum, plan: SmartLibrarySearch.Plan) -> Bool {
        guard !Task.isCancelled else { return false }
        return collection(name: album.name, songs: album.songs, plan: plan)
    }

    static func artist(_ artist: ShadowArtist, query: String) -> Bool {
        self.artist(artist, plan: SmartLibrarySearch.shared.plan(query))
    }

    static func artist(_ artist: ShadowArtist, plan: SmartLibrarySearch.Plan) -> Bool {
        guard !Task.isCancelled else { return false }
        return collection(name: artist.name, songs: artist.songs, plan: plan)
    }

    private static func collection(name: String, songs: [FileInfo], plan: SmartLibrarySearch.Plan) -> Bool {
        let name = name.medioSearchNormalized
        let nameMatches = plan.text.split(whereSeparator: \.isWhitespace).allSatisfy { name.contains($0) }
        if nameMatches {
            if plan.filters.isEmpty { return true }
            // A collection name can match even when its songs have incomplete tags.
            // Metadata filters still require an actual matching song in that collection.
            let filters = SmartLibrarySearch.Plan(text: "", filters: plan.filters)
            if songs.contains(where: { file($0, plan: filters) }) { return true }
        }
        return songs.contains { file($0, plan: plan) }
    }
}

private func cancellableBackgroundWork<Value: Sendable>(
    priority: TaskPriority,
    operation: @escaping @Sendable () async -> Value
) async -> Value {
    let worker = Task.detached(priority: priority, operation: operation)
    return await withTaskCancellationHandler {
        await worker.value
    } onCancel: {
        worker.cancel()
    }
}

// MARK: - Base helpers

@MainActor
class ScreenViewModel: ObservableObject {
    @Published var errorMessage: String? = nil

    private var scheduledUpdateKeys: Set<String> = []

    func scheduleCoalescedUpdate(
        key: String = "default",
        _ update: @escaping @MainActor () -> Void
    ) {
        guard scheduledUpdateKeys.insert(key).inserted else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledUpdateKeys.remove(key)
            update()
        }
    }
}

/// Long-lived app coordinator living in SwiftUI as a view model.
/// Subscribes to playback changes and schedules lightweight notifications.
@MainActor
final class PlaybackEventsViewModel: ScreenViewModel {
    private let playbackStore: PlaybackStore
    private let libraryStore: LibraryStore
    private let notificationsService: NotificationsService
    private let listeningHistoryRepository: ListeningHistoryRepository
    private let settingsStore: SettingsStore
    private var cancellables: Set<AnyCancellable> = []
    private var lastNotifiedMediaID: String? = nil
    private var activeListeningSession: ListeningSessionDraft? = nil
    private var medioReCappedEnabled: Bool = true
    private var historyWriteTask: Task<Void, Never>?

    private struct ListeningSessionDraft {
        var item: MediaItem
        var libraryItem: FileInfo?
        var startedAt: Date
        var lastUpdateAt: Date
        var lastPositionMs: Int
        var maxPositionMs: Int
        var listenedMs: Int
        var durationMs: Int?
    }

    init(
        playbackStore: PlaybackStore,
        libraryStore: LibraryStore,
        notificationsService: NotificationsService,
        listeningHistoryRepository: ListeningHistoryRepository,
        settingsStore: SettingsStore
    ) {
        self.playbackStore = playbackStore
        self.libraryStore = libraryStore
        self.notificationsService = notificationsService
        self.listeningHistoryRepository = listeningHistoryRepository
        self.settingsStore = settingsStore
        self.medioReCappedEnabled = settingsStore.medioReCappedEnabled
        super.init()

        Publishers.CombineLatest(playbackStore.$nowPlaying, playbackStore.$isPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item, isPlaying in
                guard let self else { return }
                guard isPlaying, let item else { return }
                guard self.lastNotifiedMediaID != item.id else { return }
                self.lastNotifiedMediaID = item.id
                Task {
                    do {
                        try await self.notificationsService.scheduleLocal(
                            title: "Now playing",
                            body: [item.title, item.artist].compactMap { $0 }.joined(separator: " — "),
                            after: 1
                        )
                    } catch {
                        AppLog.persistence.error("Now Playing notification could not be scheduled: \(error.localizedDescription, privacy: .private)")
                    }
                }
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(playbackStore.$nowPlaying, playbackStore.clock.$value)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item, playback in
                self?.trackListening(item: item, playback: playback)
            }
            .store(in: &cancellables)

        settingsStore.$medioReCappedEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isEnabled in
                guard let self else { return }
                self.medioReCappedEnabled = isEnabled
                if !isEnabled {
                    self.discardActiveListeningSession()
                }
            }
            .store(in: &cancellables)
    }

    deinit {
        if medioReCappedEnabled {
            let session = activeListeningSession
            let repository = listeningHistoryRepository
            if let session, let finalized = Self.finalizedSession(from: session, endedAt: Date()) {
                let previous = historyWriteTask
                Task {
                    if let previous { await previous.value }
                    do {
                        try await repository.appendSession(finalized)
                    } catch {
                        AppLog.persistence.error("Final listening session could not be saved: \(error.localizedDescription, privacy: .private)")
                    }
                }
            }
        }
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    private func trackListening(item: MediaItem?, playback: PlaybackState) {
        let now = Date()
        guard medioReCappedEnabled else {
            discardActiveListeningSession()
            return
        }
        guard playback.isPlaying, let item else {
            finalizeActiveListeningSession(endedAt: now)
            return
        }

        if activeListeningSession?.item.id != item.id {
            finalizeActiveListeningSession(endedAt: now)
            activeListeningSession = ListeningSessionDraft(
                item: item,
                libraryItem: libraryStore.librarySongs.first(where: { $0.id == item.id }),
                startedAt: now,
                lastUpdateAt: now,
                lastPositionMs: playback.positionMs,
                maxPositionMs: playback.positionMs,
                listenedMs: 0,
                durationMs: playback.durationMs
            )
            return
        }

        guard var session = activeListeningSession else { return }
        let positionDelta = playback.positionMs - session.lastPositionMs
        let wallClockDelta = Int(max(0, now.timeIntervalSince(session.lastUpdateAt)) * 1000)
        let listenedDelta: Int
        if positionDelta >= 0, positionDelta <= 5_000 {
            listenedDelta = positionDelta
        } else {
            listenedDelta = min(wallClockDelta, 5_000)
        }
        session.listenedMs += max(0, listenedDelta)
        session.lastPositionMs = playback.positionMs
        session.maxPositionMs = max(session.maxPositionMs, playback.positionMs)
        session.lastUpdateAt = now
        session.durationMs = playback.durationMs ?? session.durationMs
        if session.libraryItem == nil {
            session.libraryItem = libraryStore.librarySongs.first(where: { $0.id == item.id })
        }
        activeListeningSession = session
    }

    private func finalizeActiveListeningSession(endedAt: Date) {
        guard let session = activeListeningSession else { return }
        activeListeningSession = nil
        guard let finalized = Self.finalizedSession(from: session, endedAt: endedAt) else { return }
        let repository = listeningHistoryRepository
        let previous = historyWriteTask
        historyWriteTask = Task {
            if let previous { await previous.value }
            do {
                try await repository.appendSession(finalized)
            } catch {
                AppLog.persistence.error("Listening session could not be saved: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func flushListeningHistory() async {
        if medioReCappedEnabled {
            finalizeActiveListeningSession(endedAt: Date())
        }
        await historyWriteTask?.value
    }

    private func discardActiveListeningSession() {
        activeListeningSession = nil
    }

    nonisolated private static func finalizedSession(from draft: ListeningSessionDraft, endedAt: Date) -> ListeningSession? {
        let listenedMs = max(draft.listenedMs, 0)
        let duration = draft.durationMs ?? draft.libraryItem?.durationMs
        let completed: Bool
        if let duration, duration > 0 {
            completed = draft.maxPositionMs >= max(0, duration - 5_000) || listenedMs >= Int(Double(duration) * 0.8)
        } else {
            completed = false
        }
        return ListeningSession(
            id: UUID(),
            mediaID: draft.item.id,
            title: draft.item.title,
            artist: draft.item.artist ?? draft.libraryItem?.author,
            album: draft.item.album ?? draft.libraryItem?.album,
            genre: draft.item.genre ?? draft.libraryItem?.genre,
            year: draft.item.year ?? draft.libraryItem?.year,
            startedAt: draft.startedAt,
            endedAt: endedAt,
            listenedMs: listenedMs,
            durationMs: duration,
            completed: completed
        )
    }
}

// MARK: - Tabs

struct HomePrioritySlot: Hashable, Identifiable {
    enum Content: Hashable {
        case favorites
        case folder(FileInfo, storageSlot: Int)
        case empty(storageSlot: Int)
    }

    let content: Content

    var id: String {
        switch content {
        case .favorites:
            return MedioShadowFolder.favoritesID
        case .folder(let item, let storageSlot):
            return "priority:\(storageSlot):\(item.id)"
        case .empty(let storageSlot):
            return "priority-empty:\(storageSlot)"
        }
    }

    var searchText: String {
        switch content {
        case .favorites:
            return MedioShadowFolder.favoritesName
        case .folder(let item, _):
            return [item.displayName, item.id.appRelativeDisplayPath].joined(separator: " ")
        case .empty(let storageSlot):
            return "priority folder \(storageSlot + 2) choose folder"
        }
    }
}

@MainActor
final class HomeViewModel: ScreenViewModel {
    @Published var query: String = ""
    @Published private(set) var isFiltering = false
    @Published private(set) var prioritySlots: [HomePrioritySlot] = []
    @Published private(set) var filteredItems: [FileInfo] = []

    private let collectionStore: CollectionStore
    let libraryStore: LibraryStore
    private let playbackService: PlaybackService
    private let settingsStore: SettingsStore
    private let playMediaUseCase: PlayMediaUseCase
    private var cancellables: Set<AnyCancellable> = []
    private var recomputeTask: Task<Void, Never>?

    init(collectionStore: CollectionStore = .shared, libraryStore: LibraryStore, playbackService: PlaybackService, settingsStore: SettingsStore, playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase()) {
        self.collectionStore = collectionStore
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.settingsStore = settingsStore
        self.playMediaUseCase = playMediaUseCase
        super.init()
        libraryStore.$homeItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        libraryStore.$allItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        libraryStore.$favorites
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .handleEvents(receiveOutput: { [weak self] _ in self?.isFiltering = true })
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }.store(in: &cancellables)
        Publishers.CombineLatest4(
            settingsStore.$homeSortBy,
            settingsStore.$homeSortAscending,
            settingsStore.$priorityFoldersCount,
            settingsStore.$priorityFolderPaths
        )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _, _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        settingsStore.$favoritesPriorityFolderEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        settingsStore.$favoritesHomeFolderEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        settingsStore.$primaryPriorityFolderPath
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        settingsStore.$prioritySlotArtworkPaths
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        settingsStore.$prioritySlotImageOnlyKeys
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioCollectionsDidChange)
            .sink { [weak self] _ in self?.scheduleRecompute() }.store(in: &cancellables)
        recompute()
    }

    convenience init(collectionStore: CollectionStore = .shared, libraryStore: LibraryStore, playbackService: PlaybackService) {
        self.init(
            collectionStore: collectionStore,
            libraryStore: libraryStore,
            playbackService: playbackService,
            settingsStore: SettingsStore()
        )
    }

    deinit {
        recomputeTask?.cancel()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func recompute() {
        let q = query.medioSearchNormalized
        let plan = SmartLibrarySearch.shared.plan(q)
        let rawPrioritySlots = makePrioritySlots()
        prioritySlots = q.isEmpty
            ? rawPrioritySlots
            : rawPrioritySlots.filter { $0.searchText.medioSearchNormalized.contains(q) }

        let pinnedFolderPaths = Set(rawPrioritySlots.compactMap { slot -> String? in
            if case .folder(let item, _) = slot.content { return item.id }
            return nil
        })
        let regularItems = homeItemsIncludingFavoritesShadow()
            .filter { !pinnedFolderPaths.contains($0.id) }
        recomputeTask?.cancel()
        isFiltering = false
        let sort = settingsStore.homeSortBy, ascending = settingsStore.homeSortAscending
        let savedID = CollectionStore.savedID
        if regularItems.count < 500 {
            filteredItems = sortedHomeItems(regularItems.filter { $0.id.hasPrefix("medio://") ? (q.isEmpty || $0.displayName.medioSearchNormalized.contains(q)) : SearchMatch.file($0, plan: plan) })
        } else {
            isFiltering = true
            recomputeTask = Task { [weak self] in
                let result = await cancellableBackgroundWork(priority: .userInitiated) {
                    let matches = regularItems.filter { !Task.isCancelled && ($0.id.hasPrefix("medio://") ? (q.isEmpty || $0.displayName.medioSearchNormalized.contains(q)) : SearchMatch.file($0, plan: plan)) }
                    let saved = matches.filter { $0.id == savedID }
                    return saved + FileSortOrdering.sorted(matches.filter { $0.id != savedID }, by: sort, ascending: ascending)
                }
                guard !Task.isCancelled, let self, self.query.medioSearchNormalized == q else { return }
                self.filteredItems = result
                self.isFiltering = false
            }
        }
    }

    private func scheduleRecompute() {
        isFiltering = true
        scheduleCoalescedUpdate(key: "home.recompute") { [weak self] in
            self?.recompute()
        }
    }

    private func sortedHomeItems(_ items: [FileInfo]) -> [FileInfo] {
        let regular = FileSortOrdering.sorted(items.filter { $0.id != CollectionStore.savedID }, by: settingsStore.homeSortBy, ascending: settingsStore.homeSortAscending)
        return items.filter { $0.id == CollectionStore.savedID } + regular
    }

    func play(_ item: FileInfo) async {
        guard !item.isDirectory else { return }
        await playMediaUseCase.execute(
            selected: item,
            context: .explicit(files: libraryStore.librarySongs),
            libraryStore: libraryStore,
            playbackService: playbackService
        )
    }

    private func homeItemsIncludingFavoritesShadow() -> [FileInfo] {
        var items = libraryStore.homeItems + collectionStore.homeItems
        if !(settingsStore.priorityFoldersCount > 0 && settingsStore.favoritesPriorityFolderEnabled),
           !libraryStore.favorites.isEmpty {
            items.append(MedioShadowFolder.favorites)
        }
        return items
    }

    private func makePrioritySlots() -> [HomePrioritySlot] {
        guard settingsStore.priorityFoldersCount > 0 else { return [] }
        var slots: [HomePrioritySlot]
        if settingsStore.favoritesPriorityFolderEnabled {
            slots = [HomePrioritySlot(content: .favorites)]
        } else if let path = settingsStore.priorityFolderPath(at: -1),
                  let folder = folderInfo(for: path) {
            slots = [HomePrioritySlot(content: .folder(folder, storageSlot: -1))]
        } else {
            slots = [HomePrioritySlot(content: .empty(storageSlot: -1))]
        }
        let storedSlotCount = max(0, settingsStore.priorityFoldersCount - 1)
        for storageSlot in 0..<storedSlotCount {
            if let path = settingsStore.priorityFolderPath(at: storageSlot),
               let folder = folderInfo(for: path) {
                slots.append(HomePrioritySlot(content: .folder(folder, storageSlot: storageSlot)))
            } else {
                slots.append(HomePrioritySlot(content: .empty(storageSlot: storageSlot)))
            }
        }
        return slots
    }

    private func folderInfo(for path: String) -> FileInfo? {
        if let reference = RemoteFolderReference(path) { return FileInfo(id: path, isDirectory: true, displayName: reference.title) }
        guard let resolvedPath = resolvedPriorityFolderPath(for: path) else { return nil }
        if let item = libraryStore.allItems.first(where: { $0.id == resolvedPath && $0.isDirectory }) {
            return item
        }
        if let item = libraryStore.homeItems.first(where: { $0.id == resolvedPath && $0.isDirectory }) {
            return item
        }
        let name = URL(fileURLWithPath: resolvedPath).lastPathComponent
        guard !name.isEmpty else { return nil }
        return FileInfo(id: resolvedPath, isDirectory: true, displayName: name, author: nil, album: nil)
    }

    private func resolvedPriorityFolderPath(for path: String) -> String? {
        let standardizedPath = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        guard !standardizedPath.isEmpty else { return nil }

        if let documentsPath = AppFileRoot.documentsPath,
           standardizedPath == documentsPath {
            return singleDirectChildFolderPath(of: standardizedPath)
        }

        if let exact = knownDirectoryPath(matching: standardizedPath) {
            return shouldCollapsePriorityWrapper(path: exact)
                ? collapsedSingleChildFolderPath(from: exact)
                : exact
        }

        if let byName = uniqueKnownDirectoryPath(named: URL(fileURLWithPath: standardizedPath).lastPathComponent) {
            return shouldCollapsePriorityWrapper(path: byName)
                ? collapsedSingleChildFolderPath(from: byName)
                : byName
        }

        if let recovered = singleDirectChildFolderPath(of: standardizedPath) {
            return collapsedSingleChildFolderPath(from: recovered)
        }

        return nil
    }

    private func shouldCollapsePriorityWrapper(path: String) -> Bool {
        let standardizedPath = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        if let documentsPath = AppFileRoot.documentsPath, standardizedPath == documentsPath {
            return true
        }
        return URL(fileURLWithPath: standardizedPath).lastPathComponent.localizedCaseInsensitiveCompare("Data") == .orderedSame
    }

    private func knownDirectoryPath(matching path: String) -> String? {
        let candidates = libraryStore.allItems + libraryStore.homeItems
        return candidates.first { item in
            item.isDirectory && URL(fileURLWithPath: item.id, isDirectory: true).standardizedFileURL.path == path
        }?.id
    }

    private func uniqueKnownDirectoryPath(named name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidates = (libraryStore.allItems + libraryStore.homeItems)
            .filter { item in
                item.isDirectory
                    && item.displayName.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
            }
            .map(\.id)
        let unique = Array(Set(candidates))
        return unique.count == 1 ? unique[0] : nil
    }

    private func collapsedSingleChildFolderPath(from path: String) -> String {
        var current = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        var seen: Set<String> = [current]
        while let next = singleDirectChildFolderPath(of: current), seen.insert(next).inserted {
            current = next
        }
        return current
    }

    private func singleDirectChildFolderPath(of parentPath: String) -> String? {
        let parent = URL(fileURLWithPath: parentPath, isDirectory: true).standardizedFileURL.path
        let childFolders = libraryStore.allItems.filter { item in
            guard item.isDirectory else { return false }
            let childURL = URL(fileURLWithPath: item.id, isDirectory: true).standardizedFileURL
            return childURL.deletingLastPathComponent().path == parent
        }
        guard childFolders.count == 1 else { return nil }

        let directFiles = libraryStore.allItems.filter { item in
            guard !item.isDirectory else { return false }
            let fileURL = URL(fileURLWithPath: item.id, isDirectory: false).standardizedFileURL
            return fileURL.deletingLastPathComponent().path == parent
        }
        guard directFiles.isEmpty else { return nil }
        return childFolders[0].id
    }
}

@MainActor
final class LibraryViewModel: ScreenViewModel {
    @Published var query: String = ""
    @Published private(set) var isFiltering = false
    @Published private(set) var filteredAlbums: [ShadowAlbum] = []
    @Published private(set) var filteredArtists: [ShadowArtist] = []
    @Published private(set) var filteredSongs: [FileInfo] = []

    let libraryStore: LibraryStore
    private let playbackService: PlaybackService
    private let settingsStore: SettingsStore
    private let playMediaUseCase: PlayMediaUseCase
    private var recomputeTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        libraryStore: LibraryStore,
        playbackService: PlaybackService,
        settingsStore: SettingsStore? = nil,
        playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase()
    ) {
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.settingsStore = settingsStore ?? SettingsStore()
        self.playMediaUseCase = playMediaUseCase
        super.init()
        Publishers.CombineLatest3(libraryStore.$albums, libraryStore.$artists, libraryStore.$librarySongs)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .handleEvents(receiveOutput: { [weak self] _ in self?.isFiltering = true })
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }.store(in: &cancellables)
        Publishers.CombineLatest(self.settingsStore.$homeSortBy, self.settingsStore.$homeSortAscending)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        self.settingsStore.$showUnknownArtists
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        self.settingsStore.$showUnknownAlbums
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        recompute()
    }

    deinit {
        recomputeTask?.cancel()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func recompute() {
        let q = query.medioSearchNormalized
        let plan = SmartLibrarySearch.shared.plan(q)
        let albums = libraryStore.albums
        let artists = libraryStore.artists
        let songs = libraryStore.librarySongs
        let sort = settingsStore.homeSortBy
        let ascending = settingsStore.homeSortAscending
        let showUnknownArtists = settingsStore.showUnknownArtists
        let showUnknownAlbums = settingsStore.showUnknownAlbums
        recomputeTask?.cancel()
        isFiltering = true
        recomputeTask = Task { [weak self] in
            let result = await cancellableBackgroundWork(priority: .userInitiated) {
                let albums = Self.sortedCollections(
                    albums.filter {
                        (showUnknownAlbums || !isUnknownAlbumName($0.name)) && SearchMatch.album($0, plan: plan)
                    },
                    sort: sort,
                    ascending: ascending,
                    name: { $0.name },
                    songs: { $0.songs },
                    kind: { $0.releaseKind.rawValue }
                )
                let artists = Self.sortedCollections(
                    artists.filter {
                        (showUnknownArtists || !isUnknownArtistName($0.name)) && SearchMatch.artist($0, plan: plan)
                    },
                    sort: sort,
                    ascending: ascending,
                    name: { $0.name },
                    songs: { $0.songs },
                    kind: { _ in "Artist" }
                )
                let songs = FileSortOrdering.sorted(
                    songs.filter { !$0.isDirectory && SearchMatch.file($0, plan: plan) },
                    by: sort,
                    ascending: ascending
                )
                return (albums, artists, songs)
            }
            guard !Task.isCancelled, let self, self.query.medioSearchNormalized == q else { return }
            self.filteredAlbums = result.0
            self.filteredArtists = result.1
            self.filteredSongs = result.2
            self.isFiltering = false
        }
    }

    private func scheduleRecompute() {
        isFiltering = true
        scheduleCoalescedUpdate(key: "library.recompute") { [weak self] in
            self?.recompute()
        }
    }

    nonisolated private static func sortedCollections<T: Sendable>(
        _ values: [T],
        sort: HomeSortBy,
        ascending: Bool,
        name: @Sendable (T) -> String,
        songs: @Sendable (T) -> [FileInfo],
        kind: @Sendable (T) -> String
    ) -> [T] {
        guard sort != .added else {
            return ascending ? values : Array(values.reversed())
        }

        let decorated = values.map { value in
            let tracks = songs(value)
            let date: Date
            switch sort {
            case .dateModified: date = tracks.map(FileSortOrdering.dateModified(for:)).max() ?? .distantPast
            case .releaseDate: date = tracks.map(FileSortOrdering.releaseDate(for:)).max() ?? .distantPast
            default: date = .distantPast
            }
            let size = sort == .size ? tracks.reduce(0) { $0 + ($1.fileSizeBytes ?? 0) } : 0
            return (value: value, name: name(value), kind: sort == .kind ? kind(value) : "", date: date, size: size)
        }
        let ordered = decorated.sorted { lhs, rhs in
            let nameBefore = lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            switch sort {
            case .added: return false
            case .name: return nameBefore
            case .kind:
                let comparison = lhs.kind.localizedCaseInsensitiveCompare(rhs.kind)
                return comparison == .orderedSame ? nameBefore : comparison == .orderedAscending
            case .dateModified, .releaseDate: return lhs.date == rhs.date ? nameBefore : lhs.date < rhs.date
            case .size: return lhs.size == rhs.size ? nameBefore : lhs.size < rhs.size
            }
        }.map { $0.value }
        return ascending ? ordered : Array(ordered.reversed())
    }

    func playSong(_ song: FileInfo) async {
        guard !song.isDirectory else { return }
        await playMediaUseCase.execute(
            selected: song,
            context: .explicit(files: libraryStore.librarySongs),
            libraryStore: libraryStore,
            playbackService: playbackService
        )
    }
}

@MainActor
final class SearchSongsViewModel: ScreenViewModel {
    @Published var query: String = ""
    @Published var selectedFilters: Set<String> = [] {
        didSet { if selectedFilters != oldValue { markQueryPending(); recompute() } }
    }
    @Published var scope: SearchContentScope = .all { didSet { if scope != oldValue { markQueryPending(); recompute() } } }
    @Published var sort: SearchResultSort = .relevance { didSet { if sort != oldValue { updateVisibleResults() } } }
    @Published private(set) var visibleSongs: [FileInfo] = []
    @Published private(set) var visibleAlbums: [ShadowAlbum] = []
    @Published private(set) var visibleArtists: [ShadowArtist] = []
    @Published private(set) var isFiltering = false
    @Published private(set) var filteredArtists: [ShadowArtist] = []
    @Published private(set) var filteredAlbums: [ShadowAlbum] = []
    @Published private(set) var filteredSongs: [FileInfo] = []
    @Published private(set) var lyricMatches: [String: LyricSearchMatch] = [:]

    let libraryStore: LibraryStore
    private let playbackService: PlaybackService
    private let lyricsRepository: LyricsRepository?
    private let settingsStore: SettingsStore?
    private let playMediaUseCase: PlayMediaUseCase
    private var loadedLyricIDs: Set<String> = []
    private var lyricLineIndex: [String: [LyricSearchLine]] = [:]
    private var visibleResultTask: Task<Void, Never>?
    private var visibleResultGeneration = 0
    private var isSortingResults = false
    private var isQueryPending = false
    private var searchFilterTask: Task<Void, Never>?
    private var songFilterTask: Task<Void, Never>?
    private var lyricSearchTask: Task<Void, Never>?
    private var songFilterGeneration = 0
    private var queryGeneration: UInt64 = 0
    private var lyricSearchGeneration: UInt64 = 0
    private var isFilteringMetadata = false
    private var isFilteringSongs = false
    private var isSearchingLyrics = false
    private var cancellables: Set<AnyCancellable> = []

    init(
        libraryStore: LibraryStore,
        playbackService: PlaybackService,
        lyricsRepository: LyricsRepository? = nil,
        settingsStore: SettingsStore? = nil,
        playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase()
    ) {
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.lyricsRepository = lyricsRepository
        self.settingsStore = settingsStore
        self.playMediaUseCase = playMediaUseCase
        super.init()
        Publishers.CombineLatest3(libraryStore.$albums, libraryStore.$artists, libraryStore.$librarySongs)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .handleEvents(receiveOutput: { [weak self] _ in self?.markQueryPending() })
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }.store(in: &cancellables)
        settingsStore?.$showUnknownArtists
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        settingsStore?.$showUnknownAlbums
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }
            .store(in: &cancellables)
        ArtistCountryStore.shared.$revision.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRecompute() }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioLyricsAvailabilityDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                if let path = notification.userInfo?["path"] as? String {
                    let identity = RemoteMediaIdentity(path)?.lyricsIdentity ?? path
                    let ids = self.loadedLyricIDs.filter { (RemoteMediaIdentity($0)?.lyricsIdentity ?? $0) == identity }
                    for id in ids { self.loadedLyricIDs.remove(id); self.lyricLineIndex[id] = nil; self.lyricMatches[id] = nil }
                } else {
                    self.loadedLyricIDs = []; self.lyricLineIndex = [:]; self.lyricMatches = [:]
                }
                self.markQueryPending(); self.recompute()
            }.store(in: &cancellables)
        recompute()
    }

    deinit {
        visibleResultTask?.cancel()
        searchFilterTask?.cancel()
        songFilterTask?.cancel()
        lyricSearchTask?.cancel()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func toggleFilter(_ phrase: String) {
        guard SmartLibrarySearch.phrases.contains(phrase) else { return }
        var next = selectedFilters
        if next.remove(phrase) == nil {
            let exclusivePairs = [
                ["with lyrics", "without lyrics"],
                ["instrumental", "with vocals"],
                ["music only", "videos only"]
            ]
            for pair in exclusivePairs where pair.contains(phrase) { next.subtract(pair) }
            next.insert(phrase)
        }
        selectedFilters = next
    }

    func clearFilters() { selectedFilters = [] }

    func recompute() {
        isQueryPending = false
        let q = query.medioSearchNormalized
        let currentQueryGeneration = queryGeneration
        let plan = SmartLibrarySearch.shared.plan(q, filters: scope == .lyrics ? [] : selectedFilters)
        let artists = libraryStore.artists
        let albums = libraryStore.albums
        let songs = libraryStore.librarySongs
        let countries = countrySearchText(for: songs, plan: plan)
        let searchesLyricContent = scope == .lyrics || (scope == .all && !q.isEmpty)
        if !searchesLyricContent { lyricMatches = [:] }
        let currentLyricMatches = lyricMatches.filter { $0.value.query == q }
        let metadataFilters = SmartLibrarySearch.Plan(text: "", filters: plan.filters)
        let showUnknownArtists = settingsStore?.showUnknownArtists ?? true
        let showUnknownAlbums = settingsStore?.showUnknownAlbums ?? true
        songFilterGeneration += 1
        let generation = songFilterGeneration
        songFilterTask?.cancel()
        lyricSearchGeneration &+= 1
        lyricSearchTask?.cancel()
        isSearchingLyrics = false
        searchFilterTask?.cancel()
        isFiltering = true
        isFilteringMetadata = true
        isFilteringSongs = false
        searchFilterTask = Task { [weak self] in
            let result = await cancellableBackgroundWork(priority: .userInitiated) {
                let artists = artists.filter { artist in
                    (showUnknownArtists || !isUnknownArtistName(artist.name))
                        && SearchMatch.artist(artist, plan: plan)
                }
                let albums = albums.filter { album in
                    (showUnknownAlbums || !isUnknownAlbumName(album.name))
                        && SearchMatch.album(album, plan: plan)
                }
                let songs = songs.filter { song in
                    guard !Task.isCancelled, !song.isDirectory else { return false }
                    return (q.isEmpty && plan.filters.isEmpty)
                        || SearchMatch.file(song, plan: plan)
                        || (SearchMatch.file(song, plan: metadataFilters)
                            && (countries[song.id]?.contains(q) == true || currentLyricMatches[song.id] != nil))
                }
                return (artists, albums, songs)
            }
            guard !Task.isCancelled, let self, self.query.medioSearchNormalized == q,
                  self.queryGeneration == currentQueryGeneration else { return }
            self.filteredArtists = result.0
            self.filteredAlbums = result.1
            if self.songFilterGeneration == generation { self.filteredSongs = result.2 }
            self.isFilteringMetadata = false
            self.updateVisibleResults()
            self.updateFilteringState()
        }
        if q.isEmpty {
            lyricSearchTask?.cancel()
            lyricMatches = [:]
            if scope == .lyrics { refreshLyricMatches(query: q) }
            return
        }
        if searchesLyricContent { refreshLyricMatches(query: q) }
    }

    private func scheduleRecompute() {
        isFiltering = true
        scheduleCoalescedUpdate(key: "search.recompute") { [weak self] in
            self?.recompute()
        }
    }

    private func markQueryPending() {
        isQueryPending = true
        visibleResultGeneration &+= 1
        visibleResultTask?.cancel()
        isSortingResults = false
        queryGeneration &+= 1
        lyricSearchGeneration &+= 1
        searchFilterTask?.cancel()
        songFilterTask?.cancel()
        lyricSearchTask?.cancel()
        isFilteringMetadata = false
        isFilteringSongs = false
        isSearchingLyrics = false
        lyricMatches = [:]
        isFiltering = true
    }

    private func updateFilteringState() {
        isFiltering = isQueryPending || isFilteringMetadata || isFilteringSongs || isSearchingLyrics || isSortingResults
    }

    func playSong(_ song: FileInfo) async {
        guard !song.isDirectory, [.all, .songs, .lyrics].contains(scope), visibleSongs.contains(where: { $0.id == song.id }) else { return }
        await playMediaUseCase.execute(
            selected: song,
            context: .explicit(files: visibleSongs),
            libraryStore: libraryStore,
            playbackService: playbackService
        )
    }

    private func recomputeFilteredSongs(query q: String) {
        let currentQueryGeneration = queryGeneration
        let plan = SmartLibrarySearch.shared.plan(q, filters: scope == .lyrics ? [] : selectedFilters)
        let songs = libraryStore.librarySongs
        let countries = countrySearchText(for: songs, plan: plan)
        let matches = lyricMatches.filter { $0.value.query == q }
        let metadataFilters = SmartLibrarySearch.Plan(text: "", filters: plan.filters)
        songFilterGeneration += 1
        let generation = songFilterGeneration
        songFilterTask?.cancel()
        isFilteringSongs = true
        isFiltering = true
        songFilterTask = Task { [weak self] in
            let filtered = await cancellableBackgroundWork(priority: .userInitiated) {
                songs.filter { song in
                    guard !Task.isCancelled, !song.isDirectory else { return false }
                    return SearchMatch.file(song, plan: plan)
                        || (SearchMatch.file(song, plan: metadataFilters)
                            && (countries[song.id]?.contains(q) == true || matches[song.id] != nil))
                }
            }
            guard !Task.isCancelled, let self, self.query.medioSearchNormalized == q,
                  self.songFilterGeneration == generation,
                  self.queryGeneration == currentQueryGeneration else { return }
            self.filteredSongs = filtered
            self.isFilteringSongs = false
            self.updateVisibleResults()
            self.updateFilteringState()
        }
    }

    private func updateVisibleResults() {
        visibleResultGeneration += 1
        let generation = visibleResultGeneration
        visibleResultTask?.cancel()
        let scope = scope, sort = sort, query = query.medioSearchNormalized
        let rankingQuery = query
        let currentQueryGeneration = queryGeneration
        let songs = filteredSongs, albums = filteredAlbums, artists = filteredArtists, matches = lyricMatches
        isSortingResults = true; updateFilteringState()
        visibleResultTask = Task { [weak self] in
            let result = await cancellableBackgroundWork(priority: .userInitiated) {
                let visibleSongs = [.all, .songs, .lyrics].contains(scope)
                    ? SearchResultOrdering.songs(scope == .lyrics ? songs.filter { matches[$0.id]?.query == query } : songs,
                                                 query: rankingQuery, sort: sort, matches: matches) : []
                let visibleAlbums = [.all, .albums].contains(scope)
                    ? SearchResultOrdering.collections(albums, query: rankingQuery, sort: sort, name: { $0.name }, songs: { $0.songs }) : []
                let visibleArtists = [.all, .artists].contains(scope)
                    ? SearchResultOrdering.collections(artists, query: rankingQuery, sort: sort, name: { $0.name }, songs: { $0.songs }) : []
                return (visibleSongs, visibleAlbums, visibleArtists)
            }
            guard !Task.isCancelled, let self, self.visibleResultGeneration == generation,
                  self.queryGeneration == currentQueryGeneration else { return }
            self.visibleSongs = result.0; self.visibleAlbums = result.1; self.visibleArtists = result.2
            self.isSortingResults = false; self.updateFilteringState()
        }
    }

    func songMatchReason(_ song: FileInfo) -> String? {
        let text = query.medioSearchNormalized
        guard !text.isEmpty else { return nil }
        if SearchResultOrdering.score(song.displayName, query: text) > 0 { return nil }
        if lyricMatches[song.id]?.query == query.medioSearchNormalized { return String(localized: "Lyrics") }
        if let artist = song.author, SearchResultOrdering.score(artist, query: text) > 0 { return String(localized: "Artist") + ": " + artist }
        if let album = song.album, SearchResultOrdering.score(album, query: text) > 0 { return String(localized: "Album") + ": " + album }
        if let genre = song.genre, SearchResultOrdering.score(genre, query: text) > 0 { return String(localized: "Genre") + ": " + genre }
        if let year = song.year, year.contains(text) { return String(localized: "Year") + ": " + year }
        let country = ArtistCountryStore.shared.searchText(for: song.author)
        if country.medioSearchNormalized.contains(text) { return String(localized: "Country") + ": " + country }
        return String(localized: "Song Metadata")
    }
    func albumMatchReason(_ album: ShadowAlbum) -> String? {
        let text = SmartLibrarySearch.shared.plan(query.medioSearchNormalized).text
        return !query.isEmpty && SearchResultOrdering.score(album.name, query: text) == 0 ? String(localized: "Includes matching songs") : nil
    }
    func artistMatchReason(_ artist: ShadowArtist) -> String? {
        let text = SmartLibrarySearch.shared.plan(query.medioSearchNormalized).text
        return !query.isEmpty && SearchResultOrdering.score(artist.name, query: text) == 0 ? String(localized: "Includes matching songs") : nil
    }

    private func countrySearchText(for songs: [FileInfo], plan: SmartLibrarySearch.Plan) -> [String: String] {
        guard !plan.text.isEmpty else { return [:] }
        var byArtist: [String: String] = [:]
        var bySong: [String: String] = [:]
        for song in songs {
            let artist = song.author ?? ""
            let text: String
            if let cached = byArtist[artist] { text = cached }
            else {
                text = ArtistCountryStore.shared.searchText(for: song.author).medioSearchNormalized
                byArtist[artist] = text
            }
            bySong[song.id] = text
        }
        return bySong
    }

    private func refreshLyricMatches(query q: String) {
        lyricSearchGeneration &+= 1
        let generation = lyricSearchGeneration
        let currentQueryGeneration = queryGeneration
        lyricSearchTask?.cancel()
        guard let lyricsRepository else { return }
        let librarySongs = libraryStore.librarySongs
        let existingIndex = lyricLineIndex
        let loadedIDs = loadedLyricIDs
        isSearchingLyrics = true
        updateFilteringState()

        lyricSearchTask = Task { [weak self] in
            defer {
                if let self, self.lyricSearchGeneration == generation,
                   self.queryGeneration == currentQueryGeneration,
                   self.query.medioSearchNormalized == q {
                    self.isSearchingLyrics = false
                    self.lyricSearchTask = nil
                    self.updateFilteringState()
                }
            }
            let initial = await cancellableBackgroundWork(priority: .utility) {
                let songs = librarySongs.filter { !$0.isDirectory }
                return (
                    Self.makeLyricMatches(query: q, songs: songs, index: existingIndex),
                    songs.filter { !loadedIDs.contains($0.id) },
                    songs
                )
            }
            guard !Task.isCancelled, let self, self.query.medioSearchNormalized == q else { return }
            if initial.0 != self.lyricMatches {
                self.lyricMatches = initial.0
                self.recomputeFilteredSongs(query: q)
            }
            let missingSongs = initial.1
            let songs = initial.2
            guard !missingSongs.isEmpty else { return }

            if let batchRepository = lyricsRepository as? LyricsSearchRepository {
                let loadedLyrics: [String: String]
                do {
                    loadedLyrics = try await batchRepository.loadLyricsForSearch(for: missingSongs)
                } catch {
                    AppLog.persistence.error("Lyrics search batch could not be loaded: \(error.localizedDescription, privacy: .private)")
                    return
                }
                let loadedIndex = await cancellableBackgroundWork(priority: .utility) {
                    Self.makeLyricLineIndex(loadedLyrics)
                }
                guard !Task.isCancelled else { return }
                self.loadedLyricIDs.formUnion(missingSongs.map(\.id))
                self.lyricLineIndex.merge(loadedIndex) { _, new in new }
                guard self.query.medioSearchNormalized == q else { return }
                let index = self.lyricLineIndex
                let matches = await cancellableBackgroundWork(priority: .utility) {
                    Self.makeLyricMatches(query: q, songs: songs, index: index)
                }
                guard !Task.isCancelled, self.query.medioSearchNormalized == q else { return }
                self.lyricMatches = matches
                self.recomputeFilteredSongs(query: q)
                return
            }

            var loadedIDs: Set<String> = []
            var loadedLyrics: [String: String] = [:]
            var failedLoads = 0

            for song in missingSongs {
                guard !Task.isCancelled else { return }
                let lyrics: String?
                do {
                    lyrics = try await lyricsRepository.loadLyrics(forMediaPath: song.id)
                } catch {
                    failedLoads += 1
                    continue
                }
                guard !Task.isCancelled else { return }
                loadedIDs.insert(song.id)
                if let lyrics {
                    loadedLyrics[song.id] = lyrics
                }
            }

            let lyricsToIndex = loadedLyrics
            let loadedIndex = await cancellableBackgroundWork(priority: .utility) {
                Self.makeLyricLineIndex(lyricsToIndex)
            }

            guard !Task.isCancelled else { return }
            if failedLoads > 0 {
                AppLog.persistence.error("Lyrics search skipped \(failedLoads) unreadable file(s).")
            }
            self.loadedLyricIDs.formUnion(loadedIDs)
            self.lyricLineIndex.merge(loadedIndex) { _, new in new }
            guard self.query.medioSearchNormalized == q else { return }
            let index = self.lyricLineIndex
            let matches = await cancellableBackgroundWork(priority: .utility) {
                Self.makeLyricMatches(query: q, songs: songs, index: index)
            }
            guard !Task.isCancelled, self.query.medioSearchNormalized == q else { return }
            self.lyricMatches = matches
            self.recomputeFilteredSongs(query: q)
        }
    }

    nonisolated private static func makeLyricMatches(
        query q: String,
        songs: [FileInfo],
        index: [String: [LyricSearchLine]]
    ) -> [String: LyricSearchMatch] {
        var matches: [String: LyricSearchMatch] = [:]
        for song in songs {
            guard !Task.isCancelled else { break }
            guard let lines = index[song.id],
                  let line = lines.first(where: { q.isEmpty || $0.normalized.contains(q) }) else { continue }
            matches[song.id] = LyricSearchMatch(query: q, line: line.display)
        }
        return matches
    }

    private struct LyricSearchLine: Sendable {
        let normalized: String
        let display: String
    }

    nonisolated private static func makeLyricLineIndex(_ lyricsByPath: [String: String]) -> [String: [LyricSearchLine]] {
        lyricsByPath.mapValues { lyrics in
            lyrics.components(separatedBy: .newlines).compactMap { rawLine in
                guard !Task.isCancelled else { return nil }
                let cleaned = cleanLyricSearchLine(rawLine)
                guard !cleaned.isEmpty else { return nil }
                return LyricSearchLine(normalized: cleaned.medioSearchNormalized, display: cleaned)
            }
        }
    }

    nonisolated private static func firstMatchingLyricLine(in lyrics: String, query q: String) -> String? {
        for rawLine in lyrics.components(separatedBy: .newlines) {
            let cleaned = cleanLyricSearchLine(rawLine)
            guard !cleaned.isEmpty else { continue }
            if cleaned.medioSearchNormalized.contains(q) {
                return cleaned
            }
        }
        return nil
    }

    nonisolated fileprivate static func cleanLyricSearchLine(_ line: String) -> String {
        var result = line.trimmingCharacters(in: .whitespacesAndNewlines)
        result = result.replacingOccurrences(
            of: #"\[[^\]]*\]"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"^\d+\s*$"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"\d{1,2}:\d{2}[:.,]\d{1,3}\s*-->\s*\d{1,2}:\d{2}[:.,]\d{1,3}"#,
            with: "",
            options: .regularExpression
        )
        return result
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct LyricSearchMatch: Equatable, Sendable {
    let query: String
    let line: String
}

@MainActor
final class PlaygroundViewModel: ScreenViewModel {
    @Published private(set) var favoriteCount: Int = 0
    @Published private(set) var queueCount: Int = 0
    @Published private(set) var albumCount: Int = 0
    @Published private(set) var artistCount: Int = 0

    private let libraryStore: LibraryStore
    private let playbackStore: PlaybackStore
    private var cancellables: Set<AnyCancellable> = []

    init(libraryStore: LibraryStore, playbackStore: PlaybackStore) {
        self.libraryStore = libraryStore
        self.playbackStore = playbackStore
        super.init()
        Publishers.CombineLatest4(
            libraryStore.$favorites.map(\.count),
            playbackStore.$queue.map(\.count),
            libraryStore.$albums.map(\.count),
            libraryStore.$artists.map(\.count)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] fav, queue, albums, artists in
            self?.favoriteCount = fav
            self?.queueCount = queue
            self?.albumCount = albums
            self?.artistCount = artists
        }
        .store(in: &cancellables)
        refreshCounts()
    }

    deinit {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func refreshCounts() {
        favoriteCount = libraryStore.favorites.count
        queueCount = playbackStore.queue.count
        albumCount = libraryStore.albums.count
        artistCount = libraryStore.artists.count
    }
}

@MainActor
final class FavoritesViewModel: ScreenViewModel {
    @Published var query: String = ""
    @Published private(set) var allFavorites: [FileInfo] = []
    @Published private(set) var filtered: [FileInfo] = []

    private let libraryStore: LibraryStore
    private let playbackService: PlaybackService
    private let settingsStore: SettingsStore
    private let playMediaUseCase: PlayMediaUseCase
    private var cancellables: Set<AnyCancellable> = []

    init(
        libraryStore: LibraryStore,
        playbackService: PlaybackService,
        settingsStore: SettingsStore? = nil,
        playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase()
    ) {
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.settingsStore = settingsStore ?? SettingsStore()
        self.playMediaUseCase = playMediaUseCase
        super.init()
        Publishers.CombineLatest3(
            libraryStore.$favorites,
            libraryStore.$librarySongs,
            libraryStore.$favoriteAddedDates
        )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in self?.syncFromStore() }
            .store(in: &cancellables)
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }.store(in: &cancellables)
        Publishers.CombineLatest(self.settingsStore.$favoritesSortBy, self.settingsStore.$favoritesSortAscending)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.recompute() }
            .store(in: &cancellables)
        RemoteFavoriteStore.shared.$songs.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFromStore() }.store(in: &cancellables)
        syncFromStore()
    }

    deinit {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func syncFromStore() {
        let favoriteSet = libraryStore.favorites
        allFavorites = (libraryStore.librarySongs + RemoteFavoriteStore.shared.songs).filter { favoriteSet.contains($0.id) }
        recompute()
    }

    func recompute() {
        let q = query.medioSearchNormalized
        let plan = SmartLibrarySearch.shared.plan(q)
        let matches = allFavorites.filter { SearchMatch.file($0, plan: plan) }
        let sorted = matches.sorted { lhs, rhs in
            let nameComparison = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            let nameBefore = nameComparison == .orderedSame ? lhs.id < rhs.id : nameComparison == .orderedAscending
            switch settingsStore.favoritesSortBy {
            case .dateAdded:
                let lhsDate = libraryStore.favoriteAddedDates[lhs.id] ?? FileSortOrdering.dateModified(for: lhs)
                let rhsDate = libraryStore.favoriteAddedDates[rhs.id] ?? FileSortOrdering.dateModified(for: rhs)
                return lhsDate == rhsDate ? nameBefore : lhsDate < rhsDate
            case .name:
                return nameBefore
            case .dateModified:
                let lhsDate = FileSortOrdering.dateModified(for: lhs)
                let rhsDate = FileSortOrdering.dateModified(for: rhs)
                return lhsDate == rhsDate ? nameBefore : lhsDate < rhsDate
            case .releaseDate:
                let lhsDate = FileSortOrdering.releaseDate(for: lhs)
                let rhsDate = FileSortOrdering.releaseDate(for: rhs)
                return lhsDate == rhsDate ? nameBefore : lhsDate < rhsDate
            case .size:
                let lhsSize = lhs.fileSizeBytes ?? 0
                let rhsSize = rhs.fileSizeBytes ?? 0
                return lhsSize == rhsSize ? nameBefore : lhsSize < rhsSize
            }
        }
        filtered = settingsStore.favoritesSortAscending ? sorted : Array(sorted.reversed())
    }

    func play(_ item: FileInfo) async {
        await playMediaUseCase.execute(
            selected: item,
            context: .explicit(files: allFavorites),
            libraryStore: libraryStore,
            playbackService: playbackService,
            autoMixCollectionID: "favorites"
        )
    }
}

@MainActor
final class QueueViewModel: ScreenViewModel {
    @Published private(set) var queue: [MediaItem] = []
    @Published private(set) var currentIndex: Int? = nil
    @Published private(set) var nowPlaying: MediaItem? = nil
    @Published private(set) var playback: PlaybackState = PlaybackState()

    private let playbackStore: PlaybackStore
    private let playbackService: PlaybackService
    private let lyricsRepository: LyricsRepository?
    private var cancellables: Set<AnyCancellable> = []

    init(playbackStore: PlaybackStore, playbackService: PlaybackService, lyricsRepository: LyricsRepository? = nil) {
        self.playbackStore = playbackStore
        self.playbackService = playbackService
        self.lyricsRepository = lyricsRepository
        super.init()

        Publishers.CombineLatest3(playbackStore.$queue, playbackStore.$currentIndex, playbackStore.$nowPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] queue, index, item in
                self?.queue = queue
                self?.currentIndex = index
                self?.nowPlaying = item
            }
            .store(in: &cancellables)

        playbackStore.clock.$value
            .map { state in var controls = state; controls.positionMs = 0; return controls }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playback in
                self?.playback = playback
            }
            .store(in: &cancellables)

        syncFromStore()
    }

    deinit {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func syncFromStore() {
        queue = playbackStore.queue
        currentIndex = playbackStore.currentIndex ?? playbackStore.playback.queueIndex
        nowPlaying = playbackStore.nowPlaying
        playback = playbackStore.playback
    }

    func play(at index: Int) async {
        guard index >= 0, index < queue.count else { return }
        await playbackService.updateQueue(queue, currentIndex: index, preservingCurrentItem: false)
        await playbackService.play()
        syncFromStore()
    }

    func remove(at offsets: IndexSet) async {
        syncFromStore()
        let retained = queue.indices.filter { !offsets.contains($0) }
        guard retained.count != queue.count else { return }
        let oldIndex = currentIndex ?? 0
        let newIndex = retained.firstIndex(of: oldIndex)
            ?? retained.firstIndex(where: { $0 > oldIndex })
            ?? max(retained.count - 1, 0)
        await playbackService.updateQueue(retained.map { queue[$0] }, currentIndex: newIndex,
                                          preservingCurrentItem: retained.contains(oldIndex))
        syncFromStore()
    }

    func move(from offsets: IndexSet, to destination: Int) async {
        syncFromStore()
        let moved = queue.indices.filter { offsets.contains($0) }
        guard !moved.isEmpty else { return }
        var order = queue.indices.filter { !offsets.contains($0) }
        let insertionIndex = min(max(destination - moved.filter { $0 < destination }.count, 0), order.count)
        order.insert(contentsOf: moved, at: insertionIndex)
        let newIndex = order.firstIndex(of: currentIndex ?? 0) ?? 0
        await playbackService.updateQueue(order.map { queue[$0] }, currentIndex: newIndex,
                                          preservingCurrentItem: true)
        syncFromStore()
    }

    func clear() async {
        await playbackService.setQueue([], startAt: 0)
        syncFromStore()
    }
}

@MainActor
final class SettingsViewModel: ScreenViewModel {
    @Published var lyricsEnabled: Bool {
        didSet { autosave() }
    }
    @Published var priorityFoldersCount: Int {
        didSet { autosave() }
    }
    @Published var homeSortBy: HomeSortBy {
        didSet { autosave() }
    }
    @Published var homeSortAscending: Bool {
        didSet { autosave() }
    }
    @Published var nowPlayingBackgroundMode: NowPlayingBackgroundMode {
        didSet { autosave() }
    }
    @Published var appCanConnectToInternet: Bool {
        didSet { autosave() }
    }
    @Published var medioReCappedEnabled: Bool {
        didSet { autosave() }
    }
    @Published var showUnknownArtists: Bool {
        didSet { autosave() }
    }
    @Published var showUnknownAlbums: Bool {
        didSet { autosave() }
    }

    private let settingsStore: SettingsStore
    private var isSyncingFromStore = false

    init(settingsStore: SettingsStore, preferencesRepository: PreferencesRepository? = nil) {
        self.settingsStore = settingsStore
        self.lyricsEnabled = settingsStore.lyricsEnabled
        self.priorityFoldersCount = settingsStore.priorityFoldersCount
        self.homeSortBy = settingsStore.homeSortBy
        self.homeSortAscending = settingsStore.homeSortAscending
        self.nowPlayingBackgroundMode = settingsStore.nowPlayingBackgroundMode
        self.appCanConnectToInternet = settingsStore.appCanConnectToInternet
        self.medioReCappedEnabled = settingsStore.medioReCappedEnabled
        self.showUnknownArtists = settingsStore.showUnknownArtists
        self.showUnknownAlbums = settingsStore.showUnknownAlbums
        super.init()
    }

    private func autosave() {
        guard !isSyncingFromStore else { return }
        apply()
    }

    func apply() {
        settingsStore.lyricsEnabled = lyricsEnabled
        settingsStore.priorityFoldersCount = priorityFoldersCount
        settingsStore.homeSortBy = homeSortBy
        settingsStore.homeSortAscending = homeSortAscending
        settingsStore.nowPlayingBackgroundMode = nowPlayingBackgroundMode
        settingsStore.appCanConnectToInternet = appCanConnectToInternet
        settingsStore.medioReCappedEnabled = medioReCappedEnabled
        settingsStore.showUnknownArtists = showUnknownArtists
        settingsStore.showUnknownAlbums = showUnknownAlbums

    }

    func resetFromStore() {
        isSyncingFromStore = true
        lyricsEnabled = settingsStore.lyricsEnabled
        priorityFoldersCount = settingsStore.priorityFoldersCount
        homeSortBy = settingsStore.homeSortBy
        homeSortAscending = settingsStore.homeSortAscending
        nowPlayingBackgroundMode = settingsStore.nowPlayingBackgroundMode
        appCanConnectToInternet = settingsStore.appCanConnectToInternet
        medioReCappedEnabled = settingsStore.medioReCappedEnabled
        showUnknownArtists = settingsStore.showUnknownArtists
        showUnknownAlbums = settingsStore.showUnknownAlbums
        isSyncingFromStore = false
    }
}

@MainActor
final class FolderViewModel: ScreenViewModel {
    let path: String
    @Published var query: String = ""
    @Published private(set) var items: [FileInfo] = []
    @Published private(set) var filtered: [FileInfo] = []

    var libraryStore: LibraryStore
    var playbackService: PlaybackService
    var playMediaUseCase: PlayMediaUseCase
    var favoritesRepository: FavoritesRepository?
    private let settingsStore: SettingsStore
    private var cancellables: Set<AnyCancellable> = []

    init(
        path: String,
        libraryStore: LibraryStore,
        playbackService: PlaybackService,
        favoritesRepository: FavoritesRepository? = nil,
        settingsStore: SettingsStore? = nil,
        playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase()
    ) {
        self.path = path
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.favoritesRepository = favoritesRepository
        self.settingsStore = settingsStore ?? SettingsStore()
        self.playMediaUseCase = playMediaUseCase
        super.init()
        libraryStore.$allItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.load() }
            .store(in: &cancellables)
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }.store(in: &cancellables)
        Publishers.CombineLatest(self.settingsStore.$homeSortBy, self.settingsStore.$homeSortAscending)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.recompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioCollectionsDidChange)
            .sink { [weak self] _ in self?.load() }.store(in: &cancellables)
        load()
    }

    deinit {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func load() {
        let pathWithSlash = path.hasSuffix("/") ? path : path + "/"
        items = libraryStore.allItems.filter { item in
            guard item.id.hasPrefix(pathWithSlash) else { return false }
            let suffix = String(item.id.dropFirst(pathWithSlash.count))
            return !suffix.contains("/")
        }
        let references = Set(CollectionStore.shared.references(in: path))
        let existing = Set(items.map(\.id))
        items += libraryStore.allItems.filter { references.contains($0.id) && !existing.contains($0.id) }
        recompute()
    }

    func recompute() {
        let q = query.medioSearchNormalized
        let plan = SmartLibrarySearch.shared.plan(q)
        filtered = CollectionStore.shared.order(FileSortOrdering.sorted(
            items.filter { SearchMatch.file($0, plan: plan) },
            by: settingsStore.homeSortBy,
            ascending: settingsStore.homeSortAscending
        ), in: path)
    }

    func refresh(scanUseCase: ScanLibraryUseCase) async {
        await libraryStore.refresh(scanUseCase: scanUseCase)
        load()
    }

    func play(_ item: FileInfo) async {
        guard !item.isDirectory else { return }
        await playMediaUseCase.execute(
            selected: item,
            context: .explicit(files: filtered.filter { !$0.isDirectory }),
            libraryStore: libraryStore,
            playbackService: playbackService,
            autoMixCollectionID: SavedCollection.folder(path, name: "").id
        )
    }

    func toggleFavorite(_ item: FileInfo) async {
        guard let repo = favoritesRepository else { return }
        await libraryStore.toggleFavorite(item.id, favoritesRepository: repo)
    }
}

@MainActor
struct AlbumMetadataSummary: Equatable {
    let songCountInAlbumFolders: Int
    let totalTracks: String
    let genre: String
    let discNumbers: String
    let lyricsIncluded: String
    let credits: String
    let subtitleArtist: String
    let subtitleYear: String

    static let empty = AlbumMetadataSummary(
        songCountInAlbumFolders: 0,
        totalTracks: "NA",
        genre: "NA",
        discNumbers: "NA",
        lyricsIncluded: "N",
        credits: "",
        subtitleArtist: "Unknown Artist",
        subtitleYear: "NA"
    )

    static func loading(songCountInAlbumFolders: Int) -> AlbumMetadataSummary {
        AlbumMetadataSummary(
            songCountInAlbumFolders: songCountInAlbumFolders,
            totalTracks: "NA",
            genre: "NA",
            discNumbers: "NA",
            lyricsIncluded: "N",
            credits: "",
            subtitleArtist: "Unknown Artist",
            subtitleYear: "NA"
        )
    }

    nonisolated static func make(songs: [FileInfo], songCountInAlbumFolders: Int) async -> AlbumMetadataSummary {
        let tags = await AlbumTagReader.readTags(for: songs.filter { RemoteMediaIdentity($0.id) == nil })
        let overrides = songs.map { UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: $0.id) }
        let genres = zip(songs, overrides).map { song, override in override?.genre ?? song.genre ?? tags[song.id]?.genre }
        let years = overrides.map { $0?.year }.merging(songs.map { $0.year ?? tags[$0.id]?.year })
        let albumArtists = songs.map { $0.albumArtist ?? tags[$0.id]?.albumArtist }
        let authors = songs.map { tags[$0.id]?.author ?? $0.author }
        let writers = songs.map { $0.composer ?? tags[$0.id]?.writer }
        let hasLyrics = tags.values.contains { $0.hasLyrics }
        let subtitleArtist = uniqueOrNA(songs.map { tags[$0.id]?.albumArtist ?? $0.author })
        let subtitleYear = uniqueOrNA(years)

        return AlbumMetadataSummary(
            songCountInAlbumFolders: songCountInAlbumFolders,
            totalTracks: "NA",
            genre: uniqueOrNA(genres),
            discNumbers: uniqueOrNA(tags.map { $0.value.discNumber }),
            lyricsIncluded: hasLyrics ? "Y" : "N",
            credits: [(String(localized: "Album Artist"), uniqueOrNA(albumArtists)),
                      (String(localized: "Artist"), uniqueOrNA(authors)),
                      (String(localized: "Writer"), uniqueOrNA(writers))]
                .filter { $0.1 != "NA" }.map { "\($0.0): \($0.1)" }.joined(separator: " • "),
            subtitleArtist: subtitleArtist,
            subtitleYear: subtitleYear
        )
    }

    private nonisolated static func uniqueOrNA(_ values: [String?]) -> String {
        var seen: Set<String> = []
        var unique: [String] = []
        for raw in values {
            guard let value = raw?.nilIfEmpty, !["na", "n/a", "unknown artist"].contains(value.lowercased()) else { continue }
            let key = value.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            unique.append(value)
        }
        return unique.isEmpty ? "NA" : unique.joined(separator: ", ")
    }
}

private struct AlbumTagInfo {
    var genre: String?
    var year: String?
    var discNumber: String?
    var albumArtist: String?
    var author: String?
    var writer: String?
    var hasLyrics: Bool = false
}

private enum AlbumTagReader {
    static func readTags(for songs: [FileInfo]) async -> [String: AlbumTagInfo] {
        await cancellableBackgroundWork(priority: .utility) {
            var result: [String: AlbumTagInfo] = [:]
            for song in songs where !Task.isCancelled {
                result[song.id] = await readTag(for: song.id)
            }
            return result
        }
    }

    private static func readTag(for path: String) async -> AlbumTagInfo {
        let url = URL(fileURLWithPath: path)
        var info = AlbumTagInfo()
        do {
            let asset = AVURLAsset(url: url)
            let metadata = try await asset.load(.metadata)
            let commonMetadata = try await asset.load(.commonMetadata)
            for item in metadata + commonMetadata {
                let rawKey = item.commonKey?.rawValue
                    ?? item.identifier?.rawValue
                    ?? item.key.map { String(describing: $0) }
                    ?? ""
                let key = rawKey.lowercased()
                let value = (try? await item.load(.stringValue))?.nilIfEmpty
                if key.contains("genre") {
                    info.genre = info.genre ?? value
                } else if key.contains("year") || key.contains("date") {
                    info.year = info.year ?? normalizedYear(value)
                } else if key.contains("disc") || key.contains("disk") {
                    info.discNumber = info.discNumber ?? value
                } else if key.contains("albumartist") || key.contains("album artist") || key.contains("album_artist") {
                    info.albumArtist = info.albumArtist ?? value
                } else if key.contains("author") {
                    info.author = info.author ?? value
                } else if key.contains("writer") || key.contains("composer") {
                    info.writer = info.writer ?? value
                } else if key.contains("lyric") || key.contains("uslt") || key.contains("syncedlyrics") {
                    info.hasLyrics = info.hasLyrics || value != nil
                }
            }
        } catch {}
        return info
    }

    private static func normalizedYear(_ value: String?) -> String? {
        guard let value = value?.nilIfEmpty else { return nil }
        if let match = value.range(of: #"^\d{4}"#, options: .regularExpression) {
            return String(value[match])
        }
        return value
    }
}

private extension Array where Element == String? {
    func merging(_ other: [String?]) -> [String?] {
        self + other
    }
}

private func isUnknownArtistName(_ name: String) -> Bool {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
        .localizedCaseInsensitiveCompare("Unknown Artist") == .orderedSame
}

private func isUnknownAlbumName(_ name: String) -> Bool {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
        .localizedCaseInsensitiveCompare("Unknown Album") == .orderedSame
}

@MainActor
private func shouldShowUnknownArtist(_ artist: ShadowArtist, settingsStore: SettingsStore) -> Bool {
    settingsStore.showUnknownArtists || !isUnknownArtistName(artist.name)
}

@MainActor
private func shouldShowUnknownAlbum(_ album: ShadowAlbum, settingsStore: SettingsStore) -> Bool {
    settingsStore.showUnknownAlbums || !isUnknownAlbumName(album.name)
}

struct RemoteAlbumSource: Equatable {
    let serverID: UUID
    let albumID: String
    var coverID: String?
}
struct RemoteArtistSource: Equatable {
    let serverID: UUID
    let artistID: String
    var coverID: String?
}

extension RemoteCatalogItem {
    func collectionFileInfo(serverID: UUID, localPath: String? = nil) -> FileInfo {
        let media = mediaItem(serverID: serverID)
        return FileInfo(id: localPath ?? media.id, isDirectory: false, displayName: media.title, author: media.artist,
            album: media.album, durationMs: media.durationMs, genre: media.genre, year: media.year,
            trackNumber: trackNumber.map(String.init), discNumber: discNumber.map(String.init),
            fileModificationDate: fileModificationDate, fileSizeBytes: fileSizeBytes,
            typeIdentifier: media.isVideo ? "public.movie" : "public.audio", musicDetails: musicDetails, embeddedMetadataFields: Set([("title", Optional(title)), ("artist", artist), ("album", album), ("genre", genre), ("year", year.map(String.init))].compactMap { $0.1?.isEmpty == false ? $0.0 : nil }))
    }
}

/// Reads saved/associated lyrics once per song and keeps content search away from the UI actor.
@MainActor
private final class CollectionLyricsSearchIndex {
    private struct Line: Sendable { let normalized: String; let display: String }
    private let repository: LyricsRepository?
    private var loadedIDs: Set<String> = []
    private var lines: [String: [Line]] = [:]
    private var task: Task<Void, Never>?
    private var generation = 0

    init(repository: LyricsRepository?) { self.repository = repository }
    deinit { task?.cancel() }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }

    func invalidate(path: String?) {
        cancel()
        guard let path else { loadedIDs.removeAll(); lines.removeAll(); return }
        let identity = RemoteMediaIdentity(path)?.lyricsIdentity ?? path
        let changed = loadedIDs.filter { (RemoteMediaIdentity($0)?.lyricsIdentity ?? $0) == identity }
        loadedIDs.subtract(changed)
        for id in changed { lines.removeValue(forKey: id) }
    }

    func search(query: String, songs: [FileInfo], completion: @escaping @MainActor ([String: LyricSearchMatch]) -> Void) {
        cancel()
        guard let repository else { completion([:]); return }
        let currentGeneration = generation
        let loadedIDs = loadedIDs
        let existingLines = lines
        task = Task { [weak self] in
            let missing = await cancellableBackgroundWork(priority: .utility) {
                songs.filter { !$0.isDirectory && !loadedIDs.contains($0.id) }
            }
            var textByID: [String: String] = [:]
            var completedIDs: Set<String> = []
            if !missing.isEmpty {
                if let batch = repository as? LyricsSearchRepository {
                    do {
                        textByID = try await batch.loadLyricsForSearch(for: missing)
                        completedIDs.formUnion(missing.map(\.id))
                    } catch {
                        // Keep failures retryable; existing indexed lyrics remain searchable.
                    }
                } else {
                    for song in missing {
                        guard !Task.isCancelled else { return }
                        do {
                            if let text = try await repository.loadLyrics(forMediaPath: song.id) { textByID[song.id] = text }
                            completedIDs.insert(song.id)
                        } catch { }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            let texts = textByID
            let result = await cancellableBackgroundWork(priority: .utility) {
                var index = existingLines
                for (id, text) in texts {
                    guard !Task.isCancelled else { break }
                    index[id] = text.components(separatedBy: .newlines).compactMap { raw in
                        let display = SearchSongsViewModel.cleanLyricSearchLine(raw)
                        return display.isEmpty ? nil : Line(normalized: display.medioSearchNormalized, display: display)
                    }
                }
                var matches: [String: LyricSearchMatch] = [:]
                for song in songs {
                    guard !Task.isCancelled else { break }
                    if let line = index[song.id]?.first(where: { query.isEmpty || $0.normalized.contains(query) }) {
                        matches[song.id] = LyricSearchMatch(query: query, line: line.display)
                    }
                }
                return (index, matches)
            }
            guard !Task.isCancelled, let self, self.generation == currentGeneration else { return }
            self.loadedIDs.formUnion(completedIDs)
            self.lines = result.0
            self.task = nil
            completion(result.1)
        }
    }
}

@MainActor
final class AlbumViewModel: ScreenViewModel {
    let name: String
    let artistName: String?
    private let includingServerID: UUID?
    let remoteSource: RemoteAlbumSource?
    var isRemote: Bool { remoteSource != nil }
    @Published private(set) var remoteLoading = false
    @Published private(set) var remoteError: String?
    @Published private(set) var remoteHasMore = false
    @Published private(set) var remoteRevision = UUID()
    private var remotePage = 0
    private var remoteGeneration = 0
    var artworkPath: String? {
        guard let source = remoteSource, let cover = source.coverID else { return songs.first?.id }
        return RemoteMediaIdentity(serverID: source.serverID, songID: source.albumID, coverID: cover).value
    }
    @Published var query: String = ""
    @Published var searchScope: SearchContentScope = .songs { didSet { if searchScope != oldValue { recompute() } } }
    @Published var searchSort: SearchResultSort = .relevance { didSet { if searchSort != oldValue { applySearchResults() } } }
    @Published private(set) var lyricMatches: [String: LyricSearchMatch] = [:]
    @Published private(set) var isSearchingLyrics = false
    @Published private(set) var songs: [FileInfo] = []
    @Published private(set) var filtered: [FileInfo] = []
    @Published private(set) var metadata: AlbumMetadataSummary = .empty

    private let libraryStore: LibraryStore
    private let playbackService: PlaybackService
    private let playMediaUseCase: PlayMediaUseCase
    private var cancellables: Set<AnyCancellable> = []
    private var metadataTask: Task<Void, Never>?
    private var metadataGeneration: Int = 0
    private let lyricIndex: CollectionLyricsSearchIndex
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0

    init(
        name: String,
        artistName: String? = nil,
        libraryStore: LibraryStore,
        playbackService: PlaybackService,
        playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase(),
        remoteSource: RemoteAlbumSource? = nil,
        lyricsRepository: LyricsRepository? = nil,
        includingServerID: UUID? = nil
    ) {
        self.includingServerID = includingServerID
        self.name = name
        self.artistName = artistName
        self.remoteSource = remoteSource
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.playMediaUseCase = playMediaUseCase
        self.lyricIndex = CollectionLyricsSearchIndex(repository: lyricsRepository)
        super.init()
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioLyricsAvailabilityDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                self.lyricIndex.invalidate(path: notification.userInfo?["path"] as? String)
                self.recompute()
            }.store(in: &cancellables)
        if remoteSource != nil { return }
        libraryStore.$albums
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.load() }
            .store(in: &cancellables)
        libraryStore.$artists
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.load() }
            .store(in: &cancellables)
        load()
    }

    deinit {
        metadataTask?.cancel()
        searchTask?.cancel()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    private var unifiedRemoteSongs: [FileInfo] = []
    func loadUnified() async {
        guard !isRemote else { return }
        remoteLoading = true
        defer { remoteLoading = false }
        do {
            let remote = try await UnifiedCollectionLoader.songs(artist: artistName, album: name, includingServerID: includingServerID)
            try Task.checkCancellation()
            unifiedRemoteSongs = remote
            load()
        } catch is CancellationError { } catch { errorMessage = error.localizedDescription }
    }

    func load() {
        guard !isRemote else { return }
        let nextSongs = AlbumTrackOrdering.sorted(MusicIdentity.uniqueSongs((ExternalSourceStore.shared.useDeviceLibrary ? albumSongs() : []) + unifiedRemoteSongs))
        let nextSongCountInAlbumFolders = songCountInAlbumFolders(for: nextSongs)
        guard nextSongs != songs || metadata.songCountInAlbumFolders != nextSongCountInAlbumFolders else {
            recompute()
            return
        }

        songs = nextSongs
        let loadingMetadata = AlbumMetadataSummary.loading(songCountInAlbumFolders: nextSongCountInAlbumFolders)
        if metadata != loadingMetadata {
            metadata = loadingMetadata
        }
        loadMetadata()
        recompute()
    }

    func recompute() {
        lyricIndex.cancel()
        let q = query.medioSearchNormalized
        lyricMatches = [:]
        isSearchingLyrics = searchScope == .lyrics
        applySearchResults()
        guard isSearchingLyrics else { return }
        lyricIndex.search(query: q, songs: songs) { [weak self] matches in
            guard let self, self.searchScope == .lyrics, self.query.medioSearchNormalized == q else { return }
            self.lyricMatches = matches
            self.isSearchingLyrics = false
            self.applySearchResults()
        }
    }

    private func applySearchResults() {
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        let q = query.medioSearchNormalized
        let scope = searchScope
        let sort = searchSort
        let plan = SmartLibrarySearch.shared.plan(q)
        let currentSongs = songs
        let matches = lyricMatches.filter { $0.value.query == q }
        let operation: @Sendable () -> [FileInfo] = {
            let result = currentSongs.filter { song in
                scope == .lyrics ? matches[song.id] != nil : SearchMatch.file(song, plan: plan)
            }
            // An unfiltered album keeps its track/disc sequence.
            if sort == .relevance && q.isEmpty { return result }
            return SearchResultOrdering.songs(result, query: scope == .lyrics ? q : plan.text, sort: sort, matches: matches)
        }
        if currentSongs.count < 200 {
            filtered = operation()
        } else {
            searchTask = Task { [weak self] in
                let result = await cancellableBackgroundWork(priority: .userInitiated) { operation() }
                guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
                self.filtered = result
                self.searchTask = nil
            }
        }
    }

    func songMatchReason(_ song: FileInfo) -> String? {
        guard !query.medioSearchNormalized.isEmpty else { return nil }
        if searchScope == .lyrics, lyricMatches[song.id] != nil { return String(localized: "Lyrics") }
        let text = SmartLibrarySearch.shared.plan(query.medioSearchNormalized).text
        guard !text.isEmpty, SearchResultOrdering.score(song.displayName, query: text) == 0 else { return nil }
        if let artist = song.author, SearchResultOrdering.score(artist, query: text) > 0 { return String(localized: "Artist") + ": " + artist }
        if let album = song.album, SearchResultOrdering.score(album, query: text) > 0 { return String(localized: "Album") + ": " + album }
        if let genre = song.genre, SearchResultOrdering.score(genre, query: text) > 0 { return String(localized: "Genre") + ": " + genre }
        if let year = song.year, year.contains(text) { return String(localized: "Year") + ": " + year }
        let country = ArtistCountryStore.shared.searchText(for: song.author)
        if country.medioSearchNormalized.contains(text) { return String(localized: "Country") + ": " + country }
        return String(localized: "Song Metadata")
    }

    func play(_ song: FileInfo) async {
        guard filtered.contains(where: { $0.id == song.id }) else { return }
        if isRemote {
            guard let index = filtered.firstIndex(where: { $0.id == song.id }) else { return }
            let queue = filtered.map { MediaItem(id: $0.id, title: $0.displayName, artist: $0.author, album: $0.album,
                genre: $0.genre, year: $0.year, isVideo: false, durationMs: $0.durationMs) }
            if let audio = playbackService as? AudioPlaybackService { await audio.setQueue(queue, startAt: index, autoMixCollectionID: nil) }
            else { await playbackService.setQueue(queue, startAt: index) }
            await playbackService.play()
            return
        }
        await playMediaUseCase.execute(
            selected: song,
            context: .explicit(files: filtered),
            libraryStore: libraryStore,
            playbackService: playbackService,
            autoMixCollectionID: SavedCollection.album(name, artist: artistName).id
        )
    }

    func reloadRemote() async {
        guard isRemote else { return }
        remoteGeneration += 1; remotePage = 0; remoteHasMore = false
        songs = []; filtered = []; remoteError = nil
        await appendRemote(generation: remoteGeneration)
    }
    func loadMoreRemote() async {
        guard isRemote, remoteHasMore, !remoteLoading else { return }
        await appendRemote(generation: remoteGeneration)
    }
    private func appendRemote(generation: Int) async {
        guard let source = remoteSource else { return }
        remoteLoading = true; remoteError = nil
        defer { if generation == remoteGeneration { remoteLoading = false; remoteRevision = UUID() } }
        do {
            let connection = try ExternalSourceStore.shared.connection(source.serverID)
            let result = try await OpenSubsonicClient.shared.page(connection: connection, kind: .songs, query: "", page: remotePage, albumID: source.albumID)
            guard !Task.isCancelled, generation == remoteGeneration else { return }
            let seen = Set(songs.map(\.id))
            let additions = result.items.map { $0.collectionFileInfo(serverID: source.serverID) }.filter { !seen.contains($0.id) }
            songs = AlbumTrackOrdering.sorted(songs + additions)
            remoteHasMore = result.hasNext && !additions.isEmpty
            remotePage += 1
            let first = songs.first
            metadata = AlbumMetadataSummary(songCountInAlbumFolders: songs.count, totalTracks: String(songs.count),
                genre: first?.genre ?? "NA", discNumbers: "NA", lyricsIncluded: "N", credits: "",
                subtitleArtist: first?.author ?? artistName ?? "Unknown Artist", subtitleYear: first?.year ?? "NA")
            recompute()
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, generation == remoteGeneration else { return }
            remoteError = error.localizedDescription; remoteHasMore = false
        }
    }

    private func albumSongs() -> [FileInfo] {
        let indexed = libraryStore.albums.filter { MusicIdentity.normalized($0.name) == MusicIdentity.normalized(name) }.flatMap(\.songs)
        let candidates = indexed.isEmpty ? libraryStore.librarySongs : indexed
        return candidates.filter { song in
            MusicIdentity.normalized(song.album ?? "Unknown Album") == MusicIdentity.normalized(name)
                && (artistName.map { expected in
                    MusicIdentity.normalized(song.albumArtist ?? song.author ?? "") == MusicIdentity.normalized(expected)
                        || BuildLibraryIndexUseCase.splitArtistNames(song.author ?? "").contains { MusicIdentity.normalized($0) == MusicIdentity.normalized(expected) }
                } ?? true)
        }
    }

    private func loadMetadata() {
        metadataGeneration += 1
        let generation = metadataGeneration
        let currentSongs = songs
        let folderSongCount = songCountInAlbumFolders(for: currentSongs)
        metadataTask?.cancel()
        metadataTask = Task {
            let summary = await AlbumMetadataSummary.make(
                songs: currentSongs,
                songCountInAlbumFolders: folderSongCount
            )
            guard !Task.isCancelled, generation == metadataGeneration else { return }
            metadata = summary
        }
    }

    private func songCountInAlbumFolders(for songs: [FileInfo]) -> Int {
        let folderPaths = Set(songs.map { URL(fileURLWithPath: $0.id).deletingLastPathComponent().path })
        guard !folderPaths.isEmpty else { return 0 }
        let songsInFolders = libraryStore.librarySongs.filter { song in
            folderPaths.contains(URL(fileURLWithPath: song.id).deletingLastPathComponent().path)
        }
        return max(songs.count, songsInFolders.count)
    }
}

enum ArtistDiscographyEntry: Identifiable {
    case local(ShadowAlbum)
    case remote(serverID: UUID, item: RemoteCatalogItem)
    var id: String {
        switch self { case .local(let album): "local/" + album.id
        case .remote(let serverID, let item): serverID.uuidString + "/album/" + item.id }
    }
    var title: String {
        switch self { case .local(let album): album.name; case .remote(_, let item): item.title }
    }
    var artworkPath: String? {
        switch self { case .local(let album): album.songs.first?.id
        case .remote(let serverID, let item): item.collectionFileInfo(serverID: serverID).id }
    }
    var year: String? {
        switch self { case .local(let album): album.releaseYear; case .remote(_, let item): item.year.map(String.init) }
    }
}

@MainActor
final class ArtistViewModel: ScreenViewModel {
    let name: String
    private let includingServerID: UUID?
    let remoteSource: RemoteArtistSource?
    var isRemote: Bool { remoteSource != nil }
    @Published private(set) var remoteLoading = false
    @Published private(set) var remoteError: String?
    @Published private(set) var remoteHasMoreAlbums = false
    @Published private(set) var remoteHasMoreSongs = false
    @Published private(set) var remoteAlbums: [RemoteCatalogItem] = []
    @Published private(set) var remoteRevision = UUID()
    private var remoteAlbumPage = 0
    private var remoteSongPage = 0
    private var remoteGeneration = 0
    var discography: [ArtistDiscographyEntry] {
        guard searchScope == .all || searchScope == .albums else { return [] }
        if let source = remoteSource {
            return visibleRemoteAlbums.map { .remote(serverID: source.serverID, item: $0) }
        }
        return filteredAlbums.map(ArtistDiscographyEntry.local)
    }
    @Published private(set) var visibleRemoteAlbums: [RemoteCatalogItem] = []
    @Published var query: String = ""
    @Published var searchScope: SearchContentScope = .all { didSet { if searchScope != oldValue { recompute() } } }
    @Published var searchSort: SearchResultSort = .relevance { didSet { if searchSort != oldValue { applySearchResults() } } }
    @Published private(set) var lyricMatches: [String: LyricSearchMatch] = [:]
    @Published private(set) var isSearchingLyrics = false
    @Published private(set) var songs: [FileInfo] = []
    @Published private(set) var filtered: [FileInfo] = []
    @Published private(set) var mostPlayedSongs: [FileInfo] = []
    @Published private(set) var filteredMostPlayedSongs: [FileInfo] = []
    @Published private(set) var albums: [ShadowAlbum] = []
    @Published private(set) var filteredAlbums: [ShadowAlbum] = []
    @Published private(set) var artistImage: UIImage?

    private let libraryStore: LibraryStore
    private let playbackService: PlaybackService
    private let playMediaUseCase: PlayMediaUseCase
    private let listeningHistoryRepository: ListeningHistoryRepository
    private let settingsStore: SettingsStore?
    private let artistImageLoader: ArtistProfileImageLoader
    private var cancellables: Set<AnyCancellable> = []
    private var artistImageTask: Task<Void, Never>?
    private var listeningHistoryTask: Task<Void, Never>?
    private var listenedMsBySongID: [String: Int] = [:]
    nonisolated private static let mostPlayedSongLimit = 5
    private let lyricIndex: CollectionLyricsSearchIndex
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0

    init(
        name: String,
        libraryStore: LibraryStore,
        playbackService: PlaybackService,
        settingsStore: SettingsStore? = nil,
        listeningHistoryRepository: ListeningHistoryRepository = SQLiteListeningHistoryRepository(),
        artistProfileRepository: ArtistProfileRepository = UserDefaultsArtistProfileRepository.shared,
        onlineArtistImageRepository: OnlineArtistImageRepository = WikimediaPublicDomainArtistImageRepository.shared,
        playMediaUseCase: PlayMediaUseCase = PlayMediaUseCase(),
        remoteSource: RemoteArtistSource? = nil,
        lyricsRepository: LyricsRepository? = nil,
        includingServerID: UUID? = nil
    ) {
        self.includingServerID = includingServerID
        self.name = name
        self.remoteSource = remoteSource
        self.libraryStore = libraryStore
        self.playbackService = playbackService
        self.playMediaUseCase = playMediaUseCase
        self.lyricIndex = CollectionLyricsSearchIndex(repository: lyricsRepository)
        self.listeningHistoryRepository = listeningHistoryRepository
        self.settingsStore = settingsStore
        self.artistImageLoader = ArtistProfileImageLoader(
            profileRepository: artistProfileRepository,
            onlineRepository: onlineArtistImageRepository
        )
        super.init()
        $query
            .map(\.medioSearchNormalized)
            .removeDuplicates()
            .debounce(for: DispatchQueue.SchedulerTimeType.Stride.milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioSmartSearchDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioLyricsAvailabilityDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                self.lyricIndex.invalidate(path: notification.userInfo?["path"] as? String)
                self.recompute()
            }.store(in: &cancellables)
        if remoteSource != nil { loadArtistImage(); return }
        libraryStore.$artists
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.load() }
            .store(in: &cancellables)
        settingsStore?.$appCanConnectToInternet
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Turning networking off must still load an already saved portrait.
                self?.loadArtistImage()
            }
            .store(in: &cancellables)
        settingsStore?.$showUnknownAlbums
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .medioArtistProfileImagesDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                guard let changedArtist = notification.userInfo?["artist"] as? String else {
                    self.loadArtistImage()
                    return
                }
                let changedKey = notification.userInfo?["artistKey"] as? String
                    ?? UserDefaultsArtistProfileRepository.storageKey(for: changedArtist)
                if changedKey == UserDefaultsArtistProfileRepository.storageKey(for: self.name) {
                    self.loadArtistImage()
                }
            }
            .store(in: &cancellables)
        load()
        listeningHistoryTask = Task { await refreshListeningHistory() }
        loadArtistImage()
    }

    deinit {
        artistImageTask?.cancel()
        searchTask?.cancel()
        listeningHistoryTask?.cancel()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    private var unifiedRemoteSongs: [FileInfo] = []
    func loadUnified() async {
        guard !isRemote else { return }
        remoteLoading = true
        defer { remoteLoading = false }
        do {
            let remote = try await UnifiedCollectionLoader.songs(artist: name, album: nil, includingServerID: includingServerID)
            try Task.checkCancellation()
            unifiedRemoteSongs = remote
            load()
        } catch is CancellationError { } catch { errorMessage = error.localizedDescription }
    }

    func load() {
        guard !isRemote else { return }
        let local = ExternalSourceStore.shared.useDeviceLibrary ? (libraryStore.artists.first(where: { MusicIdentity.normalized($0.name) == MusicIdentity.normalized(name) })?.songs ?? []) : []
        let nextSongs = MusicIdentity.uniqueSongs(local + unifiedRemoteSongs)
        let nextAlbums = Self.groupAlbums(from: nextSongs)
            .sorted { album1, album2 in
                let year1 = album1.songs.compactMap(\.year).first ?? ""
                let year2 = album2.songs.compactMap(\.year).first ?? ""
                return year1 < year2
            }
        guard nextSongs != songs || nextAlbums != albums else {
            recompute()
            return
        }

        songs = nextSongs
        albums = nextAlbums
        recompute()
    }

    func recompute() {
        lyricIndex.cancel()
        let q = query.medioSearchNormalized
        lyricMatches = [:]
        let includeLyricContent = searchScope == .lyrics || (searchScope == .all && !q.isEmpty && SmartLibrarySearch.shared.plan(q).filters.isEmpty)
        isSearchingLyrics = includeLyricContent
        applySearchResults()
        guard includeLyricContent else { return }
        let scope = searchScope
        lyricIndex.search(query: q, songs: songs) { [weak self] matches in
            guard let self, self.searchScope == scope, self.query.medioSearchNormalized == q else { return }
            self.lyricMatches = matches
            self.isSearchingLyrics = false
            self.applySearchResults()
        }
    }

    private func applySearchResults() {
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        let q = query.medioSearchNormalized
        let scope = searchScope
        let sort = searchSort
        let plan = SmartLibrarySearch.shared.plan(q)
        let currentSongs = songs
        let currentAlbums = albums
        let currentRemoteAlbums = remoteAlbums
        let serverID = remoteSource?.serverID
        let matches = lyricMatches.filter { $0.value.query == q }
        let history = listenedMsBySongID
        let showUnknownAlbums = settingsStore?.showUnknownAlbums ?? true
        let operation: @Sendable () -> ([FileInfo], [ShadowAlbum], [RemoteCatalogItem], [FileInfo]) = {
            let metadataSongs = currentSongs.filter { SearchMatch.file($0, plan: plan) }
            let results: [FileInfo]
            switch scope {
            case .lyrics: results = currentSongs.filter { matches[$0.id] != nil }
            case .all: results = currentSongs.filter { SearchMatch.file($0, plan: plan) || matches[$0.id] != nil }
            case .songs: results = metadataSongs
            case .albums, .artists: results = []
            }
            let visibleSongs = sort == .relevance && q.isEmpty ? results : SearchResultOrdering.songs(results, query: scope == .lyrics ? q : plan.text, sort: sort, matches: matches)
            var visibleAlbums: [ShadowAlbum] = []
            var remoteAlbums: [RemoteCatalogItem] = []
            if scope == .all || scope == .albums {
                visibleAlbums = currentAlbums.filter { (showUnknownAlbums || !isUnknownAlbumName($0.name)) && SearchMatch.album($0, plan: plan) }
                let matchingAlbumNames = Set(metadataSongs.compactMap { $0.album?.medioSearchNormalized })
                remoteAlbums = currentRemoteAlbums.filter { item in
                    guard showUnknownAlbums || !isUnknownAlbumName(item.title) else { return false }
                    if q.isEmpty { return true }
                    if matchingAlbumNames.contains(item.title.medioSearchNormalized) { return true }
                    guard let serverID else { return false }
                    return SearchMatch.file(item.collectionFileInfo(serverID: serverID), plan: plan)
                }
                if sort == .title || !q.isEmpty {
                    visibleAlbums = SearchResultOrdering.collections(visibleAlbums, query: plan.text, sort: sort, name: { $0.name }, songs: { $0.songs })
                    remoteAlbums = SearchResultOrdering.collections(remoteAlbums, query: plan.text, sort: sort, name: { $0.title }, songs: { _ in [] })
                }
            }
            let mostPlayed = Self.mostPlayedSongs(from: currentSongs, listenedMsBySongID: history)
            return (visibleSongs, visibleAlbums, remoteAlbums, mostPlayed)
        }
        let apply: @MainActor (([FileInfo], [ShadowAlbum], [RemoteCatalogItem], [FileInfo])) -> Void = { [weak self] result in
            guard let self, self.searchGeneration == generation else { return }
            self.filtered = result.0
            self.filteredAlbums = result.1
            self.visibleRemoteAlbums = result.2
            self.mostPlayedSongs = result.3
            // Keep Top Songs a browsing section; search results appear once below it.
            self.filteredMostPlayedSongs = q.isEmpty && (scope == .all || scope == .songs) ? result.3 : []
        }
        if currentSongs.count + currentAlbums.count + currentRemoteAlbums.count < 200 {
            apply(operation())
        } else {
            searchTask = Task { [weak self] in
                let result = await cancellableBackgroundWork(priority: .userInitiated) { operation() }
                guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
                apply(result)
                self.searchTask = nil
            }
        }
    }

    func songMatchReason(_ song: FileInfo) -> String? {
        let q = query.medioSearchNormalized
        guard !q.isEmpty else { return nil }
        let text = SmartLibrarySearch.shared.plan(q).text
        if searchScope == .lyrics || (lyricMatches[song.id] != nil && !SearchMatch.file(song, plan: SmartLibrarySearch.shared.plan(q))) { return String(localized: "Lyrics") }
        guard !text.isEmpty, SearchResultOrdering.score(song.displayName, query: text) == 0 else { return nil }
        if let artist = song.author, SearchResultOrdering.score(artist, query: text) > 0 { return String(localized: "Artist") + ": " + artist }
        if let album = song.album, SearchResultOrdering.score(album, query: text) > 0 { return String(localized: "Album") + ": " + album }
        if let genre = song.genre, SearchResultOrdering.score(genre, query: text) > 0 { return String(localized: "Genre") + ": " + genre }
        if let year = song.year, year.contains(text) { return String(localized: "Year") + ": " + year }
        let country = ArtistCountryStore.shared.searchText(for: song.author)
        if country.medioSearchNormalized.contains(text) { return String(localized: "Country") + ": " + country }
        return String(localized: "Song Metadata")
    }

    func albumMatchReason(_ album: ShadowAlbum) -> String? {
        let q = query.medioSearchNormalized
        let text = SmartLibrarySearch.shared.plan(q).text
        return !q.isEmpty && SearchResultOrdering.score(album.name, query: text) == 0 ? String(localized: "Includes matching songs") : nil
    }

    func refreshListeningHistory() async {
        let sessions: [ListeningSession]
        do {
            sessions = try await listeningHistoryRepository.loadSessions()
        } catch {
            errorMessage = "Listening history could not be loaded."
            AppLog.persistence.error("Listening history could not be loaded: \(error.localizedDescription, privacy: .private)")
            return
        }
        guard !Task.isCancelled else { return }
        listenedMsBySongID = sessions.reduce(into: [:]) { totals, session in
            guard session.listenedMs > 0 else { return }
            totals[session.mediaID, default: 0] += session.listenedMs
        }
        recompute()
    }

    func play(_ song: FileInfo) async {
        guard searchScope == .all || searchScope == .songs || searchScope == .lyrics,
              filtered.contains(where: { $0.id == song.id }) else { return }
        if isRemote {
            guard let index = filtered.firstIndex(where: { $0.id == song.id }) else { return }
            let queue = filtered.map { MediaItem(id: $0.id, title: $0.displayName, artist: $0.author, album: $0.album,
                genre: $0.genre, year: $0.year, isVideo: false, durationMs: $0.durationMs) }
            if let audio = playbackService as? AudioPlaybackService { await audio.setQueue(queue, startAt: index, autoMixCollectionID: nil) }
            else { await playbackService.setQueue(queue, startAt: index) }
            await playbackService.play()
            return
        }
        await playMediaUseCase.execute(
            selected: song,
            context: .explicit(files: filtered),
            libraryStore: libraryStore,
            playbackService: playbackService,
            autoMixCollectionID: SavedCollection.artist(name).id
        )
    }

    func reloadRemote() async {
        guard isRemote else { return }
        remoteGeneration += 1; remoteAlbumPage = 0; remoteSongPage = 0
        songs = []; filtered = []; remoteAlbums = []; visibleRemoteAlbums = []
        remoteHasMoreAlbums = false; remoteHasMoreSongs = false; remoteError = nil
        await loadRemoteBatch(albums: true, songs: true, generation: remoteGeneration)
    }
    func loadMoreRemoteAlbums() async {
        guard remoteHasMoreAlbums, !remoteLoading else { return }
        await loadRemoteBatch(albums: true, songs: false, generation: remoteGeneration)
    }
    func loadMoreRemoteSongs() async {
        guard remoteHasMoreSongs, !remoteLoading else { return }
        await loadRemoteBatch(albums: false, songs: true, generation: remoteGeneration)
    }
    private func loadRemoteBatch(albums loadAlbums: Bool, songs loadSongs: Bool, generation: Int) async {
        guard let source = remoteSource else { return }
        remoteLoading = true; remoteError = nil
        defer { if generation == remoteGeneration { remoteLoading = false; remoteRevision = UUID() } }
        do {
            let connection = try ExternalSourceStore.shared.connection(source.serverID)
            if loadAlbums {
                let result = try await OpenSubsonicClient.shared.page(connection: connection, kind: .albums, query: "", page: remoteAlbumPage, artistID: source.artistID)
                guard !Task.isCancelled, generation == remoteGeneration else { return }
                let seen = Set(remoteAlbums.map(\.id))
                let additions = result.items.filter { !seen.contains($0.id) }
                remoteAlbums.append(contentsOf: additions)
                remoteHasMoreAlbums = result.hasNext && !additions.isEmpty
                remoteAlbumPage += 1
            }
            if loadSongs {
                let result = try await OpenSubsonicClient.shared.artistSongs(connection: connection, artistID: source.artistID, query: "", page: remoteSongPage)
                guard !Task.isCancelled, generation == remoteGeneration else { return }
                let seen = Set(songs.map(\.id))
                let additions = result.items.map { $0.collectionFileInfo(serverID: source.serverID) }.filter { !seen.contains($0.id) }
                songs.append(contentsOf: additions)
                remoteHasMoreSongs = result.hasNext && !additions.isEmpty
                remoteSongPage += 1
            }
            recompute()
            loadArtistImage()
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, generation == remoteGeneration else { return }
            remoteError = error.localizedDescription
            remoteHasMoreAlbums = false; remoteHasMoreSongs = false
            recompute()
        }
    }

    private func loadArtistImage() {
        let canFetchOnline = settingsStore?.appCanConnectToInternet == true
        artistImageTask?.cancel()
        let artistName = name
        let loader = artistImageLoader
        artistImageTask = Task { [weak self] in
            let image = await loader.image(for: artistName, canFetchOnline: canFetchOnline)
            guard !Task.isCancelled, let self else { return }
            self.artistImage = image
        }
    }

    private static func groupAlbums(from songs: [FileInfo]) -> [ShadowAlbum] {
        let grouped = Dictionary(grouping: songs, by: { ($0.album?.nilIfEmpty) ?? "Unknown Album" })
        return grouped
            .map { name, songs in
                ShadowAlbum(
                    name: name,
                    songs: AlbumTrackOrdering.sorted(songs)
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    nonisolated private static func mostPlayedSongs(
        from songs: [FileInfo],
        listenedMsBySongID: [String: Int]
    ) -> [FileInfo] {
        Array(
            songs
                .filter { (listenedMsBySongID[$0.id] ?? 0) > 0 }
                .sorted { lhs, rhs in
                    let lhsMs = listenedMsBySongID[lhs.id] ?? 0
                    let rhsMs = listenedMsBySongID[rhs.id] ?? 0
                    if lhsMs != rhsMs { return lhsMs > rhsMs }
                    return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                }
                .prefix(mostPlayedSongLimit)
        )
    }
}

@MainActor
final class CreateFolderViewModel: ScreenViewModel {
    @Published var name: String = ""
    let parentPath: String?

    init(parentPath: String?) {
        self.parentPath = parentPath
        super.init()
    }

    func create() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Folder name cannot be empty."
            return
        }
        guard AppFilePathPolicy.isValidLeafName(trimmedName) else {
            errorMessage = AppFilePolicyError.invalidName.localizedDescription
            return
        }
        name = trimmedName
        errorMessage = nil
    }
}

@MainActor
final class VideoFullscreenViewModel: ScreenViewModel {
    let mediaID: String
    init(mediaID: String) {
        self.mediaID = mediaID
        super.init()
    }
}
