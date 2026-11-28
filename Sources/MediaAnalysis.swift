import Foundation
import SwiftUI
import Combine
import UIKit

struct MediaAnalysisOptions: Codable, Equatable, Sendable {
    var onDevice = true
    var internet = false
}

/// The checkpoint contains only a page cursor, never the server's catalog.
private struct MediaAnalysisCheckpoint: Codable {
    var options: MediaAnalysisOptions
    var deviceIndex = 0
    var serverIndex = 0
    var page = 0
    var offset = 0
    var completed = 0
    var failures = 0
    var serverIDs: [UUID]
}

@MainActor
final class MediaAnalysisCoordinator: ObservableObject {
    static let shared = MediaAnalysisCoordinator()
    @Published private(set) var running = false
    @Published private(set) var completed = 0
    @Published private(set) var failures = 0
    @Published private(set) var current = ""
    @Published private(set) var status = ""
    @Published private(set) var localFraction: Double?
    @Published private(set) var canResume = false
    private var task: Task<Void, Never>?
    private let defaults: UserDefaults
    private let checkpointKey = "medio.media-analysis.checkpoint.v1"
    private var subscriptions = Set<AnyCancellable>()
    private var lastCheckpoint = Date.distantPast
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        canResume = defaults.data(forKey: checkpointKey).flatMap { try? JSONDecoder().decode(MediaAnalysisCheckpoint.self, from: $0) } != nil
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in
            Task { @MainActor in self?.pause() }
        }.store(in: &subscriptions)
    }
    func pause() { task?.cancel() }
    func start(options requested: MediaAnalysisOptions, library: LibraryStore, resume: Bool = false) {
        guard !running else { return }
        var options = requested
        options.internet = options.internet && OnlineAccessStore.shared.masterEnabled
        guard options.onDevice || options.internet else { return }
        let sources = ExternalSourceStore.shared
        let servers = options.internet ? sources.activeServers : []
        let local = sources.useDeviceLibrary ? library.allItems.filter { !$0.isDirectory && [.music, .video].contains($0.fileType) && RemoteMediaIdentity($0.id) == nil } : []
        var checkpoint = resume ? defaults.data(forKey: checkpointKey).flatMap { try? JSONDecoder().decode(MediaAnalysisCheckpoint.self, from: $0) } : nil
        if checkpoint?.options != options || checkpoint?.serverIDs != servers.map(\.id) { checkpoint = nil }
        var cursor = checkpoint ?? MediaAnalysisCheckpoint(options: options, serverIDs: servers.map(\.id))
        cursor.deviceIndex = min(cursor.deviceIndex, local.count)
        running = true; canResume = true; completed = cursor.completed; failures = cursor.failures
        task = Task(priority: .utility) { @MainActor in
            await MusicAnalysisCoordinator.shared.suspend()
            defer { MusicAnalysisCoordinator.shared.resume(); running = false; current = ""; task = nil; localFraction = nil }
            do {
                while cursor.deviceIndex < local.count {
                    try checkPolicy(options)
                    let item = local[cursor.deviceIndex]
                    current = item.displayName
                    status = String(localized: "Analyzing on-device media")
                    localFraction = local.isEmpty ? nil : Double(cursor.deviceIndex) / Double(local.count)
                    do { try await analyze(item, options: options) }
                    catch is CancellationError { throw CancellationError() }
                    catch { cursor.failures += 1 }
                    cursor.deviceIndex += 1; cursor.completed += 1
                    save(cursor)
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
                localFraction = nil
                while cursor.serverIndex < servers.count {
                    try checkPolicy(options)
                    let server = servers[cursor.serverIndex]
                    status = String(localized: "Analyzing server") + " · " + server.title + " · " + String(localized: "Page") + " \(cursor.page + 1)"
                    let connection = try sources.connection(server.id)
                    let page = try await OpenSubsonicClient.shared.page(connection: connection, kind: .songs, query: "", page: cursor.page)
                    for (index, record) in page.items.enumerated() where index >= cursor.offset {
                        try checkPolicy(options)
                        let item = record.collectionFileInfo(serverID: server.id)
                        current = item.displayName
                        do { try await analyze(item, options: options) }
                        catch is CancellationError { throw CancellationError() }
                        catch { cursor.failures += 1 }
                        cursor.offset = index + 1; cursor.completed += 1
                        save(cursor)
                        try await Task.sleep(nanoseconds: 30_000_000)
                    }
                    if page.hasNext { cursor.page += 1; cursor.offset = 0 }
                    else { cursor.serverIndex += 1; cursor.page = 0; cursor.offset = 0 }
                    save(cursor)
                }
                defaults.removeObject(forKey: checkpointKey); canResume = false
                status = String(localized: "Analysis Complete")
            } catch is CancellationError {
                save(cursor, force: true); status = String(localized: "Analysis Paused")
            } catch {
                save(cursor, force: true); status = error.localizedDescription
            }
        }
    }
    private func checkPolicy(_ options: MediaAnalysisOptions) throws {
        try Task.checkCancellation()
        if options.internet && !OnlineAccessStore.shared.masterEnabled { throw CancellationError() }
        if MediaBackgroundPolicy.isRestricted { throw CancellationError() }
    }
    private func save(_ cursor: MediaAnalysisCheckpoint, force: Bool = false) {
        if force || Date().timeIntervalSince(lastCheckpoint) >= 2 {
            if let data = try? JSONEncoder().encode(cursor) { defaults.set(data, forKey: checkpointKey) }
            lastCheckpoint = Date()
        }
        completed = cursor.completed; failures = cursor.failures; canResume = true
    }
    private func analyze(_ item: FileInfo, options: MediaAnalysisOptions) async throws {
        if item.fileType == .music {
            // A computer-only pass never opens a remote stream. Downloaded files
            // are scanned through their normal local paths in the device pass.
            let canAnalyzeLocally = options.onDevice && RemoteMediaIdentity(item.id) == nil
            _ = try await MusicAnalysisCoordinator.shared.prepare(item, local: canAnalyzeLocally, online: options.internet, explicit: true)
            return
        }
        guard item.fileType == .video else { return }
        var saved = MovieMetadataStore.shared.load(item.id)
        let fingerprint = AudioMusicAnalysis.fingerprint(item)
        if saved.fileFingerprint != nil && saved.fileFingerprint != fingerprint { saved = MovieMetadata() }
        if options.onDevice, RemoteMediaIdentity(item.id) == nil, !saved.analyzedOnDevice {
            saved = try await MovieMetadataLookup.local(url: URL(fileURLWithPath: item.id), previous: saved)
        }
        if options.internet, saved.onlineCheckedAt.map({ Date().timeIntervalSince($0) > 30 * 86_400 }) ?? true {
            let year = item.year.flatMap(Int.init) ?? MovieFileName.year(item.displayName)
            if var found = try await MovieMetadataLookup().lookup(title: item.displayName, year: year) {
                found.analyzedOnDevice = saved.analyzedOnDevice
                // Keep useful embedded details absent from the online record.
                if found.directors.isEmpty { found.directors = saved.directors }
                if found.cast.isEmpty { found.cast = saved.cast }
                if found.countries.isEmpty { found.countries = saved.countries }
                if found.genres.isEmpty { found.genres = saved.genres }
                if found.releaseDate == nil { found.releaseDate = saved.releaseDate }
                saved = found
                Self.applyMovieTitle(saved, path: item.id)
            }
            saved.onlineCheckedAt = Date()
        }
        saved.fileFingerprint = fingerprint
        try MovieMetadataStore.shared.save(saved, path: item.id)
    }
    static func applyMovieTitle(_ metadata: MovieMetadata, path: String) {
        let repository = UserDefaultsVisualMetadataOverridesRepository.shared
        var display = repository.loadOverride(forMediaPath: path) ?? VisualMetadataOverride()
        // A successful exact title/year match confirms which numbers are release
        // metadata. Original filenames and explicit user overrides are retained.
        if display.title == nil { display.title = metadata.title }
        if display.year == nil { display.year = metadata.releaseDate.map { String($0.prefix(4)) } }
        if display.genre == nil, !metadata.genres.isEmpty { display.genre = metadata.genres.joined(separator: ", ") }
        repository.saveOverride(display, forMediaPath: path)
    }
}

struct MediaAnalysisSettings: View {
    let container: AppContainer
    @ObservedObject private var analysis = MediaAnalysisCoordinator.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @AppStorage("medio.media-analysis.device") private var onDevice = true
    @AppStorage("medio.media-analysis.internet") private var internet = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Section {
            Toggle("On This Device", isOn: $onDevice).disabled(analysis.running).accessibilityIdentifier("settings_analysis_device")
            Toggle("On the Internet", isOn: $internet)
                .foregroundStyle(online.masterEnabled ? Color.primary : Color.secondary)
                .disabled(!online.masterEnabled || analysis.running).accessibilityIdentifier("settings_analysis_internet")
            if analysis.running {
                if let fraction = analysis.localFraction { ProgressView(value: fraction) }
                else { ProgressView() }
                Text(analysis.current).lineLimit(1)
                Button("Pause Analysis") { analysis.pause() }.accessibilityIdentifier("settings_analysis_pause")
            } else {
                Button("Analyze All Media") { start(resume: false) }
                    .disabled(!onDevice && !(internet && online.masterEnabled)).accessibilityIdentifier("settings_analyze_all")
                if analysis.canResume {
                    Button("Resume Analysis") { start(resume: true) }
                        .disabled(!onDevice && !(internet && online.masterEnabled)).accessibilityIdentifier("settings_analysis_resume")
                }
            }
            if !analysis.status.isEmpty {
                Text(analysis.status).font(.caption).foregroundStyle(.secondary)
                Text("\(analysis.completed) processed · \(analysis.failures) could not be analyzed").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Analyze All Media")
        } footer: {
            Text(online.masterEnabled
                 ? "Choose either or both. Online search uses MusicBrainz and Wikidata. Saved results are reused. Analysis pauses in the background or Low Power Mode."
                 : "Analyze files on this device, including downloads. Enable internet access in Privacy & Internet to search online too.")
        }
        .onChange(of: scenePhase) { if $0 != .active { analysis.pause() } }
        .onChange(of: online.masterEnabled) { if !$0 && internet { analysis.pause() } }
    }
    private func start(resume: Bool) {
        analysis.start(options: MediaAnalysisOptions(onDevice: onDevice, internet: internet), library: container.libraryStore, resume: resume)
    }
}
