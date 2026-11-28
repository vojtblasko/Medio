@preconcurrency import VLCKit
@preconcurrency import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers
import CoreImage

struct ImportedPlaybackTrack: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case audio, captions }
    var id: UUID = UUID()
    var name: String
    var storedPath: String
    var kind: Kind
    var sourceURL: URL? = nil
    var url: URL { sourceURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Medio/Playback Tracks").appendingPathComponent(storedPath) }
}
struct VideoFilePreferences: Codable, Equatable, Sendable {
    var movieOverride: Bool?
    var tracks: [ImportedPlaybackTrack] = []
    var audioID: UUID?
    var captionID: UUID?
    var subtitleOffset: Double?
    var subtitleLanguage: String?
    var embeddedAudioName: String?
    var embeddedCaptionName: String?
    var captionsDisabled: Bool?
    static func load(_ path: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: key(path)) else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }
    func save(_ path: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.key(path))
        NotificationCenter.default.post(name: Notification.Name("MedioVideoPreferencesDidChange"), object: nil, userInfo: ["path": path])
    }
    private static func key(_ path: String) -> String { "medio.video-file.v1." + PersistedMediaPath.encode(path) }
    func isMovie(durationMs: Int?) -> Bool { movieOverride ?? ((durationMs ?? 0) >= 50 * 60 * 1000) }
}
enum PlaybackJumpPreferences {
    static let choices = [5, 10, 15, 30, 60]
    static func seconds(movie: Bool, forward: Bool, defaults: UserDefaults = .standard) -> Int {
        let value = defaults.integer(forKey: key(movie: movie, forward: forward))
        return choices.contains(value) ? value : (movie ? 10 : 15)
    }
    static func key(movie: Bool, forward: Bool) -> String { "medio.jump." + (movie ? "movie." : "audio.") + (forward ? "forward" : "backward") }
    static func target(position: Double, duration: Double, seconds: Int, forward: Bool) -> Double {
        min(duration.isFinite && duration > 0 ? duration : .greatestFiniteMagnitude, max(0, position + Double(forward ? seconds : -seconds)))
    }
}

struct MoviePlaybackSettings: View {
    @AppStorage("medio.pip.movies") private var moviePiP = false
    @AppStorage("medio.pip.musicVideos") private var musicPiP = false
    var body: some View {
        Section("Skip Intervals") {
            JumpIntervalPicker(movie: true, forward: false, title: "Movies · Backward")
            JumpIntervalPicker(movie: true, forward: true, title: "Movies · Forward")
            JumpIntervalPicker(movie: false, forward: false, title: "Audio · Backward")
            JumpIntervalPicker(movie: false, forward: true, title: "Audio · Forward")
            Text("Applies to Medio’s jump buttons and remote skip commands. Apple’s player keeps its standard jump buttons.").font(.caption).foregroundStyle(.secondary)
        }
        Section("Automatic Picture in Picture") {
            Toggle("Movies", isOn: $moviePiP)
            Toggle("Music Videos", isOn: $musicPiP)
            Text("Start Picture in Picture when leaving an actively playing video. Manual Picture in Picture remains available.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
private struct JumpIntervalPicker: View {
    let movie: Bool
    let forward: Bool
    let title: LocalizedStringKey
    @State private var seconds = 15
    var body: some View {
        Picker(title, selection: $seconds) {
            ForEach(PlaybackJumpPreferences.choices, id: \.self) { value in Text(value == 60 ? "1 min" : "\(value) s").tag(value) }
        }
        .onAppear { seconds = PlaybackJumpPreferences.seconds(movie: movie, forward: forward) }
        .onChange(of: seconds) { UserDefaults.standard.set($0, forKey: PlaybackJumpPreferences.key(movie: movie, forward: forward)) }
    }
}

struct FilePlaybackDetails: View {
    @EnvironmentObject private var router: AppRouter
    let path: String
    let item: FileInfo?
    @ObservedObject var container: AppContainer
    @ObservedObject var nowPlaying: NowPlayingViewModel
    @State private var preferences = VideoFilePreferences()
    @State private var assignedLyrics: String?
    @State private var showNativeStems = false
    @State private var syncMessage: String?
    @State private var synchronization: Task<Void, Never>?
    @State private var embeddedAudioNames: [String] = []
    @State private var embeddedCaptionNames: [String] = []
    private var movie: Bool { preferences.movieOverride ?? (item?.fileType == .video && preferences.isMovie(durationMs: item?.durationMs)) }
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Group {
        Section("Playback & Tracks") {
            if StemsFile.isCandidate(URL(fileURLWithPath: path)), container.playbackService is AudioPlaybackService {
                Button("Stems", systemImage: "slider.horizontal.3") { showNativeStems = true }
                    .accessibilityIdentifier("file_native_stems")
            }
            if item?.fileType == .video || item?.fileType == .music {
                Toggle("Is Movie", isOn: Binding(get: { preferences.movieOverride ?? (item?.fileType == .video && preferences.isMovie(durationMs: item?.durationMs)) }, set: { value in
                    preferences.movieOverride = value; persist()
                }))
                Text("Videos of 50 minutes or longer are movies by default. You can override this for any video.").font(.caption).foregroundStyle(.secondary)
                Button("Use Automatic Movie Detection") { preferences.movieOverride = nil; persist() }
                if item?.fileType == .video { Button("Import from Files", systemImage: "waveform") { importTracks(.audio) } }
            }
            Button("Import from Files", systemImage: "captions.bubble") { importTracks(.captions) }
            if item?.fileType == .video {
                Picker("Audio Track", selection: Binding(get: { preferences.audioID.map { "imported:" + $0.uuidString } ?? preferences.embeddedAudioName.map { "embedded:" + $0 } ?? "original" }, set: { choice in Task { await chooseAudio(choice) } })) {
                    Text("Original Audio").tag("original")
                    ForEach(embeddedAudioNames, id: \.self) { Text($0).tag("embedded:" + $0) }
                    ForEach(preferences.tracks.filter { $0.kind == .audio }) { Text($0.name).tag("imported:" + $0.id.uuidString) }
                }.accessibilityIdentifier("file_audio_track_picker")
                Picker("Subtitles", selection: Binding(get: { preferences.captionsDisabled == true ? "off" : preferences.captionID.map { "imported:" + $0.uuidString } ?? preferences.embeddedCaptionName.map { "embedded:" + $0 } ?? "automatic" }, set: { choice in Task { await chooseCaptions(choice) } })) {
                    Text("Automatic").tag("automatic")
                    Text("Off").tag("off")
                    ForEach(embeddedCaptionNames, id: \.self) { Text($0).tag("embedded:" + $0) }
                    ForEach(preferences.tracks.filter { $0.kind == .captions }) { Text($0.name).tag("imported:" + $0.id.uuidString) }
                }.accessibilityIdentifier("file_subtitle_track_picker")
            }
            if movie {
                Button("Search Subtitles", systemImage: "magnifyingglass") { router.present(.movieSubtitles(path: path)) }
                    .accessibilityIdentifier("file_search_subtitles")
                if let assignedLyrics {
                    LabeledContentCompat(title: "Assigned Subtitles", value: preferences.tracks.first { $0.url.path == assignedLyrics }?.name ?? URL(fileURLWithPath: assignedLyrics).lastPathComponent)
                    Picker("Spoken Language", selection: Binding(get: { preferences.subtitleLanguage ?? "en" }, set: { preferences.subtitleLanguage = $0; persist() })) {
                        ForEach(["en", "cs", "de", "fr", "sk", "bg", "es", "it", "pt", "ja", "ko", "zh", "ru", "uk", "ar", "hi"], id: \.self) { code in
                            Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                        }
                    }
                    Button("Auto-Synchronize Subtitles", systemImage: "waveform") { synchronize(assignedLyrics) }
                        .accessibilityIdentifier("file_sync_subtitles")
                    Text("Matches dialogue on this device. Use subtitles in the spoken language. A reliable match adjusts the whole subtitle track; different edits may need manual timing.").font(.caption).foregroundStyle(.secondary)
                    Stepper(value: Binding(get: { preferences.subtitleOffset ?? 0 }, set: { preferences.subtitleOffset = $0; persist(); applyToPlayer() }), in: -120...120, step: 0.5) {
                        Text("Subtitle Delay: \(String(format: "%+.1f", preferences.subtitleOffset ?? 0)) s")
                    }
                    if let syncMessage { Text(syncMessage).font(.caption).foregroundStyle(.secondary) }
                } else { Text("No subtitles assigned").foregroundStyle(.secondary) }
            } else {
                Button("Search LRCLIB for Lyrics", systemImage: "magnifyingglass") { router.present(.lrclibSearch(path: path)) }
                    .accessibilityIdentifier("file_search_lrclib")
                if let assignedLyrics { LabeledContentCompat(title: "Assigned Lyrics", value: URL(fileURLWithPath: assignedLyrics).lastPathComponent) }
                else { Text("No lyrics file assigned").foregroundStyle(.secondary) }
            }
            ForEach(preferences.tracks) { track in
                HStack {
                    Button {
                        Task { await select(track) }
                    } label: {
                        Label(track.name, systemImage: (track.id == preferences.audioID || track.id == preferences.captionID) ? "checkmark.circle.fill" : track.kind == .audio ? "waveform" : "captions.bubble")
                    }
                    Spacer()
                    Button(role: .destructive) { remove(track) } label: { Image(systemName: "trash") }
                        .accessibilityLabel("Remove \(track.name)")
                }.buttonStyle(.borderless)
            }
            if preferences.audioID != nil { Button("Use Embedded Audio") { preferences.audioID = nil; preferences.embeddedAudioName = nil; persist(); applyToPlayer() } }
            if preferences.captionID != nil { Button(movie ? "Turn Subtitles Off" : "Turn Imported Captions Off") {
                Task {
                    do {
                        try await container.lyricsFileAssociationRepository.removeAssociatedLyricsFile(forMediaPath: path)
                        assignedLyrics = nil; preferences.captionID = nil; preferences.subtitleOffset = nil; preferences.captionsDisabled = true
                        persist(); applyToPlayer(); nowPlaying.refreshLyrics()
                    } catch { self.error = error.localizedDescription }
                }
            } }
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        }
        .disabled(busy)
        if movie { MovieMetadataSection(path: path, item: item) }
        }
        .sheet(isPresented: $showNativeStems) {
            if let player = container.playbackService as? AudioPlaybackService {
                StemsMixPanel(path: path, title: item?.displayName ?? URL(fileURLWithPath: path).lastPathComponent, player: player)
            }
        }
        .onDisappear { synchronization?.cancel() }
        .task(id: path) {
            preferences = await MovieSidecarTracks.prepare(path: path)
            await loadEmbeddedChoices()
            _ = try? await container.lyricsRepository.loadLyrics(forMediaPath: path)
            assignedLyrics = container.lyricsFileAssociationRepository.getAssociatedLyricsFile(forMediaPath: path)
            if assignedLyrics == nil, let repository = container.lyricsRepository as? FileLyricsRepository {
                assignedLyrics = try? await repository.assignedLyricsFilePath(forMediaPath: path)
            }
        }
    }
    private func loadEmbeddedChoices() async {
        guard nowPlaying.item?.id == path, let service = container.playbackService as? AudioPlaybackService else { return }
        if service.directVideo.identity == path {
            embeddedAudioNames = service.directVideo.decoder?.audioTracks.map(\.trackName) ?? []
            embeddedCaptionNames = service.directVideo.decoder?.textTracks.map(\.trackName) ?? []
        } else if let asset = service.videoPlayer.currentItem?.asset {
            embeddedAudioNames = (try? await asset.loadMediaSelectionGroup(for: .audible))?.options.map(\.displayName) ?? []
            embeddedCaptionNames = (try? await asset.loadMediaSelectionGroup(for: .legible))?.options.map(\.displayName) ?? []
        }
    }
    private func chooseAudio(_ choice: String) async {
        if choice.hasPrefix("imported:"), let track = preferences.tracks.first(where: { "imported:" + $0.id.uuidString == choice }) { await select(track); return }
        preferences.audioID = nil
        preferences.embeddedAudioName = choice.hasPrefix("embedded:") ? String(choice.dropFirst(9)) : nil
        persist(); applyToPlayer()
    }
    private func chooseCaptions(_ choice: String) async {
        if choice.hasPrefix("imported:"), let track = preferences.tracks.first(where: { "imported:" + $0.id.uuidString == choice }) { await select(track); return }
        do {
            try await container.lyricsFileAssociationRepository.removeAssociatedLyricsFile(forMediaPath: path)
            assignedLyrics = nil; preferences.captionID = nil
            preferences.embeddedCaptionName = choice.hasPrefix("embedded:") ? String(choice.dropFirst(9)) : nil
            preferences.captionsDisabled = choice == "off"
            persist(); applyToPlayer(); nowPlaying.refreshLyrics()
        } catch { self.error = error.localizedDescription }
    }
    private func synchronize(_ captions: String) {
        busy = true; error = nil; syncMessage = nil
        synchronization = Task { defer { busy = false; synchronization = nil }
            do {
                preferences.subtitleOffset = try await SubtitleAlignment.analyze(path: path, captions: URL(fileURLWithPath: captions), language: preferences.subtitleLanguage ?? "en")
                persist(); applyToPlayer(); nowPlaying.refreshLyrics()
                syncMessage = String(localized: "Subtitles synchronized to dialogue.")
            } catch { self.error = error.localizedDescription }
        }
    }
    private func persist() { do { try preferences.save(path) } catch { self.error = error.localizedDescription } }
    private func applyToPlayer() {
        guard nowPlaying.item?.id == path, let service = container.playbackService as? AudioPlaybackService else { return }
        Task { do { try await service.applyVideoPreferences(path: path, preferences: preferences) } catch { self.error = error.localizedDescription } }
    }
    private func select(_ track: ImportedPlaybackTrack) async {
        if track.kind == .audio { preferences.audioID = track.id; preferences.embeddedAudioName = nil }
        else {
            preferences.captionID = track.id
            preferences.embeddedCaptionName = nil; preferences.captionsDisabled = false
            preferences.subtitleOffset = nil
            do {
                try await container.lyricsFileAssociationRepository.setAssociatedLyricsFile(track.url.path, forMediaPath: path)
                assignedLyrics = track.url.path
                if nowPlaying.item?.id == path { nowPlaying.refreshLyrics() }
            } catch { self.error = error.localizedDescription; return }
        }
        persist(); applyToPlayer()
    }
    private func remove(_ track: ImportedPlaybackTrack) {
        Task {
            if assignedLyrics == track.url.path {
                do { try await container.lyricsFileAssociationRepository.removeAssociatedLyricsFile(forMediaPath: path); assignedLyrics = nil; nowPlaying.refreshLyrics() }
                catch { self.error = error.localizedDescription; return }
            }
            preferences.tracks.removeAll { $0.id == track.id }
            if preferences.audioID == track.id { preferences.audioID = nil }
            if preferences.captionID == track.id { preferences.captionID = nil }
            persist(); applyToPlayer()
        }
    }
    private func importTracks(_ kind: ImportedPlaybackTrack.Kind) {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                let urls = try await container.documentPickingService.pickFile(contentTypes: kind == .audio ? [.audio] : [.data], allowsMultipleSelection: true)
                for url in urls {
                    let track = try await PlaybackTrackImport.copy(url, kind: kind)
                    preferences.tracks.append(track)
                }
                persist()
                if let last = preferences.tracks.last { await select(last) }
            } catch SystemUIError.cancelled { }
            catch { self.error = error.localizedDescription }
        }
    }
}
private struct LabeledContentCompat: View {
    let title: LocalizedStringKey
    let value: String
    var body: some View { VStack(alignment: .leading) { Text(title).font(.caption).foregroundStyle(.secondary); Text(value) } }
}
enum PlaybackTrackImport {
    static func copy(_ url: URL, kind: ImportedPlaybackTrack.Kind) async throws -> ImportedPlaybackTrack {
        try await Task.detached(priority: .utility) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if kind == .captions && !["srt", "vtt", "lrc"].contains(url.pathExtension.lowercased()) {
                throw CategorizationError.invalid(String(localized: "Choose an SRT, VTT, or LRC caption file."))
            }
            if kind == .captions {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 8 * 1_024 * 1_024 else { throw CategorizationError.invalid("Caption file is too large (maximum 8 MB).") }
                guard !CaptionCue.parse(try CaptionCue.read(url)).isEmpty else { throw CategorizationError.invalid(String(localized: "No timed captions were found in this file.")) }
            } else {
                guard try await AVURLAsset(url: url).load(.isPlayable) else { throw CategorizationError.invalid(String(localized: "This file has no playable audio track.")) }
            }
            let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("Medio/Playback Tracks", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
            try FileManager.default.copyItem(at: url, to: target)
            return ImportedPlaybackTrack(name: url.lastPathComponent, storedPath: target.lastPathComponent, kind: kind)
        }.value
    }
}

struct CaptionCue: Sendable, Equatable {
    var start: Double
    var end: Double
    var text: String
    static func read(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(data: data, encoding: .isoLatin1) else { throw CategorizationError.invalid("Unable to decode captions") }
        return text
    }
    static func parse(_ raw: String) -> [Self] {
        func time(_ input: String) -> Double? {
            let fields = input.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
            guard fields.count == 2 || fields.count == 3 else { return nil }
            return fields.reduce(0) { $0 * 60 + $1 }
        }
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var result: [Self] = []
        for index in lines.indices {
            let parts = lines[index].components(separatedBy: "-->")
            if parts.count == 2, let start = time(parts[0]), let end = time(String(parts[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "")), end > start {
                var text: [String] = []; var cursor = index + 1
                while cursor < lines.count && !lines[cursor].trimmingCharacters(in: .whitespaces).isEmpty { text.append(lines[cursor]); cursor += 1 }
                let plain = text.joined(separator: "\n").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                if !plain.isEmpty { result.append(Self(start: start, end: end, text: plain)) }
            } else if lines[index].hasPrefix("["), let closing = lines[index].firstIndex(of: "]"), let start = time(String(lines[index][lines[index].index(after: lines[index].startIndex)..<closing])) {
                let text = String(lines[index][lines[index].index(after: closing)...])
                if !text.isEmpty { result.append(Self(start: start, end: start + 8, text: text)) }
            }
        }
        return result.sorted { $0.start < $1.start }
    }
}

/// Draws selected external captions into decoded frames, including PiP, without modifying the file.
final class CaptionFrameRenderer: @unchecked Sendable {
    private let cues: [CaptionCue]
    private let cache = NSCache<NSString, CIImage>()
    init(cues: [CaptionCue]) { self.cues = cues; cache.countLimit = 12 }
    func render(_ request: AVAsynchronousCIImageFilteringRequest) {
        let time = request.compositionTime.seconds
        var low = 0, high = cues.count
        while low < high { let mid = (low + high) / 2; if cues[mid].start <= time { low = mid + 1 } else { high = mid } }
        guard low > 0, time < cues[low - 1].end else { request.finish(with: request.sourceImage, context: nil); return }
        let cue = cues[low - 1], size = request.sourceImage.extent.size
        let key = "\(low)-\(size.width)-\(size.height)" as NSString
        let overlay: CIImage
        if let cached = cache.object(forKey: key) { overlay = cached }
        else {
            let style = NSMutableParagraphStyle(); style.alignment = .center
            let font = UIFont.systemFont(ofSize: max(16, min(64, size.height * 0.045)), weight: .semibold)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white, .paragraphStyle: style, .strokeColor: UIColor.black, .strokeWidth: -3]
            let text = NSAttributedString(string: cue.text, attributes: attributes)
            let width = min(1800, size.width * 0.86)
            let height = min(size.height * 0.4, text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
            let strip = CGSize(width: width + 16, height: ceil(height) + 10)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let image = UIGraphicsImageRenderer(size: strip, format: format).image { _ in
                UIColor.black.withAlphaComponent(0.65).setFill(); UIBezierPath(roundedRect: CGRect(origin: .zero, size: strip), cornerRadius: 6).fill()
                text.draw(in: CGRect(x: 8, y: 5, width: width, height: height))
            }
            guard let cg = image.cgImage else { request.finish(with: request.sourceImage, context: nil); return }
            overlay = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: request.sourceImage.extent.minX + (size.width - strip.width) / 2, y: request.sourceImage.extent.minY + size.height * 0.08)); cache.setObject(overlay, forKey: key)
        }
        request.finish(with: overlay.composited(over: request.sourceImage), context: nil)
    }
}

@MainActor
enum VideoPlaybackItem {
    static func item(path: String, preferences: VideoFilePreferences, sourceURL: URL? = nil) async throws -> AVPlayerItem {
        let playable = sourceURL ?? URL(fileURLWithPath: path)
        let original = AVURLAsset(url: playable)
        var asset: AVAsset = original
        if let track = preferences.tracks.first(where: { $0.id == preferences.audioID && $0.kind == .audio }) {
            let external = AVURLAsset(url: track.url)
            guard let audio = try await external.loadTracks(withMediaType: .audio).first else { throw CategorizationError.invalid(String(localized: "This file has no playable audio track.")) }
            let composition = AVMutableComposition()
            let duration = try await original.load(.duration)
            for source in try await original.load(.tracks) where [.video, .text, .subtitle, .closedCaption].contains(source.mediaType) {
                if let destination = composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    let range = CMTimeRangeGetIntersection(CMTimeRange(start: .zero, duration: duration), otherRange: try await source.load(.timeRange))
                    try destination.insertTimeRange(range, of: source, at: range.start)
                    destination.preferredTransform = try await source.load(.preferredTransform)
                }
            }
            guard let destination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CategorizationError.invalid("Unable to add audio") }
            let audioRange = try await audio.load(.timeRange)
            try destination.insertTimeRange(CMTimeRange(start: audioRange.start, duration: CMTimeMinimum(duration, audioRange.duration)), of: audio, at: .zero)
            asset = composition
        }
        let item = AVPlayerItem(asset: asset)
        let captionURL = preferences.tracks.first(where: { $0.id == preferences.captionID && $0.kind == .captions })?.url
            ?? AppContainer.shared.lyricsFileAssociationRepository.getAssociatedLyricsFile(forMediaPath: path).map { URL(fileURLWithPath: $0) }
        if let captionURL, preferences.captionsDisabled != true {
            let delay = preferences.subtitleOffset ?? 0
            let cues = try await Task.detached(priority: .utility) {
                CaptionCue.parse(try CaptionCue.read(captionURL)).map { CaptionCue(start: $0.start + delay, end: $0.end + delay, text: $0.text) }
            }.value
            guard !cues.isEmpty else { throw CategorizationError.invalid(String(localized: "No timed captions were found in this file.")) }
            let renderer = CaptionFrameRenderer(cues: cues)
            item.videoComposition = AVMutableVideoComposition(asset: asset, applyingCIFiltersWithHandler: { renderer.render($0) })
        }
        for (characteristic, name) in [(AVMediaCharacteristic.audible, preferences.embeddedAudioName), (.legible, preferences.embeddedCaptionName)] {
            if let group = try? await asset.loadMediaSelectionGroup(for: characteristic) {
                if characteristic == .legible, preferences.captionsDisabled == true || preferences.captionID != nil { item.select(nil, in: group) }
                else if let name, let option = group.options.first(where: { $0.displayName == name }) { item.select(option, in: group) }
            }
        }
        return item
    }
}

struct NativeVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let path: String
    var showsControls = true
    var movie: Bool
    var onClose: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(onClose: onClose) }
    @MainActor final class Coordinator: NSObject, @preconcurrency AVPlayerViewControllerDelegate, UIGestureRecognizerDelegate {
        var onClose: (() -> Void)?
        init(onClose: (() -> Void)?) { self.onClose = onClose }
        @objc func swipeDown(_ gesture: UISwipeGestureRecognizer) { onClose?() }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
        func playerViewController(_ playerViewController: AVPlayerViewController, restoreUserInterfaceForFullScreenExitWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            onClose?()
            completionHandler(true)
        }
    }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = context.coordinator
        if onClose != nil {
            let swipe = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swipeDown(_:)))
            swipe.direction = .down; swipe.delegate = context.coordinator; swipe.cancelsTouchesInView = false
            controller.view.addGestureRecognizer(swipe)
        }
        configure(controller)
        if #available(iOS 16, *) { controller.speeds = [0.5, 0.75, 1, 1.25, 1.5, 2].map { AVPlaybackSpeed(rate: Float($0), localizedName: "\($0)×") } }
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onClose = onClose
        if controller.player !== player { controller.player = player }
        configure(controller)
    }
    private func configure(_ controller: AVPlayerViewController) {
        controller.showsPlaybackControls = showsControls
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = UserDefaults.standard.bool(forKey: movie ? "medio.pip.movies" : "medio.pip.musicVideos")
        controller.view.backgroundColor = .black
    }
}
struct NativeMovieScreen: View {
    let player: AVPlayer
    let path: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var playbackStore = AppContainer.shared.playbackStore
    private var movie: Bool { VideoFilePreferences.load(path).isMovie(durationMs: playbackStore.playback.durationMs) }
    var body: some View {
        NativeVideoPlayer(player: player, path: path, movie: movie, onClose: { dismiss() })
            .ignoresSafeArea()
            .background(.black)
            .onChange(of: playbackStore.nowPlaying?.id) { if $0 != path { dismiss() } }
    }
}

/// Allows users to reclaim copies made by older releases. Playback never uses them.
struct VideoCacheSettings: View {
    @State private var status: String?
    var body: some View {
        Section("Video Playback Cache") {
            Text("Videos play directly from the original file or server stream. Clear cached copies left by older versions to reclaim storage.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Clear Video Playback Cache") {
                do {
                    for name in ["Medio Video Compatibility", "Medio Remote Video"] {
                        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(name, isDirectory: true)
                        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
                    }
                    status = String(localized: "Video playback cache cleared.")
                } catch { status = error.localizedDescription }
            }
            if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Original-file decoding. This engine never downloads or converts a video to
/// a second file; libVLC reads local media or the authenticated streaming URL.
@MainActor
final class DirectVideoPlayback: NSObject, ObservableObject, VLCMediaPlayerDelegate, @preconcurrency VLCPictureInPictureMediaControlling {
    @Published private(set) var identity: String?
    @Published private(set) var positionMs = 0
    @Published private(set) var durationMs: Int?
    @Published private(set) var playing = false
    @Published private(set) var error: String?
    private(set) var sourceURL: URL?
    private(set) var decoder: VLCMediaPlayer?
    #if targetEnvironment(simulator)
    var simulatorVolume: Int32 = 100 {
        didSet { decoder?.audio?.volume = simulatorVolume }
    }
    #endif
    var changed: (() -> Void)?
    var ended: (() -> Void)?
    private var started = false
    private var addedTracks = Set<URL>()
    private var importedTrackIDs: [UUID: String] = [:]
    private var pendingTrackIDs: [ImportedPlaybackTrack.Kind: (UUID, Set<String>)] = [:]
    private var appliedAudioID: UUID?
    private var appliedCaptionID: UUID?
    private var selectionPreferences: VideoFilePreferences?
    private var lastTick = Date.distantPast
    // libVLC binds its video output to one drawable. Reparent that drawable on
    // fullscreen transitions instead of changing drawable mid-stream.
    private lazy var outputSurface: DirectVideoOutputView = {
        let view = DirectVideoOutputView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        view.playback = self
        view.backgroundColor = .black
        return view
    }()
    @Published private(set) var pictureInPictureAvailable = false
    @Published private(set) var pictureInPictureActive = false
    private var pipController: (any VLCPictureInPictureWindowControlling)?
    func pictureInPictureReady(_ controller: any VLCPictureInPictureWindowControlling) {
        pipController = controller; pictureInPictureAvailable = true
        controller.stateChangeEventHandler = { [weak self] active in
            Task { @MainActor in self?.pictureInPictureActive = active }
        }
    }
    func togglePictureInPicture() {
        if pictureInPictureActive { pipController?.stopPictureInPicture() }
        else { pipController?.startPictureInPicture() }
    }
    func seek(by offset: Int64, completion: @escaping () -> Void) { seek(positionMs + Int(clamping: offset)); completion() }
    func mediaLength() -> Int64 { Int64(durationMs ?? 0) }
    func mediaTime() -> Int64 { Int64(positionMs) }
    func isMediaSeekable() -> Bool { decoder?.isSeekable == true }
    func isMediaPlaying() -> Bool { playing }

    private struct Surface { weak var view: UIView?; let priority: Int }
    private var surfaces: [Surface] = []

    func install(url: URL, identity: String) {
        guard self.identity != identity else { return }
        stop()
        self.identity = identity; sourceURL = url; error = nil
        let player = VLCMediaPlayer(options: ["--no-video-title-show", "--no-metadata-network-access", "--quiet"])
        let media = VLCMedia(url: url)
        media?.addOption(":network-caching=600")
        player.media = media
        player.minimalTimePeriod = 250_000
        player.timeChangeUpdateInterval = 0.25
        player.delegate = self
        decoder = player
        player.drawable = outputSurface
        renderSurface()
    }
    func apply(_ preferences: VideoFilePreferences) {
        guard let decoder else { return }
        selectionPreferences = preferences
        captureAddedTracks()
        for track in preferences.tracks where track.id == preferences.audioID || track.id == preferences.captionID {
            let choices = track.kind == .audio ? decoder.audioTracks : decoder.textTracks
            if let id = importedTrackIDs[track.id], let choice = choices.first(where: { $0.trackId == id }) {
                choice.isSelectedExclusively = true
            } else if addedTracks.insert(track.url).inserted {
                pendingTrackIDs[track.kind] = (track.id, Set(choices.map(\.trackId)))
                _ = decoder.addPlaybackSlave(track.url, type: track.kind == .audio ? .audio : .subtitle, enforce: true)
            }
        }
        if preferences.audioID == nil {
            if let name = preferences.embeddedAudioName, let track = decoder.audioTracks.first(where: { $0.trackName == name }) { track.isSelectedExclusively = true }
            else if appliedAudioID != nil, let track = decoder.audioTracks.first(where: { !importedTrackIDs.values.contains($0.trackId) }) { track.isSelectedExclusively = true }
        }
        if preferences.captionsDisabled == true { decoder.deselectAllTextTracks() }
        else if preferences.captionID == nil, let name = preferences.embeddedCaptionName, let track = decoder.textTracks.first(where: { $0.trackName == name }) { track.isSelectedExclusively = true }
        else if preferences.captionID == nil, preferences.embeddedCaptionName == nil, appliedCaptionID != nil {
            if let track = decoder.textTracks.first(where: { !importedTrackIDs.values.contains($0.trackId) }) { track.isSelectedExclusively = true }
            else { decoder.deselectAllTextTracks() }
        }
        appliedAudioID = preferences.audioID; appliedCaptionID = preferences.captionID
        decoder.currentVideoSubTitleDelay = Int((preferences.subtitleOffset ?? 0) * 1_000_000)
    }
    private func captureAddedTracks() {
        guard let decoder else { return }
        for kind in [ImportedPlaybackTrack.Kind.audio, .captions] {
            guard let pending = pendingTrackIDs[kind] else { continue }
            let choices = kind == .audio ? decoder.audioTracks : decoder.textTracks
            if let track = choices.last(where: { !pending.1.contains($0.trackId) }) {
                importedTrackIDs[pending.0] = track.trackId; pendingTrackIDs.removeValue(forKey: kind)
                // libVLC announces a slave before it can select that stream.
                // Select once the resulting ES exists instead of relying on
                // addPlaybackSlave(enforce:) to win that asynchronous race.
                let wanted = kind == .audio ? selectionPreferences?.audioID : selectionPreferences?.captionID
                if wanted == pending.0, kind != .captions || selectionPreferences?.captionsDisabled != true {
                    track.isSelectedExclusively = true
                }
            }
        }
    }
    func play() { guard identity != nil else { return }; decoder?.play() }
    func pause() { decoder?.pause(); playing = false; changed?() }
    func seek(_ milliseconds: Int) {
        decoder?.time = VLCTime(int: Int32(clamping: max(0, milliseconds)))
        positionMs = max(0, milliseconds); changed?()
    }
    func stop() {
        identity = nil; sourceURL = nil; started = false; addedTracks.removeAll()
        importedTrackIDs.removeAll(); pendingTrackIDs.removeAll(); appliedAudioID = nil; appliedCaptionID = nil
        selectionPreferences = nil
        decoder?.delegate = nil; decoder?.stop(); decoder?.drawable = nil; decoder = nil
        pipController?.stopPictureInPicture(); pipController = nil; pictureInPictureAvailable = false; pictureInPictureActive = false
        playing = false; positionMs = 0; durationMs = nil; error = nil
    }
    func attach(_ view: UIView, priority: Int) {
        surfaces.removeAll { $0.view == nil || $0.view === view }
        surfaces.append(Surface(view: view, priority: priority)); renderSurface()
    }
    func detach(_ view: UIView) { surfaces.removeAll { $0.view == nil || $0.view === view }; renderSurface() }
    private func renderSurface() {
        guard let host = surfaces.filter({ $0.view?.window != nil }).max(by: { $0.priority < $1.priority })?.view else { return }
        guard outputSurface.superview !== host else { return }
        outputSurface.removeFromSuperview()
        outputSurface.frame = host.bounds
        outputSurface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(outputSurface)
        outputSurface.setNeedsLayout()
        outputSurface.layoutIfNeeded()
    }
    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.tick() }
    }
    nonisolated func mediaPlayerLengthChanged(_ length: Int64) {
        Task { @MainActor [weak self] in self?.tick(force: true) }
    }
    nonisolated func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        Task { @MainActor [weak self] in
            guard let self, self.identity != nil, let decoder = self.decoder, decoder.state == newState else { return }
            self.playing = decoder.isPlaying
            if newState == .playing {
                self.started = true
                #if targetEnvironment(simulator)
                decoder.audio?.volume = self.simulatorVolume
                #endif
                if let identity = self.identity { self.apply(self.selectionPreferences ?? VideoFilePreferences.load(identity)) }
            }
            if newState == .error { self.error = String(localized: "Unable to play this video. Check the server connection and media format.") }
            self.tick(force: true)
            if newState == .stopped, self.started { self.started = false; self.ended?() }
        }
    }
    private func tick(force: Bool = false) {
        guard identity != nil, let decoder else { return }
        guard force || Date().timeIntervalSince(lastTick) >= 0.2 else { return }
        lastTick = Date()
        captureAddedTracks()
        positionMs = max(0, Int(decoder.time.intValue))
        let length = Int(decoder.media?.length.intValue ?? 0)
        durationMs = length > 0 ? length : nil
        playing = decoder.isPlaying
        pipController?.invalidatePlaybackState()
        changed?()
    }
}

private final class DirectVideoOutputView: UIView, @preconcurrency VLCPictureInPictureDrawable {
    weak var playback: DirectVideoPlayback?
    override func addSubview(_ view: UIView) {
        super.addSubview(view)
        view.frame = bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        for view in subviews where view.frame != bounds { view.frame = bounds }
    }
    func mediaController() -> any VLCPictureInPictureMediaControlling { playback! }
    func pictureInPictureReady() -> (((any VLCPictureInPictureWindowControlling)?) -> Void)? {
        { [weak self] controller in
            guard let controller else { return }
            Task { @MainActor in self?.playback?.pictureInPictureReady(controller) }
        }
    }
}

private final class DirectVideoHostingView: UIView {
    weak var playback: DirectVideoPlayback?
    var priority = 0
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { playback?.detach(self) } else { playback?.attach(self, priority: priority) }
    }
}
struct DirectVideoSurface: UIViewRepresentable {
    let playback: DirectVideoPlayback
    var fullscreen = false
    func makeUIView(context: Context) -> UIView {
        let view = DirectVideoHostingView()
        view.backgroundColor = .black; view.playback = playback; view.priority = fullscreen ? 1 : 0
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        if view.window != nil { playback.attach(view, priority: fullscreen ? 1 : 0) }
    }
    static func dismantleUIView(_ view: UIView, coordinator: ()) { (view as? DirectVideoHostingView)?.playback?.detach(view) }
}
private struct MovieAirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white; view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = true
        return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
private final class MovieMenuControl: UIButton {
    var presentationChanged: ((Bool) -> Void)?
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        presentationChanged?(true)
    }
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        presentationChanged?(false)
    }
}
private struct MovieMenuButton: UIViewRepresentable {
    var title: String? = nil
    var symbol: String? = nil
    let label: String
    var identifier = ""
    var value: String? = nil
    let presentationChanged: (Bool) -> Void
    let makeMenu: () -> UIMenu
    final class Coordinator {
        var makeMenu: () -> UIMenu
        init(_ makeMenu: @escaping () -> UIMenu) { self.makeMenu = makeMenu }
    }
    func makeCoordinator() -> Coordinator { Coordinator(makeMenu) }
    func makeUIView(context: Context) -> UIButton {
        let button = MovieMenuControl(type: .system)
        button.tintColor = .white
        button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 17, weight: .medium)
        button.showsMenuAsPrimaryAction = true
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { completion in completion(coordinator.makeMenu().children) }])
        return button
    }
    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.makeMenu = makeMenu
        (button as? MovieMenuControl)?.presentationChanged = presentationChanged
        button.setTitle(title, for: .normal)
        button.setImage(symbol.flatMap { UIImage(systemName: $0) }, for: .normal)
        button.accessibilityLabel = label; button.accessibilityIdentifier = identifier; button.accessibilityValue = value
    }
}

/// A seekable timeline without a drag handle, matching the system movie player.
private struct MovieTimeline: View {
    let position: Double
    let duration: Double
    let changed: (Double) -> Void
    let finished: () -> Void
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white).frame(width: geometry.size.width * min(1, max(0, position / max(1, duration))))
            }.frame(height: 5).frame(maxHeight: .infinity).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    changed(min(1, max(0, value.location.x / max(1, geometry.size.width))) * duration)
                }.onEnded { _ in finished() })
        }.frame(height: 44)
            .accessibilityElement().accessibilityLabel("Playback Position")
            .accessibilityValue("\(Int(position / max(1, duration) * 100))%")
            .accessibilityAdjustableAction { direction in
                changed(min(duration, max(0, position + (direction == .increment ? 10_000 : -10_000))))
                finished()
            }
    }
}

struct DirectMovieScreen: View {
    @ObservedObject var playback: DirectVideoPlayback
    let service: AudioPlaybackService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var compact: Bool { verticalSizeClass == .compact }
    @State private var controlsVisible = true
    @State private var menuPresented = false
    @State private var interaction = UUID()
    @State private var seekPosition: Double?
    private var speed: Float { playback.decoder?.rate ?? 1 }
    private var movie: Bool { VideoFilePreferences.load(playback.identity ?? "").isMovie(durationMs: playback.durationMs) }
    private func touched() { controlsVisible = true; interaction = UUID() }
    private func jump(forward: Bool) {
        touched()
        let seconds = PlaybackJumpPreferences.seconds(movie: movie, forward: forward)
        let value = PlaybackJumpPreferences.target(position: Double(playback.positionMs) / 1000, duration: Double(playback.durationMs ?? 0) / 1000, seconds: seconds, forward: forward)
        Task { await service.seek(toMs: Int(value * 1000)) }
    }
    private func saveSelection(audio: String? = nil, captions: String? = nil, captionsOff: Bool = false) {
        guard let identity = playback.identity else { return }
        var preferences = VideoFilePreferences.load(identity)
        if let audio { preferences.audioID = nil; preferences.embeddedAudioName = audio }
        if captionsOff { preferences.captionID = nil; preferences.embeddedCaptionName = nil; preferences.captionsDisabled = true }
        else if let captions { preferences.captionID = nil; preferences.embeddedCaptionName = captions; preferences.captionsDisabled = false }
        try? preferences.save(identity)
    }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            DirectVideoSurface(playback: playback, fullscreen: true).ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityIdentifier("direct_fullscreen_video")
            // libVLC installs renderer subviews. Keep gesture handling above that
            // hierarchy so taps always recover hidden controls.
            Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                .onTapGesture { controlsVisible.toggle(); interaction = UUID() }
                .gesture(DragGesture(minimumDistance: 35).onEnded { value in
                    if value.translation.height > 90, value.translation.height > abs(value.translation.width) * 1.5 { dismiss() }
                })
                .accessibilityIdentifier("movie_video_gesture_surface")
            if controlsVisible {
                VStack(spacing: compact ? 8 : 20) {
                    HStack(spacing: 12) {
                        Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                            .modifier(PlayerControlGlass(circular: true)).accessibilityLabel("Close Fullscreen Video")
                        HStack(spacing: 2) {
                            if playback.pictureInPictureAvailable {
                                Button { touched(); playback.togglePictureInPicture() } label: {
                                    Image(systemName: "pip.enter").frame(width: 44, height: 44)
                                }.accessibilityLabel("Picture in Picture")
                            }
                            MovieAirPlayPicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
                        }.padding(.horizontal, 4).modifier(PlayerControlGlass())
                        Spacer(minLength: 8)
                        HStack(spacing: 2) {
                            MovieMenuButton(symbol: "waveform", label: String(localized: "Audio Tracks"), identifier: "movie_audio_tracks", presentationChanged: { menuPresented = $0; touched() }) {
                                guard let decoder = playback.decoder else { return UIMenu(children: []) }
                                return UIMenu(children: decoder.audioTracks.map { track in
                                    UIAction(title: track.trackName, state: track.isSelected ? .on : .off) { _ in
                                        track.isSelectedExclusively = true; saveSelection(audio: track.trackName); touched()
                                    }
                                })
                            }.frame(width: 44, height: 44)
                            MovieMenuButton(symbol: "captions.bubble", label: String(localized: "Subtitles"), identifier: "movie_subtitle_tracks", presentationChanged: { menuPresented = $0; touched() }) {
                                guard let decoder = playback.decoder else { return UIMenu(children: []) }
                                let off = UIAction(title: String(localized: "Off"), state: decoder.textTracks.contains(where: { $0.isSelected }) ? .off : .on) { _ in
                                    decoder.deselectAllTextTracks(); saveSelection(captionsOff: true); touched()
                                }
                                return UIMenu(children: [off] + decoder.textTracks.map { track in
                                    UIAction(title: track.trackName, state: track.isSelected ? .on : .off) { _ in
                                        track.isSelectedExclusively = true; saveSelection(captions: track.trackName); touched()
                                    }
                                })
                            }.frame(width: 44, height: 44)
                        }.padding(.horizontal, 4).modifier(PlayerControlGlass())
                    }
                    Spacer()
                    if let error = playback.error { Text(error).padding().modifier(PlayerControlGlass()) }
                    HStack(spacing: 24) {
                        Button { jump(forward: false) } label: { Image(systemName: "gobackward.\(PlaybackJumpPreferences.seconds(movie: movie, forward: false))").font(.system(size: 32, weight: .medium)).frame(width: 64, height: 64) }
                            .modifier(PlayerControlGlass(circular: true)).accessibilityLabel("Skip Backward")
                        Button {
                            touched()
                            Task { if playback.playing { await service.pause() } else { await service.play() } }
                        } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill").font(.system(size: 48, weight: .semibold)).frame(width: 96, height: 96) }
                            .modifier(PlayerControlGlass(circular: true)).accessibilityLabel(playback.playing ? "Pause" : "Play")
                        Button { jump(forward: true) } label: { Image(systemName: "goforward.\(PlaybackJumpPreferences.seconds(movie: movie, forward: true))").font(.system(size: 32, weight: .medium)).frame(width: 64, height: 64) }
                            .modifier(PlayerControlGlass(circular: true)).accessibilityLabel("Skip Forward")
                    }.padding(8)
                    Spacer()
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Text(timestamp(Int(seekPosition ?? Double(playback.positionMs))))
                                .frame(minWidth: compact ? 48 : 40)
                            MovieTimeline(position: seekPosition ?? Double(playback.positionMs), duration: Double(max(1, playback.durationMs ?? 1)), changed: { seekPosition = $0; touched() }, finished: {
                                guard let position = seekPosition else { return }
                                Task { await service.seek(toMs: Int(position)); seekPosition = nil; touched() }
                            }).disabled(playback.durationMs == nil)
                            Text("−" + timestamp(max(0, (playback.durationMs ?? 0) - Int(seekPosition ?? Double(playback.positionMs)))))
                                .frame(minWidth: compact ? 54 : 46)
                        }.font(.caption.monospacedDigit())
                        HStack {
                            Spacer()
                            MovieMenuButton(symbol: "speedometer", label: String(localized: "Playback Speed"), identifier: "movie_speed", value: String(speed), presentationChanged: { menuPresented = $0; touched() }) {
                                UIMenu(children: [Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2].map { value in
                                    UIAction(title: "\(value.formatted())×", state: value == speed ? .on : .off) { _ in playback.decoder?.rate = value; touched() }
                                })
                            }.frame(width: 44, height: 44).modifier(PlayerControlGlass(circular: true))
                        }
                    }
                }.padding(compact ? 12 : 16).transition(.opacity)
            }
        }.foregroundStyle(.white).buttonStyle(.plain).preferredColorScheme(.dark)
            .animation(.easeInOut(duration: 0.2), value: controlsVisible)
            .task(id: interaction) {
                if AppRuntime.isUITesting && ProcessInfo.processInfo.arguments.contains("-medioUITestKeepVideoControls") { return }
                guard controlsVisible, !menuPresented, playback.playing, seekPosition == nil else { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if !Task.isCancelled { controlsVisible = false }
            }
            .onChange(of: playback.identity) { if $0 == nil { dismiss() } }
    }
    private func timestamp(_ value: Int) -> String {
        let seconds = max(0, value / 1000)
        if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
