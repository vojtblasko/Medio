import Foundation
import OSLog
import UIKit
import AVFoundation

enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "Medio"

    static let files = Logger(subsystem: subsystem, category: "files")
    static let library = Logger(subsystem: subsystem, category: "library")
    static let persistence = Logger(subsystem: subsystem, category: "persistence")
    static let playback = Logger(subsystem: subsystem, category: "playback")
}

enum AppPerformance {
    static let signposter = OSSignposter(
        subsystem: Bundle.main.bundleIdentifier ?? "Medio",
        category: "performance"
    )
}

enum AppRuntime {
    @MainActor private static var didPrepareUITestState = false
    static var isUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains("-medioUITestMode")
    }

    static var shouldResetUITestState: Bool {
        ProcessInfo.processInfo.arguments.contains("-medioUITestReset")
    }

    @MainActor
    static func prepareUITestStateIfNeeded() {
        guard isUITesting, !didPrepareUITestState else { return }
        didPrepareUITestState = true
        UIView.setAnimationsEnabled(false)
        let fileManager = FileManager.default
        if shouldResetUITestState {
            // The indexed analysis store is lazy and has not opened yet at launch.
            for suffix in ["", "-wal", "-shm"] {
                try? fileManager.removeItem(at: URL(fileURLWithPath: MediaAnalysisStorage.defaultURL.path + suffix))
            }
            if let bundleID = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: bundleID)
            }
            UserDefaults.standard.removeObject(forKey: SettingsPersistence.key)
            UserDefaults.standard.removeObject(forKey: SettingsPersistence.legacyKey)
            do { try SettingsPersistence.save(.defaults, to: .standard) }
            catch { AppLog.persistence.error("Could not reset UI-test settings: \(error.localizedDescription, privacy: .private)") }
            if let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
                do {
                    let contents = try fileManager.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)
                    for url in contents { try fileManager.removeItem(at: url) }
                } catch {
                    AppLog.files.error("Could not reset the UI-test Documents directory: \(error.localizedDescription, privacy: .private)")
                }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestLiquidBackground") {
            var snapshot = (try? SettingsPersistence.load(from: .standard)) ?? .defaults
            snapshot.nowPlayingBackgroundModeRaw = NowPlayingBackgroundMode.liquid.rawValue
            try? SettingsPersistence.save(snapshot, to: .standard)
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestWhitePlayerBackground") {
            var snapshot = (try? SettingsPersistence.load(from: .standard)) ?? .defaults
            snapshot.nowPlayingBackgroundModeRaw = NowPlayingBackgroundMode.custom.rawValue
            snapshot.nowPlayingCustomBackgroundColorRgba = 0xFFFFFFFF
            do {
                try SettingsPersistence.save(snapshot, to: .standard)
            } catch {
                AppLog.persistence.error("Could not prepare the white UI-test player background: \(error.localizedDescription, privacy: .private)")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestEmptyPrioritySlots") {
            var snapshot = (try? SettingsPersistence.load(from: .standard)) ?? .defaults
            snapshot.priorityFoldersCount = 4
            snapshot.priorityFolderPaths = [nil, nil, nil]
            snapshot.primaryPriorityFolderPath = nil
            snapshot.favoritesPriorityFolderEnabled = false
            snapshot.favoritesHomeFolderEnabled = false
            snapshot.prioritySlotArtworkPaths = ["primary": "/missing/priority-preview.png"]
            snapshot.prioritySlotImageOnlyKeys = ["primary"]
            do {
                try SettingsPersistence.save(snapshot, to: .standard)
            } catch {
                AppLog.persistence.error("Could not prepare the empty UI-test priority slots: \(error.localizedDescription, privacy: .private)")
            }
        }
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestVisualAudit") { VisualAuditFixture.prepare(documents: documents) }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestStems") {
            let environment = ProcessInfo.processInfo.environment
            let encoded = (0..<8).compactMap { environment["MEDIO_UITEST_STEMS_\($0)"] }.joined()
            if let data = Data(base64Encoded: encoded), data.count <= 1_048_576, !data.isEmpty {
                try? data.write(to: documents.appendingPathComponent("Native Mix.stem.mp4"), options: .atomic)
            }
        }
        let folder = documents.appendingPathComponent("Example Folder", isDirectory: true)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            AppLog.files.error("Could not create the UI-test fixture folder: \(error.localizedDescription, privacy: .private)")
        }
        for name in ["Song One.mp3", "Song Two.mp3", "Example Video.mp4"] {
            let url = documents.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: url.path) {
                if !fileManager.createFile(atPath: url.path, contents: Data()) {
                    AppLog.files.error("Could not create UI-test fixture \(name, privacy: .private)")
                }
            }
        }
        #if targetEnvironment(simulator)
        if let encoded = ProcessInfo.processInfo.environment["MEDIO_UI_VIDEO_FIXTURE"], let data = Data(base64Encoded: encoded), data.count < 200_000 {
            let ext = ProcessInfo.processInfo.environment["MEDIO_UI_VIDEO_EXTENSION"] == "mp4" ? "mp4" : "mkv"
            let url = documents.appendingPathComponent("Fullscreen Fixture." + ext)
            try? data.write(to: url, options: .atomic)
            var preferences = VideoFilePreferences(); preferences.movieOverride = true
            try? preferences.save(url.path)
        }
        #endif
        if ProcessInfo.processInfo.arguments.contains("-medioUITestMixAudio") {
            for (index, name) in ["Mix One.wav", "Mix Two.wav"].enumerated() {
                let url = documents.appendingPathComponent(name)
                guard !fileManager.fileExists(atPath: url.path),
                      let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1),
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160_000) else { continue }
                buffer.frameLength = 160_000
                if let channel = buffer.floatChannelData?[0] {
                    for frame in 0..<160_000 {
                        let time = Double(frame) / 8000
                        let envelope = 0.12 + 0.20 * abs(sin(time * (1.7 + Double(index))))
                        channel[frame] = Float(sin(time * 2 * .pi * Double(180 + index * 80)) * envelope)
                    }
                    do { let audio = try AVAudioFile(forWriting: url, settings: format.settings); try audio.write(from: buffer) }
                    catch { AppLog.files.error("Could not create mix audio fixture: \(error.localizedDescription, privacy: .private)") }
                }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestLyrics") {
            let lyrics = "[00:00.000]A long opening lyric that wraps naturally across the screen\n[00:06.000]The next line slides into place\n[00:18.000]After the quiet we sing again"
            if let directory = try? LyricsManagedStorage.ensureLyricsDirectoryExists(fileManager: fileManager) {
                for name in ["Song One.mp3", "Song Two.mp3", "Example Video.mp4", "Mix One.wav", "Mix Two.wav"] {
                    let safeName = LyricsManagedStorage.safeName(forMediaPath: documents.appendingPathComponent(name).path)
                    try? lyrics.write(to: directory.appendingPathComponent(safeName + ".lrc"), atomically: true, encoding: .utf8)
                }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestArtwork") {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600)).image { context in
                let colors = [UIColor(red: 0.04, green: 0.28, blue: 0.28, alpha: 1).cgColor,
                              UIColor(red: 0.65, green: 0.35, blue: 0.13, alpha: 1).cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 600, y: 600), options: [])
                }
                UIColor(red: 0.95, green: 0.69, blue: 0.35, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(x: 250, y: 80, width: 260, height: 260)).fill()
                UIColor(red: 0.04, green: 0.18, blue: 0.23, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(x: -160, y: 290, width: 720, height: 480)).fill()
            }
            let url = documents.appendingPathComponent("Artwork Test Image.png")
            try? image.pngData()?.write(to: url)
            for name in ["Song One.mp3", "Song Two.mp3", "Example Video.mp4", "Mix One.wav", "Mix Two.wav"] {
                UserDefaultsVisualMetadataOverridesRepository.shared.saveOverride(VisualMetadataOverride(coverArtworkPath: url.path), forMediaPath: documents.appendingPathComponent(name).path)
            }
            UserDefaultsArtistProfileRepository.shared.setImage(image, for: "Example Artist")
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestPriorityImage") {
            let size = CGSize(width: 240, height: 480)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                UIColor.systemBlue.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.systemYellow.setFill()
                context.fill(CGRect(x: 70, y: 0, width: 100, height: 480))
            }
            let url = documents.appendingPathComponent("Priority Test Image.png")
            do {
                guard let data = image.pngData() else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url)
                var snapshot = (try? SettingsPersistence.load(from: .standard)) ?? .defaults
                snapshot.priorityFoldersCount = 4
                snapshot.prioritySlotArtworkPaths = ["0": url.path]
                snapshot.prioritySlotImageOnlyKeys = ["0"]
                try SettingsPersistence.save(snapshot, to: .standard)
                UserDefaults.standard.set(["0": true], forKey: "medio.priorityBackgroundEnabled")
                UserDefaults.standard.set(["0": false], forKey: "medio.priorityFolderEnabled")
            } catch {
                AppLog.files.error("Could not prepare the UI-test priority image: \(error.localizedDescription, privacy: .private)")
            }
        }

    }
}

struct UITestMediaLibraryRepository: MediaLibraryRepository, MediaLibraryProgressDataSource {
    private var isEmpty: Bool {
        ProcessInfo.processInfo.arguments.contains("-medioUITestEmptyLibrary")
    }

    private var isSlow: Bool {
        ProcessInfo.processInfo.arguments.contains("-medioUITestSlowLibrary")
    }

    private var shouldFail: Bool {
        ProcessInfo.processInfo.arguments.contains("-medioUITestLibraryFailure")
    }

    private var bypassesCache: Bool {
        let hasCachedFixture = ProcessInfo.processInfo.arguments.contains("-medioUITestCachedLibraryRefresh")
        return isEmpty || shouldFail || (isSlow && !hasCachedFixture)
    }

    func loadLibrary() async throws -> (items: [FileInfo], songs: [FileInfo], albums: [ShadowAlbum], artists: [ShadowArtist]) {
        let items = try await scanAndCacheItems()
        return BuildLibraryIndexUseCase().execute(items)
    }

    func loadCachedItems() -> [FileInfo]? { bypassesCache ? nil : fixtureItems() }
    func cachedSnapshotDate() -> Date? { bypassesCache ? nil : Date(timeIntervalSince1970: 1_700_000_000) }
    func scanAndCacheItems() async throws -> [FileInfo] {
        try await scanAndCacheItems(progress: nil)
    }

    func scanAndCacheItems(progress: LibraryScanProgressHandler?) async throws -> [FileInfo] {
        if let progress {
            await progress(LibraryScanProgress(phase: .preparing, completedItemCount: 0, totalItemCount: nil))
        }
        if isSlow {
            // An asynchronous delay makes loading observable without blocking UI work.
            if ProcessInfo.processInfo.arguments.contains("-medioUITestScanProgress") {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                if let progress { await progress(.init(phase: .scanningFiles, completedItemCount: 25, totalItemCount: 100)) }
                try await Task.sleep(nanoseconds: 4_000_000_000)
                if let progress { await progress(.init(phase: .scanningFiles, completedItemCount: 75, totalItemCount: 100)) }
                try await Task.sleep(nanoseconds: 4_000_000_000)
            } else { try await Task.sleep(nanoseconds: 12_000_000_000) }
        }
        try Task.checkCancellation()
        if shouldFail { throw LibraryScanError.unreadableItems }
        let items = fixtureItems()
        if let progress {
            await progress(LibraryScanProgress(
                phase: .scanningFiles,
                completedItemCount: items.count,
                totalItemCount: items.count
            ))
        }
        return items
    }

    private func fixtureItems() -> [FileInfo] {
        if isEmpty { return [] }
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return [] }
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["MEDIO_UI_VIDEO_FIXTURE"] != nil {
            let ext = ProcessInfo.processInfo.environment["MEDIO_UI_VIDEO_EXTENSION"] == "mp4" ? "mp4" : "mkv"
            return [FileInfo(id: documents.appendingPathComponent("Fullscreen Fixture." + ext).path, isDirectory: false, displayName: "Fullscreen Fixture", durationMs: 30_000, typeIdentifier: "public.movie")]
        }
        #endif
        if ProcessInfo.processInfo.arguments.contains("-medioUITestVisualAudit") { return VisualAuditFixture.files(documents: documents) }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestStems") {
            return [FileInfo(id: documents.appendingPathComponent("Native Mix.stem.mp4").path, isDirectory: false,
                displayName: "Native Stem Fixture", author: "Medio Tests", album: "Stems Tests", durationMs: 6_000, typeIdentifier: "public.audio")]
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestMixAudio") {
            return ["Mix One.wav", "Mix Two.wav"].enumerated().map { index, filename in
                FileInfo(id: documents.appendingPathComponent(filename).path, isDirectory: false,
                    displayName: index == 0 && ProcessInfo.processInfo.arguments.contains("-medioUITestLongTitle")
                        ? "A Very Long Song Title That Keeps Going Beyond the Player Width" : "Song \(index == 0 ? "One" : "Two")",
                    author: "Example Artist", album: "Example Album", durationMs: 20_000,
                    musicDetails: ["bpm": index == 0 ? "122" : "124", "key": index == 0 ? "C minor" : "G minor"])
            }
        }
        var items = [
            FileInfo(
                id: documents.appendingPathComponent("Example Folder", isDirectory: true).path,
                isDirectory: true,
                displayName: "Example Folder",
                author: nil,
                album: nil
            ),
            FileInfo(
                id: documents.appendingPathComponent("Song One.mp3").path,
                isDirectory: false,
                displayName: "Song One",
                author: "Example Artist",
                album: "Example Album",
                durationMs: 180_000
            ),
            FileInfo(
                id: documents.appendingPathComponent("Song Two.mp3").path,
                isDirectory: false,
                displayName: "Song Two",
                author: "Example Artist",
                album: "Example Album",
                durationMs: 190_000
            ),
            FileInfo(
                id: documents.appendingPathComponent("Example Video.mp4").path,
                isDirectory: false,
                displayName: "Example Video",
                author: "Example Artist",
                album: "Example Album",
                durationMs: 60_000
            )
        ]
        if ProcessInfo.processInfo.arguments.contains("-medioUITestLongLibrary") {
            items += (1...24).map { index in
                FileInfo(
                    id: documents.appendingPathComponent("Fixture Track \(index).mp3").path,
                    isDirectory: false,
                    displayName: String(format: "Fixture Track %02d", index),
                    author: "Fixture Artist",
                    album: "Fixture Album",
                    durationMs: 120_000
                )
            }
        }
        return items
    }
}

enum AppFilePolicyError: LocalizedError, Equatable {
    case documentsDirectoryUnavailable
    case invalidName
    case outsideDocuments
    case destinationIsNotDirectory

    var errorDescription: String? {
        switch self {
        case .documentsDirectoryUnavailable:
            return String(localized: "Documents directory not found.")
        case .invalidName:
            return String(localized: "Enter a valid name without slashes or path components.")
        case .outsideDocuments:
            return String(localized: "The selected location is outside Medio.")
        case .destinationIsNotDirectory:
            return String(localized: "Choose a valid folder.")
        }
    }
}

/// Defines the only filesystem boundary the app is allowed to mutate.
struct AppFilePathPolicy {
    let rootURL: URL
    private let fileManager: FileManager

    init(rootURL: URL, fileManager: FileManager = .default) {
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.fileManager = fileManager
    }

    static func documents(fileManager: FileManager = .default) throws -> AppFilePathPolicy {
        guard let root = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw AppFilePolicyError.documentsDirectoryUnavailable
        }
        return AppFilePathPolicy(rootURL: root, fileManager: fileManager)
    }

    func contains(_ url: URL) -> Bool {
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
        let root = rootURL.path
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    func validatedDirectory(_ url: URL, mustExist: Bool = true) throws -> URL {
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath()
        guard contains(candidate) else { throw AppFilePolicyError.outsideDocuments }

        if mustExist {
            var isDirectory = ObjCBool(false)
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw AppFilePolicyError.destinationIsNotDirectory
            }
        }
        return candidate
    }

    func destination(in parent: URL, named rawName: String, isDirectory: Bool) throws -> URL {
        let parent = try validatedDirectory(parent)
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidLeafName(name) else { throw AppFilePolicyError.invalidName }

        let destination = parent.appendingPathComponent(name, isDirectory: isDirectory).standardizedFileURL
        guard contains(destination), destination.deletingLastPathComponent().path == parent.path else {
            throw AppFilePolicyError.outsideDocuments
        }
        return destination
    }

    func stableIdentity(for url: URL) -> String {
        let candidate = url.standardizedFileURL
        guard contains(candidate) else { return candidate.path }
        if candidate.path == rootURL.path { return "medio://documents" }
        let relative = candidate.path.dropFirst(rootURL.path.count + 1)
        return "medio://documents/" + relative
    }

    func url(forStableIdentity identity: String) -> URL? {
        let prefix = "medio://documents"
        guard identity == prefix || identity.hasPrefix(prefix + "/") else {
            let url = URL(fileURLWithPath: identity).standardizedFileURL
            return contains(url) ? url : nil
        }
        let relative = identity == prefix ? "" : String(identity.dropFirst(prefix.count + 1))
        guard !relative.split(separator: "/").contains("..") else { return nil }
        let url = relative.isEmpty ? rootURL : rootURL.appendingPathComponent(relative)
        return contains(url) ? url.standardizedFileURL : nil
    }

    static func isValidLeafName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("/") else { return false }
        guard !name.contains("/"), !name.contains(":"), !name.contains("\0") else { return false }
        return name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

enum PersistedMediaPath {
    static func encode(_ path: String) -> String {
        guard !path.contains("://") else { return path }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return (try? AppFilePathPolicy.documents())?.stableIdentity(for: url) ?? url.path
    }

    static func decode(_ identity: String) -> String {
        guard identity.hasPrefix("medio://documents") else { return identity }
        return (try? AppFilePathPolicy.documents())?.url(forStableIdentity: identity)?.path ?? identity
    }

    static func lookupKeys(for path: String) -> [String] {
        let standardized = path.contains("://") ? path : URL(fileURLWithPath: path).standardizedFileURL.path
        let encoded = encode(standardized)
        return encoded == standardized ? [encoded] : [encoded, standardized]
    }
}

final class LibrarySearchTextIndex: @unchecked Sendable {
    static let shared = LibrarySearchTextIndex()
    private let lock = NSLock()
    private var itemText: [String: String] = [:]
    private var albumText: [String: String] = [:]
    private var artistText: [String: String] = [:]

    func rebuild(items: [FileInfo], songs: [FileInfo], albums: [ShadowAlbum], artists: [ShadowArtist]) {
        var nextItems: [String: String] = [:]
        for item in items + songs {
            nextItems[item.id] = [item.displayName, item.author ?? "", item.album ?? ""]
                .joined(separator: " ")
                .lowercased()
        }
        let nextAlbums = Dictionary(uniqueKeysWithValues: albums.map { album in
            let songText = album.songs.compactMap { nextItems[$0.id] }.joined(separator: " ")
            return (album.name, (album.name + " " + songText).lowercased())
        })
        let nextArtists = Dictionary(uniqueKeysWithValues: artists.map { artist in
            let songText = artist.songs.compactMap { nextItems[$0.id] }.joined(separator: " ")
            return (artist.name, (artist.name + " " + songText).lowercased())
        })
        lock.lock()
        itemText = nextItems
        albumText = nextAlbums
        artistText = nextArtists
        lock.unlock()
    }

    func fileMatches(id: String, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        lock.lock()
        defer { lock.unlock() }
        return itemText[id]?.contains(query) == true
    }

    func albumMatches(name: String, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        lock.lock()
        defer { lock.unlock() }
        return albumText[name]?.contains(query) == true
    }

    func artistMatches(name: String, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        lock.lock()
        defer { lock.unlock() }
        return artistText[name]?.contains(query) == true
    }
}

struct FileOperationFailure: Error, Equatable {
    let source: URL
    let message: String
}

struct FileOperationBatchResult: Equatable {
    var completed: [URL] = []
    var failures: [FileOperationFailure] = []

    var isComplete: Bool { failures.isEmpty }
}

/// Serializes mutations and performs replacements through a sibling temporary file.
actor AppFileMutationCoordinator {
    static let shared = AppFileMutationCoordinator()

    func copyReplacingItem(at source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".medio-import-\(UUID().uuidString)")

        do {
            try fileManager.copyItem(at: source, to: temporary)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    func copyItem(at source: URL, toUniqueDestinationIn directory: URL) throws -> URL {
        let fileManager = FileManager.default
        let destination = Self.uniqueDestinationURL(
            fileManager: fileManager,
            initial: directory.appendingPathComponent(source.lastPathComponent)
        )
        try copyReplacingItem(at: source, to: destination)
        return destination
    }

    func moveItem(at source: URL, toUniqueDestinationIn directory: URL) throws -> URL {
        let fileManager = FileManager.default
        let destination = Self.uniqueDestinationURL(
            fileManager: fileManager,
            initial: directory.appendingPathComponent(source.lastPathComponent)
        )
        try fileManager.moveItem(at: source, to: destination)
        return destination
    }

    func importItems(_ sources: [URL], to directory: URL) -> FileOperationBatchResult {
        var result = FileOperationBatchResult()
        var seenSources = Set<String>()

        for source in sources {
            let didAccess = source.startAccessingSecurityScopedResource()
            defer { if didAccess { source.stopAccessingSecurityScopedResource() } }

            let standardizedSource = source.standardizedFileURL
            let duplicateKey = standardizedSource.path
            guard seenSources.insert(duplicateKey).inserted else { continue }
            guard Self.isImportableSource(standardizedSource),
                  AppFilePathPolicy.isValidLeafName(standardizedSource.lastPathComponent) else {
                result.failures.append(FileOperationFailure(source: source, message: "The item cannot be imported."))
                continue
            }

            do {
                let destination = try copyItem(at: standardizedSource, toUniqueDestinationIn: directory)
                result.completed.append(destination)
            } catch {
                result.failures.append(FileOperationFailure(source: source, message: error.localizedDescription))
            }
        }
        return result
    }

    private nonisolated static func isImportableSource(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".DS_Store" else { return false }
        guard name.localizedCaseInsensitiveCompare("Add music files here.txt") != .orderedSame else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    nonisolated static func uniqueDestinationURL(fileManager: FileManager, initial: URL) -> URL {
        guard fileManager.fileExists(atPath: initial.path) else { return initial }
        let ext = initial.pathExtension
        let base = ext.isEmpty ? initial.lastPathComponent : initial.deletingPathExtension().lastPathComponent
        let parent = initial.deletingLastPathComponent()
        for index in 2...10_000 {
            let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            let candidate = parent.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        return parent.appendingPathComponent(UUID().uuidString)
    }
}

actor AppStartupCoordinator {
    private var didPrepare = false

    func prepareFileSystem() async {
        guard !didPrepare else { return }
        didPrepare = true
        let interval = AppPerformance.signposter.beginInterval("StartupMigrations")
        defer { AppPerformance.signposter.endInterval("StartupMigrations", interval) }
        let fileManager = FileManager.default

        do {
            guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
                throw AppFilePolicyError.documentsDirectoryUnavailable
            }
            let markerURL = documentsURL.appendingPathComponent("Add music files here.txt")
            if fileManager.fileExists(atPath: markerURL.path) {
                try fileManager.removeItem(at: markerURL)
            }
            _ = try LyricsManagedStorage.ensureLyricsDirectoryExists(fileManager: fileManager)
            try LyricsManagedStorage.migrateFromApplicationSupportIfNeeded(fileManager: fileManager)

            if let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
                for name in ["medio-library-cache.v2.json", "medio-library-cache.v3.json"] {
                    let obsoleteCache = cachesURL.appendingPathComponent(name)
                    if fileManager.fileExists(atPath: obsoleteCache.path) {
                        try fileManager.removeItem(at: obsoleteCache)
                    }
                }
            }
        } catch {
            AppLog.files.error("Startup filesystem migration failed: \(error.localizedDescription, privacy: .private)")
        }
    }
}

/// Query plans and metadata snapshots keep disk reads out of per-song matching.
final class SmartLibrarySearch: @unchecked Sendable {
    static let shared = SmartLibrarySearch()
    struct Plan: Sendable {
        var text: String
        var filters: Set<String>
    }
    private let lock = NSLock()
    private var lyrics: Set<String> = []
    private var profiles: [String: MusicCategorization] = [:]
    private var profileData: [String: Data] = [:]
    @MainActor private var rebuildTask: Task<Void, Never>?
    @MainActor private var needsLyricsRefresh = true
    @MainActor private var isActive = true
    static let phrases = ["with lyrics", "without lyrics", "instrumental", "with vocals", "danceable", "slow", "energetic", "music only", "videos only"]
    static func parse(_ query: String, phrases: [String: String]) -> Plan {
        var text = " " + query.medioSearchNormalized + " "
        var filters = Set<String>()
        for key in Self.phrases {
            guard let phrase = phrases[key], !phrase.isEmpty else { continue }
            let token = " " + phrase.medioSearchNormalized + " "
            if text.contains(token) { filters.insert(key); text = text.replacingOccurrences(of: token, with: " ") }
        }
        return Plan(text: text.trimmingCharacters(in: .whitespacesAndNewlines), filters: filters)
    }
    /// Typed text always remains searchable content. Metadata filters are explicit
    /// selections so titles such as “Slow” and “Instrumental” cannot disappear.
    func plan(_ query: String, filters: Set<String> = []) -> Plan {
        Plan(text: query.medioSearchNormalized, filters: filters.intersection(Self.phrases))
    }
    func matches(_ item: FileInfo, plan: Plan) -> Bool {
        lock.lock(); let hasLyrics = lyrics.contains(item.id); let profile = profiles[item.id]; lock.unlock()
        let details = item.musicDetails ?? [:]
        func value(_ field: MusicDetailField) -> String { profile?.effective(field)?.value ?? details[field.rawValue] ?? (field == .genre ? item.genre ?? "" : "") }
        for filter in plan.filters {
            switch filter {
            case "with lyrics": if !hasLyrics { return false }
            case "without lyrics": if hasLyrics || ![FileInfo.FileType.music, .video].contains(item.fileType) { return false }
            case "music only": if item.fileType != .music { return false }
            case "videos only": if item.fileType != .video { return false }
            case "instrumental": if !value(.vocals).lowercased().contains("instrumental") { return false }
            case "with vocals": if !["vocals", "mixed"].contains(value(.vocals).lowercased()) { return false }
            case "danceable": if (Double(value(.danceability)) ?? -1) < 60 { return false }
            case "slow": if !(20...90).contains(Double(value(.bpm)) ?? -1) { return false }
            case "energetic": if (Double(value(.energy)) ?? -1) < 65 { return false }
            default: break
            }
        }
        guard !plan.text.isEmpty else { return true }
        let text = ([item.displayName, item.author ?? "", item.album ?? "", item.year ?? ""] + MusicDetailField.allCases.map(value)).joined(separator: " ").medioSearchNormalized
        return plan.text.split(whereSeparator: \.isWhitespace).allSatisfy { text.contains($0) }
    }
    @MainActor func rebuild(songs: [FileInfo], repository: LyricsRepository, refreshLyrics: Bool = true) {
        needsLyricsRefresh = needsLyricsRefresh || refreshLyrics
        rebuildTask?.cancel()
        guard isActive, !MediaBackgroundPolicy.isRestricted else { return }
        rebuildTask = Task {
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            let cached = profileSnapshot()
            let worker = Task.detached(priority: .utility) {
                var profiles: [String: MusicCategorization] = [:], data: [String: Data] = [:]
                for song in songs {
                    guard !Task.isCancelled else { break }
                    guard let bytes = MusicCategorizationStore.rawProfileData(for: song.id) else { continue }
                    data[song.id] = bytes
                    if cached.1[song.id] == bytes { profiles[song.id] = cached.0[song.id] }
                    else { profiles[song.id] = try? JSONDecoder().decode(MusicCategorization.self, from: bytes) }
                }
                return (profiles, data)
            }
            let values = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            install(profiles: values.0, data: values.1, lyrics: nil)
            if needsLyricsRefresh {
                do {
                    let texts = try await (repository as? LyricsSearchRepository)?.loadLyricsForSearch(for: songs)
                    guard !Task.isCancelled else { return }
                    let availability = Set((texts ?? [:]).filter { $0.value.contains { !$0.isWhitespace } }.keys)
                    install(profiles: values.0, data: values.1, lyrics: availability)
                    needsLyricsRefresh = false
                } catch {
                    // Keep the last successful snapshot and retry on the next rebuild.
                    // A temporarily unavailable Files provider does not remove lyrics.
                    guard !Task.isCancelled else { return }
                }
            }
            NotificationCenter.default.post(name: .medioSmartSearchDidChange, object: self)
        }
    }
    @MainActor func stopBackgroundWork() { rebuildTask?.cancel(); rebuildTask = nil }
    @MainActor func setActive(_ active: Bool) {
        isActive = active
        if !active { stopBackgroundWork() }
    }
    private func profileSnapshot() -> ([String: MusicCategorization], [String: Data]) {
        lock.lock(); defer { lock.unlock() }; return (profiles, profileData)
    }
    private func install(profiles: [String: MusicCategorization], data: [String: Data], lyrics: Set<String>?) {
        lock.lock(); defer { lock.unlock() }; self.profiles = profiles; self.profileData = data
        if let lyrics { self.lyrics = lyrics }
    }
}
extension Notification.Name { static let medioSmartSearchDidChange = Notification.Name("medioSmartSearchDidChange") }

/// A small, deterministic catalog for walking through direct, metadata and lyric matches.
/// It is reachable only through the UI-test launch flag.
private enum VisualAuditFixture {
    static let catalog = [
        ("Moonlight", "Mara Ellis", "Night Drive", "Under the moon we find our way"),
        ("First Light", "Mara Ellis", "Night Drive", "We follow the moon into the morning"),
        ("Coastline", "Harbor Lights", "Open Water", "The slow tide carries us home"),
        ("Night Arc", "Moon Atlas", "After Hours", "Across a city made of stars"),
        ("Blue Hour", "Juniper Club", "Moon Maps", "Every road begins again"),
        ("Afterglow", "Northbound", "Paper Moon", "Hold on to the light"),
        ("A Letter from the Other Side of the Ocean", "Harbor Lights", "Open Water", "Let the water lead you home")
    ]
    static func files(documents: URL) -> [FileInfo] {
        let folder = documents.appendingPathComponent("Music", isDirectory: true)
        return [FileInfo(id: folder.path, isDirectory: true, displayName: "Music")] + catalog.enumerated().map { index, item in
            FileInfo(id: folder.appendingPathComponent(item.0 + ".wav").path, isDirectory: false,
                     displayName: item.0, author: item.1, album: item.2, durationMs: 180_000,
                     genre: index < 2 ? "Electronic" : "Alternative", year: "2025", trackNumber: String(index == 1 ? 2 : 1))
        }
    }
    @MainActor static func prepare(documents: URL) {
        let manager = FileManager.default
        let folder = documents.appendingPathComponent("Music", isDirectory: true)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let palette: [UIColor] = [.systemIndigo, .systemIndigo, .systemTeal, .systemPurple, .systemOrange, .systemBlue, .systemTeal]
        let lyricsFolder = try? LyricsManagedStorage.ensureLyricsDirectoryExists(fileManager: manager)
        for (index, item) in catalog.enumerated() {
            let media = folder.appendingPathComponent(item.0 + ".wav")
            if let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1),
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000) {
                buffer.frameLength = 8_000
                if let channel = buffer.floatChannelData?[0] { for frame in 0..<8_000 { channel[frame] = 0 } }
                if let audio = try? AVAudioFile(forWriting: media, settings: format.settings) { try? audio.write(from: buffer) }
            }
            let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600)).image { context in
                palette[index].setFill(); context.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
                UIColor.white.withAlphaComponent(0.7).setFill()
                UIBezierPath(ovalIn: CGRect(x: 230, y: 90, width: 270, height: 270)).fill()
                UIColor.black.withAlphaComponent(0.35).setFill()
                UIBezierPath(ovalIn: CGRect(x: -100, y: 330, width: 800, height: 500)).fill()
            }
            let artwork = documents.appendingPathComponent("Audit Art \(index).png")
            try? image.pngData()?.write(to: artwork)
            UserDefaultsVisualMetadataOverridesRepository.shared.saveOverride(VisualMetadataOverride(coverArtworkPath: artwork.path), forMediaPath: media.path)
            UserDefaultsArtistProfileRepository.shared.setImage(image, for: item.1)
            if let lyricsFolder {
                let path = lyricsFolder.appendingPathComponent(LyricsManagedStorage.safeName(forMediaPath: media.path) + ".lrc")
                try? "[00:00.000]\(item.3)\n[00:08.000]There is a place for us tonight\n[00:20.000]We sing until the morning".write(to: path, atomically: true, encoding: .utf8)
            }
        }
    }
}
