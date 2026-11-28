import SwiftUI
import Combine
import UniformTypeIdentifiers

/// The default local-only path retains the existing Home and Library presentations.
struct SourceHomeScreen: View {
    @ObservedObject var vm: HomeViewModel
    @ObservedObject private var sources = ExternalSourceStore.shared
    var body: some View {
        HomeScreen(vm: vm)
    }
}
struct SourceLibraryScreen: View {
    @ObservedObject var vm: LibraryViewModel
    var body: some View {
        LibraryScreen(vm: vm)
    }
}
struct SourceSearchScreen: View {
    @ObservedObject var vm: SearchSongsViewModel
    @ObservedObject private var sources = ExternalSourceStore.shared
    @EnvironmentObject private var router: AppRouter
    private enum SearchSource: Hashable { case device, server(UUID) }
    @State private var selectedSource = SearchSource.device
    private var effectiveSource: SearchSource? {
        switch selectedSource {
        case .device where sources.useDeviceLibrary: return .device
        case .server(let id) where sources.activeServers.contains(where: { $0.id == id }): return .server(id)
        default: return sources.useDeviceLibrary ? .device : sources.activeServers.first.map { .server($0.id) }
        }
    }
    var body: some View {
        Group {
            switch effectiveSource {
            case .device: SearchScreen(vm: vm)
            case .server(let id): ExternalServerBrowser(serverID: id, initialKind: .songs).id(id)
            case nil:
                VStack(spacing: 16) {
                    CompatibleContentUnavailableView(String(localized: "No sources selected"), systemImage: "magnifyingglass")
                    Button("Manage Library Sources") { router.present(.externalServerSettings) }
                }.padding(24).navigationTitle("Search")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if effectiveSource != nil && !sources.activeServers.isEmpty { sourcePicker }
        }
        .onAppear { restoreAvailableSource() }
        .onChange(of: sources.revision) { _ in restoreAvailableSource() }
        .onChange(of: sources.useDeviceLibrary) { _ in restoreAvailableSource() }
    }
    private var sourcePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if sources.useDeviceLibrary {
                    sourceButton(.device, title: String(localized: "On This Device"), symbol: "internaldrive")
                }
                ForEach(sources.activeServers) { server in
                    sourceButton(.server(server.id), title: server.title, symbol: "server.rack")
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("search_source_picker")
    }
    private func sourceButton(_ source: SearchSource, title: String, symbol: String) -> some View {
        let selected = effectiveSource == source
        return Button { selectedSource = source; MedioHaptics.selection() } label: {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).frame(minHeight: 44)
                .foregroundStyle(.primary)
                .background(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.05), in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(sourceIdentifier(source))
    }
    private func sourceIdentifier(_ source: SearchSource) -> String {
        switch source {
        case .device: "search_source_device"
        case .server(let id): "search_source_server_" + id.uuidString
        }
    }
    private func restoreAvailableSource() { selectedSource = effectiveSource ?? .device }
}

/// Device and server entries feed the same Library list and gallery.
enum LibraryDisplayEntry: Identifiable {
    case artist(ShadowArtist), album(ShadowAlbum), song(FileInfo), remote(UnifiedRemoteEntry)
    var id: String {
        switch self {
        case .artist(let value): "local/artist/" + value.id
        case .album(let value): "local/album/" + value.id
        case .song(let value): "local/song/" + value.id
        case .remote(let value): value.id
        }
    }
    var title: String {
        switch self {
        case .artist(let value): value.name
        case .album(let value): value.name
        case .song(let value): value.displayName
        case .remote(let value): value.item.title
        }
    }
    var mediaItem: MediaItem? {
        switch self {
        case .song(let value): MediaItem(id: value.id, title: value.displayName, artist: value.author,
            album: value.album, genre: value.genre, year: value.year, isVideo: value.fileType == .video, durationMs: value.durationMs)
        case .remote(let value) where value.kind == .songs: value.item.mediaItem(serverID: value.serverID)
        default: nil
        }
    }
    var remoteFile: FileInfo? {
        guard case .remote(let entry) = self else { return nil }
        return entry.item.collectionFileInfo(serverID: entry.serverID)
    }
}

/// Missing server fields remain unknown, after known values in both directions.
enum LibraryDisplayOrdering {
    private struct Value {
        let entry: LibraryDisplayEntry
        let index: Int
        let kind: String?
        let modified: Date?
        let released: Date?
        let size: Int?
    }
    static func supports(_ sort: HomeSortBy, entries: [LibraryDisplayEntry]) -> Bool {
        if sort == .name || sort == .added { return true }
        return entries.contains { entry in
            let songs: [FileInfo]
            switch entry {
            case .song(let song): songs = [song]
            case .album(let album): songs = album.songs
            case .artist(let artist): songs = artist.songs
            case .remote(let remote):
                switch sort {
                case .kind: return remote.kind != .albums || remote.item.songCount != nil
                case .dateModified: return remote.item.fileModificationDate != nil
                case .releaseDate: return remote.item.year.flatMap(yearDate) != nil
                case .size: return remote.item.fileSizeBytes != nil
                case .name, .added: return true
                }
            }
            switch sort {
            case .kind: return true
            case .dateModified: return songs.contains { $0.fileModificationDate != nil || $0.contentCreationDate != nil || $0.fileCreationDate != nil }
            case .releaseDate: return songs.contains { $0.contentCreationDate != nil || $0.year.flatMap(yearDate) != nil || $0.fileCreationDate != nil || $0.fileModificationDate != nil }
            case .size: return songs.contains { $0.fileSizeBytes != nil }
            case .name, .added: return true
            }
        }
    }
    static func sorted(_ entries: [LibraryDisplayEntry], by sort: HomeSortBy, ascending: Bool) -> [LibraryDisplayEntry] {
        if sort == .added { return ascending ? entries : Array(entries.reversed()) }
        let values = entries.enumerated().map { index, entry -> Value in
            let songs: [FileInfo]
            let kind: String?
            switch entry {
            case .song(let song): songs = [song]; kind = song.localizedTypeDescription ?? song.fileType.rawValue
            case .album(let album): songs = album.songs; kind = album.releaseKind.rawValue
            case .artist(let artist): songs = artist.songs; kind = String(localized: "Artist")
            case .remote(let remote):
                let item = remote.item
                let remoteKind: String?
                switch remote.kind {
                case .artists: remoteKind = String(localized: "Artist")
                case .albums:
                    remoteKind = item.songCount.map { count in
                        let duration = item.duration.flatMap { (0...86_400).contains($0) ? $0 * 1000 : nil }
                        return AlbumReleaseKind.classify(trackCount: count, totalDurationMs: duration).rawValue
                    }
                case .songs:
                    remoteKind = item.fileExtension.flatMap { UTType(filenameExtension: $0)?.localizedDescription }
                        ?? item.contentType.flatMap { UTType(mimeType: $0)?.localizedDescription }
                        ?? String(localized: "Music")
                }
                return Value(entry: entry, index: index, kind: remoteKind, modified: item.fileModificationDate,
                    released: item.year.flatMap(yearDate), size: item.fileSizeBytes)
            }
            let sizes = songs.compactMap(\.fileSizeBytes)
            let size = sizes.isEmpty ? nil : sizes.reduce(0) { sum, value in
                let (next, overflow) = sum.addingReportingOverflow(max(0, value))
                return overflow ? Int.max : next
            }
            return Value(entry: entry, index: index, kind: kind,
                modified: songs.compactMap { $0.fileModificationDate ?? $0.contentCreationDate ?? $0.fileCreationDate }.max(),
                released: songs.compactMap { $0.contentCreationDate ?? $0.year.flatMap(yearDate) ?? $0.fileCreationDate ?? $0.fileModificationDate }.max(), size: size)
        }
        return values.sorted { lhs, rhs in
            if sort == .name { return nameBefore(lhs.entry, rhs.entry, ascending: ascending) }
            let comparison: ComparisonResult?
            let lhsKnown: Bool, rhsKnown: Bool
            switch sort {
            case .kind: comparison = compare(lhs.kind, rhs.kind); lhsKnown = lhs.kind != nil; rhsKnown = rhs.kind != nil
            case .dateModified: comparison = compare(lhs.modified, rhs.modified); lhsKnown = lhs.modified != nil; rhsKnown = rhs.modified != nil
            case .releaseDate: comparison = compare(lhs.released, rhs.released); lhsKnown = lhs.released != nil; rhsKnown = rhs.released != nil
            case .size: comparison = compare(lhs.size, rhs.size); lhsKnown = lhs.size != nil; rhsKnown = rhs.size != nil
            case .name, .added: comparison = nil; lhsKnown = true; rhsKnown = true
            }
            if lhsKnown != rhsKnown { return lhsKnown }
            if !lhsKnown { return lhs.index < rhs.index }
            if let comparison, comparison != .orderedSame { return ascending ? comparison == .orderedAscending : comparison == .orderedDescending }
            // Home keeps release-date ties alphabetical in either direction.
            return nameBefore(lhs.entry, rhs.entry, ascending: sort == .releaseDate ? true : ascending)
        }.map(\.entry)
    }
    private static func yearDate(_ year: String) -> Date? { Int(year).flatMap(yearDate) }
    private static func yearDate(_ year: Int) -> Date? {
        guard (1...9999).contains(year) else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: 1, day: 1))
    }
    private static func compare<T: Comparable>(_ lhs: T?, _ rhs: T?) -> ComparisonResult? {
        guard let lhs, let rhs else { return nil }
        return lhs == rhs ? .orderedSame : lhs < rhs ? .orderedAscending : .orderedDescending
    }
    private static func compare(_ lhs: String?, _ rhs: String?) -> ComparisonResult? {
        guard let lhs, let rhs else { return nil }
        return lhs.localizedCaseInsensitiveCompare(rhs)
    }
    private static func nameBefore(_ lhs: LibraryDisplayEntry, _ rhs: LibraryDisplayEntry, ascending: Bool) -> Bool {
        let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if comparison == .orderedSame { return ascending ? lhs.id < rhs.id : lhs.id > rhs.id }
        return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
    }
}

struct LibraryDisplayRow: View {
    let entry: LibraryDisplayEntry
    let librarySongs: [FileInfo]
    var canFetchProfileImage = false
    @ObservedObject private var sources = ExternalSourceStore.shared
    @ViewBuilder var body: some View {
        switch entry {
        case .artist(let artist): ArtistRow(artist: artist, canFetchProfileImage: canFetchProfileImage)
        case .album(let album): AlbumRow(album: album)
        case .song(let song): MediaItemRow(item: song, librarySongs: librarySongs)
        case .remote(let remote):
            if remote.kind == .songs, let file = entry.remoteFile {
                MediaItemRow(item: file, librarySongs: librarySongs).prepareVisibleRemoteSong(file)
            } else {
                HStack(alignment: .center, spacing: 12) {
                    if remote.kind == .artists {
                        ArtistProfileArtworkView(artistName: remote.item.title, canFetchOnline: OnlineAccessStore.shared.masterEnabled)
                    } else {
                        RemoteCover(serverID: remote.serverID, coverID: remote.item.coverID, size: 44,
                                    cornerRadius: 6, fallbackTitle: remote.item.title, fallbackSystemImage: "square.stack")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(remote.item.title).font(.body).foregroundStyle(.primary)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if remote.kind != .artists, let artist = remote.item.artist {
                            Text(artist).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
        }
    }
}
/// The same collection card is used by Library galleries and server search.
struct RemoteLibraryCollectionCard: View {
    let entry: UnifiedRemoteEntry
    @ViewBuilder var body: some View {
        if entry.kind == .artists {
            VStack(spacing: 10) {
                GeometryReader { geometry in
                    ArtistProfileArtworkView(artistName: entry.item.title, canFetchOnline: OnlineAccessStore.shared.masterEnabled,
                                             size: geometry.size.width, cornerRadius: geometry.size.width / 2)
                }.aspectRatio(1, contentMode: .fit)
                Text(entry.item.title).font(.headline).lineLimit(2)
            }.frame(maxWidth: .infinity)
        } else {
            TabletMediaCard(path: entry.item.collectionFileInfo(serverID: entry.serverID).id,
                title: entry.item.title, subtitle: entry.item.artist ?? String(localized: "Albums"), symbol: "square.stack")
        }
    }
}

/// One visible-song pipeline is reused by Library, album and artist rows.
/// Waiting rows cancel when they leave the viewport; two started jobs finish saving.
@MainActor
private final class VisibleRemoteSongPreparation {
    static let shared = VisibleRemoteSongPreparation()
    private var active = 0
    private var jobs: [String: Task<Void, Never>] = [:]
    func prepare(_ song: FileInfo, container: AppContainer) async {
        guard RemoteMediaIdentity(song.id) != nil, !Task.isCancelled else { return }
        let identity = RemoteMediaIdentity(song.id)!.lyricsIdentity
        if let job = jobs[identity] { await job.value; return }
        while active >= 2 {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
        }
        guard !Task.isCancelled else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        if let job = jobs[identity] { await job.value; return }
        active += 1
        let media = MediaItem(id: song.id, title: song.displayName, artist: song.author, album: song.album,
            genre: song.genre, year: song.year, isVideo: song.fileType == .video, durationMs: song.durationMs)
        // Once one of the two slots starts, finish saving even if its row scrolls away.
        let job = Task { @MainActor in
            let lifetime = LyricsAttachmentBackgroundTask { self.jobs[identity]?.cancel() }
            defer { lifetime.end(); self.active -= 1; self.jobs[identity] = nil }
            await container.lrclibAttachments.prepareRemoteLyrics(for: [media])
            guard !Task.isCancelled else { return }
            await MusicAnalysisCoordinator.shared.prepareRemoteInBackground(song)
        }
        jobs[identity] = job
        await job.value
    }
}
private struct VisibleRemoteSongModifier: ViewModifier {
    let song: FileInfo
    @EnvironmentObject private var container: AppContainer
    func body(content: Content) -> some View {
        content.modifier(RemoteAvailabilityPresentation(identity: song.id)).task(id: song.id) {
            await VisibleRemoteSongPreparation.shared.prepare(song, container: container)
        }
    }
}
extension View {
    @ViewBuilder func prepareVisibleRemoteSong(_ song: FileInfo) -> some View {
        if RemoteMediaIdentity(song.id) != nil || RemoteFolderReference(song.id) != nil { modifier(VisibleRemoteSongModifier(song: song)) }
        else { self }
    }
}

struct SourceDirectoryList: View {
    var libraryOnly: Bool
    var searchMode = false
    @ObservedObject private var sources = ExternalSourceStore.shared
    @EnvironmentObject private var router: AppRouter
    private var servers: [ExternalServer] { libraryOnly ? sources.libraryServers : sources.activeServers }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Your Libraries").font(.title2.bold())
                    Text("Choose where to listen.").font(.subheadline).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 500), spacing: 16)], spacing: 16) {
                    if sources.useDeviceLibrary {
                        Button { router.push(searchMode ? .deviceSearch : (libraryOnly ? .deviceMusicLibrary : .deviceHome)) } label: {
                            MusicSourceCard(title: String(localized: "Device Library"), subtitle: String(localized: "On This Device"), symbol: "folder", seed: "device")
                        }.buttonStyle(.plain).accessibilityIdentifier("source_device")
                    }
                    ForEach(servers) { server in
                        Button { router.push(searchMode ? .externalSearch(serverID: server.id) : .externalServer(id: server.id)) } label: {
                            MusicSourceCard(title: server.title, subtitle: String(localized: "Music Library"), symbol: "music.note.list", seed: server.id.uuidString)
                        }.buttonStyle(.plain).accessibilityIdentifier("source_server_" + server.id.uuidString)
                    }
                }
                if !sources.useDeviceLibrary && servers.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(libraryOnly ? "No library sources selected" : "No sources selected").font(.headline)
                        Text(libraryOnly ? "Enable Device Library or Display in Library Tab for a server. All enabled servers remain available from Home." : "Enable Device Library or add your own music server in Settings.").foregroundStyle(.secondary)
                    }.padding(.vertical, 20)
                }
                Button("Manage Library Sources", systemImage: "externaldrive") { router.present(.externalServerSettings) }
                    .font(.subheadline.weight(.medium)).buttonStyle(.plain).foregroundStyle(.secondary).frame(minHeight: 44)
                    .accessibilityIdentifier("manage_sources")
            }
            .padding(20).frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Color(uiColor: .systemBackground))
        .navigationTitle(searchMode ? String(localized: "Search") : (libraryOnly ? String(localized: "Library") : String(localized: "Home")))
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Settings", systemImage: "gearshape") { router.present(.settings) }
            }
        }
        .accessibilityIdentifier("source_directories")
    }
}

private struct MusicSourceCard: View {
    var title: String
    var subtitle: String
    var symbol: String
    var seed: String
    var body: some View {
        HStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(RemoteArtworkPalette.colors(for: seed)[0].opacity(0.25))
                    .frame(width: 72, height: 88).rotationEffect(.degrees(12)).offset(x: 12, y: -2)
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: RemoteArtworkPalette.colors(for: seed), startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 76, height: 88).rotationEffect(.degrees(-6))
                    .overlay { Image(systemName: symbol).font(.system(size: 30, weight: .medium)).foregroundStyle(.white.opacity(0.9)) }
            }.frame(width: 94, height: 104).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title3.weight(.bold)).foregroundStyle(.primary).lineLimit(2)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .padding(18).frame(maxWidth: .infinity, minHeight: 146, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .accessibilityElement(children: .combine)
    }
}

struct ExternalServerSettingsScreen: View {
    @ObservedObject private var sources = ExternalSourceStore.shared
    @State private var editing: ExternalServer?
    @State private var error: String?
    var body: some View {
        List {
            Section {
                Toggle("Use Device Library", isOn: $sources.useDeviceLibrary).accessibilityIdentifier("sources_device_enabled")
            } footer: { Text("Home shows your files and server connections together. Servers with Display in Library Tab enabled blend into your music library.") }
            Section {
                ForEach(sources.servers) { server in
                    Button { editing = server } label: {
                        HStack {
                            Image(systemName: "server.rack").foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(server.title).foregroundStyle(.primary)
                                Text(server.enabled ? (server.showInLibrary ? "Home and Library" : "Home only") : "Disabled")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }.accessibilityIdentifier("edit_server_" + server.id.uuidString)
                }
                .onDelete { offsets in
                    let selected = offsets.compactMap { sources.servers.indices.contains($0) ? sources.servers[$0] : nil }
                    do { for server in selected { try sources.remove(server) } } catch { self.error = error.localizedDescription }
                }
                Button("Add Server", systemImage: "plus") { editing = ExternalServer() }.accessibilityIdentifier("sources_add_server")
            } header: { Text("External Servers") } footer: {
                Text("Enter your own OpenSubsonic-compatible server address, such as a Navidrome server. No servers are added automatically. Logins are stored in your device Keychain.")
            }
        }.compactAwareInsetGroupedListStyle().navigationTitle("Library Sources")
            .sheet(item: $editing) { server in CompatibleNavigationStack { ExternalServerEditor(server: server) } }
            .alert("Server Settings", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK") { error = nil } } message: { Text(error ?? "") }
    }
}

struct ExternalServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sources = ExternalSourceStore.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @EnvironmentObject private var container: AppContainer
    @State var server: ExternalServer
    @State private var secret = ""
    @State private var error: String?
    @State private var testing = false
    @State private var verified = false
    @State private var connectionTask: Task<Void, Never>?
    private enum Field { case nickname, address, username, secret }
    @FocusState private var focusedField: Field?
    var body: some View {
        Form {
            if !online.masterEnabled {
                Section {
                    Text("Internet access is off. Enable it to connect to your servers.")
                    Button("Enable Internet Access") { container.settingsStore.appCanConnectToInternet = true }
                        .accessibilityIdentifier("server_enable_internet")
                }
            }
            Section("Connection") {
                TextField("Nickname", text: $server.nickname).focused($focusedField, equals: .nickname).accessibilityIdentifier("server_nickname")
                TextField("Server Address", text: $server.address).keyboardType(.URL).textInputAutocapitalization(.never).disableAutocorrection(true).focused($focusedField, equals: .address).accessibilityIdentifier("server_address")
                Picker("Authentication", selection: $server.authentication) {
                    Text("Username and Password").tag(ExternalServer.Authentication.password)
                    Text("API Key").tag(ExternalServer.Authentication.apiKey)
                    Text("No Login").tag(ExternalServer.Authentication.anonymous)
                }.accessibilityIdentifier("server_authentication")
                if server.authentication == .password {
                    TextField("Username", text: $server.username).textInputAutocapitalization(.never).disableAutocorrection(true).focused($focusedField, equals: .username).accessibilityIdentifier("server_username")
                }
                if server.authentication != .anonymous {
                    SecureField(server.authentication == .apiKey ? "API Key" : "Password", text: $secret).textInputAutocapitalization(.never).disableAutocorrection(true).focused($focusedField, equals: .secret).accessibilityIdentifier("server_secret")
                }
                if server.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http:") {
                    Toggle("Allow Unencrypted HTTP", isOn: $server.allowHTTP)
                    Text("HTTP does not encrypt your login or music traffic. Use it only on a network you trust.").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    focusedField = nil
                    connectionTask?.cancel(); testing = true; verified = false; error = nil
                    let connection = ServerConnection(server: server, secret: secret)
                    connectionTask = Task {
                        defer { testing = false }
                        do {
                            try await OpenSubsonicClient.shared.ping(connection)
                            guard !Task.isCancelled, server == connection.server, secret == connection.secret else { return }
                            verified = true
                        } catch is CancellationError {} catch { self.error = error.localizedDescription }
                    }
                } label: {
                    HStack { Text("Test Connection"); Spacer(); if testing { ProgressView() } }
                }.disabled(testing).accessibilityIdentifier("server_test_connection")
                if verified { Label("Connection Verified", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("server_error") }
            }
            Section {
                Toggle("Enable Server", isOn: $server.enabled).accessibilityIdentifier("server_enabled")
                Toggle("Display in Library Tab", isOn: $server.showInLibrary).accessibilityIdentifier("server_show_in_library")
            } footer: { Text("Useful for keeping a large home-server catalog separate from your personal library. Enabled servers always appear in Home.") }
        }
        .navigationTitle("Server Settings")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    focusedField = nil
                    do { try sources.save(server, secret: secret); dismiss() } catch { self.error = error.localizedDescription }
                }.disabled(testing).accessibilityIdentifier("server_save")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
            }
        }
        .onAppear {
            do { secret = try sources.credentials.read(server.id) ?? "" } catch { self.error = error.localizedDescription }
        }
        .onChange(of: server) { _ in verified = false }
        .onChange(of: secret) { _ in verified = false }
        .onDisappear { connectionTask?.cancel() }
    }
}

@MainActor
final class RemoteCatalogModel: ObservableObject {
    @Published private(set) var rows: [RemoteCatalogItem] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var hasNext = false
    @Published private(set) var loadingMore = false
    private var generation = 0
    private var nextPage = 0
    private var rowIDs = Set<String>()
    private struct ContentKey: Equatable {
        var server: ExternalServer; var kind: RemoteCatalogKind; var query: String
        var page: Int; var albumID: String?; var artistID: String?
    }
    private var contentKey: ContentKey?
    func load(connection: ServerConnection, kind: RemoteCatalogKind, query: String, page: Int, albumID: String?, artistID: String? = nil, client: OpenSubsonicClient = .shared) async {
        generation += 1; let current = generation
        let key = ContentKey(server: connection.server, kind: kind, query: query, page: page, albumID: albumID, artistID: artistID)
        if contentKey != key { rows = []; hasNext = false }
        contentKey = key
        loading = true; loadingMore = false; error = nil
        defer { if generation == current { loading = false } }
        do {
            if !query.isEmpty { try await Task.sleep(nanoseconds: 300_000_000) }
            let result = try await client.page(connection: connection, kind: kind, query: query, page: page, albumID: albumID, artistID: artistID)
            guard !Task.isCancelled, current == generation else { return }
            rows = result.items; rowIDs = Set(rows.map(\.id)); hasNext = result.hasNext; nextPage = result.page + 1
        } catch is CancellationError {} catch {
            if current == generation && !Task.isCancelled { rows = []; hasNext = false; self.error = error.localizedDescription }
        }
    }
    func loadMore(connection: ServerConnection, client: OpenSubsonicClient = .shared) async {
        guard let key = contentKey, key.server == connection.server, !loading, !loadingMore, hasNext, error == nil else { return }
        let current = generation
        loadingMore = true
        defer { if generation == current { loadingMore = false } }
        do {
            let result = try await client.page(connection: connection, kind: key.kind, query: key.query, page: nextPage, albumID: key.albumID, artistID: key.artistID)
            guard !Task.isCancelled, current == generation else { return }
            let additions = result.items.filter { rowIDs.insert($0.id).inserted }
            rows.append(contentsOf: additions)
            hasNext = result.hasNext && !additions.isEmpty
            nextPage = result.page + 1
        } catch is CancellationError {} catch {
            if !Task.isCancelled, generation == current { self.error = error.localizedDescription }
        }
    }
    func fail(_ error: Error) { generation += 1; loading = false; loadingMore = false; hasNext = false; self.error = error.localizedDescription }
}

@MainActor
final class RemoteDirectoryModel: ObservableObject {
    @Published private(set) var rows: [RemoteDirectoryItem] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var hasNext = false
    @Published private(set) var loadingMore = false
    private var generation = 0
    private struct ContentKey: Equatable {
        var server: ExternalServer; var location: RemoteDirectoryLocation; var query: String
    }
    private var key: ContentKey?
    private var nextPage = 0
    private var rowIDs = Set<String>()

    func load(connection: ServerConnection, location: RemoteDirectoryLocation, query: String, page: Int,
              client: OpenSubsonicClient = .shared) async {
        generation += 1
        let current = generation
        let nextKey = ContentKey(server: connection.server, location: location, query: query)
        if key != nextKey { rows = []; hasNext = false }
        key = nextKey
        loading = true; loadingMore = false; error = nil
        defer { if generation == current { loading = false } }
        do {
            if !query.isEmpty { try await Task.sleep(nanoseconds: 300_000_000) }
            let result = try await client.directory(connection: connection, location: location, query: query, page: page)
            guard !Task.isCancelled, current == generation else { return }
            rows = result.items; rowIDs = Set(rows.map(\.id)); hasNext = result.hasNext; nextPage = result.page + 1
        } catch is CancellationError {} catch {
            if !Task.isCancelled, current == generation { fail(error) }
        }
    }
    func loadMore(connection: ServerConnection, client: OpenSubsonicClient = .shared) async {
        guard let key, key.server == connection.server, !loading, !loadingMore, hasNext, error == nil else { return }
        let current = generation
        loadingMore = true
        defer { if current == generation { loadingMore = false } }
        do {
            let result = try await client.directory(connection: connection, location: key.location, query: key.query, page: nextPage)
            guard !Task.isCancelled, current == generation else { return }
            let additions = result.items.filter { rowIDs.insert($0.id).inserted }
            rows.append(contentsOf: additions)
            hasNext = result.hasNext && !additions.isEmpty
            nextPage = result.page + 1
        } catch is CancellationError {} catch {
            if !Task.isCancelled, current == generation { self.error = error.localizedDescription }
        }
    }
    func fail(_ error: Error) {
        generation += 1; loading = false; loadingMore = false; hasNext = false; self.error = error.localizedDescription
    }
}

extension RemoteDirectoryItem {
    func fileInfo(serverID: UUID) -> FileInfo {
        if let song {
            return song.collectionFileInfo(serverID: serverID)
        }
        let reference = RemoteFolderReference(serverID: serverID, title: title, location: location ?? .directory(id))
        return FileInfo(id: reference.path, isDirectory: true,
                        displayName: title, author: nil, album: nil, localizedTypeDescription: String(localized: "Folder"))
    }
}

/// Loads a source, then delegates every layout to the same browser as Home.
struct ExternalServerBrowser: View {
    var serverID: UUID
    var albumID: String?
    var albumTitle: String?
    var artistID: String?
    var coverID: String?
    var collectionArtist: String?
    var location: RemoteDirectoryLocation
    private var searchesCatalog: Bool
    @ObservedObject private var sources = ExternalSourceStore.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @StateObject private var directory = RemoteDirectoryModel()
    @StateObject private var catalog = RemoteCatalogModel()
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var query = ""
    @State private var searchScope = SearchContentScope.songs
    @State private var loadedCatalogKind = RemoteCatalogKind.songs
    @State private var retry = UUID()
    @State private var showViewOptions = false
    @State private var playbackError: String?
    @State private var errorTitle = String(localized: "Unable to Play")
    @State private var files: [FileInfo] = []
    @State private var songs: [RemoteCatalogItem] = []
    @State private var entryLookup: [String: RemoteDirectoryItem] = [:]
    @State private var catalogCollectionLookup: [String: UnifiedRemoteEntry] = [:]
    @State private var sort = HomeSortBy.name
    @State private var ascending = true
    @State private var selectedIDs = Set<String>()
    @State private var lastEntryID: String?
    @AppStorage("medio.home.viewStyle") private var browserViewStyle: FileBrowserViewStyle = .list
    @AppStorage(FileBrowserIconSizing.storageKey) private var browserIconSize = FileBrowserIconSizing.defaultSize

    init(serverID: UUID, albumID: String? = nil, albumTitle: String? = nil, artistID: String? = nil,
         initialKind: RemoteCatalogKind = .albums, coverID: String? = nil, collectionArtist: String? = nil,
         location: RemoteDirectoryLocation = .root) {
        self.serverID = serverID; self.albumID = albumID; self.albumTitle = albumTitle
        self.artistID = artistID; self.coverID = coverID; self.collectionArtist = collectionArtist
        self.location = location; searchesCatalog = initialKind == .songs
    }
    private var server: ExternalServer? { sources.servers.first { $0.id == serverID } }
    private var usesCatalog: Bool { albumID != nil || artistID != nil || searchesCatalog }
    private var searchKind: RemoteCatalogKind {
        if artistID != nil { return .albums }
        if albumID != nil { return .songs }
        switch searchScope { case .albums: return .albums; case .artists: return .artists; default: return .songs }
    }
    private var effectiveBrowserStyle: FileBrowserViewStyle {
        // Metadata collections use semantic cards; actual folders retain their desktop canvas.
        searchesCatalog && searchKind != .songs && browserViewStyle == .desktop ? .icons : browserViewStyle
    }
    private var loading: Bool { usesCatalog ? catalog.loading : directory.loading }
    private var error: String? { usesCatalog ? catalog.error : directory.error }
    private var hasNext: Bool { usesCatalog ? catalog.hasNext : directory.hasNext }
    private var loadingMore: Bool { usesCatalog ? catalog.loadingMore : directory.loadingMore }
    private var title: String { searchesCatalog ? String(localized: "Search") : (albumTitle ?? server?.title ?? String(localized: "External Server")) }
    private var storagePath: String { "medio://server-browser/\(serverID)/\(albumID ?? artistID ?? String(describing: location))" }
    private var request: Request { Request(revision: sources.revision, internet: online.masterEnabled, query: query, retry: retry, location: location, kind: searchKind) }
    private struct Request: Hashable { var revision: UUID; var internet: Bool; var query: String; var retry: UUID; var location: RemoteDirectoryLocation; var kind: RemoteCatalogKind }

    var body: some View {
        FileDirectoryBrowser(items: FileSortOrdering.sorted(files, by: sort, ascending: ascending), style: effectiveBrowserStyle, iconSize: browserIconSize,
            usesTabletCards: browserViewStyle == .list && UIDevice.current.userInterfaceIdiom == .pad && !files.isEmpty,
            header: { directoryHeader }, contentState: { contentState },
            row: { itemButton($0, presentation: .list) }, icon: { itemButton($0, presentation: .icons) },
            tablet: { itemButton($0, presentation: .desktop) }, desktop: { desktopContent })
        .modifier(LibraryLoadingPresentation(isLoading: loading || loadingMore, isUpdating: !files.isEmpty))
        .accessibilityIdentifier("external_server_browser")
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .browserOptionsToolbar { optionsMenu }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
        .textInputAutocapitalization(.never).disableAutocorrection(true)
        .onReceive(directory.$rows) { if !usesCatalog { updateRows($0) } }
        .onReceive(directory.$error) { error in
            if error != nil, !usesCatalog, let data = UserDefaults.standard.data(forKey: directoryCacheKey), let cached = try? JSONDecoder().decode([RemoteDirectoryItem].self, from: data) { updateRows(cached) }
        }
        .onReceive(catalog.$rows) { rows in
            guard usesCatalog, loadedCatalogKind == searchKind else { return }
            let entries = rows.map { item in
                switch loadedCatalogKind {
                case .artists: return RemoteDirectoryItem(id: "artist/" + item.id, title: item.title, location: .directory(item.id))
                case .albums: return RemoteDirectoryItem(id: "album/" + item.id, title: item.title, location: .album(item.id))
                case .songs: return RemoteDirectoryItem(id: "song/" + item.id, title: item.title, song: item)
                }
            }
            if loadedCatalogKind == .songs { catalogCollectionLookup = [:] }
            else {
                var lookup: [String: UnifiedRemoteEntry] = [:]
                for (entry, record) in zip(entries, rows) {
                    lookup[entry.fileInfo(serverID: serverID).id] = UnifiedRemoteEntry(serverID: serverID, kind: loadedCatalogKind, item: record)
                }
                catalogCollectionLookup = lookup
            }
            updateRows(entries)
        }
        .onChange(of: searchScope) { _ in if searchesCatalog { catalogCollectionLookup = [:]; updateRows([]) } }
        .task(id: request) { await load() }
        .refreshable { await OpenSubsonicClient.shared.invalidateDirectoryCache(); retry = UUID() }
        .safeAreaInset(edge: .top, spacing: 0) { if searchesCatalog { serverSearchScopes } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if loadingMore { ProgressView().padding(8).accessibilityIdentifier("remote_loading_more") }
        }
        .fullScreenCover(isPresented: $showViewOptions) { FileBrowserViewOptionsPanel(iconSize: $browserIconSize) }
        .alert(errorTitle, isPresented: Binding(get: { playbackError != nil }, set: { if !$0 { playbackError = nil } })) {
            Button("OK") { playbackError = nil }
        } message: { Text(playbackError ?? "") }
    }
    private var serverSearchScopes: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(server?.title ?? String(localized: "External Server"), systemImage: "server.rack")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.top, 6)
                .accessibilityIdentifier("server_search_source")
            SearchScopeChips(scope: $searchScope, scopes: [.songs, .albums, .artists], sort: nil,
                defaultSortTitle: String(localized: "Relevance"))
        }.background(Color(uiColor: .systemBackground))
    }

    private var directoryHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            RemotePlaybackBanner()
            FolderArtworkView(path: storagePath, librarySongs: files, size: 180, cornerRadius: 16).frame(maxWidth: .infinity)
            CollectionPlaybackButtons(entry: .folder(RemoteFolderReference(serverID: serverID, title: title, location: location).path, name: title),
                disabled: songs.isEmpty, songs: songs.map { $0.collectionFileInfo(serverID: serverID) },
                shuffle: { play(shuffled: true) }, play: { play(shuffled: false) })
            if error != nil && !files.isEmpty { contentState }

        }
    }
    @ViewBuilder private var contentState: some View {
        if let error {
            VStack(alignment: .leading, spacing: 12) {
                Label("Couldn’t Load Library", systemImage: "exclamationmark.icloud").font(.headline)
                Text(error).foregroundStyle(.secondary)
                Button("Retry") { retry = UUID() }.accessibilityIdentifier("remote_retry")
            }.padding(.vertical, 20).accessibilityIdentifier("remote_error")
        } else if !loading {
            CompatibleContentUnavailableView(searchesCatalog ? String(localized: "No Results") : (query.isEmpty ? String(localized: "Folder Empty") : String(localized: "No Results")), systemImage: searchesCatalog ? "magnifyingglass" : "folder")
                .accessibilityIdentifier("remote_empty")
        }
    }
    private var optionsMenu: some View {
        NativeBrowserOptionsMenu(accessibilityLabel: String(localized: "Folder Options")) {
            UIMenu(children: [
                BrowserOptionsMenu.section([
                    BrowserOptionsMenu.action("Download", "arrow.down.circle") { download() },
                    BrowserOptionsMenu.action("About Server", "info.circle") { router.present(.fileAbout(path: HomeServerIdentity.path(serverID))) },
                    BrowserOptionsMenu.action("Manage Library Sources", "externaldrive") { router.present(.externalServerSettings) },
                    BrowserOptionsMenu.action("Settings", "gearshape") { router.present(.settings) }
                ]),
                BrowserOptionsMenu.views(selected: browserViewStyle) { browserViewStyle = $0 },
                BrowserOptionsMenu.sorts(HomeSortBy.menuCases, selected: sort, ascending: ascending, title: { $0.title }) { value in if sort == value { ascending.toggle() } else { sort = value } },
                BrowserOptionsMenu.section([BrowserOptionsMenu.action("View Options", "slider.horizontal.3") { showViewOptions = true }])
            ])
        }.accessibilityIdentifier("remote_source_options")
    }
    private func download(_ item: FileInfo? = nil) {
        Task {
            do {
                if let item, RemoteDownloads.localURL(item.id) != nil {
                    try await RemoteDownloads.shared.remove(item.id)
                    return
                }
                let connection = try sources.connection(serverID)
                if let item, let song = entry(for: item)?.song { try await RemoteDownloads.shared.download(song, connection: connection) }
                else { try await RemoteDownloads.shared.downloadDirectory(connection: connection, location: item.flatMap { entry(for: $0)?.location } ?? location) }
            } catch { errorTitle = String(localized: "Unable to Download"); playbackError = error.localizedDescription }
        }
    }
    private func itemButton(_ item: FileInfo, presentation: FileBrowserViewStyle) -> some View {
        Button { if selectedIDs.isEmpty { open(item) } else if selectedIDs.contains(item.id) { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) } } label: {
            Group {
                if let collection = catalogCollectionLookup[item.id] {
                    if presentation == .list {
                        LibraryDisplayRow(entry: .remote(collection), librarySongs: [])
                    } else {
                        RemoteLibraryCollectionCard(entry: collection)
                    }
                } else {
                    switch presentation {
                    case .list: MediaItemRow(item: item, librarySongs: files)
                    case .icons: FileBrowserIconTile(item: item, librarySongs: files, isSelecting: false, isSelected: false,
                        isMovable: false, usesCardBackground: false, iconSize: FileBrowserIconSizing.clamped(browserIconSize))
                    case .desktop: TabletMediaCard(path: item.id, title: item.displayName, subtitle: item.author ?? "", symbol: item.isDirectory ? "folder.fill" : (item.fileType == .video ? (item.isMoviePresentation ? "film" : "play.rectangle") : "music.note"), folder: item.isDirectory)
                    }
                }
            }.overlay(alignment: .trailing) { if selectedIDs.contains(item.id) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) } }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(item.displayName)
            .accessibilityIdentifier("remote_item_" + (entry(for: item)?.id ?? item.id))
            .modifier(RemoteDownloadRowPresentation(identity: item.id))
            .onAppear { loadMoreIfNeeded(item) }
            .prepareVisibleRemoteSong(item)
            .contextMenu {
                Button("Select", systemImage: "checkmark.circle") { selectedIDs.insert(item.id) }
                RemoteFileDownloadAction(identity: item.id) { download(item) }
                if item.isDirectory {
                    CollectionBookmarkButton(entry: .folder(item.id, name: item.displayName))
                    Menu("Priority Folder") { ForEach(-1..<max(0, container.settingsStore.priorityFoldersCount - 1), id: \.self) { slot in Button("\(slot + 2)") { container.settingsStore.assignPriorityFolder(item.id, to: slot) } } }
                }
                if !item.isDirectory {
                    Button("About Media", systemImage: "info.circle") { router.present(.fileAbout(path: item.id)) }
                    Button("Create Radio Station", systemImage: "dot.radiowaves.left.and.right") { router.present(.radio(path: item.id)) }
                }
            }
    }
    private var desktopContent: some View {
        DesktopFileCanvas(items: FileSortOrdering.sorted(files, by: sort, ascending: ascending), librarySongs: files, storageContainerPath: storagePath,
            filesystemContainerPath: nil, defaultDropTitle: "", emptyTitle: query.isEmpty ? String(localized: "Folder Empty") : String(localized: "No Results"), emptySystemImage: "folder", showsEmptyState: false,
            isLoading: loading, isSelecting: false, selectedItemIDs: [], isMovable: { _ in false }, isFolderDropEnabled: { _ in false },
            onOpen: open, dragPaths: { [$0.id] }, makeMenu: { item in
                var actions: [UIMenuElement] = [BrowserOptionsMenu.action("Select", "checkmark.circle") { selectedIDs.insert(item.id) }, BrowserOptionsMenu.action(RemoteDownloads.localURL(item.id) != nil ? "Remove Download" : "Download", RemoteDownloads.localURL(item.id) != nil ? "trash" : "arrow.down.circle") { download(item) }]
                if !item.isDirectory {
                    actions.append(BrowserOptionsMenu.action("About Media", "info.circle") { router.present(.fileAbout(path: item.id)) })
                    actions.append(BrowserOptionsMenu.action("Create Radio Station", "dot.radiowaves.left.and.right") { router.present(.radio(path: item.id)) })
                }
                return UIMenu(children: actions)
            }, onMove: { _, _ in }, onImport: { _, _ in }, onSpringLoad: { _ in }, onItemAppear: loadMoreIfNeeded) {
                directoryHeader
                if files.isEmpty { contentState }
            }
    }
    private func entry(for item: FileInfo) -> RemoteDirectoryItem? { entryLookup[item.id] }

    private var directoryCacheKey: String { "medio.remote-directory." + RemoteFolderReference(serverID: serverID, title: "", location: location).path }
    private func updateRows(_ entries: [RemoteDirectoryItem]) {
        if !entries.isEmpty, let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: directoryCacheKey) }
        let appending = files.count < entries.count && !files.isEmpty && entries[files.count - 1].id == lastEntryID
        let additions = appending ? Array(entries.dropFirst(files.count)) : entries
        let newFiles = additions.map { $0.fileInfo(serverID: serverID) }
        var lookup = appending ? entryLookup : [:]
        for (file, entry) in zip(newFiles, additions) { lookup[file.id] = entry }
        if appending { files.append(contentsOf: newFiles); songs.append(contentsOf: additions.compactMap(\.song)) }
        else { files = newFiles; songs = additions.compactMap(\.song) }
        entryLookup = lookup
        lastEntryID = entries.last?.id
    }

    private func loadMoreIfNeeded(_ item: FileInfo) {
        guard hasNext, !loading, !loadingMore, files.suffix(12).contains(where: { $0.id == item.id }) else { return }
        Task {
            do {
                let connection = try sources.connection(serverID)
                if usesCatalog { await catalog.loadMore(connection: connection) }
                else { await directory.loadMore(connection: connection) }
            } catch { if usesCatalog { catalog.fail(error) } else { directory.fail(error) } }
        }
    }
    private func open(_ item: FileInfo) {
        guard let entry = entry(for: item) else { return }
        if usesCatalog, searchKind != .songs {
            let prefix = searchKind == .artists ? "artist/" : "album/"
            guard entry.id.hasPrefix(prefix), let result = catalog.rows.first(where: { prefix + $0.id == entry.id }) else { return }
            if searchKind == .artists {
                router.push(.externalArtist(serverID: serverID, artistID: result.id, title: result.title, coverID: result.coverID))
            } else {
                router.push(.externalAlbum(serverID: serverID, albumID: result.id, title: result.title, coverID: result.coverID, artist: result.artist))
            }
        } else if let location = entry.location {
            router.push(.externalDirectory(serverID: serverID, location: location, title: entry.title))
        } else if let song = entry.song { play(song) }
    }
    private func play(_ song: RemoteCatalogItem? = nil, shuffled: Bool = false) {
        let tracks = shuffled ? songs.shuffled() : songs
        guard !tracks.isEmpty else { return }
        let index = song.flatMap { selected in tracks.firstIndex { $0.id == selected.id } } ?? 0
        do {
            if tracks.contains(where: { RemoteDownloads.localURL($0.mediaItem(serverID: serverID).id) == nil }) { _ = try sources.connection(serverID) }
            let queue = tracks.map { $0.mediaItem(serverID: serverID) }
            Task {
                if let audio = container.playbackService as? AudioPlaybackService { await audio.setQueue(queue, startAt: index, autoMixCollectionID: SavedCollection.folder(RemoteFolderReference(serverID: serverID, title: title, location: location).path, name: title).id) }
                else { await container.playbackService.setQueue(queue, startAt: index) }
                await container.playbackService.play()
            }
        } catch { errorTitle = String(localized: "Unable to Play"); playbackError = error.localizedDescription }
    }
    private func load() async {
        RemoteDownloadState.shared.refresh()
        if !usesCatalog, let data = UserDefaults.standard.data(forKey: directoryCacheKey), let cached = try? JSONDecoder().decode([RemoteDirectoryItem].self, from: data) { updateRows(cached) }
        do {
            let connection = try sources.connection(serverID)
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if usesCatalog {
                loadedCatalogKind = searchKind
                await catalog.load(connection: connection, kind: searchKind,
                    query: query, page: 0, albumID: albumID, artistID: artistID)
            } else {
                await directory.load(connection: connection, location: location, query: query, page: 0)
            }
        } catch { if usesCatalog { catalog.fail(error) } else { directory.fail(error) } }
    }
}

@MainActor
final class RemotePlaybackState: ObservableObject {
    static let shared = RemotePlaybackState()
    enum State: Equatable { case idle, loading, failed(String) }
    @Published var state = State.idle
}
struct RemotePlaybackBanner: View {
    @ObservedObject private var playback = RemotePlaybackState.shared
    var body: some View {
        Group {
            switch playback.state {
            case .idle: EmptyView()
            case .loading:
                HStack { ProgressView(); Text("Buffering from Server…") }.font(.footnote).padding(10).frame(maxWidth: .infinity).background(.regularMaterial)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.icloud").font(.footnote).padding(10).frame(maxWidth: .infinity).background(.regularMaterial)
            }
        }.accessibilityIdentifier("remote_playback_status")
    }
}

struct RemoteSongInfo: View {
    var identity: RemoteMediaIdentity
    var item: MediaItem?
    @ObservedObject private var sources = ExternalSourceStore.shared
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var container: AppContainer
    @State private var metadata: RemoteCatalogItem?
    @State private var profile = MusicCategorization()
    @State private var preparing = false
    @State private var showStems = false
    @State private var errorMessage: String?

    private var song: FileInfo {
        if let metadata = metadata ?? RemoteDownloadMetadata.shared.record(identity.value)?.song { return metadata.collectionFileInfo(serverID: identity.serverID) }
        return FileInfo(id: identity.value, isDirectory: false, displayName: item?.title ?? String(localized: "Unknown Title"),
            author: item?.artist, album: item?.album, durationMs: item?.durationMs, genre: item?.genre, year: item?.year, typeIdentifier: "public.audio")
    }
    var body: some View {
        FileAboutPanel(path: identity.value, item: song, container: container, nowPlayingVM: container.nowPlayingViewModel)
            .task { if let connection = try? sources.connection(identity.serverID) { metadata = try? await OpenSubsonicClient.shared.song(connection: connection, id: identity.songID) } }
    }
    private func analyze() async {
        guard !preparing else { return }
        preparing = true; errorMessage = nil
        defer { preparing = false }
        do {
            profile = try await MusicAnalysisCoordinator.shared.prepare(song)
            let media = MediaItem(id: song.id, title: song.displayName, artist: song.author, album: song.album,
                genre: song.genre, year: song.year, isVideo: song.fileType == .video, durationMs: song.durationMs)
            _ = try await container.lrclibAttachments.resolveLyrics(for: media)
        } catch is CancellationError {} catch { errorMessage = error.localizedDescription }
    }
}

struct ServerAboutView: View {
    let serverID: UUID
    @ObservedObject private var sources = ExternalSourceStore.shared
    @EnvironmentObject private var router: AppRouter
    @State private var details: [String: String] = [:]
    @State private var status = "Connecting…"
    var body: some View {
        List {
            if let server = sources.servers.first(where: { $0.id == serverID }) {
                Section {
                    Label(server.title, systemImage: "server.rack").font(.title2)
                    row("Address", server.address)
                    row("Status", status)
                    row("Host", URL(string: server.address)?.host ?? "")
                    row("Port", String(URL(string: server.address)?.port ?? (server.address.hasPrefix("https:") ? 443 : 80)))
                    row("Connection", server.address.hasPrefix("https:") ? "HTTPS" : "HTTP")
                    row("Authentication", server.authentication.rawValue)
                    if !server.username.isEmpty { row("Username", server.username) }
                    row("Enabled", server.enabled ? "Yes" : "No")
                    row("Show in Library", server.showInLibrary ? "Yes" : "No")
                }
                Section("Server Metadata") {
                    ForEach(details.keys.sorted(), id: \.self) { key in
                        row(key, formatted(details[key] ?? ""))
                    }
                    Text("Metadata is reported by this server. Connection dates record successful connections from this device.").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    CollectionBookmarkButton(entry: .folder(HomeServerIdentity.path(serverID), name: server.title))
                    Button("Server Settings", systemImage: "gearshape") { router.present(.externalServerSettings) }
                }
            }
        }.navigationTitle("About Server")
        .task(id: serverID) {
            details = ServerConnectionDetails.values(serverID)
            do {
                let connection = try sources.connection(serverID)
                try await OpenSubsonicClient.shared.ping(connection)
                _ = try? await OpenSubsonicClient.shared.response("getMusicFolders", connection: connection)
                status = String(localized: "Connected")
            } catch { status = error.localizedDescription }
            details = ServerConnectionDetails.values(serverID)
        }
    }
    private func formatted(_ value: String) -> String {
        if let date = ISO8601DateFormatter().date(from: value) { return date.formatted(date: .abbreviated, time: .shortened) }
        return value
    }
    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).multilineTextAlignment(.trailing).lineLimit(nil).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}


struct RemoteFileDownloadAction: View {
    let identity: String
    let action: () -> Void
    @ObservedObject private var state = RemoteDownloadState.shared
    var body: some View {
        let key = RemoteDownloadState.key(identity)
        // Read the identity's saved file, not a folder-wide or reused menu state.
        let saved = state.downloaded.contains(key) && RemoteDownloads.localURL(identity) != nil
        Button(saved ? "Remove Download" : "Download", systemImage: saved ? "trash" : "arrow.down.circle", action: action)
            .id(key + (saved ? ".saved" : ".download"))
            .disabled(state.transfers[key] != nil)
    }
}

struct RemoteAvailabilityPresentation: ViewModifier {
    let identity: String
    @ObservedObject private var availability = RemoteServerAvailability.shared
    @ObservedObject private var sources = ExternalSourceStore.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @ObservedObject private var downloads = RemoteDownloadState.shared
    private var unavailable: Bool {
        let remote = RemoteMediaIdentity(identity)
        let folder = RemoteFolderReference(identity)
        guard let id = remote?.serverID ?? folder?.serverID else { return false }
        let offline = !online.masterEnabled || availability.disconnected.contains(id) || sources.servers.first(where: { $0.id == id })?.enabled != true
        guard offline else { return false }
        if downloads.downloaded.contains(RemoteDownloadState.key(identity)) { return false }
        if let folder, RemoteDownloadMetadata.shared.folderHasDownload(folder) { return false }
        return true
    }
    func body(content: Content) -> some View { content.opacity(unavailable ? 0.38 : 1) }
}

struct RemoteDownloadRowPresentation: ViewModifier {
    let identity: String
    @ObservedObject private var state = RemoteDownloadState.shared
    func body(content: Content) -> some View {
        let progress = state.transfers[RemoteDownloadState.key(identity)]
        content
            .padding(.bottom, progress == nil ? 0 : 22)
            .frame(maxWidth: .infinity)
            .background {
                if let progress {
                    GeometryReader { geometry in
                        RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.18))
                            .frame(width: geometry.size.width * (progress.fraction ?? 0))
                    }.allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if let progress {
                    HStack {
                        if let fraction = progress.fraction { Text(fraction, format: .percent.precision(.fractionLength(0))) }
                        else { Text(ByteCountFormatter.string(fromByteCount: progress.received, countStyle: .file)) }
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: Int64(max(0, progress.bytesPerSecond)), countStyle: .file) + "/s")
                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.bottom, 3)
                        .allowsHitTesting(false).accessibilityElement(children: .combine).accessibilityIdentifier("remote_download_progress")
                }
            }
    }
}
