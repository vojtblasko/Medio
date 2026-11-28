import SwiftUI
import UniformTypeIdentifiers

struct SavedCollection: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case album, artist, folder }
    var kind: Kind
    var name: String
    var key: String
    var artistName: String?
    var added = Date()
    var id: String { "\(kind.rawValue):\(key):\(artistName ?? "")" }
    static func album(_ name: String, artist: String? = nil) -> Self { .init(kind: .album, name: name, key: name, artistName: artist) }
    static func artist(_ name: String) -> Self { .init(kind: .artist, name: name, key: name) }
    static func folder(_ path: String, name: String) -> Self { .init(kind: .folder, name: name, key: PersistedMediaPath.encode(path)) }
    var route: SheetRoute {
        switch kind {
        case .album: if let artistName { return .artistAlbum(artistName: artistName, albumName: key) }; return .album(name: key)
        case .artist: return .artist(name: key)
        case .folder: return .folder(path: PersistedMediaPath.decode(key))
        }
    }
}

struct MedioPlaylist: Codable, Identifiable {
    var id = "medio://playlist/" + UUID().uuidString
    var name: String
    var paths: [String] = []
    var tags: [String] = []
    var isRadio = false
    var temporary = false
    var created = Date()
}

/// Collections retain references to canonical media paths, never duplicate audio files.
@MainActor
final class CollectionStore: ObservableObject {
    static let shared = CollectionStore()
    static let savedID = "medio://saved"
    @Published private(set) var playlists: [MedioPlaylist]
    @Published private(set) var saved: [SavedCollection]
    @Published private(set) var folderReferences: [String: [String]]
    @Published private(set) var folderOrders: [String: [String]]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func read<T: Decodable>(_ key: String, fallback: T) -> T {
            guard let data = defaults.data(forKey: key), let value = try? JSONDecoder().decode(T.self, from: data) else { return fallback }
            return value
        }
        playlists = read("medio.collections.playlists", fallback: [])
        saved = read("medio.collections.saved", fallback: [])
        folderReferences = read("medio.collections.references", fallback: [:])
        folderOrders = read("medio.collections.orders", fallback: [:])
    }
    private func persist() {
        defaults.set(try? JSONEncoder().encode(playlists.filter { !$0.temporary }), forKey: "medio.collections.playlists")
        defaults.set(try? JSONEncoder().encode(saved), forKey: "medio.collections.saved")
        defaults.set(try? JSONEncoder().encode(folderReferences), forKey: "medio.collections.references")
        defaults.set(try? JSONEncoder().encode(folderOrders), forKey: "medio.collections.orders")
        NotificationCenter.default.post(name: .medioCollectionsDidChange, object: nil)
    }
    func toggle(_ entry: SavedCollection) {
        if saved.contains(where: { $0.id == entry.id }) { saved.removeAll { $0.id == entry.id } }
        else {
            saved.append(entry)
            if entry.kind == .folder, let i = playlists.firstIndex(where: { $0.id == entry.key }) { playlists[i].temporary = false }
        }
        persist()
    }
    @discardableResult func create(name: String, songs: [FileInfo] = [], tags: [String] = [], radio: Bool = false, temporary: Bool = false) -> String {
        for song in songs where RemoteMediaIdentity(song.id) != nil {
            if let data = try? JSONEncoder().encode(song) { defaults.set(data, forKey: "medio.collection.remote." + song.id) }
        }
        let playlist = MedioPlaylist(name: name, paths: songs.map { PersistedMediaPath.encode($0.id) }, tags: tags, isRadio: radio, temporary: temporary)
        playlists.append(playlist); persist(); return playlist.id
    }
    func playlist(_ id: String) -> MedioPlaylist? { playlists.first { $0.id == id } }
    func relocate(from source: String, to destination: String) {
        func remap(_ identity: String) -> String {
            let path = PersistedMediaPath.decode(identity)
            guard path == source || path.hasPrefix(source + "/") else { return identity }
            return PersistedMediaPath.encode(destination + path.dropFirst(source.count))
        }
        for index in playlists.indices { playlists[index].paths = playlists[index].paths.map(remap) }
        folderReferences = Dictionary(folderReferences.map { (remap($0.key), $0.value.map(remap)) }, uniquingKeysWith: { a, b in a + b.filter { !a.contains($0) } })
        folderOrders = Dictionary(folderOrders.map { (remap($0.key), $0.value.map(remap)) }, uniquingKeysWith: { a, _ in a })
        for index in saved.indices where saved[index].kind == .folder { saved[index].key = remap(saved[index].key) }
        persist()
    }
    func delete(_ id: String) {
        playlists.removeAll { $0.id == id }
        saved.removeAll { $0.kind == .folder && $0.key == id }
        persist()
    }
    func update(_ playlist: MedioPlaylist) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[i] = playlist
        for index in saved.indices where saved[index].kind == .folder && saved[index].key == playlist.id {
            saved[index].name = playlist.name
        }
        persist()
    }
    func add(paths: [String], to destination: String) {
        let paths = paths.map { PersistedMediaPath.encode($0) }
        if let i = playlists.firstIndex(where: { $0.id == destination }) {
            for path in paths where !playlists[i].paths.contains(path) { playlists[i].paths.append(path) }
        } else {
            let key = PersistedMediaPath.encode(destination)
            var references = folderReferences[key] ?? []
            for path in paths where !references.contains(path) { references.append(path) }
            folderReferences[key] = references
        }
        persist()
    }
    func removeReferences(_ paths: [String], from folder: String) {
        let key = PersistedMediaPath.encode(folder)
        let paths = Set(paths.map(PersistedMediaPath.encode))
        folderReferences[key]?.removeAll { paths.contains($0) }
        persist()
    }
    func references(in path: String) -> [String] { (folderReferences[PersistedMediaPath.encode(path)] ?? []).map(PersistedMediaPath.decode) }
    func order(_ items: [FileInfo], in path: String) -> [FileInfo] {
        guard let paths = folderOrders[PersistedMediaPath.encode(path)] else { return items }
        let ranks = Dictionary(paths.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        return items.enumerated().sorted {
            let a = ranks[PersistedMediaPath.encode($0.element.id)] ?? (paths.count + $0.offset)
            let b = ranks[PersistedMediaPath.encode($1.element.id)] ?? (paths.count + $1.offset)
            return a < b
        }.map(\.element)
    }
    func clearOrder(in path: String) { folderOrders.removeValue(forKey: PersistedMediaPath.encode(path)); persist() }
    func setOrder(_ items: [FileInfo], in path: String) { folderOrders[PersistedMediaPath.encode(path)] = items.map { PersistedMediaPath.encode($0.id) }; persist() }
    func songs(in id: String, library: [FileInfo]) -> [FileInfo] {
        let byPath = Dictionary(library.map { (PersistedMediaPath.encode($0.id), $0) }, uniquingKeysWith: { a, _ in a })
        return (playlist(id)?.paths ?? []).compactMap { path in
            if let song = byPath[path] { return song }
            let decoded = PersistedMediaPath.decode(path)
            guard RemoteMediaIdentity(decoded) != nil, let data = defaults.data(forKey: "medio.collection.remote." + decoded) else { return nil }
            return try? JSONDecoder().decode(FileInfo.self, from: data)
        }
    }
    var homeItems: [FileInfo] {
        playlists.map { FileInfo(id: $0.id, isDirectory: true, displayName: $0.name, author: nil, album: nil, fileCreationDate: $0.created) }
    }
}

extension Notification.Name { static let medioCollectionsDidChange = Notification.Name("MedioCollectionsDidChange") }

struct CollectionBookmarkButton: View {
    let entry: SavedCollection
    @ObservedObject private var store = CollectionStore.shared
    private var isSaved: Bool { store.saved.contains { $0.id == entry.id } }
    var body: some View {
        Button { MedioHaptics.selection(); store.toggle(entry) } label: {
            Label(isSaved ? "Saved" : "Save", systemImage: isSaved ? "bookmark.fill" : "bookmark").labelStyle(.titleAndIcon)
                .font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 12).frame(minHeight: 44)
                .background(Color(.secondarySystemBackground), in: Capsule())
        }
            .buttonStyle(.plain).accessibilityLabel(isSaved ? "Remove from Saved" : "Bookmark")
    }
}

struct CollectionPlaybackButtons: View {
    let entry: SavedCollection?
    var disabled: Bool = false
    var songs: [FileInfo]? = nil
    let shuffle: () -> Void
    let play: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 12) {
                    HStack {
                        if let entry { CollectionBookmarkButton(entry: entry) }
                        Spacer(minLength: 0)
                        shuffleButton
                    }
                    if let entry { CollectionAutoMixButton(entry: entry, songs: songs, compact: true) }
                    playButton
                }
            } else if #available(iOS 16.0, *) {
                ViewThatFits(in: .horizontal) {
                    horizontalControls.fixedSize(horizontal: true, vertical: false)
                    VStack(spacing: 12) {
                        HStack(spacing: 8) {
                            if let entry { CollectionBookmarkButton(entry: entry); CollectionAutoMixButton(entry: entry, songs: songs, compact: true) }
                            Spacer(minLength: 0)
                            shuffleButton
                        }
                        playButton
                    }
                }.frame(maxWidth: .infinity)
            } else { horizontalControls }
        }.buttonStyle(.plain)
    }

    private var horizontalControls: some View {
        HStack(spacing: 8) {
            if let entry { CollectionBookmarkButton(entry: entry); CollectionAutoMixButton(entry: entry, songs: songs, compact: true) }
            shuffleButton
            playButton.frame(minWidth: 94)
        }
    }

    private var shuffleButton: some View {
        Button { MedioHaptics.selection(); shuffle() } label: {
            Image(systemName: "shuffle").font(.system(size: 18, weight: .semibold)).frame(width: 44, height: 44)
                .background(Color(.secondarySystemBackground), in: Circle())
        }.accessibilityLabel("Shuffle").disabled(disabled)
    }

    private var playButton: some View {
        Button { MedioHaptics.impact(); play() } label: {
            Label("Play", systemImage: "play.fill").font(.headline).lineLimit(1)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.primary, in: Capsule()).foregroundStyle(Color(.systemBackground))
        }.disabled(disabled)
    }
}

struct PlaylistArtwork: View {
    let id: String
    var size: CGFloat = 180
    @ObservedObject private var store = CollectionStore.shared
    @State private var custom: UIImage?
    var body: some View {
        Group {
            if let custom { Image(uiImage: custom).resizable().scaledToFill().frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 10)) }
            else {
                AlbumStackArtwork(paths: (store.playlist(id)?.paths ?? []).map(PersistedMediaPath.decode), size: size)
            }
        }.frame(width: size, height: size)
            .onAppear(perform: load)
            .onReceive(NotificationCenter.default.publisher(for: .medioVisualMetadataOverridesDidChange)) { _ in load() }
    }
    private func load() { custom = VisualArtworkOverrideStore.image(at: UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: id)?.coverArtworkPath) }
}

struct SavedCollectionsScreen: View {
    @ObservedObject var library: LibraryStore
    @ObservedObject private var store = CollectionStore.shared
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var router: AppRouter
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("medio.saved.sort") private var sort: HomeSortBy = .name
    @AppStorage("medio.saved.ascending") private var ascending = true
    @State private var query = ""
    private var entries: [SavedCollection] {
        let entries = store.saved.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        let lookup = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let items = entries.map { entry in
            sortItem(entry)
        }
        return FileSortOrdering.sorted(items, by: sort, ascending: ascending).compactMap { lookup[$0.id] }
    }
    private func sortItem(_ entry: SavedCollection) -> FileInfo {
        let songs: [FileInfo]
        switch entry.kind {
        case .album: songs = library.albums.first { $0.name == entry.key }?.songs ?? []
        case .artist: songs = library.artists.first { $0.name == entry.key }?.songs ?? []
        case .folder:
            let path = PersistedMediaPath.decode(entry.key)
            if path.hasPrefix("medio://playlist/") { songs = store.songs(in: path, library: library.librarySongs) }
            else {
                let references = Set(store.references(in: path))
                songs = library.librarySongs.filter { $0.id.hasPrefix(path + "/") || references.contains($0.id) }
            }
        }
        return FileInfo(id: entry.id, isDirectory: entry.kind == .folder, displayName: entry.name, author: entry.artistName, album: nil, year: songs.compactMap(\.year).min(), fileCreationDate: entry.added, fileModificationDate: songs.compactMap(\.fileModificationDate).max() ?? entry.added, fileSizeBytes: songs.reduce(0) { $0 + ($1.fileSizeBytes ?? 0) }, localizedTypeDescription: entry.kind.rawValue)
    }
    var body: some View {
        ScrollView {
            LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())], spacing: 24) {
                if !library.favorites.isEmpty, query.isEmpty || String(localized: "Favorites").localizedCaseInsensitiveContains(query) {
                    Button { router.push(.favorites) } label: {
                        VStack(spacing: 10) {
                            AlbumStackArtwork(paths: library.favorites.sorted(), size: 145)
                                .overlay(alignment: .bottomTrailing) { FavoriteSymbolView(selected: true).padding(10).background(.regularMaterial, in: Circle()) }
                            Text("Favorites").font(.headline).frame(maxWidth: .infinity)
                        }
                    }.buttonStyle(.plain).accessibilityIdentifier("saved_likes")
                }
                ForEach(entries) { entry in
                    Button { router.push(entry.route) } label: {
                        VStack(spacing: 10) {
                            artwork(entry)
                            Text(entry.name).font(.headline).lineLimit(2).frame(maxWidth: .infinity)
                        }
                    }.buttonStyle(.plain)
                        .contextMenu { Button("Remove from Saved", systemImage: "bookmark.slash") { store.toggle(entry) } }
                }
            }.padding()
            if store.saved.isEmpty && library.favorites.isEmpty {
                CompatibleContentUnavailableView(String(localized: "No Saved Items Yet"), systemImage: "bookmark") {
                    Text("Bookmark albums, artists, folders, or playlists to find them here.")
                } actions: {
                    Button("New Playlist", systemImage: "plus") { router.present(.createPlaylist) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }.padding(.vertical, 24)
            } else if entries.isEmpty && !query.isEmpty && (library.favorites.isEmpty || !String(localized: "Favorites").localizedCaseInsensitiveContains(query)) {
                CompatibleContentUnavailableView(String(localized: "No Results"), systemImage: "magnifyingglass") {
                    Text("Try another search or clear the current filter.")
                }
            }
        }.compatibleRootPageTitle("Saved").searchable(text: $query, placement: dynamicTypeSize.isAccessibilitySize ? .toolbar : .navigationBarDrawer(displayMode: .automatic))
            .neutralCollectionChrome()
            .browserOptionsToolbar {
                NativeBrowserOptionsMenu(accessibilityLabel: "Saved Options") {
                    UIMenu(children: [
                        BrowserOptionsMenu.sorts([HomeSortBy.name, .kind, .added, .dateModified, .releaseDate, .size], selected: sort, ascending: ascending, title: { $0.title }) { selected in
                            if sort == selected { ascending.toggle() } else { sort = selected }
                        }
                    ])
                }
            }
    }
    @ViewBuilder private func artwork(_ entry: SavedCollection) -> some View {
        let size: CGFloat = 145
        switch entry.kind {
        case .artist: ArtistProfileArtworkView(artistName: entry.key, size: size, cornerRadius: size / 2)
        case .album:
            if let song = library.albums.first(where: { $0.name == entry.key })?.songs.first(where: { entry.artistName == nil || $0.author == entry.artistName || $0.albumArtist == entry.artistName }) {
                SongArtworkView(path: song.id, size: size, cornerRadius: 10)
            } else { Image(systemName: "square.stack").frame(width: size, height: size) }
        case .folder: FolderArtworkView(path: PersistedMediaPath.decode(entry.key), librarySongs: library.librarySongs, size: size, cornerRadius: 10)
        }
    }
}

struct CreatePlaylistPanel: View {
    @EnvironmentObject private var router: AppRouter
    @State private var name = ""
    var body: some View {
        Form {
            TextField("Playlist Name", text: $name)
            Button("Create Playlist") {
                let id = CollectionStore.shared.create(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
                router.present(.folder(path: id))
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.navigationTitle("New Playlist")
    }
}

struct PlaylistPanel: View {
    @ObservedObject var library: LibraryStore
    let id: String
    @ObservedObject private var store = CollectionStore.shared
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var router: AppRouter
    @State private var reordering = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var adding = false
    @State private var about = false
    @State private var query = ""
    @State private var settledQuery = ""
    private var playlist: MedioPlaylist? { store.playlist(id) }
    private var songs: [FileInfo] { store.songs(in: id, library: library.librarySongs) }
    private var filtered: [FileInfo] { songs.filter { SearchMatch.file($0, query: settledQuery.medioSearchNormalized) } }
    var body: some View {
        List {
            if let playlist {
                VStack(spacing: 12) {
                    PlaylistArtwork(id: id)
                    Text(playlist.name).font(.title.bold())
                    Text(CollectionDuration.label(for: songs)).font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("playlist_duration")
                    if playlist.temporary { Text("Temporary Radio").font(.caption).foregroundStyle(.secondary) }
                    if !playlist.tags.isEmpty { Text(playlist.tags.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary) }
                    CollectionPlaybackButtons(entry: .folder(id, name: playlist.name), disabled: songs.isEmpty,
                                              shuffle: { play(shuffle: true) }, play: { play() })
                }.frame(maxWidth: .infinity).listRowSeparator(.hidden)
                if playlist.paths.count > songs.count { Text("Some songs are unavailable on this device.").font(.caption).foregroundStyle(.secondary) }
            }
            ForEach(filtered) { song in
                HStack {
                    if reordering { Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).onDrag { NSItemProvider(object: song.id as NSString) } }
                    Button {
                        if selecting { if !selected.insert(song.id).inserted { selected.remove(song.id) } }
                        else { play(song: song) }
                    } label: {
                        HStack {
                            if selecting { Image(systemName: selected.contains(song.id) ? "checkmark.circle.fill" : "circle") }
                            SongTitleAndDurationRow(item: song)
                        }
                    }.buttonStyle(.plain)
                }
                .onDrop(of: [.text], isTargeted: nil) { providers in
                    guard reordering, let provider = providers.first else { return false }
                    _ = provider.loadObject(ofClass: String.self) { value, _ in
                        guard let value else { return }
                        Task { @MainActor in move(value, before: song.id) }
                    }
                    return true
                }
                .contextMenu {
                    Button("About Song", systemImage: "info.circle") { router.present(.fileAbout(path: song.id)) }
                    Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) { remove([song.id]) }
                }
            }.onMove { indices, destination in
                guard query.isEmpty, var value = playlist else { return }
                var ordered = songs; ordered.move(fromOffsets: indices, toOffset: destination)
                let available = Set(songs.map { PersistedMediaPath.encode($0.id) })
                let unavailable = value.paths.filter { !available.contains($0) }
                value.paths = ordered.map { PersistedMediaPath.encode($0.id) } + unavailable
                store.update(value)
            }
            if songs.isEmpty { Button("Add Songs", systemImage: "plus") { adding = true } }
        }.listStyle(.plain).navigationTitle(playlist?.name ?? "Playlist")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic)).neutralCollectionChrome()
            .task(id: query) {
                do { try await Task.sleep(nanoseconds: 450_000_000); settledQuery = query }
                catch { }
            }
            .environment(\.editMode, .constant(reordering ? .active : .inactive))
            .browserOptionsToolbar {
                NativeBrowserOptionsMenu(accessibilityLabel: playlist?.isRadio == true ? String(localized: "Radio Options") : String(localized: "Playlist Options")) {
                    UIMenu(children: [
                        BrowserOptionsMenu.action("Select", "checkmark.circle") { selecting = true },
                        BrowserOptionsMenu.action(reordering ? "Done Reordering" : "Reorder", "line.3.horizontal") { query = ""; settledQuery = ""; reordering.toggle() },
                        BrowserOptionsMenu.action("Add Songs", "plus") { adding = true },
                        BrowserOptionsMenu.action(playlist?.isRadio == true ? "About Radio" : "About Playlist", "info.circle") { about = true }
                    ])
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if selecting {
                        HStack {
                            Button("Remove") { remove(Array(selected)); selected = []; selecting = false }.disabled(selected.isEmpty)
                            Button("Done") { selecting = false }
                        }
                    } else if reordering { Button("Done") { reordering = false } }
                }
            }
            .sheet(isPresented: $adding) { PlaylistSongPicker(library: library, id: id).environmentObject(container) }
            .sheet(isPresented: $about) { PlaylistAboutPanel(id: id).environmentObject(container) }
    }
    private func remove(_ paths: [String]) { guard var value = playlist else { return }; let encoded = Set(paths.map(PersistedMediaPath.encode)); value.paths.removeAll { encoded.contains($0) }; store.update(value) }
    private func move(_ path: String, before target: String) {
        guard var value = playlist, let from = value.paths.firstIndex(of: PersistedMediaPath.encode(path)), let to = value.paths.firstIndex(of: PersistedMediaPath.encode(target)), from != to else { return }
        value.paths.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to); store.update(value)
    }
    private func play(song: FileInfo? = nil, shuffle: Bool = false) {
        guard let first = song ?? (shuffle ? songs.randomElement() : songs.first) else { return }
        Task {
            await PlayMediaUseCase().execute(selected: first, context: .explicit(files: songs), libraryStore: library,
                                            playbackService: container.playbackService,
                                            autoMixCollectionID: SavedCollection.folder(id, name: playlist?.name ?? "").id)
            if container.playbackStore.playback.shuffleEnabled != shuffle { await container.playbackService.toggleShuffle() }
        }
    }
}

private struct PlaylistSongPicker: View {
    @ObservedObject var library: LibraryStore
    let id: String
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var query = ""
    var body: some View {
        NavigationView {
            List(library.librarySongs.filter { SearchMatch.file($0, query: query.medioSearchNormalized) }) { song in
                Button { if !selected.insert(song.id).inserted { selected.remove(song.id) } } label: {
                    HStack { Image(systemName: selected.contains(song.id) ? "checkmark.circle.fill" : "circle"); SongTitleAndDurationRow(item: song) }
                }.buttonStyle(.plain)
            }.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic)).navigationTitle("Add Songs").medioTopFade()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Add") { CollectionStore.shared.add(paths: library.librarySongs.filter { selected.contains($0.id) }.map(\.id), to: id); dismiss() }.disabled(selected.isEmpty) }
                }
        }
    }
}

private struct PlaylistAboutPanel: View {
    let id: String
    @ObservedObject private var store = CollectionStore.shared
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        NavigationView {
            Form {
                PlaylistArtwork(id: id)
                TextField("Name", text: Binding(get: { store.playlist(id)?.name ?? "" }, set: { name in guard var value = store.playlist(id) else { return }; value.name = name; store.update(value) }))
                Button("Choose Icon", systemImage: "photo") {
                    Task {
                        do {
                            let urls = try await container.documentPickingService.pickFile(contentTypes: [.image], allowsMultipleSelection: false)
                            guard let url = urls.first else { return }
                            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                            let path = try VisualArtworkOverrideStore.saveArtwork(Data(contentsOf: url))
                            let repo = UserDefaultsVisualMetadataOverridesRepository.shared
                            var value = repo.loadOverride(forMediaPath: id) ?? VisualMetadataOverride(); value.coverArtworkPath = path; repo.saveOverride(value, forMediaPath: id)
                        } catch SystemUIError.cancelled { } catch { self.error = error.localizedDescription }
                    }
                }
                if let value = store.playlist(id), value.isRadio {
                    Section("About Radio") {
                        CompatibleLabeledContent("Generated", value: value.created.formatted(date: .abbreviated, time: .shortened))
                        CompatibleLabeledContent("Main Themes", value: value.tags.joined(separator: " · "))
                    }
                    Section("Artists Present") {
                        let artists = Set(store.songs(in: id, library: container.libraryStore.librarySongs)
                            .flatMap { BuildLibraryIndexUseCase.splitArtistNames($0.author ?? "") }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                        ForEach(artists, id: \.self) { Text($0) }
                    }
                }
                if let value = store.playlist(id), value.temporary { Button("Keep Playlist") { var value = value; value.temporary = false; store.update(value) } }
                if let error { Text(error).foregroundStyle(.red) }
            }.background(SystemSheetHost(presenter: container.systemUIPresenter)).navigationTitle(store.playlist(id)?.isRadio == true ? String(localized: "About Radio") : String(localized: "About Playlist")).medioTopFade().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

extension View {
    func neutralCollectionChrome() -> some View {
        self.background(Color(.systemBackground)).medioTopFade()
    }
}

enum CollectionDuration {
    static func label(for songs: [FileInfo]) -> String {
        let milliseconds = songs.reduce(Int64(0)) { $0 + Int64(max(0, $1.durationMs ?? 0)) }
        let seconds = milliseconds / 1000
        let time = seconds >= 3600
            ? String(format: "%lld:%02lld:%02lld", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            : String(format: "%lld:%02lld", seconds / 60, seconds % 60)
        let suffix = songs.contains { $0.durationMs == nil } ? " + unknown durations" : ""
        return "\(songs.count) songs · \(time)\(suffix)"
    }
}
