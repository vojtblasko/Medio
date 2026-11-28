import AppIntents
import Foundation
import MediaIntents

/// All voice actions share the foreground app's player and repositories.
@MainActor
enum SiriMusic {
    static var container: AppContainer { .shared }
    private static var loadTask: Task<Void, Never>?

    static func prepare() async {
        if let loadTask { await loadTask.value; return }
        _ = container.nowPlayingSync
        let task = Task { @MainActor in
            await container.startupCoordinator.prepareFileSystem()
            await container.libraryStore.loadOnLaunch(
                dataSource: container.mediaLibraryRepository,
                scanUseCase: ScanLibraryUseCase(dataSource: container.mediaLibraryRepository))
            await container.libraryStore.loadFavoritesOnLaunch(favoritesRepository: container.favoritesRepository)
        }
        loadTask = task
        await task.value
    }

    static func current() throws -> MediaItem {
        guard let item = container.playbackStore.nowPlaying else { throw SiriMusicError.nothingPlaying }
        return item
    }

    static func search(_ query: String, lyricsOnly: Bool = false) async throws -> [FileInfo] {
        await prepare()
        let songs = container.libraryStore.librarySongs
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return songs }
        if !lyricsOnly {
            let matches = MusicVoiceSearch.matches(query, songs: songs,
                favorites: container.libraryStore.favorites, countries: Dictionary(uniqueKeysWithValues: songs.map { ($0.id, ArtistCountryStore.shared.searchText(for: $0.author)) }))
            if !matches.isEmpty { return matches }
        }
        let needle = MusicVoiceSearch.lyricsQuery(query)
        guard !needle.isEmpty else { return [] }
        if let repository = container.lyricsRepository as? any LyricsSearchRepository {
            let lyrics = try await repository.loadLyricsForSearch(for: songs)
            return songs.filter { lyrics[$0.id].map { MusicVoiceSearch.lyricText($0).contains(needle) } ?? false }
        }
        return []
    }

    static func play(_ songs: [FileInfo]) async throws {
        guard let first = songs.first else { throw SiriMusicError.noMatches }
        container.remoteCommandsService.connect(playbackService: container.playbackService, playbackStore: container.playbackStore)
        await PlayMediaUseCase().execute(selected: first, context: .explicit(files: songs),
            libraryStore: container.libraryStore, playbackService: container.playbackService)
    }
}

enum SiriMusicError: LocalizedError {
    case nothingPlaying, noMatches, folderMissing, ambiguousFolder, alreadyInFolder
    var errorDescription: String? { switch self {
    case .nothingPlaying: String(localized: "Nothing is playing in Medio.")
    case .noMatches: String(localized: "No matching music in your imported library. Import the music or save its lyrics first.")
    case .folderMissing: String(localized: "That folder is not in your Medio library.")
    case .ambiguousFolder: String(localized: "Several folders have that name. Use the folder’s relative path.")
    case .alreadyInFolder: String(localized: "This song is already in that folder.")
    } }
}

/// Deterministic local matching; no catalog or AI requests.
enum MusicVoiceSearch {
    static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func lyricsQuery(_ value: String) -> String {
        let text = normalized(value)
        for prefix in ["play the song with the lyrics ", "play the song with lyrics ", "song with the lyrics ", "song with lyrics ", "lyrics "] {
            if text.hasPrefix(prefix) { return String(text.dropFirst(prefix.count)) }
        }
        return text
    }
    static func lyricText(_ value: String) -> String {
        normalized(value.replacingOccurrences(of: #"\[[^\]]*\]|\d{2}:\d{2}:\d{2}[,.]\d{3}\s*-->\s*\d{2}:\d{2}:\d{2}[,.]\d{3}"#, with: " ", options: .regularExpression))
    }
    static func matches(_ query: String, songs: [FileInfo], favorites: Set<String> = [], countries: [String: String] = [:]) -> [FileInfo] {
        let needle = normalized(query)
        guard !needle.isEmpty else { return songs }
        if ["favorites", "my favorites", "favourites"].contains(needle) {
            return songs.filter { favorites.contains($0.id) }
        }
        // Exact names take precedence over interpreting words such as “by” as grammar.
        let exact = songs.filter { song in
            [song.displayName, song.author, song.album, URL(fileURLWithPath: song.id).deletingLastPathComponent().lastPathComponent].compactMap { $0 }.contains { normalized($0) == needle }
        }
        if !exact.isEmpty { return AlbumTrackOrdering.sorted(exact) }
        let ignored: Set<String> = ["play", "some", "music", "song", "songs", "the", "by", "album", "artist", "playlist", "folder", "from", "in", "medio", "s", "country", "countries"]
        let tokens = needle.split(separator: " ").map(String.init).filter { !ignored.contains($0) }
        guard !tokens.isEmpty else { return [] }
        return AlbumTrackOrdering.sorted(songs.filter { song in
            let fields = normalized([song.displayName, song.author, song.album, song.genre, countries[song.id],
                URL(fileURLWithPath: song.id).deletingLastPathComponent().lastPathComponent].compactMap { $0 }.joined(separator: " "))
            return tokens.allSatisfy { token in
                if token.hasSuffix("s"), let decade = Int(token.dropLast()), decade % 10 == 0,
                   let year = song.year.flatMap({ Int($0.prefix(4)) }) {
                    let base = decade < 100 ? (decade >= 30 ? 1900 : 2000) + decade : decade
                    return year >= base && year < base + 10
                }
                return fields.split(separator: " ").contains { token.count <= 2 ? $0 == token : $0.hasPrefix(token) }
            }
        })
    }
}

@available(iOS 16.0, *)
enum MedioPlaybackAction: String, AppEnum {
    case resume, pause, stop, next, previous, shuffleOn, shuffleOff, repeatOff, repeatOne, repeatAll
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Playback Action"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .resume: "Resume", .pause: "Pause", .stop: "Stop", .next: "Next Song", .previous: "Previous Song",
        .shuffleOn: "Shuffle On", .shuffleOff: "Shuffle Off", .repeatOff: "Repeat Off", .repeatOne: "Repeat Song", .repeatAll: "Repeat All"]
}

@available(iOS 16.0, *)
struct ControlMedioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Control Playback"
    static let description = IntentDescription("Control music playing in Medio.")
    @Parameter(title: "Action") var action: MedioPlaybackAction
    init() {}
    init(_ action: MedioPlaybackAction) { self.action = action }
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        try await Self.execute(action, player: SiriMusic.container.playbackService, store: SiriMusic.container.playbackStore)
        return .result(dialog: "Playback updated.")
    }
    @MainActor static func execute(_ action: MedioPlaybackAction, player: PlaybackService, store: PlaybackStore) async throws {
        guard store.nowPlaying != nil else { throw SiriMusicError.nothingPlaying }
        switch action {
        case .resume: await player.play()
        case .pause: await player.pause()
        case .stop: await player.pause(); await player.seek(toMs: 0)
        case .next: await player.skipNext()
        case .previous: await player.skipPrevious()
        case .shuffleOn, .shuffleOff:
            if store.playback.shuffleEnabled != (action == .shuffleOn) { await player.toggleShuffle() }
        case .repeatOff, .repeatOne, .repeatAll:
            let desired: RepeatMode = action == .repeatOne ? .one : action == .repeatAll ? .all : .off
            let modes: [RepeatMode] = [.off, .one, .all]
            let current = modes.firstIndex(of: store.playback.repeatMode) ?? 0
            let target = modes.firstIndex(of: desired) ?? 0
            for _ in 0..<((target - current + modes.count) % modes.count) { await player.cycleRepeatMode() }
        }
    }

}

@available(iOS 16.0, *)
struct PlayMedioMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Music"
    static let description = IntentDescription("Search imported songs, artists, albums, folders, genres, countries, decades, and saved lyrics.")
    @Parameter(title: "Music", default: "") var query: String
    @Parameter(title: "Search Lyrics Only", default: false) var lyricsOnly: Bool
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let songs = try await SiriMusic.search(query, lyricsOnly: lyricsOnly)
        try await SiriMusic.play(songs)
        return .result(dialog: "Playing \(songs.first!.displayName) in Medio.")
    }
}

@available(iOS 16.0, *)
struct IdentifyMedioSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Identify Current Song"
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let song = try SiriMusic.current()
        let description = [song.title, song.artist, song.album].compactMap { $0 }.joined(separator: " — ")
        return .result(value: description, dialog: "\(description)")
    }
}

@available(iOS 16.0, *)
struct FavoriteMedioSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Favorite Current Song"
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let song = try SiriMusic.current()
        // Propagate persistence failure instead of announcing an unsuccessful save.
        _ = try await SiriMusic.container.favoritesRepository.setFavorite(song.id, isFavorite: true)
        await SiriMusic.container.libraryStore.loadFavoritesOnLaunch(favoritesRepository: SiriMusic.container.favoritesRepository)
        return .result(dialog: "Added \(song.title) to favorites.")
    }
}

@available(iOS 16.0, *)
struct AddMedioSongToFolderIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Add Current Song to Folder"
    static let description = IntentDescription("Copies the playing file into an existing library folder.")
    @Parameter(title: "Folder") var folder: String
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let song = try SiriMusic.current()
        await SiriMusic.prepare()
        let root = try AppFilePathPolicy.documents().rootURL
        let candidates = SiriMusic.container.libraryStore.allItems.filter { item in
            item.isDirectory && (MusicVoiceSearch.normalized(item.displayName) == MusicVoiceSearch.normalized(folder)
                || MusicVoiceSearch.normalized(String(item.id.dropFirst(root.path.count + 1))) == MusicVoiceSearch.normalized(folder))
        }
        guard !candidates.isEmpty else { throw SiriMusicError.folderMissing }
        guard candidates.count == 1, let destination = candidates.first else { throw SiriMusicError.ambiguousFolder }
        guard URL(fileURLWithPath: song.id).deletingLastPathComponent().path != destination.id else { throw SiriMusicError.alreadyInFolder }
        let result = try await FileMoveService().importBatch(at: [URL(fileURLWithPath: song.id)], toFolder: destination.id)
        guard result.isComplete, result.completed.count == 1 else {
            throw NSError(domain: "MedioSiri", code: 1, userInfo: [NSLocalizedDescriptionKey:
                result.failures.first?.message ?? String(localized: "The song could not be copied to that folder.")])
        }
        await SiriMusic.container.libraryStore.refresh(scanUseCase: ScanLibraryUseCase(dataSource: SiriMusic.container.mediaLibraryRepository))
        return .result(dialog: "Added \(song.title) to \(destination.displayName).")
    }
}

@available(iOS 16.0, *)
struct SeekMedioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Seek in Current Song"
    @Parameter(title: "Position in Seconds") var seconds: Int
    @MainActor func perform() async throws -> some IntentResult {
        _ = try SiriMusic.current()
        let maximum = (SiriMusic.container.playbackStore.playback.durationMs ?? Int.max) / 1000
        await SiriMusic.container.playbackService.seek(toMs: min(max(0, seconds), maximum) * 1000)
        return .result()
    }
}

@available(iOS 16.0, *)
struct MedioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayMedioMusicIntent(), phrases: ["Play music in \(.applicationName)", "Search music in \(.applicationName)"], shortTitle: "Play Music", systemImageName: "play.fill")
        AppShortcut(intent: ControlMedioIntent(.stop), phrases: ["Stop music in \(.applicationName)"], shortTitle: "Stop", systemImageName: "stop.fill")
        AppShortcut(intent: ControlMedioIntent(.pause), phrases: ["Pause music in \(.applicationName)"], shortTitle: "Pause", systemImageName: "pause.fill")
        AppShortcut(intent: ControlMedioIntent(.resume), phrases: ["Resume music in \(.applicationName)"], shortTitle: "Resume", systemImageName: "play.circle")
        AppShortcut(intent: ControlMedioIntent(.next), phrases: ["Next song in \(.applicationName)"], shortTitle: "Next Song", systemImageName: "forward.end.fill")
        AppShortcut(intent: ControlMedioIntent(.previous), phrases: ["Previous song in \(.applicationName)"], shortTitle: "Previous Song", systemImageName: "backward.end.fill")
        AppShortcut(intent: IdentifyMedioSongIntent(), phrases: ["What is playing in \(.applicationName)", "Who sings this song in \(.applicationName)", "What album is this on in \(.applicationName)"], shortTitle: "What's Playing", systemImageName: "music.note")
        AppShortcut(intent: FavoriteMedioSongIntent(), phrases: ["Favorite this song in \(.applicationName)", "Add this song to my favorites in \(.applicationName)"], shortTitle: "Favorite Song", systemImageName: "hand.thumbsup.fill")
        AppShortcut(intent: AddMedioSongToFolderIntent(), phrases: ["Add this song to a folder in \(.applicationName)"], shortTitle: "Add to Folder", systemImageName: "folder.badge.plus")
        AppShortcut(intent: SeekMedioIntent(), phrases: ["Seek in \(.applicationName)"], shortTitle: "Seek", systemImageName: "goforward")
    }
}

// iOS 27's audio search contract exposes only this app's local catalog.
@available(iOS 27.0, *)
@AppEntity(schema: .audio.song)
struct MedioSongEntity {
    static let defaultQuery = MedioSongQuery()
    let id: String
    var title: String
    var artistName: String
    var albumTitle: String?
    var composerName: String?
    var artists: [MedioArtistEntity]
    var album: MedioAlbumEntity?
    var composers: [MedioArtistEntity]
    var internationalStandardRecordingCode: String?
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(artistName)")
    }
    init(_ song: FileInfo) {
        id = (try? AppFilePathPolicy.documents().stableIdentity(for: URL(fileURLWithPath: song.id))) ?? song.id
        title = song.displayName
        artistName = song.author ?? String(localized: "Unknown Artist")
        albumTitle = song.album
        composerName = song.composer
        artists = song.author.map { [MedioArtistEntity(name: $0)] } ?? []
        album = song.album.map { MedioAlbumEntity(title: $0, artistName: song.albumArtist ?? song.author ?? "") }
        composers = song.composer.map { [MedioArtistEntity(name: $0)] } ?? []
        internationalStandardRecordingCode = nil
    }
}

@available(iOS 27.0, *)
struct MedioSongQuery: EntityStringQuery, IntentValueQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [MedioSongEntity] {
        await SiriMusic.prepare()
        let entities = SiriMusic.container.libraryStore.librarySongs.map(MedioSongEntity.init)
        return identifiers.compactMap { id in entities.first { $0.id == id } }
    }
    @MainActor func entities(matching string: String) async throws -> [MedioSongEntity] {
        try await SiriMusic.search(string).map(MedioSongEntity.init)
    }
    @MainActor func suggestedEntities() async throws -> [MedioSongEntity] {
        Array(try await SiriMusic.search("").prefix(20)).map(MedioSongEntity.init)
    }
    @MainActor func values(for input: AudioSearch) async throws -> [MedioSongEntity] {
        switch input.criteria {
        case .searchQuery(let query): return try await entities(matching: query)
        case .unspecified: return try await suggestedEntities()
        case .url(let urls):
            // Resolve local identities only. Never fetch a URL supplied by Siri.
            return try await entities(for: urls.filter { $0.scheme == "medio" }.map(\.absoluteString))
        @unknown default: return []
        }
    }
}

@available(iOS 27.0, *)
@AppEnum(schema: .audio.playbackAttributes)
enum MedioAudioAttributes: String {
    case shuffle, `repeat`
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.shuffle: "Shuffle", .repeat: "Repeat"]
}

@available(iOS 27.0, *)
@AppIntent(schema: .audio.playAudio)
struct PlayMedioAudioIntent: AudioPlaybackIntent {
    var audioEntity: MedioAudioItem
    var playbackAttributes: Set<MedioAudioAttributes>
    var warmupAudioQueueResult: MedioWarmupResult?
    var queueLocation: MedioQueueLocation?
    @MainActor func perform() async throws -> some IntentResult {
        await SiriMusic.prepare()
        let songs: [FileInfo]
        switch audioEntity {
        case .song(let song): songs = SiriMusic.container.libraryStore.librarySongs.filter { MedioSongEntity($0).id == song.id }
        case .artist(let artist): songs = SiriMusic.container.libraryStore.librarySongs.filter { $0.author == artist.name }
        case .album(let album): songs = AlbumTrackOrdering.sorted(SiriMusic.container.libraryStore.librarySongs.filter {
            $0.album == album.title && ($0.albumArtist ?? $0.author ?? "") == album.artistName
        })
        case .collection(let collection): songs = try await SiriMusic.search(collection.id)
        }
        guard let first = songs.first else { throw SiriMusicError.noMatches }
        let player = SiriMusic.container.playbackService
        let state = SiriMusic.container.playbackStore.playback
        if let queueLocation {
            let items = BuildPlaybackQueueUseCase().execute(selected: first, context: .explicit(files: songs), libraryStore: SiriMusic.container.libraryStore).queue
            await QueueUseCases.PlayNextUseCase.insert(items, atEnd: queueLocation == .tail,
                store: SiriMusic.container.playbackStore, service: player)
        } else {
            try await SiriMusic.play(songs)
        }
        if playbackAttributes.contains(.shuffle) != state.shuffleEnabled { await player.toggleShuffle() }
        let modes: [RepeatMode] = [.off, .one, .all]
        let target = playbackAttributes.contains(.repeat) ? 2 : 0
        let current = modes.firstIndex(of: state.repeatMode) ?? 0
        for _ in 0..<((target - current + 3) % 3) { await player.cycleRepeatMode() }
        return .result()
    }
}


@available(iOS 27.0, *)
@UnionValue
enum MedioAudioItem {
    case song(MedioSongEntity)
    case artist(MedioArtistEntity)
    case album(MedioAlbumEntity)
    case collection(MedioSongCollection)
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Music"
    static let caseDisplayRepresentations: [Cases: DisplayRepresentation] = [
        .song: "Song", .artist: "Artist", .album: "Album", .collection: "Collection"
    ]
}

@available(iOS 27.0, *)
@AppEntity(schema: .audio.artist)
struct MedioArtistEntity {
    static let defaultQuery = MedioArtistQuery()
    var id: String { name }
    var name: String
    init(name: String) { self.name = name }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

@available(iOS 27.0, *)
struct MedioArtistQuery: EntityStringQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [MedioArtistEntity] {
        await SiriMusic.prepare()
        let names = Set(SiriMusic.container.libraryStore.librarySongs.flatMap { [$0.author, $0.composer].compactMap { $0 } })
        return identifiers.filter { names.contains($0) }.map { MedioArtistEntity(name: $0) }
    }
    @MainActor func entities(matching string: String) async throws -> [MedioArtistEntity] {
        await SiriMusic.prepare()
        return Set(SiriMusic.container.libraryStore.librarySongs.compactMap(\.author)).sorted()
            .filter { $0.localizedStandardContains(string) }.map { MedioArtistEntity(name: $0) }
    }
}

@available(iOS 27.0, *)
@AppEntity(schema: .audio.album)
struct MedioAlbumEntity {
    static let defaultQuery = MedioAlbumQuery()
    var id: String { (try? String(data: JSONEncoder().encode([title, artistName]), encoding: .utf8)) ?? title }
    var title: String
    var artistName: String
    var artists: [MedioArtistEntity]
    var universalProductCode: String?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(artistName)") }
    init(title: String, artistName: String) {
        self.title = title; self.artistName = artistName
        artists = artistName.isEmpty ? [] : [MedioArtistEntity(name: artistName)]
        universalProductCode = nil
    }
}

@available(iOS 27.0, *)
struct MedioAlbumQuery: EntityStringQuery {
    @MainActor private func albums() async -> [MedioAlbumEntity] {
        await SiriMusic.prepare()
        var seen = Set<String>()
        return SiriMusic.container.libraryStore.librarySongs.compactMap { song in
            guard let title = song.album else { return nil }
            let album = MedioAlbumEntity(title: title, artistName: song.albumArtist ?? song.author ?? "")
            return seen.insert(album.id).inserted ? album : nil
        }
    }
    @MainActor func entities(for identifiers: [String]) async throws -> [MedioAlbumEntity] {
        let all = await albums()
        return identifiers.compactMap { id in all.first { $0.id == id } }
    }
    @MainActor func entities(matching string: String) async throws -> [MedioAlbumEntity] {
        await albums().filter { ($0.title + " " + $0.artistName).localizedStandardContains(string) }
    }
}

@available(iOS 27.0, *)
@AppEntity(schema: .audio.songCollection)
struct MedioSongCollection {
    static let defaultQuery = MedioCollectionQuery()
    let id: String
    var title: String?
    init(id: String, title: String?) { self.id = id; self.title = title }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title ?? String(localized: "Music"))") }
}

@available(iOS 27.0, *)
struct MedioCollectionQuery: EntityQuery, IntentValueQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [MedioSongCollection] {
        var result: [MedioSongCollection] = []
        for id in identifiers {
            if !(try await SiriMusic.search(id)).isEmpty { result.append(MedioSongCollection(id: id, title: id.isEmpty ? String(localized: "Library") : id)) }
        }
        return result
    }
    @MainActor func values(for input: AudioSearch) async throws -> [MedioSongCollection] {
        switch input.criteria {
        case .searchQuery(let query): return try await entities(for: [query])
        case .unspecified: return try await entities(for: [""])
        case .url: return []
        @unknown default: return []
        }
    }
}

@available(iOS 27.0, *)
@AppEntity(schema: .audio.warmupAudioQueueResult)
struct MedioWarmupResult {
    static let defaultQuery = Query()
    let id: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Prepared Queue") }
    struct Query: EntityStringQuery {
        func entities(matching string: String) async throws -> [MedioWarmupResult] { [] }
        func entities(for identifiers: [String]) async throws -> [MedioWarmupResult] { [] }
    }
}

@available(iOS 27.0, *)
@AppEnum(schema: .audio.queueInsertionLocation)
enum MedioQueueLocation: String {
    case next, tail
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.next: "Play Next", .tail: "Play Last"]
}


@available(iOS 16.0, *)
struct PlayMedioCountryIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Music by Country"
    static let description = IntentDescription("Play imported songs using their artist country.")
    @Parameter(title: "Country") var country: String
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        await SiriMusic.prepare()
        let query = MusicVoiceSearch.normalized(CountryNaming.searchText(country))
        let code = CountryNaming.code(country)
        let songs = SiriMusic.container.libraryStore.librarySongs.filter { song in
            let artistCountries = ArtistCountryStore.shared.searchText(for: song.author)
            let tokens = MusicVoiceSearch.normalized(artistCountries).split(separator: " ")
            return tokens.contains(Substring(code.lowercased())) || (!query.isEmpty && MusicVoiceSearch.normalized(artistCountries).contains(query))
        }
        try await SiriMusic.play(songs)
        return .result(dialog: "Playing music from \(CountryNaming.display(country)).")
    }
}
