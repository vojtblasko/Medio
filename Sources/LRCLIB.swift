@preconcurrency import AVFoundation
import Combine
import Foundation
import CryptoKit
import UIKit

struct LRCLIBRecord: Codable, Identifiable, Equatable, Sendable {
    var id: Int
    var trackName: String?
    var artistName: String?
    var albumName: String?
    var duration: Double?
    var instrumental: Bool
    var plainLyrics: String?
    var syncedLyrics: String?
    var text: String? {
        for text in [syncedLyrics, plainLyrics] {
            if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return nil
    }
    var synchronized: Bool { !(syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
    func matches(title: String, artist: String, album: String?, duration: Double) -> Bool {
        func normalize(_ value: String?) -> String {
            (value ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        guard !instrumental, text != nil, normalize(trackName) == normalize(title), normalize(artistName) == normalize(artist),
              let actual = self.duration, actual.isFinite, duration.isFinite, abs(actual - duration) <= 2 else { return false }
        if let album, !album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return normalize(albumName) == normalize(album) }
        return true
    }
}

enum LRCLIBError: LocalizedError, Equatable {
    case offline, internetDisabled, invalidResponse, responseTooLarge, busy, localContentExists, cannotVerify, noLyrics
    var errorDescription: String? {
        switch self {
        case .offline: String(localized: "Cannot reach LRCLIB. Check your connection and try again.")
        case .internetDisabled: String(localized: "Enable internet access in Privacy & Internet to search LRCLIB.")
        case .invalidResponse: String(localized: "LRCLIB returned an unexpected response. Try again later.")
        case .responseTooLarge: String(localized: "The LRCLIB response is too large to load safely.")
        case .busy: String(localized: "LRCLIB is busy. Please try again shortly.")
        case .localContentExists: String(localized: "On-device lyrics or subtitles already exist. They have been kept.")
        case .cannotVerify: String(localized: "Medio could not check this file for existing lyrics or subtitles. Nothing was attached.")
        case .noLyrics: String(localized: "This LRCLIB result has no usable lyrics.")
        }
    }
}

struct LRCLIBClient: Sendable {
    static let shared = LRCLIBClient()
    let session: URLSession
    let allowed: @Sendable () async -> Bool
    private let policy: LRCLIBRequestPolicy
    init(session: URLSession? = nil, allowed: @escaping @Sendable () async -> Bool = { await OnlineAccessStore.shared.allows(.lyricsLookup) }) {
        self.allowed = allowed
        policy = session == nil ? .shared : LRCLIBRequestPolicy(minimumInterval: 0)
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 25
            config.httpMaximumConnectionsPerHost = 2; config.urlCache = nil
            #if targetEnvironment(simulator)
            if AppRuntime.isUITesting && ProcessInfo.processInfo.arguments.contains("-medioUITestLRCLIB") { config.protocolClasses = [LRCLIBUITestProtocol.self] }
            #endif
            self.session = URLSession(configuration: config)
        }
    }
    func request(_ endpoint: String, parameters: [URLQueryItem], maximumBytes: Int = 2_097_152) async throws -> Data? {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            guard await allowed() else { throw LRCLIBError.internetDisabled }
            try await policy.waitForTurn()
            do { return try await requestOnce(endpoint, parameters: parameters, maximumBytes: maximumBytes) }
            catch let retry as LRCLIBRetry {
                await policy.backOff(seconds: retry.delay)
                guard attempt < 2, retry.delay <= 8 else { throw LRCLIBError.busy }
            }
        }
        throw LRCLIBError.busy
    }
    private func requestOnce(_ endpoint: String, parameters: [URLQueryItem], maximumBytes: Int) async throws -> Data? {
        guard await allowed() else { throw LRCLIBError.internetDisabled }
        var parts = URLComponents(string: "https://lrclib.net/api/" + endpoint)!
        parts.queryItems = parameters
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: parts.url!)
        request.setValue("Medio/1.0 (iOS music player)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: OnlineUsageTaskDelegate(feature: .lyricsLookup))
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw LRCLIBError.invalidResponse }
            if http.statusCode == 404 { return nil }
            if [429, 502, 503, 504].contains(http.statusCode) {
                throw LRCLIBRetry(delay: Self.retryDelay(http.value(forHTTPHeaderField: "Retry-After")))
            }
            guard (200..<300).contains(http.statusCode) else { throw LRCLIBError.invalidResponse }
            guard response.expectedContentLength <= maximumBytes else { throw LRCLIBError.responseTooLarge }
            var data = Data(); data.reserveCapacity(32_768)
            for try await byte in bytes {
                guard data.count < maximumBytes else { throw LRCLIBError.responseTooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            guard await allowed() else { throw LRCLIBError.internetDisabled }
            return data
        } catch is CancellationError { throw CancellationError() }
        catch let retry as LRCLIBRetry { throw retry }
        catch let error as LRCLIBError { throw error }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw LRCLIBError.offline
        }
    }
    static func retryDelay(_ header: String?, now: Date = Date()) -> TimeInterval {
        if let header, let seconds = Double(header), seconds.isFinite { return max(0, seconds) }
        if let header {
            let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0); format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            if let date = format.date(from: header) { return max(0, date.timeIntervalSince(now)) }
        }
        return 1
    }
    func search(_ query: String) async throws -> [LRCLIBRecord] {
        let query = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        guard !query.isEmpty else { return [] }
        guard let data = try await request("search", parameters: [.init(name: "q", value: query)]) else { return [] }
        guard let records = try? JSONDecoder().decode([LRCLIBRecord].self, from: data) else { throw LRCLIBError.invalidResponse }
        var ids = Set<Int>()
        return Array(records.filter { ids.insert($0.id).inserted }.prefix(50))
    }
    func search(title: String, artist: String?) async throws -> [LRCLIBRecord] {
        let title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        guard !title.isEmpty else { return [] }
        var parameters = [URLQueryItem(name: "track_name", value: title)]
        if let artist, !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parameters.append(.init(name: "artist_name", value: String(artist.prefix(500))))
        }
        guard let data = try await request("search", parameters: parameters),
              let records = try? JSONDecoder().decode([LRCLIBRecord].self, from: data) else { throw LRCLIBError.invalidResponse }
        var ids = Set<Int>()
        return Array(records.filter { ids.insert($0.id).inserted }.prefix(50))
    }
    func exact(title: String, artist: String, album: String?, duration: Double) async throws -> LRCLIBRecord? {
        guard duration.isFinite, duration >= 1, duration <= 3600 else { return nil }
        var parameters = [URLQueryItem(name: "track_name", value: title), .init(name: "artist_name", value: artist), .init(name: "duration", value: String(duration))]
        if let album, !album.isEmpty { parameters.append(.init(name: "album_name", value: album)) }
        var busy = false
        do {
            if let data = try await request("get", parameters: parameters) {
                guard let record = try? JSONDecoder().decode(LRCLIBRecord.self, from: data) else { throw LRCLIBError.invalidResponse }
                if record.matches(title: title, artist: artist, album: album, duration: duration) { return record }
            }
        } catch LRCLIBError.busy { busy = true }
        let searchParameters = [URLQueryItem(name: "track_name", value: title), .init(name: "artist_name", value: artist)]
        guard let data = try await request("search", parameters: searchParameters) else {
            if busy { throw LRCLIBError.busy }; return nil
        }
        guard let records = try? JSONDecoder().decode([LRCLIBRecord].self, from: data) else { throw LRCLIBError.invalidResponse }
        if let exact = records.first(where: { $0.matches(title: title, artist: artist, album: album, duration: duration) }) { return exact }
        // Folder names are often supplied as album tags. A unique recording match
        // may still be used, while alternate versions and ambiguous matches are rejected.
        let recordingMatches = records.filter { $0.matches(title: title, artist: artist, album: nil, duration: duration) }
        return recordingMatches.count == 1 ? recordingMatches.first : nil
    }
}

private struct LRCLIBRetry: Error { let delay: TimeInterval }

private actor LRCLIBRequestPolicy {
    static let shared = LRCLIBRequestPolicy(minimumInterval: 0.5)
    private let minimumInterval: TimeInterval
    private var nextRequest = Date.distantPast
    init(minimumInterval: TimeInterval) { self.minimumInterval = minimumInterval }
    func waitForTurn() async throws {
        while true {
            try Task.checkCancellation()
            let now = Date(), delay = nextRequest.timeIntervalSince(now)
            guard delay <= 8 else { throw LRCLIBError.busy }
            if delay > 0 {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // Another in-flight response may have extended Retry-After while sleeping.
                continue
            }
            nextRequest = now.addingTimeInterval(minimumInterval)
            return
        }
    }
    func backOff(seconds: TimeInterval) { nextRequest = max(nextRequest, Date().addingTimeInterval(seconds)) }
}

/// Downloaded lyrics are a fallback, separate from user-authored files and associations.
/// One small manifest per song avoids a catalog-sized in-memory dictionary.
struct LRCLIBAttachmentStore: @unchecked Sendable {
    private static let lock = NSLock()
    let rootURL: URL?
    init(rootURL: URL? = nil, fileManager: FileManager = .default, subdirectory: String = "LRCLIB") {
        self.rootURL = rootURL ?? (try? LyricsManagedStorage.lyricsDirectoryURL(fileManager: fileManager).appendingPathComponent(subdirectory, isDirectory: true))
    }
    private func directory(_ path: String) -> URL? {
        let key = RemoteMediaIdentity(path)?.lyricsIdentity ?? PersistedMediaPath.encode(path)
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return rootURL?.appendingPathComponent(hash, isDirectory: true)
    }
    private struct Manifest: Codable { var id: Int; var filename: String }
    func lyricsURL(for path: String) -> URL? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return lyricsURLUnlocked(for: path)
    }
    private func lyricsURLUnlocked(for path: String) -> URL? {
        guard let primary = directory(path) else { return nil }
        var folders = [primary]
        if let identity = RemoteMediaIdentity(path), identity.lyricsIdentity != path {
            let legacyHash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            if let legacy = rootURL?.appendingPathComponent(legacyHash, isDirectory: true) { folders.append(legacy) }
        }
        for folder in folders {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("record.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.filename == URL(fileURLWithPath: manifest.filename).lastPathComponent,
              ["lrc", "txt"].contains(URL(fileURLWithPath: manifest.filename).pathExtension) else { continue }
            let url = folder.appendingPathComponent(manifest.filename)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
    func loadLyrics(for path: String) -> String? {
        guard let url = lyricsURL(for: path), let data = try? Data(contentsOf: url), data.count <= 1_048_576 else { return nil }
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
    func owns(path: String) -> Bool {
        guard let rootURL else { return false }
        return URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(rootURL.standardizedFileURL.path + "/")
    }
    func save(_ record: LRCLIBRecord, for path: String) throws -> String {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let existing = lyricsURLUnlocked(for: path), let text = try? String(contentsOf: existing, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        guard let text = record.text, !record.instrumental, text.utf8.count <= 1_048_576 else { throw LRCLIBError.noLyrics }
        guard let directory = directory(path) else { throw LRCLIBError.cannotVerify }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "LRCLIB \(record.id)-\(UUID().uuidString)." + (record.synchronized ? "lrc" : "txt")
        let target = directory.appendingPathComponent(filename)
        try Data(text.utf8).write(to: target, options: .withoutOverwriting)
        do { try JSONEncoder().encode(Manifest(id: record.id, filename: filename)).write(to: directory.appendingPathComponent("record.json"), options: .atomic) }
        catch { try? FileManager.default.removeItem(at: target); throw error }
        return text
    }
}

enum DeviceLyricProtection {
    static func hasLocalContent(path: String, associations: any LyricsFileAssociationRepository, repository: any LyricsRepository, skipAssetProbe: Bool = false) async throws -> Bool {
        guard RemoteMediaIdentity(path) == nil, FileManager.default.fileExists(atPath: path) else { throw LRCLIBError.cannotVerify }
        if associations.getAssociatedLyricsFile(forMediaPath: path) != nil { return true }
        if try await repository.loadLyrics(forMediaPath: path) != nil { return true }
        return try await hasSupplementalContent(path: path, skipAssetProbe: skipAssetProbe)
    }
    static func hasSupplementalContent(path: String, skipAssetProbe: Bool = false) async throws -> Bool {
        let preferences = VideoFilePreferences.load(path)
        if preferences.tracks.contains(where: { $0.kind == .captions }) || preferences.captionID != nil { return true }
        let media = URL(fileURLWithPath: path)
        let sidecars = try await Task.detached(priority: .utility) {
            let extensions = Set(["lrc", "srt", "vtt", "ass", "ssa", "sub", "sbv", "ttml", "ttlm", "xml", "txt"])
            let base = media.deletingPathExtension().lastPathComponent.lowercased()
            return try FileManager.default.contentsOfDirectory(at: media.deletingLastPathComponent(), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]).contains {
                let name = $0.deletingPathExtension().lastPathComponent.lowercased()
                guard extensions.contains($0.pathExtension.lowercased()), name == base || name.hasPrefix(base + "."),
                      let attributes = try? $0.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else { return false }
                // Preserve large or non-UTF8 user sidecars conservatively without loading them.
                guard size <= 1_048_576, let data = try? Data(contentsOf: $0) else { return true }
                guard let text = String(data: data, encoding: .utf8) else { return true }
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }.value
        if sidecars { return true }
        #if targetEnvironment(simulator)
        if AppRuntime.isUITesting && ProcessInfo.processInfo.arguments.contains("-medioUITestLRCLIB") { return false }
        #endif
        if skipAssetProbe { return false }
        do {
            let asset = AVURLAsset(url: media)
            let tracks = try await asset.load(.tracks)
            if tracks.contains(where: { [.text, .subtitle, .closedCaption].contains($0.mediaType) }) { return true }
            var metadata = try await asset.load(.metadata)
            let common = try await asset.load(.commonMetadata)
            for format in try await asset.load(.availableMetadataFormats) {
                metadata += try await asset.loadMetadata(for: format)
            }
            for item in metadata + common {
                let key = [item.identifier?.rawValue ?? "", item.commonKey?.rawValue ?? "", String(describing: item.key)].joined(separator: " ").lowercased()
                let isLyrics = item.identifier.map { [.iTunesMetadataLyrics, .id3MetadataSynchronizedLyric, .id3MetadataUnsynchronizedLyric].contains($0) } == true
                    || ["lyrics", "uslt", "sylt", "©lyr"].contains(where: key.contains)
                if isLyrics {
                    if let text = try await item.load(.stringValue), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
                    if let data = try await item.load(.dataValue), !data.isEmpty { return true }
                }
            }
            return false
        } catch is CancellationError { throw CancellationError() } catch { throw LRCLIBError.cannotVerify }
    }
}

/// A started visible-row job gets a short iOS execution window to finish its file write.
/// This does not schedule new catalog work while the app is in the background.
@MainActor
final class LyricsAttachmentBackgroundTask {
    private static var active = Set<UUID>()
    static var canFinish: Bool { UIApplication.shared.applicationState == .active || !active.isEmpty }
    private let id = UUID()
    private var token: UIBackgroundTaskIdentifier = .invalid
    init(onExpiration: @escaping @MainActor () -> Void) {
        guard UIApplication.shared.applicationState == .active else { return }
        token = UIApplication.shared.beginBackgroundTask(withName: "Finish lyric attachment") { [weak self] in
            Task { @MainActor in self?.end(); onExpiration() }
        }
        if token != .invalid { Self.active.insert(id) }
    }
    func end() {
        guard token != .invalid else { return }
        let previous = token; token = .invalid
        Self.active.remove(id)
        UIApplication.shared.endBackgroundTask(previous)
    }
}

@MainActor
final class LRCLIBAttachmentService {
    let repository: any LyricsRepository
    let associations: any LyricsFileAssociationRepository
    let store: LRCLIBAttachmentStore
    let client: LRCLIBClient
    let automaticAllowed: @MainActor () -> Bool
    let protection: @MainActor (String) async throws -> Bool
    let serverAllowed: @MainActor () -> Bool
    private let serverStore: LRCLIBAttachmentStore
    private let serverLookup: @MainActor (MediaItem) async throws -> String?
    private var attempts: [String: Date] = [:]
    private var inFlight = Set<String>()
    private var resolving = Set<String>()
    private var activeRemoteRequests = 0
    private var serverAttempts: [String: Date] = [:]
    private var remoteMetadata: [String: MediaItem] = [:]
    private var prepared: [String: Date] = [:]
    init(repository: any LyricsRepository, associations: any LyricsFileAssociationRepository, store: LRCLIBAttachmentStore = .init(), client: LRCLIBClient = .shared,
         automaticAllowed: @escaping @MainActor () -> Bool = { OnlineAccessStore.shared.masterEnabled && OnlineAccessStore.shared.automaticLyricsEnabled && CaptionLanguagePreferences.mode == .automatic && LyricsAttachmentBackgroundTask.canFinish && !MediaBackgroundPolicy.isRestricted },
         protection: (@MainActor (String) async throws -> Bool)? = nil,
         serverStore: LRCLIBAttachmentStore = .init(subdirectory: "Servers"),
         serverAllowed: @escaping @MainActor () -> Bool = { OnlineAccessStore.shared.masterEnabled && LyricsAttachmentBackgroundTask.canFinish && !MediaBackgroundPolicy.isRestricted },
         serverLookup: (@MainActor (MediaItem) async throws -> String?)? = nil) {
        self.repository = repository; self.associations = associations; self.store = store; self.client = client; self.automaticAllowed = automaticAllowed
        self.serverStore = serverStore; self.serverAllowed = serverAllowed
        self.serverLookup = serverLookup ?? { item in
            guard let identity = RemoteMediaIdentity(item.id) else { return nil }
            let connection = try ExternalSourceStore.shared.connection(identity.serverID)
            return try await OpenSubsonicClient.shared.lyrics(connection: connection, songID: identity.songID, title: item.title, artist: item.artist)
        }
        self.protection = protection ?? { path in
            if RemoteMediaIdentity(path) != nil {
                if associations.getAssociatedLyricsFile(forMediaPath: path) != nil { return true }
                if try await repository.loadLyrics(forMediaPath: path) != nil { return true }
                return await Task.detached(priority: .utility) { serverStore.loadLyrics(for: path) != nil }.value
            }
            #if targetEnvironment(simulator)
            let fixture = AppRuntime.isUITesting && ProcessInfo.processInfo.arguments.contains("-medioUITestLRCLIB")
            #else
            let fixture = false
            #endif
            return try await DeviceLyricProtection.hasLocalContent(path: path, associations: associations, repository: repository, skipAssetProbe: fixture)
        }
    }
    func attach(_ record: LRCLIBRecord, to path: String, automatic: Bool = false) async throws -> String {
        guard !VideoFilePreferences.load(path).isMovie(durationMs: nil) else { throw LRCLIBError.noLyrics }
        guard !record.instrumental, record.text != nil else { throw LRCLIBError.noLyrics }
        guard await client.allowed() else { throw LRCLIBError.internetDisabled }
        if automatic && (!automaticAllowed() || CaptionLanguagePreferences.mode != .automatic || !CaptionLanguagePreferences.matches(text: record.text, language: CaptionLanguagePreferences.language)) { throw CancellationError() }
        guard try await !protection(path) else { throw LRCLIBError.localContentExists }
        try Task.checkCancellation()
        if automatic && (!automaticAllowed() || CaptionLanguagePreferences.mode != .automatic || !CaptionLanguagePreferences.matches(text: record.text, language: CaptionLanguagePreferences.language)) { throw CancellationError() }
        let text = try await Task.detached(priority: .utility) { [store] in try store.save(record, for: path) }.value
        try await assignDownloadedLyrics(store: store, path: path, text: text)
        // If a local attachment arrives during persistence, the normal repository still wins.
        NotificationCenter.default.post(name: .medioLyricsAvailabilityDidChange, object: nil, userInfo: ["path": path])
        if RemoteMediaIdentity(path) != nil { return text }
        return try await repository.loadLyrics(forMediaPath: path) ?? text
    }
    func savedLyrics(for path: String) async -> String? {
        await Task.detached(priority: .utility) { [store] in store.loadLyrics(for: path) }.value
    }

    /// Playback and visible remote rows share one bounded priority order.
    func resolveLyrics(for item: MediaItem) async throws -> String? {
        guard !item.isMoviePresentation else { return nil }
        let identity = RemoteMediaIdentity(item.id)?.lyricsIdentity ?? item.id
        while resolving.contains(identity) { try await Task.sleep(nanoseconds: 50_000_000) }
        resolving.insert(identity); defer { resolving.remove(identity) }
        var lookupItem = remoteMetadata[identity] ?? item
        if let local = try await repository.loadLyrics(for: lookupItem) { return local }
        if RemoteMediaIdentity(item.id) != nil {
            while activeRemoteRequests >= 2 { try await Task.sleep(nanoseconds: 50_000_000) }
            activeRemoteRequests += 1; defer { activeRemoteRequests -= 1 }
            if serverAllowed(), lookupItem.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false || lookupItem.durationMs == nil {
                do {
                    let remote = RemoteMediaIdentity(item.id)!
                    let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                    let metadata = try await OpenSubsonicClient.shared.song(connection: connection, id: remote.songID)
                    lookupItem = MediaItem(id: item.id, title: metadata.title, artist: metadata.artist ?? item.artist, album: metadata.album ?? item.album, genre: metadata.genre ?? item.genre, year: metadata.year.map(String.init) ?? item.year, isVideo: false, durationMs: metadata.duration.flatMap { (1...86_400).contains($0) ? $0 * 1000 : nil } ?? item.durationMs)
                    if remoteMetadata.count >= 128 { remoteMetadata.removeValue(forKey: remoteMetadata.keys.sorted().first!) }
                    remoteMetadata[identity] = lookupItem
                } catch is CancellationError { throw CancellationError() }
                catch { /* Existing catalog tags still permit server and saved-lyrics lookup. */ }
                if let local = try await repository.loadLyrics(for: lookupItem) { return local }
            }
            if let server = try await serverLyrics(for: lookupItem) { return server }
            if let saved = await savedLyrics(for: item.id) { return saved }
            return try await automaticLyrics(for: lookupItem)
        }
        return try await automaticLyrics(for: lookupItem)
    }

    func prepareRemoteLyrics(for items: [MediaItem]) async {
        var seen = Set<String>()
        var processed = 0
        for item in items {
            if Task.isCancelled { return }
            guard let remote = RemoteMediaIdentity(item.id), seen.insert(remote.lyricsIdentity).inserted else { continue }
            let key = [remote.lyricsIdentity, item.title, item.artist ?? "", String(item.durationMs ?? 0), String(automaticAllowed()), String(serverAllowed())].joined(separator: "\u{1f}")
            if let previous = prepared[key], Date().timeIntervalSince(previous) < 60 { continue }
            guard processed < 20 else { return }
            processed += 1
            do {
                _ = try await resolveLyrics(for: item)
                if prepared.count >= 256, let oldest = prepared.min(by: { $0.value < $1.value })?.key { prepared[oldest] = nil }
                prepared[key] = Date()
            }
            catch is CancellationError { return }
            catch { AppLog.persistence.debug("Remote lyric preparation will retry later: \(error.localizedDescription, privacy: .private)") }
        }
    }

    func serverLyrics(for item: MediaItem) async throws -> String? {
        guard let identity = RemoteMediaIdentity(item.id)?.lyricsIdentity else { return nil }
        if let cached = await Task.detached(priority: .utility, operation: { [serverStore] in serverStore.loadLyrics(for: item.id) }).value { return cached }
        guard serverAllowed() else { return nil }
        if let previous = serverAttempts[identity], Date().timeIntervalSince(previous) < 60 { return nil }
        let text: String?
        do { text = try await serverLookup(item) }
        catch is CancellationError { throw CancellationError() }
        catch {
            rememberServerAttempt(identity)
            return nil // An unavailable server must not prevent an authorized LRCLIB fallback.
        }
        try Task.checkCancellation()
        guard serverAllowed() else { throw CancellationError() }
        rememberServerAttempt(identity)
        if let local = try await repository.loadLyrics(for: item) { return local }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 1_048_576 else { return nil }
        let synchronized = text.range(of: #"\[\d+:\d+"#, options: .regularExpression) != nil
        let record = LRCLIBRecord(id: 0, trackName: item.title, artistName: item.artist, albumName: item.album, duration: nil, instrumental: false, plainLyrics: synchronized ? nil : text, syncedLyrics: synchronized ? text : nil)
        let saved = try await Task.detached(priority: .utility) { [serverStore] in try serverStore.save(record, for: item.id) }.value
        try await assignDownloadedLyrics(store: serverStore, path: item.id, text: saved)
        NotificationCenter.default.post(name: .medioLyricsAvailabilityDidChange, object: nil, userInfo: ["path": item.id])
        return saved
    }

    private func assignDownloadedLyrics(store: LRCLIBAttachmentStore, path: String, text: String) async throws {
        // Recheck after persistence: a user-selected file arriving during lookup wins.
        if let current = associations.getAssociatedLyricsFile(forMediaPath: path),
           !self.store.owns(path: current), !serverStore.owns(path: current) { return }
        if let local = try await repository.loadLyrics(forMediaPath: path), local != text { return }
        guard let url = store.lyricsURL(for: path) else { throw LRCLIBError.cannotVerify }
        try await associations.setAssociatedLyricsFile(url.path, forMediaPath: path)
    }

    private func rememberServerAttempt(_ path: String) {
        if serverAttempts.count >= 128, let oldest = serverAttempts.min(by: { $0.value < $1.value })?.key { serverAttempts[oldest] = nil }
        serverAttempts[path] = Date()
    }
    func resetAutomaticAttempts() { attempts = [:]; serverAttempts = [:]; prepared = [:] }

    func automaticLyrics(for item: MediaItem) async throws -> String? {
        guard automaticAllowed(), CaptionLanguagePreferences.mode == .automatic, !item.isVideo, !item.isMoviePresentation, !inFlight.contains(item.id) else { return nil }
        guard try await !protection(item.id) else { return nil }
        let file: FileInfo
        if RemoteMediaIdentity(item.id) != nil {
            file = FileInfo(id: item.id, isDirectory: false, displayName: item.title, author: item.artist, album: item.album, durationMs: item.durationMs)
        } else { file = await FileMetadataReader.fileInfo(for: URL(fileURLWithPath: item.id)) }
        let title = file.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = [file.author, item.artist].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != "Unknown Artist" && $0 != String(localized: "Unknown Artist") } ?? ""
        guard !title.isEmpty, !artist.isEmpty, let ms = file.durationMs ?? item.durationMs, ms > 0 else { return nil }
        let album = file.album ?? item.album
        let key = [RemoteMediaIdentity(item.id)?.lyricsIdentity ?? item.id, title, artist, album ?? "", String(ms), CaptionLanguagePreferences.language].joined(separator: "\u{1f}")
        if let previous = attempts[key], Date().timeIntervalSince(previous) < 1_800 { return nil }
        inFlight.insert(item.id); defer { inFlight.remove(item.id) }
        let result: LRCLIBRecord?
        do { result = try await client.exact(title: title, artist: artist, album: album, duration: Double(ms) / 1_000) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Failed visible-row preparation must not flood the provider on every redraw.
            if attempts.count >= 128, let oldest = attempts.min(by: { $0.value < $1.value })?.key { attempts[oldest] = nil }
            attempts[key] = Date().addingTimeInterval(-1_740)
            throw error
        }
        try Task.checkCancellation()
        guard automaticAllowed() else { throw CancellationError() }
        if let result, CaptionLanguagePreferences.matches(text: result.text, language: CaptionLanguagePreferences.language) { return try await attach(result, to: item.id, automatic: true) }
        if attempts.count >= 128, let oldest = attempts.min(by: { $0.value < $1.value })?.key { attempts[oldest] = nil }
        attempts[key] = Date()
        return nil
    }
}

/// Walks metadata in small batches independently of which rows are on screen.
/// Keeps its cursors while suspended; only a started attachment receives background time.
@MainActor
final class AutomaticLyricsPreparation: ObservableObject {
    private final class JobHandle { var task: Task<Bool, Never>? }
    @Published private(set) var running = false
    @Published private(set) var checked = 0
    @Published private(set) var lastError: String?
    private struct Source {
        var connection: ServerConnection?
        var local: [FileInfo] = []
        var items: [MediaItem] = []
        var offset = 0
        var page = 0
        var finished = false
        var signatures = Set<String>()
    }
    private let service: LRCLIBAttachmentService
    private let client: OpenSubsonicClient
    private var sources: [Source] = []
    private var localSnapshot: [FileInfo] = []
    private var serverSnapshot: [ExternalServer] = []
    private var credentialSnapshot: [SHA256.Digest] = []
    private var worker: Task<Void, Never>?
    private var active = false
    private var restart = false
    private var generation = 0
    private var nextSource = 0
    private var pending: MediaItem?
    init(service: LRCLIBAttachmentService, client: OpenSubsonicClient = .shared) {
        self.service = service; self.client = client
    }
    func update(local: [FileInfo], connections: [ServerConnection], enabled: Bool) {
        let servers = connections.map(\.server)
        let credentials = connections.map { SHA256.hash(data: Data($0.secret.utf8)) }
        if local != localSnapshot || servers != serverSnapshot || credentials != credentialSnapshot {
            generation += 1
            localSnapshot = local; serverSnapshot = servers; credentialSnapshot = credentials
            sources = [Source(local: local)] + connections.map { Source(connection: $0) }
            nextSource = 0; pending = nil; checked = 0; lastError = nil
            worker?.cancel()
        }
        active = enabled
        if !enabled { worker?.cancel(); return }
        if let worker { restart = worker.isCancelled; return }
        start()
    }
    func retry() {
        service.resetAutomaticAttempts()
        let local = localSnapshot, connections = sources.compactMap(\.connection)
        localSnapshot = []; serverSnapshot = []
        update(local: local, connections: connections, enabled: active)
    }
    private func start() {
        guard active, worker == nil else { return }
        running = true
        worker = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.worker = nil; self.running = false
                if self.restart && self.active { self.restart = false; self.start() }
            }
            while self.active && !Task.isCancelled {
                let item: MediaItem
                do {
                    guard let next = try await self.nextItem() else { return }
                    item = next
                } catch is CancellationError { return }
                catch { self.lastError = error.localizedDescription; continue }
                self.pending = item
                // This task is deliberately independent of the screen/producer lifetime.
                let handle = JobHandle()
                let job = Task(priority: .utility) { @MainActor in
                    let lifetime = LyricsAttachmentBackgroundTask { handle.task?.cancel() }
                    defer { lifetime.end() }
                    do { _ = try await self.service.resolveLyrics(for: item) }
                    catch is CancellationError { return false }
                    catch { self.lastError = error.localizedDescription }
                    return true
                }
                handle.task = job
                let completed = await job.value
                handle.task = nil
                if completed { self.pending = nil; self.checked += 1 }
                else { return }
                await Task.yield()
            }
        }
    }
    private func nextItem() async throws -> MediaItem? {
        if let pending { return pending }
        guard !sources.isEmpty else { return nil }
        let current = generation
        for _ in sources.indices {
            let index = nextSource % sources.count
            nextSource = (index + 1) % sources.count
            guard !sources[index].finished else { continue }
            if let connection = sources[index].connection {
                if sources[index].offset >= sources[index].items.count {
                    let result: RemoteCatalogPage
                    do { result = try await client.page(connection: connection, kind: .songs, query: "", page: sources[index].page) }
                    catch {
                        guard generation == current else { throw CancellationError() }
                        sources[index].finished = true
                        throw error
                    }
                    try Task.checkCancellation()
                    guard generation == current else { throw CancellationError() }
                    let signature = result.items.map(\.id).joined(separator: "\u{1f}")
                    guard !result.items.isEmpty, sources[index].signatures.insert(signature).inserted else {
                        sources[index].finished = true; continue
                    }
                    sources[index].items = result.items.map { $0.mediaItem(serverID: connection.server.id) }
                    sources[index].offset = 0; sources[index].page += 1
                    // A last page is exhausted only after its buffered items were processed.
                    if !result.hasNext { sources[index].page = -1 }
                }
                let item = sources[index].items[sources[index].offset]
                sources[index].offset += 1
                if sources[index].offset == sources[index].items.count && sources[index].page == -1 { sources[index].finished = true }
                return item
            }
            while sources[index].offset < sources[index].local.count {
                let file = sources[index].local[sources[index].offset]
                sources[index].offset += 1
                guard !file.isDirectory, file.fileType != .video else { continue }
                return MediaItem(id: file.id, title: file.displayName, artist: file.author, album: file.album,
                                 genre: file.genre, year: file.year, isVideo: false, durationMs: file.durationMs)
            }
            sources[index].finished = true
        }
        return nil
    }
}
