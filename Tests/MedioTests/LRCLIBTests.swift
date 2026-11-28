import XCTest
@preconcurrency import AVFoundation
@testable import Medio

private final class LRCLIBLocalRepository: LyricsRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    init(_ text: String? = nil) { self.text = text }
    func loadLyrics(forMediaPath path: String) async throws -> String? { read() }
    private func read() -> String? { lock.lock(); defer { lock.unlock() }; return text }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws { put(lrc) }
    func deleteLyrics(forMediaPath path: String) async throws { put(nil) }
    private func put(_ value: String?) { lock.lock(); defer { lock.unlock() }; text = value }
}
private struct DelayedLocalLyrics: LyricsRepository {
    func loadLyrics(forMediaPath path: String) async throws -> String? { try await Task.sleep(nanoseconds: 120_000_000); return "Local lyrics survive permission changes" }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {}
    func deleteLyrics(forMediaPath path: String) async throws {}
}
private struct LRCLIBAssociations: LyricsFileAssociationRepository {
    var path: String? = nil
    func getAssociatedLyricsFile(forMediaPath path: String) -> String? { self.path }
    func setAssociatedLyricsFile(_ lyricsPath: String, forMediaPath path: String) async throws {}
    func removeAssociatedLyricsFile(forMediaPath path: String) async throws {}
}
private final class LRCLIBFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [URL] = []
    nonisolated(unsafe) private static var callback: (@Sendable () -> Void)?
    static func reset(callback: (@Sendable () -> Void)? = nil) { lock.lock(); defer { lock.unlock() }; urls = []; self.callback = callback }
    static func requests() -> [URL] { lock.lock(); defer { lock.unlock() }; return urls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock(); Self.urls.append(url); let count = Self.urls.count; let callback = Self.callback; Self.lock.unlock()
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        if url.path.hasSuffix("get") { callback?() }
        var status = 200
        if query["track_name"]?.hasPrefix("Missing") == true { status = 404 }
        if query["q"] == "busy" { status = 503 }
        if query["q"] == "retry-once", count == 1 { status = 503 }
        if query["q"] == "retry-cancel" { status = 429 }
        if query["track_name"] == "Busy exact", url.path.hasSuffix("get") { status = 503 }
        if query["track_name"] == "Folder album", url.path.hasSuffix("get") { status = 404 }
        let record: [String: Any] = ["id": 123, "trackName": query["track_name"] ?? "Fixture Song", "artistName": query["artist_name"] ?? "Fixture Artist", "albumName": query["album_name"] ?? "Fixture Album", "duration": Double(query["duration"] ?? "1") ?? 1, "instrumental": false, "plainLyrics": "An original test line", "syncedLyrics": "[00:00.00]An original test line"]
        let object: Any = url.path.hasSuffix("search") ? [record] : record
        let bytes = try! JSONSerialization.data(withJSONObject: object)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Retry-After": query["q"] == "retry-cancel" ? "5" : "0"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class LRCLIBTests: XCTestCase {
    func testMovieOverrideNeverStartsLyricsSearch() async throws {
        LRCLIBFixtureProtocol.reset()
        let path = "/fixture/movie-override-\(UUID()).mp3"
        let previous = VideoFilePreferences.load(path)
        defer { try? previous.save(path) }
        try VideoFilePreferences(movieOverride: true).save(path)
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), client: client(), automaticAllowed: { true }, protection: { _ in false })
        let item = MediaItem(id: path, title: "Short dialogue", artist: "Actor", isVideo: false, durationMs: 30_000)
        XCTAssertTrue(item.isMoviePresentation)
        let lyrics = try await service.resolveLyrics(for: item)
        XCTAssertNil(lyrics)
        XCTAssertTrue(LRCLIBFixtureProtocol.requests().isEmpty)
    }
    private func client(allowed: Bool = true) -> LRCLIBClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [LRCLIBFixtureProtocol.self]
        return LRCLIBClient(session: URLSession(configuration: config), allowed: { allowed })
    }
    private func record() -> LRCLIBRecord { .init(id: 123, trackName: "Fixture Song", artistName: "Fixture Artist", albumName: "Fixture Album", duration: 1, instrumental: false, plainLyrics: "An original test line", syncedLyrics: "[00:00.00]An original test line") }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LRCLIB-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    private func audio(_ directory: URL, name: String = "Fixture Song") throws -> URL {
        let url = directory.appendingPathComponent(name + ".wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_000)!
        buffer.frameLength = 8_000
        buffer.floatChannelData![0].initialize(repeating: 0, count: 8_000)
        try file.write(from: buffer); return url
    }
    override func setUp() { LRCLIBFixtureProtocol.reset() }
    func testAutomaticLookupIsOptInAndPersistsSeparatelyFromArtistImages() {
        let suite = "LRCLIBPreferences-\(UUID())"; let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OnlineAccessStore(defaults: defaults)
        XCTAssertFalse(store.automaticLyricsEnabled); XCTAssertFalse(store.allows(.lyricsLookup))
        store.masterEnabled = true; store.artistImagesEnabled = false
        XCTAssertTrue(store.allows(.lyricsLookup))
        store.automaticLyricsEnabled = true
        XCTAssertTrue(OnlineAccessStore(defaults: defaults).automaticLyricsEnabled)
    }
    func testSearchEncodesMetadataAndPrefersSynchronizedLyrics() async throws {
        let results = try await client().search("Test + Song & Artist")
        XCTAssertEqual(results.count, 1); XCTAssertTrue(results[0].synchronized)
        XCTAssertTrue(results[0].text!.hasPrefix("[00:"))
        XCTAssertTrue(LRCLIBFixtureProtocol.requests()[0].absoluteString.contains("%2B"))
    }
    func testInternetGateMakesNoRequest() async {
        do { _ = try await client(allowed: false).search("Fixture"); XCTFail("Expected gate") }
        catch { XCTAssertEqual(error as? LRCLIBError, .internetDisabled) }
        XCTAssertTrue(LRCLIBFixtureProtocol.requests().isEmpty)
    }
    func testTemporaryBusyResponseRetriesBeforeShowingAnError() async throws {
        let records = try await client().search("retry-once")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(LRCLIBFixtureProtocol.requests().count, 2)
    }
    func testCancellationDuringRetryAfterStopsFurtherRequests() async throws {
        let client = client()
        let task = Task { try await client.search("retry-cancel") }
        for _ in 0..<100 where LRCLIBFixtureProtocol.requests().isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(LRCLIBFixtureProtocol.requests().count, 1)
    }
    func testExactLookupUsesStrictStructuredSearchAfterBusyEndpoint() async throws {
        let result = try await client().exact(title: "Busy exact", artist: "Fixture Artist", album: "Fixture Album", duration: 1)
        XCTAssertEqual(result?.trackName, "Busy exact")
        XCTAssertEqual(LRCLIBFixtureProtocol.requests().map(\.lastPathComponent), ["get", "get", "get", "search"])
    }
    func testUniqueRecordingMatchCanUseLyricsWhenAlbumTagIsOnlyAFolderName() async throws {
        let result = try await client().exact(title: "Folder album", artist: "Fixture Artist", album: "Music", duration: 1)
        XCTAssertEqual(result?.trackName, "Folder album")
        XCTAssertEqual(result?.albumName, "Fixture Album")
    }
    func testAutomaticPreparationChecksDeviceSongsWithoutOpeningThePlayer() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let first = try audio(directory, name: "Automatic First"), second = try audio(directory, name: "Automatic Second")
        let store = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Online"))
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: store, client: client(), automaticAllowed: { true }, protection: { _ in false })
        let preparation = AutomaticLyricsPreparation(service: service)
        preparation.update(local: [first, second].map { FileInfo(id: $0.path, isDirectory: false, displayName: $0.deletingPathExtension().lastPathComponent, author: "Fixture Artist", durationMs: 1000) }, connections: [], enabled: true)
        for _ in 0..<300 where preparation.running { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(preparation.checked, 2)
        XCTAssertNotNil(store.loadLyrics(for: first.path))
        XCTAssertNotNil(store.loadLyrics(for: second.path))
    }
    func testRetryAfterParsesSecondsAndHTTPDate() {
        XCTAssertEqual(LRCLIBClient.retryDelay("4"), 4)
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(LRCLIBClient.retryDelay("Thu, 01 Jan 1970 00:00:05 GMT", now: now), 5)
    }
    func testExactLookupRejectsDifferentVersionAndInstrumentalResults() {
        let value = record()
        XCTAssertTrue(value.matches(title: "fixture song", artist: "Fixture Artist", album: "Fixture Album", duration: 1.5))
        XCTAssertFalse(value.matches(title: "Fixture Song (Live)", artist: "Fixture Artist", album: nil, duration: 1))
        XCTAssertFalse(value.matches(title: "Fixture Song", artist: "Other Artist", album: nil, duration: 1))
        XCTAssertFalse(value.matches(title: "Fixture Song", artist: "Fixture Artist", album: "Other Album", duration: 1))
        XCTAssertFalse(value.matches(title: "Fixture Song", artist: "Fixture Artist", album: nil, duration: 6))
        var instrumental = value; instrumental.instrumental = true
        XCTAssertFalse(instrumental.matches(title: "Fixture Song", artist: "Fixture Artist", album: nil, duration: 1))
    }
    func testNotFoundAndBusyAreDistinctAndResponsesAreBounded() async throws {
        let missing = try await client().exact(title: "Missing", artist: "Artist", album: nil, duration: 1)
        XCTAssertNil(missing)
        do { _ = try await client().search("busy"); XCTFail("Expected busy") } catch { XCTAssertEqual(error as? LRCLIBError, .busy) }
        do { _ = try await client().request("get", parameters: [], maximumBytes: 4); XCTFail("Expected limit") } catch { XCTAssertEqual(error as? LRCLIBError, .responseTooLarge) }
    }
    func testDownloadedAttachmentsDoNotOverwriteExistingDownloadOrAssociations() throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = LRCLIBAttachmentStore(rootURL: directory)
        let first = try store.save(record(), for: "/test/song.wav")
        var replacement = record(); replacement.syncedLyrics = "[00:00.00]Different text"
        XCTAssertEqual(try store.save(replacement, for: "/test/song.wav"), first)
        XCTAssertEqual(store.loadLyrics(for: "/test/song.wav"), first)
        XCTAssertNil(store.loadLyrics(for: "/test/other.wav"))
    }
    func testLocalSidecarAlwaysWinsOverDownloadedFallback() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory, name: "Unique-\(UUID())")
        let store = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Online"))
        _ = try store.save(record(), for: media.path)
        let repository = FileLyricsRepository(associationRepository: LRCLIBAssociations(), internetAttachments: store)
        let first = try await repository.loadLyrics(forMediaPath: media.path)
        XCTAssertEqual(first, record().text)
        let sidecar = media.deletingPathExtension().appendingPathExtension("srt")
        try Data("Local subtitles stay unchanged".utf8).write(to: sidecar)
        let result = try await repository.loadLyrics(forMediaPath: media.path)
        XCTAssertEqual(result, "Local subtitles stay unchanged")
        let assigned = try await repository.assignedLyricsFilePath(forMediaPath: media.path)
        XCTAssertEqual(assigned, sidecar.path)
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), "Local subtitles stay unchanged")
    }
    func testExplicitAssociationIncludingMissingFileBlocksInternetAttachment() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory)
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(path: "/missing/own.srt"), store: .init(rootURL: directory.appendingPathComponent("Online")), client: client(), automaticAllowed: { true })
        do { _ = try await service.attach(record(), to: media.path); XCTFail("Expected preserved association") }
        catch { XCTAssertEqual(error as? LRCLIBError, .localContentExists) }
        XCTAssertNil(service.store.lyricsURL(for: media.path))
    }
    func testLanguageSpecificSubtitleBlocksAttachment() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory)
        try Data("Local translated subtitles".utf8).write(to: directory.appendingPathComponent("Fixture Song.cs.srt"))
        let protected = try await DeviceLyricProtection.hasLocalContent(path: media.path, associations: LRCLIBAssociations(), repository: LRCLIBLocalRepository())
        XCTAssertTrue(protected)
    }
    func testValidAudioCanAttachAndRetainsLRCTimestampsOffline() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory)
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: .init(rootURL: directory.appendingPathComponent("Online")), client: client())
        let text = try await service.attach(record(), to: media.path)
        XCTAssertEqual(text, record().syncedLyrics)
        XCTAssertEqual(service.store.loadLyrics(for: media.path), text)
    }
    func testRemoteDownloadIsAssignedAndReadableAfterRepositoryAndAssociationReload() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "AssignedRemoteLyrics-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = directory.appendingPathComponent("associations.json")
        let associations = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: storage)
        let online = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Online"))
        let server = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Server"))
        let repository = FileLyricsRepository(associationRepository: associations, internetAttachments: online, serverAttachments: server)
        let service = LRCLIBAttachmentService(repository: repository, associations: associations, store: online, client: client(), automaticAllowed: { false }, serverStore: server, serverAllowed: { false })
        let remote = RemoteMediaIdentity(serverID: UUID(), songID: "persisted-download", coverID: "before")
        _ = try await service.attach(record(), to: remote.value)
        XCTAssertEqual(associations.getAssociatedLyricsFile(forMediaPath: remote.value), online.lyricsURL(for: remote.value)?.path)
        let restoredAssociations = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: storage)
        let restored = FileLyricsRepository(associationRepository: restoredAssociations, internetAttachments: online, serverAttachments: server)
        let changedCover = RemoteMediaIdentity(serverID: remote.serverID, songID: remote.songID, coverID: "after").value
        let text = try await restored.loadLyrics(forMediaPath: changedCover)
        let assigned = try await restored.assignedLyricsFilePath(forMediaPath: changedCover)
        XCTAssertEqual(text, record().text)
        XCTAssertEqual(assigned, online.lyricsURL(for: remote.value)?.path)
    }
    func testVisibleServerPreparationPersistsARealAssignedLyricsFile() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "AssignedServerLyrics-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let associations = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: directory.appendingPathComponent("associations.json"))
        let online = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Online")), server = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Server"))
        let repository = FileLyricsRepository(associationRepository: associations, internetAttachments: online, serverAttachments: server)
        let service = LRCLIBAttachmentService(repository: repository, associations: associations, store: online, client: client(allowed: false), automaticAllowed: { false }, serverStore: server, serverAllowed: { true }, serverLookup: { _ in "[00:01]Prepared from the server" })
        let item = MediaItem(id: RemoteMediaIdentity(serverID: UUID(), songID: "prepared-assignment").value, title: "Unique Server Song", artist: "Unique Server Artist", isVideo: false, durationMs: 1000)
        await service.prepareRemoteLyrics(for: [item])
        XCTAssertEqual(associations.getAssociatedLyricsFile(forMediaPath: item.id), server.lyricsURL(for: item.id)?.path)
        let text = try await repository.loadLyrics(forMediaPath: item.id)
        XCTAssertEqual(text, "[00:01]Prepared from the server")
    }
    func testAssignedInternetLyricsStillYieldToALaterLocalSidecar() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory, name: "Unique-\(UUID())")
        let suite = "AssignedLocalLyrics-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let associations = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: directory.appendingPathComponent("associations.json"))
        let online = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Online"))
        let repository = FileLyricsRepository(associationRepository: associations, internetAttachments: online)
        let service = LRCLIBAttachmentService(repository: repository, associations: associations, store: online, client: client())
        _ = try await service.attach(record(), to: media.path)
        XCTAssertNotNil(associations.getAssociatedLyricsFile(forMediaPath: media.path))
        let sidecar = media.deletingPathExtension().appendingPathExtension("srt")
        try Data("New device lyrics".utf8).write(to: sidecar)
        let text = try await repository.loadLyrics(forMediaPath: media.path)
        let assigned = try await repository.assignedLyricsFilePath(forMediaPath: media.path)
        XCTAssertEqual(text, "New device lyrics")
        XCTAssertEqual(assigned, sidecar.path)
    }
    func testEmptyDownloadedCacheCanBeRepairedByAttachingAgain() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory, name: "Repair-\(UUID())")
        let online = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Online"))
        _ = try online.save(record(), for: media.path)
        try Data(" \n".utf8).write(to: XCTUnwrap(online.lyricsURL(for: media.path)))
        XCTAssertNil(online.loadLyrics(for: media.path))
        let repository = FileLyricsRepository(associationRepository: LRCLIBAssociations(), internetAttachments: online)
        let service = LRCLIBAttachmentService(repository: repository, associations: LRCLIBAssociations(), store: online, client: client())
        let attached = try await service.attach(record(), to: media.path)
        XCTAssertEqual(attached, record().text)
        let reloaded = try await repository.loadLyrics(forMediaPath: media.path)
        XCTAssertEqual(reloaded, attached)
    }
    func testLocalSubtitleArrivingDuringAutomaticLookupIsNeverReplaced() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory)
        let sidecar = media.deletingPathExtension().appendingPathExtension("srt")
        LRCLIBFixtureProtocol.reset(callback: { try? Data("Arrived while searching".utf8).write(to: sidecar) })
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: .init(rootURL: directory.appendingPathComponent("Online")), client: client(), automaticAllowed: { true })
        do { _ = try await service.automaticLyrics(for: MediaItem(id: media.path, title: "Fixture Song", artist: "Fixture Artist", album: "Fixture Album", isVideo: false)); XCTFail("Expected preservation") }
        catch { XCTAssertEqual(error as? LRCLIBError, .localContentExists) }
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), "Arrived while searching")
        XCTAssertNil(service.store.lyricsURL(for: media.path))
    }
    func testAutomaticMissIsThrottledAndDisabledAutomaticMakesNoRequest() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory, name: "Missing Song")
        let item = MediaItem(id: media.path, title: "Missing Song", artist: "Fixture Artist", album: "Fixture Album", isVideo: false)
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: .init(rootURL: directory.appendingPathComponent("Online")), client: client(), automaticAllowed: { true }, protection: { _ in false })
        _ = try await service.automaticLyrics(for: item); _ = try await service.automaticLyrics(for: item)
        XCTAssertEqual(LRCLIBFixtureProtocol.requests().count, 2)
        LRCLIBFixtureProtocol.reset()
        let disabled = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), client: client(), automaticAllowed: { false })
        _ = try await disabled.automaticLyrics(for: item)
        XCTAssertTrue(LRCLIBFixtureProtocol.requests().isEmpty)
    }
    func testEmbeddedLyricsBlockAttachment() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory)
        let output = directory.appendingPathComponent("Embedded.m4a")
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: media), presetName: AVAssetExportPresetAppleM4A))
        let metadata = AVMutableMetadataItem()
        metadata.identifier = .iTunesMetadataLyrics
        metadata.value = "Local embedded lyric text" as NSString
        metadata.dataType = kCMMetadataBaseDataType_UTF8 as String
        exporter.metadata = [metadata]; exporter.outputURL = output; exporter.outputFileType = .m4a
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in exporter.exportAsynchronously { continuation.resume() } }
        XCTAssertEqual(exporter.status, .completed)
        let embedded = try await AVURLAsset(url: output).loadMetadata(for: .iTunesMetadata)
        XCTAssertTrue(embedded.contains { $0.identifier == .iTunesMetadataLyrics }, "The exported fixture must contain an actual embedded lyrics tag: \(embedded.map { $0.identifier?.rawValue ?? String(describing: $0.key) })")
        let protected = try await DeviceLyricProtection.hasLocalContent(path: output.path, associations: LRCLIBAssociations(), repository: LRCLIBLocalRepository())
        XCTAssertTrue(protected)
    }
    func testRemoteSongUsesMetadataWithoutOpeningAnAudioFile() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: .init(rootURL: directory), client: client(), automaticAllowed: { true })
        let identity = RemoteMediaIdentity(serverID: UUID(), songID: "remote-song").value
        let item = MediaItem(id: identity, title: "Fixture Song", artist: "Fixture Artist", album: "Fixture Album", isVideo: false, durationMs: 1000)
        let text = try await service.automaticLyrics(for: item)
        XCTAssertEqual(text, record().syncedLyrics)
        XCTAssertEqual(LRCLIBFixtureProtocol.requests().count, 1)
        let saved = await service.savedLyrics(for: identity)
        XCTAssertEqual(saved, text)
    }

    func testRemoteAssignedLyricsUseStableOpaqueIdentityAfterReload() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RemoteLyricAssociations-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = RemoteMediaIdentity(serverID: UUID(), songID: "folder/song+with spaces", coverID: "old-cover")
        let identity = remote.value
        let file = directory.appendingPathComponent("mine.lrc")
        try Data("[00:01]My attached lyrics".utf8).write(to: file)
        let location = directory.appendingPathComponent("associations.json")
        let first = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: location)
        try await first.setAssociatedLyricsFile(file.path, forMediaPath: identity)
        let restored = UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: location)
        XCTAssertEqual(restored.getAssociatedLyricsFile(forMediaPath: identity), file.path)
        let updated = RemoteMediaIdentity(serverID: remote.serverID, songID: remote.songID, coverID: "new-cover").value
        XCTAssertEqual(restored.getAssociatedLyricsFile(forMediaPath: updated), file.path)
        let repository = FileLyricsRepository(associationRepository: restored)
        let text = try await repository.loadLyrics(for: MediaItem(id: identity, title: "Song", artist: "Artist", isVideo: false))
        XCTAssertEqual(text, "[00:01]My attached lyrics")
        let data = try Data(contentsOf: location)
        let keys = try JSONDecoder().decode([String: String].self, from: data).keys
        XCTAssertEqual(Array(keys), [remote.lyricsIdentity])
    }

    func testRemoteMetadataMatchesDeviceLyricsTagsAndRejectsAnotherArtist() async throws {
        let title = "RemoteTag-\(UUID())", artist = "Test artist"
        let directory = try LyricsManagedStorage.ensureLyricsDirectoryExists()
        let tagged = directory.appendingPathComponent("RemoteTags-\(UUID()).lrc")
        let wrong = directory.appendingPathComponent("WrongRemoteTags-\(UUID()).lrc")
        defer { try? FileManager.default.removeItem(at: tagged); try? FileManager.default.removeItem(at: wrong) }
        try Data("[ti:\(title)]\n[ar:\(artist)]\n[00:01]Device tag match".utf8).write(to: tagged)
        try Data("[ti:\(title)]\n[ar:Another artist]\n[00:01]Wrong version".utf8).write(to: wrong)
        let repository = FileLyricsRepository()
        let item = MediaItem(id: RemoteMediaIdentity(serverID: UUID(), songID: "opaque").value, title: title, artist: artist, isVideo: false)
        let text = try await repository.loadLyrics(for: item)
        XCTAssertTrue(text?.contains("Device tag match") == true)
        var different = item; different.artist = "Unknown third artist"
        let absent = try await repository.loadLyrics(for: different)
        XCTAssertNil(absent)
    }

    func testServerLyricsPrecedeLRCLIBAndRemainAvailableOffline() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let online = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("LRCLIB"))
        let server = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Server"))
        let item = MediaItem(id: RemoteMediaIdentity(serverID: UUID(), songID: "own-server-song").value, title: "Fixture Song", artist: "Fixture Artist", isVideo: false, durationMs: 1000)
        _ = try online.save(record(), for: item.id)
        var requests = 0
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: online, client: client(), automaticAllowed: { true }, serverStore: server, serverAllowed: { true }, serverLookup: { _ in requests += 1; return "[00:01]My server lyrics" })
        let text = try await service.resolveLyrics(for: item)
        XCTAssertEqual(text, "[00:01]My server lyrics")
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(LRCLIBFixtureProtocol.requests().isEmpty)
        let offline = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: online, client: client(allowed: false), automaticAllowed: { false }, serverStore: server, serverAllowed: { false }, serverLookup: { _ in XCTFail("Offline server access"); return nil })
        let cached = try await offline.resolveLyrics(for: item)
        XCTAssertEqual(cached, text)
    }

    func testDeviceLyricsSkipBothServerAndLRCLIB() async throws {
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository("My device lyrics"), associations: LRCLIBAssociations(), client: client(), automaticAllowed: { true }, serverAllowed: { true }, serverLookup: { _ in XCTFail("Device lyrics have priority"); return nil })
        let item = MediaItem(id: RemoteMediaIdentity(serverID: UUID(), songID: "device-priority").value, title: "Fixture Song", artist: "Fixture Artist", isVideo: false, durationMs: 1000)
        let text = try await service.resolveLyrics(for: item)
        XCTAssertEqual(text, "My device lyrics")
        XCTAssertTrue(LRCLIBFixtureProtocol.requests().isEmpty)
    }

    func testManualRemoteAttachmentWorksWithAutomaticLookupDisabled() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let online = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("LRCLIB"))
        let remote = RemoteMediaIdentity(serverID: UUID(), songID: "manual-song", coverID: "first-cover")
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: online, client: client(), automaticAllowed: { false }, serverStore: .init(rootURL: directory.appendingPathComponent("Server")), serverAllowed: { false })
        let text = try await service.attach(record(), to: remote.value)
        XCTAssertEqual(text, record().syncedLyrics)
        let changedCover = RemoteMediaIdentity(serverID: remote.serverID, songID: remote.songID, coverID: "second-cover")
        let restored = await service.savedLyrics(for: changedCover.value)
        XCTAssertEqual(restored, text)
    }

    func testAttachingThroughAnotherCoverIdentityRefreshesCurrentRemoteSong() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let remote = RemoteMediaIdentity(serverID: UUID(), songID: "playing-song", coverID: "details-cover")
        let current = RemoteMediaIdentity(serverID: remote.serverID, songID: remote.songID, coverID: "player-cover")
        let repository = LRCLIBLocalRepository()
        let internet = LRCLIBAttachmentService(repository: repository, associations: LRCLIBAssociations(), store: .init(rootURL: directory.appendingPathComponent("LRCLIB")), client: client(), automaticAllowed: { false }, serverStore: .init(rootURL: directory.appendingPathComponent("Server")), serverAllowed: { false })
        let playback = PlaybackStore(), service = InMemoryPlaybackService(store: playback)
        let vm = NowPlayingViewModel(playbackStore: playback, playbackService: service, lyricsRepository: repository, internetLyrics: internet)
        await service.setQueue([MediaItem(id: current.value, title: "Fixture Song", artist: "Fixture Artist", isVideo: false, durationMs: 1000)], startAt: 0)
        for _ in 0..<100 where vm.item == nil || vm.lyricsLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(vm.lyricsText)
        _ = try await internet.attach(record(), to: remote.value)
        for _ in 0..<100 where vm.lyricsText == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.lyricsText, "An original test line")
    }

    func testPreparationBatchesAdvancePastAlreadyProcessedRows() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let serverID = UUID()
        let items = (0..<25).map { MediaItem(id: RemoteMediaIdentity(serverID: serverID, songID: "song-\($0)").value, title: "Song \($0)", artist: "Artist", isVideo: false, durationMs: 1000) }
        var lookedUp = Set<String>()
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: .init(rootURL: directory.appendingPathComponent("LRCLIB")), client: client(allowed: false), automaticAllowed: { false }, serverStore: .init(rootURL: directory.appendingPathComponent("Server")), serverAllowed: { true }, serverLookup: { item in lookedUp.insert(item.id); return nil })
        await service.prepareRemoteLyrics(for: items)
        XCTAssertEqual(lookedUp.count, 20)
        await service.prepareRemoteLyrics(for: items)
        XCTAssertEqual(lookedUp.count, 25)
        await service.prepareRemoteLyrics(for: items)
        XCTAssertEqual(lookedUp.count, 25)
        XCTAssertTrue(LRCLIBFixtureProtocol.requests().isEmpty)
    }

    func testInternetPreferenceChangeDoesNotCancelLocalLyricLoading() async throws {
        let oldInternet = OnlineAccessStore.shared.masterEnabled
        let oldAutomatic = OnlineAccessStore.shared.automaticLyricsEnabled
        OnlineAccessStore.shared.masterEnabled = false; OnlineAccessStore.shared.automaticLyricsEnabled = false
        defer { OnlineAccessStore.shared.masterEnabled = oldInternet; OnlineAccessStore.shared.automaticLyricsEnabled = oldAutomatic }
        let playback = PlaybackStore(); let service = InMemoryPlaybackService(store: playback)
        let local = DelayedLocalLyrics()
        let internet = LRCLIBAttachmentService(repository: local, associations: LRCLIBAssociations(), client: client(), automaticAllowed: { false })
        let vm = NowPlayingViewModel(playbackStore: playback, playbackService: service, lyricsRepository: local, internetLyrics: internet)
        await service.setQueue([MediaItem(id: "/fixture/local.wav", title: "Local", isVideo: false)], startAt: 0)
        try await Task.sleep(nanoseconds: 30_000_000)
        OnlineAccessStore.shared.masterEnabled = true
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(vm.lyricsText, "Local lyrics survive permission changes")
    }

    func testDisablingAutomaticDuringLookupDoesNotBlockALaterEnabledRetry() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let media = try audio(directory)
        var enabled = true; var checks = 0
        let service = LRCLIBAttachmentService(repository: LRCLIBLocalRepository(), associations: LRCLIBAssociations(), store: .init(rootURL: directory.appendingPathComponent("Online")), client: client(), automaticAllowed: { enabled }, protection: { _ in checks += 1; if checks == 2 { enabled = false }; return false })
        let item = MediaItem(id: media.path, title: "Fixture Song", artist: "Fixture Artist", album: "Fixture Album", isVideo: false)
        do { _ = try await service.automaticLyrics(for: item); XCTFail("Expected canceled attachment") } catch is CancellationError {} catch { XCTFail(error.localizedDescription) }
        XCTAssertNil(service.store.lyricsURL(for: media.path))
        enabled = true
        let result = try await service.automaticLyrics(for: item)
        XCTAssertEqual(result, record().syncedLyrics)
        XCTAssertEqual(LRCLIBFixtureProtocol.requests().count, 2)
    }

    func testPolicyCancellationClearsLoadingAndAllowsRefresh() async throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        let local = LRCLIBLocalRepository()
        var enabled = true; var checks = 0
        let internet = LRCLIBAttachmentService(repository: local, associations: LRCLIBAssociations(), store: .init(rootURL: directory), client: client(), automaticAllowed: { enabled }, protection: { _ in
            checks += 1
            if checks == 2 { enabled = false }
            return false
        })
        let playback = PlaybackStore(); let playbackService = InMemoryPlaybackService(store: playback)
        let vm = NowPlayingViewModel(playbackStore: playback, playbackService: playbackService, lyricsRepository: local, internetLyrics: internet)
        let identity = RemoteMediaIdentity(serverID: UUID(), songID: "policy-cancellation").value
        await playbackService.setQueue([MediaItem(id: identity, title: "Fixture Song", artist: "Fixture Artist", album: "Fixture Album", isVideo: false, durationMs: 1000)], startAt: 0)
        for _ in 0..<100 where checks < 2 || vm.lyricsLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(checks, 2)
        XCTAssertFalse(vm.lyricsLoading)
        XCTAssertNil(vm.lyricsText)
        enabled = true; vm.refreshLyrics()
        for _ in 0..<100 where vm.lyricsText == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.lyricsText, "An original test line")
        XCTAssertFalse(vm.lyricsLoading)
    }

}
