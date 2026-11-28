import SwiftUI
import Combine
import UniformTypeIdentifiers

/// The same entry point is used in album, artist, folder and playlist headers.
@MainActor
private final class CollectionAutoMixStatus: ObservableObject {
    @Published private(set) var enabled: Bool
    private var subscription: AnyCancellable?
    init(collectionID: String) {
        let controller = AutoMixController.shared
        enabled = controller.isEnabled(collectionID: collectionID)
        subscription = Publishers.CombineLatest(controller.$configuration, controller.$session)
            .receive(on: DispatchQueue.main)
            .map { _ in controller.isEnabled(collectionID: collectionID) }
            .removeDuplicates()
            .sink { [weak self] in self?.enabled = $0 }
    }
}

struct CollectionAutoMixButton: View {
    let entry: SavedCollection
    var suppliedSongs: [FileInfo]?
    var compact: Bool
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var router: AppRouter
    @StateObject private var status: CollectionAutoMixStatus

    init(entry: SavedCollection, songs: [FileInfo]? = nil, compact: Bool = false) {
        self.entry = entry; self.suppliedSongs = songs; self.compact = compact
        _status = StateObject(wrappedValue: CollectionAutoMixStatus(collectionID: entry.id))
    }

    private var songs: [FileInfo] {
        if let suppliedSongs { return suppliedSongs }
        switch entry.kind {
        case .album:
            if let artist = entry.artistName {
                let songs = (container.libraryStore.artists.first { $0.name == artist }?.songs ?? [])
                    .filter {
                        let album = $0.album ?? ""
                        return (album.isEmpty ? "Unknown Album" : album) == entry.key
                    }
                return AlbumTrackOrdering.sorted(songs)
            }
            return AlbumTrackOrdering.sorted(container.libraryStore.albums.first { $0.name == entry.key }?.songs ?? [])
        case .artist:
            return container.libraryStore.artists.first { $0.name == entry.key }?.songs ?? []
        case .folder:
            let path = PersistedMediaPath.decode(entry.key)
            if path.hasPrefix("medio://playlist/") {
                return CollectionStore.shared.songs(in: path, library: container.libraryStore.librarySongs)
            }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            let references = Set(CollectionStore.shared.references(in: path))
            let items = container.libraryStore.librarySongs.filter {
                URL(fileURLWithPath: $0.id).deletingLastPathComponent().path == path || references.contains($0.id)
            }
            // Match the folder's explicit order, including referenced tracks.
            let sorted = FileSortOrdering.sorted(
                items.filter { $0.id.hasPrefix(prefix) || references.contains($0.id) },
                by: container.settingsStore.homeSortBy, ascending: container.settingsStore.homeSortAscending)
            return CollectionStore.shared.order(sorted, in: path)
        }
    }

    var body: some View {
        let enabled = status.enabled
        Button {
            router.present(.autoMix(collectionID: entry.id, title: entry.name, paths: songs.map(\.id)))
        } label: {
            Label(compact ? String(localized: "Mix") : String(localized: "AutoMix"), systemImage: "waveform.path").labelStyle(.titleAndIcon)
                .font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, compact ? 10 : 14)
                .frame(minHeight: 44)
                .foregroundStyle(enabled ? Color.accentColor : Color.primary)
                .background(enabled ? Color.accentColor.opacity(0.15) : Color(uiColor: .secondarySystemBackground), in: Capsule())
                .overlay(Capsule().stroke(enabled ? Color.accentColor : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(songs.filter { $0.fileType == .music }.count < 2 && !enabled)
        .accessibilityLabel("AutoMix")
        .accessibilityValue(enabled ? String(localized: "On") : String(localized: "Off"))
        .accessibilityIdentifier("collection_automix")
    }
}

struct PlaybackLyricsSettings: View {
    @AppStorage("medio.player.lyricsPreviewEnabled") private var preview = true
    @AppStorage("medio.lyrics.keepPlaybackControls") private var keepControls = false
    @AppStorage("medio.lyrics.homeScreenEnabled") private var homeScreen = true

    var body: some View {
        Section("Lyrics") {
            Toggle("Keep Playback Controls in Full-Screen Lyrics", isOn: $keepControls)
                .accessibilityIdentifier("settings_lyrics_keep_controls")
            Toggle("Lyrics Preview under Cover", isOn: $preview)
                .accessibilityIdentifier("settings_lyrics_preview")
            Text("Turn your iPhone sideways for landscape playback and full-screen lyrics.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AnimatedArtworkSettings: View {
    @AppStorage("medio.player.animatedArtworkEnabled") private var enabled = true
    var body: some View {
        Section("Animated Artwork") {
            Toggle("Use Animated Artwork", isOn: $enabled)
                .accessibilityIdentifier("settings_animated_artwork")
            Text("Add an artwork video in About Song. Compatible iPhones can show it in Apple’s Now Playing presentation. Still artwork is used when animation is unavailable or reduced.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SongAnimatedArtworkSection: View {
    let path: String
    @EnvironmentObject private var container: AppContainer
    @State private var hasArtwork = false
    @State private var isImporting = false
    @State private var error: String?

    var body: some View {
        Section("Animated Artwork") {
            Button {
                Task { await importArtwork() }
            } label: {
                HStack {
                    Label(hasArtwork ? String(localized: "Change Artwork Video") : String(localized: "Add Artwork Video"), systemImage: "photo.badge.play")
                    Spacer(minLength: 8)
                    if isImporting { ProgressView() }
                }.frame(minHeight: 44)
            }
            .disabled(isImporting)
            .accessibilityIdentifier("song_animated_artwork_import")
            if hasArtwork {
                Button("Remove Artwork Video", role: .destructive) {
                    AnimatedArtworkStore.shared.remove(forMediaPath: path)
                    hasArtwork = false
                }.accessibilityIdentifier("song_animated_artwork_remove")
            }
            Text("Choose a short square or portrait artwork video that complements this song. The first frame becomes its still preview.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { hasArtwork = AnimatedArtworkStore.shared.hasArtwork(forMediaPath: path) }
        .alert("Animated Artwork", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    @MainActor
    private func importArtwork() async {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            let urls = try await container.documentPickingService.pickFile(contentTypes: [.movie], allowsMultipleSelection: false)
            guard let url = urls.first else { return }
            try await AnimatedArtworkStore.shared.importVideo(from: url, forMediaPath: path)
            hasArtwork = true
        } catch SystemUIError.cancelled {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}
