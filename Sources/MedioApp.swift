import SwiftUI

@main
struct MedioApp: App {
    @AppStorage("medio.appearance") private var appearance = "system"
    @UIApplicationDelegateAdaptor(MedioAppDelegate.self) private var appDelegate
    init() {
        AppRuntime.prepareUITestStateIfNeeded()
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .medioAppChrome()
                .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
        }
        .commands {
            CommandMenu("Playback") {
                Button("Play / Pause") { Task {
                    let container = AppContainer.shared
                    if container.playbackStore.playback.isPlaying { await container.playbackService.pause() }
                    else { await container.playbackService.play() }
                } }.keyboardShortcut("p", modifiers: [.command, .option])
                Button("Next") { Task { await AppContainer.shared.playbackService.skipNext() } }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous") { Task { await AppContainer.shared.playbackService.skipPrevious() } }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
            }
        }
        if #available(iOS 17, *) {
            WindowGroup("Player Window", id: "medio-player") {
                CompactPlayerWindow()
                    .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
            }
            .defaultSize(width: 360, height: 480)
        }
    }

}

/// A separate scene shares the existing playback service, never a second audio engine.
struct PlayerWindowButton: View {
    var body: some View {
        if #available(iOS 17, *) { OpenPlayerWindowButton() }
    }
}
@available(iOS 17, *)
private struct OpenPlayerWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    var body: some View {
        if supportsMultipleWindows {
            Button { openWindow(id: "medio-player") } label: {
                Label("Player Window", systemImage: "macwindow.on.rectangle")
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .accessibilityIdentifier("open_player_window")
        }
    }
}

struct CompactPlayerWindow: View {
    @StateObject private var vm = AppContainer.shared.nowPlayingViewModel
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 16) {
                    if let item = vm.item, item.isVideo,
                       let service = AppContainer.shared.playbackService as? PlaybackVideoProviding {
                        NativeVideoPlayer(player: service.videoPlayer, path: item.id,
                                          movie: VideoFilePreferences.load(item.id).isMovie(durationMs: vm.playback.durationMs))
                            .aspectRatio(16 / 9, contentMode: .fit)
                    } else if let image = vm.artwork {
                        Image(uiImage: image).resizable().scaledToFit()
                            .frame(maxHeight: max(64, min(480, geometry.size.height - 250)))
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                            .shadow(color: .black.opacity(0.3), radius: 24, x: 0, y: 14)
                    } else {
                        RoundedRectangle(cornerRadius: 24)
                            .fill(.white.opacity(0.08))
                            .overlay(Image(systemName: "music.note").font(.system(size: 64, weight: .ultraLight)).foregroundStyle(.white.opacity(0.65)))
                            .frame(width: min(geometry.size.width - 48, 320), height: min(geometry.size.width - 48, 320))
                    }
                    Text(vm.item?.title ?? String(localized: "Not Playing")).font(.title2.bold()).multilineTextAlignment(.center)
                    if let artist = vm.item?.artist { Text(artist).foregroundStyle(.secondary).lineLimit(2) }
                    Slider(value: Binding(get: { Double(vm.playback.positionMs) }, set: { position in
                        Task { await AppContainer.shared.playbackService.seek(toMs: Int(position)) }
                    }), in: 0...Double(max(1, vm.playback.durationMs ?? 1)))
                    .disabled(vm.playback.durationMs == nil)
                    .accessibilityLabel("Playback Position")
                    HStack(spacing: 32) {
                        Button { Task { await vm.prev() } } label: { Image(systemName: "backward.end.fill") }
                            .accessibilityLabel("Previous")
                        Button { Task { await vm.playPause() } } label: { Image(systemName: vm.playback.isPlaying ? "pause.fill" : "play.fill") }
                            .accessibilityLabel(vm.playback.isPlaying ? "Pause" : "Play")
                            .keyboardShortcut(" ", modifiers: [])
                        Button { Task { await vm.next() } } label: { Image(systemName: "forward.end.fill") }
                            .accessibilityLabel("Next")
                    }
                    .font(.title2).buttonStyle(.bordered).disabled(vm.item == nil)
                }
                .padding(24).frame(maxWidth: 520).frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background {
            LinearGradient(colors: vm.artworkBackgroundColors.isEmpty ? [Color(red: 0.10, green: 0.12, blue: 0.18), .black] : vm.artworkBackgroundColors.map { Color(uiColor: ArtworkContrast.readable($0)) }, startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(Color.black.opacity(0.25)).ignoresSafeArea()
        }
        .foregroundStyle(.white).tint(.white).preferredColorScheme(.dark)
        .accessibilityIdentifier("compact_player_window")
    }
}

import CarPlay
import Combine

/// CarPlay shares the phone's queue and audio engine. Only audio is offered here.
@MainActor
final class MedioCarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interface: CPInterfaceController?
    private var subscriptions = Set<AnyCancellable>()
    private var tasks: [Task<Void, Never>] = []
    private let library = CPListTemplate(title: String(localized: "Library"), sections: [])
    private let servers = CPListTemplate(title: String(localized: "Servers"), sections: [])
    private let queue = CPListTemplate(title: String(localized: "Queue"), sections: [])

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        interface = interfaceController
        let app = AppContainer.shared
        _ = app.nowPlayingSync
        library.tabImage = UIImage(systemName: "music.note.list")
        servers.tabImage = UIImage(systemName: "server.rack")
        queue.tabImage = UIImage(systemName: "text.line.first.and.arrowtriangle.forward")
        for template in [library, servers, queue] {
            template.trailingNavigationBarButtons = [CPBarButton(title: String(localized: "Now Playing")) { [weak self] _ in
                self?.interface?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
            }]
        }
        interfaceController.setRootTemplate(CPTabBarTemplate(templates: [library, servers, queue]), animated: false, completion: nil)
        app.libraryStore.objectWillChange.merge(with: app.playbackStore.objectWillChange)
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        ExternalSourceStore.shared.objectWillChange.debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        refresh()
        tasks.append(Task { await SiriMusic.prepare(); self.refresh() })
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        tasks.forEach { $0.cancel() }; tasks.removeAll(); subscriptions.removeAll(); interface = nil
    }

    private func refresh() {
        let app = AppContainer.shared
        let tracks = ExternalSourceStore.shared.useDeviceLibrary ? app.libraryStore.librarySongs.filter { $0.fileType == .music } : []
        let albums = Dictionary(grouping: tracks, by: { $0.album ?? String(localized: "Unknown Album") })
        let artists = Dictionary(grouping: tracks, by: { $0.author ?? String(localized: "Unknown Artist") })
        let categories = [(String(localized: "Albums"), albums), (String(localized: "Artists"), artists)]
        var navigation = categories.map { title, groups in
            let row = CPListItem(text: title, detailText: nil)
            row.handler = { [weak self] _, done in
                guard let self else { done(); return }
                let rows = groups.keys.sorted().prefix(CPListTemplate.maximumItemCount).map { name in
                    let item = CPListItem(text: name, detailText: nil)
                    item.handler = { [weak self] _, completion in
                        guard let self else { completion(); return }
                        self.interface?.pushTemplate(CPListTemplate(title: name, sections: [CPListSection(items: self.audioRows(groups[name] ?? []))]), animated: true, completion: nil)
                        completion()
                    }
                    return item
                }
                self.interface?.pushTemplate(CPListTemplate(title: title, sections: [CPListSection(items: Array(rows))]), animated: true, completion: nil)
                done()
            }
            return row
        }
        let allSongs = CPListItem(text: String(localized: "Songs"), detailText: nil)
        allSongs.handler = { [weak self] _, done in
            guard let self else { done(); return }
            self.interface?.pushTemplate(CPListTemplate(title: String(localized: "Songs"), sections: [CPListSection(items: self.audioRows(tracks))]), animated: true, completion: nil)
            done()
        }
        navigation.append(allSongs)
        library.updateSections([CPListSection(items: navigation)])
        let items = ExternalSourceStore.shared.activeServers.prefix(CPListTemplate.maximumItemCount).map { server in
            let item = CPListItem(text: server.title, detailText: String(localized: "Folders"))
            item.handler = { [weak self] _, done in self?.browse(server.id, location: .root, title: server.title); done() }
            return item
        }
        servers.updateSections([CPListSection(items: Array(items))])
        queue.updateSections([CPListSection(items: audioRows(app.playbackStore.queue.filter { !$0.isVideo }.map {
            FileInfo(id: $0.id, isDirectory: false, displayName: $0.title, author: $0.artist, album: $0.album, durationMs: $0.durationMs, typeIdentifier: "public.audio")
        }))])
    }

    private func audioRows(_ songs: [FileInfo]) -> [CPListItem] {
        let songs = Array(songs.prefix(CPListTemplate.maximumItemCount))
        return songs.map { song in
            let row = CPListItem(text: song.displayName, detailText: song.author)
            row.handler = { [weak self] _, done in
                let task = Task { @MainActor in
                    let app = AppContainer.shared
                    await PlayMediaUseCase().execute(selected: song, context: .explicit(files: songs), libraryStore: app.libraryStore, playbackService: app.playbackService)
                    self?.interface?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
                    done()
                }
                self?.tasks.append(task)
            }
            return row
        }
    }

    private func browse(_ id: UUID, location: RemoteDirectoryLocation, title: String, number: Int = 0) {
        let page = CPListTemplate(title: title, sections: [])
        interface?.pushTemplate(page, animated: true, completion: nil)
        tasks.append(Task { @MainActor [weak self] in
            do {
                let connection = try ExternalSourceStore.shared.connection(id)
                let result = try await OpenSubsonicClient.shared.directory(connection: connection, location: location, query: "", page: number)
                try Task.checkCancellation()
                let songs = result.items.compactMap(\.song).filter { $0.isVideo != true }.map { $0.collectionFileInfo(serverID: id) }
                let folders = result.items.compactMap { entry -> CPListItem? in
                    guard let destination = entry.location else { return nil }
                    let row = CPListItem(text: entry.title, detailText: String(localized: "Folder"))
                    row.handler = { [weak self] _, done in self?.browse(id, location: destination, title: entry.title); done() }
                    return row
                }
                var rows = folders + (self?.audioRows(songs) ?? [])
                if result.hasNext {
                    let more = CPListItem(text: String(localized: "More"), detailText: nil)
                    more.handler = { [weak self] _, done in self?.browse(id, location: location, title: title, number: number + 1); done() }
                    rows.append(more)
                }
                page.updateSections([CPListSection(items: Array(rows.prefix(CPListTemplate.maximumItemCount)))])
            } catch is CancellationError { } catch {
                let row = CPListItem(text: String(localized: "Couldn’t Load Library"), detailText: error.localizedDescription)
                row.isEnabled = false
                page.updateSections([CPListSection(items: [row])])
            }
        })
    }
}
