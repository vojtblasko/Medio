import XCTest
import AVFoundation
@preconcurrency import Network
@testable import Medio

private final class MemoryServerCredentials: ServerCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    func read(_ id: UUID) throws -> String? { lock.lock(); defer { lock.unlock() }; return values[id] }
    func write(_ value: String, id: UUID) throws { lock.lock(); defer { lock.unlock() }; values[id] = value }
    func remove(_ id: UUID) throws { lock.lock(); defer { lock.unlock() }; values[id] = nil }
}

private struct BackgroundLyricsEmptyRepository: LyricsRepository {
    func loadLyrics(forMediaPath path: String) async throws -> String? { nil }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {}
    func deleteLyrics(forMediaPath path: String) async throws {}
}
private actor AnalysisCallCounter {
    var value = 0
    func increment() { value += 1 }
}
private actor CatalogRequestControl {
    private var allowed = true
    private var delayNext = false
    func deny() { allowed = false }
    func delayOneRequest() { delayNext = true }
    func accessAllowed() async -> Bool {
        if delayNext { delayNext = false; try? await Task.sleep(nanoseconds: 200_000_000) }
        return allowed
    }
}
private final class CatalogFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let query = Dictionary(parts.queryItems!.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        if url.path.contains("stream") {
            let valid = query["apiKey"] == "analysis-fixture-key" && query["format"] == "mp3" && query["maxBitRate"] == "128"
            let bytes = Self.analysisWave
            let mime = query["id"] == "html" ? "text/html" : "audio/wav"
            var headers = ["Content-Type": mime]
            if query["id"] != "unknown-length" { headers["Content-Length"] = String(bytes.count) }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: valid ? 200 : 401, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var response: [String: Any] = ["status": "ok"]
        let offset = Int(query["songOffset"] ?? query["offset"] ?? "0") ?? 0
        let count = min(101, Int(query["songCount"] ?? query["size"] ?? "0") ?? 0)
        if query["query"] == "denied" { response = ["status": "failed", "error": ["code": 40, "message": "secret reflected by a bad server"]] }
        else if let code = ["missing": 70, "blocked": 50, "auth-method": 42, "failure": 0][query["query"] ?? ""] { response = ["status": "failed", "error": ["code": code]] }
        else if url.path.contains("getMusicFolders") {
            if url.path.contains("without-folders") || url.path.contains("virtual") { response = ["status": "failed", "error": ["code": 20]] }
            else if url.path.contains("single-root") { response["musicFolders"] = ["musicFolder": [["id": 1, "name": "Redundant Root"]]] }
            else { response["musicFolders"] = ["musicFolder": [["id": 1, "name": "Music"], ["id": "second", "name": "Concerts"]]] }
        } else if url.path.contains("getIndexes") {
            if url.path.contains("virtual") { response = ["status": "failed", "error": ["code": 20]] }
            else { response["indexes"] = ["index": [["name": "F", "artist": [["id": "folder/with+special?", "name": "Folder"]]]],
                                   "shortcut": [["id": "folder/with+special?", "name": "Folder"]],
                                   "child": [["id": "loose-song", "title": "Loose Song", "isDir": false]]] }
        } else if url.path.contains("getMusicDirectory") {
            if query["id"] == "missing" { response = ["status": "failed", "error": ["code": 70]] }
            else {
                let tracks: [[String: Any]] = (0..<250).map { ["id": "directory-song-\($0)", "title": "Track \($0)", "isDir": false, "coverArt": "original-cover"] }
                response["directory"] = ["child": [["id": "nested", "title": "Nested Folder", "isDir": true],
                                                    ["id": "movie", "title": "Movie", "isVideo": true]] + tracks]
            }
        } else if url.path.contains("search3") {
            if url.path.contains("physical-paths") {
                response["searchResult3"] = ["song": (offset..<min(253, offset + count)).map { number -> [String: Any] in
                    let path = number < 125 ? "Music/\(number).mp3" : (number < 250 ? "Spotdl/Disc A/\(number).flac" : "Music/Singles/\(number).m4a")
                    return ["id": "physical-\(number)", "title": "Track \(number)", "album": "Track \(number)", "path": (url.path.contains("absolute-paths") ? "/srv/audio/" : "") + path]
                }]
            } else {
            let start = url.path.contains("repeat-page") ? 0 : (url.path.contains("overlap") && offset > 0 ? offset - 1 : offset)
            let limit = url.path.contains("automatic-small") ? 205 : 2_000_000
            let rows: [[String: Any]] = (start..<min(limit, start + count)).map { number in
                var row: [String: Any] = ["id": "song-\(number)", "title": "Song \(number)", "artist": "Fixture Artist"]
                if url.path.contains("automatic-small") { row["duration"] = 1 }
                return row
            }
            response["searchResult3"] = ["song": rows]
            }
        } else if url.path.contains("getAlbumList2") {
            response["albumList2"] = ["album": (offset..<offset+count).map { ["id": "album-\($0)", "name": "Album \($0)"] }]
        } else if url.path.contains("getArtist") {
            if query["id"] == "missing" { response = ["status": "failed", "error": ["code": 70]] }
            else if query["id"] == "counted" { response["artist"] = ["album": (0..<10).map { ["id": "counted-album-\($0)", "name": "Album \($0)", "songCount": 12] }] }
            else { response["artist"] = ["album": (0..<250).map { ["id": "artist-album-\($0)", "name": "Artist Album \($0)"] }] }
        } else if url.path.contains("getAlbum") {
            if query["id"] == "missing" { response = ["status": "failed", "error": ["code": 70]] }
            else if query["id"]?.hasPrefix("counted-album-") == true {
                let number = Int(query["id"]!.split(separator: "-").last!)!
                response["album"] = ["song": (0..<12).map { ["id": "counted-song-\(number * 12 + $0)", "title": "Track \(number * 12 + $0)", "track": $0 + 1, "discNumber": 1] }]
            } else { response["album"] = ["song": (0..<250).map { ["id": "album-song-\($0)", "title": "Track \($0)"] }] }
        } else if url.path.contains("getLyricsBySongId") {
            if query["id"] == "legacy" || query["id"] == "metadata" { response = ["status": "failed", "error": ["code": 20]] }
            else if query["id"] == "denied" { response = ["status": "failed", "error": ["code": 40]] }
            else if query["id"] == "synced" {
                response["lyricsList"] = ["structuredLyrics": [["synced": false, "line": [["value": "Plain alternative"]]],
                                                               ["synced": true, "offset": 100, "line": [["start": 1000, "value": "Server line"], ["start": 2500, "value": "Next line"]]]]]
            } else { response["lyricsList"] = ["structuredLyrics": []] }
        } else if url.path.contains("getLyrics") {
            response["lyrics"] = ["value": ["Legacy": "[00:01.00]Legacy text", "Analyzed Song": "Enriched metadata lyrics"][query["title"] ?? ""] ?? ""]
        } else if url.path.contains("getSong") {
            response["song"] = ["id": query["id"] ?? "metadata", "title": "Analyzed Song", "artist": "Server Artist", "album": "Server Album",
                                "track": 4, "discNumber": 2, "duration": 199, "genre": "Rock", "bpm": 128.5,
                                "isrc": ["USABC2400001"], "moods": ["Happy"], "genres": [["name": "Alternative"]]]
        }
        if url.path.contains("navidrome") { response["type"] = "navidrome" }
        let bytes = try! JSONSerialization.data(withJSONObject: ["subsonic-response": response])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    private static let analysisWave: Data = {
        let count = 32_000
        var data = Data()
        func number(_ value: Int, _ bytes: Int) {
            for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) }
        }
        data.append(Data("RIFF".utf8)); number(36 + count * 2, 4)
        data.append(Data("WAVEfmt ".utf8)); number(16, 4); number(1, 2); number(1, 2)
        number(8000, 4); number(16000, 4); number(2, 2); number(16, 2)
        data.append(Data("data".utf8)); number(count * 2, 4)
        for index in 0..<count { number(Int(sin(Double(index) * .pi / 20) * 8000), 2) }
        return data
    }()
    override func stopLoading() {}
}

@MainActor
final class ExternalSourceTests: XCTestCase {
    func testServerMoviesPreserveVideoIdentityThroughDirectoryAndPlayback() throws {
        let record = try JSONDecoder().decode(SubsonicRecord.self, from: Data(#"{"id":"movie","title":"Movie","isVideo":true,"suffix":"mkv","path":"Movies/Movie.mkv","contentType":"video/x-matroska"}"#.utf8))
        let item = record.catalogItem
        let id = UUID()
        XCTAssertTrue(item.mediaItem(serverID: id).isVideo)
        XCTAssertEqual(item.collectionFileInfo(serverID: id).fileType, .video)
        XCTAssertEqual(RemoteDirectoryItem(id: "movie", title: "Movie", song: item).fileInfo(serverID: id).fileType, .video)
    }

    func testUnifiedCollectionsMergeSourceCopiesButKeepAlbumsByDifferentArtists() {
        let song = FileInfo(id: "/device/song.mp3", isDirectory: false, displayName: "Song", author: "Mara Ellis", album: "Midnight Drive", durationMs: 180000)
        let server = UUID()
        let entries: [LibraryDisplayEntry] = [.artist(ShadowArtist(name: "Mara Ellis", songs: [song])),
            .remote(UnifiedRemoteEntry(serverID: server, kind: .artists, item: RemoteCatalogItem(id: "a", title: "MARA ELLIS"))),
            .album(ShadowAlbum(name: "Midnight Drive", songs: [song])),
            .remote(UnifiedRemoteEntry(serverID: server, kind: .albums, item: RemoteCatalogItem(id: "b", title: "Midnight Drive", artist: "Mara Ellis"))),
            .remote(UnifiedRemoteEntry(serverID: server, kind: .albums, item: RemoteCatalogItem(id: "c", title: "Midnight Drive", artist: "Someone Else")))]
        XCTAssertEqual(LibraryDisplayEntry.unified(entries).count, 3)
        var remote = song
        remote = FileInfo(id: RemoteMediaIdentity(serverID: server, songID: "song").value, isDirectory: false, displayName: song.displayName, author: song.author, album: song.album, durationMs: 181000)
        let result = MusicIdentity.uniqueSongs([song, remote])
        XCTAssertEqual(result.map(\.id), [song.id], "Prefer device playback for the same recording")
    }

    func testServerRadioUsesArtistEvidenceWhenMeasurementsAreUnavailable() {
        let id = UUID()
        let seed = RemoteCatalogItem(id: "seed", title: "Seed", artist: "Artist").collectionFileInfo(serverID: id)
        let other = RemoteCatalogItem(id: "other", title: "Other", artist: "Artist").collectionFileInfo(serverID: id)
        let unknown = RemoteCatalogItem(id: "unknown", title: "Unknown").collectionFileInfo(serverID: id)
        XCTAssertEqual(SimilarMusicRadio.rank(seed: seed, seedProfile: MusicCategorization(), songs: [seed, other, unknown], profiles: [:]).map(\.id), [other.id])
        XCTAssertEqual(SimilarMusicRadio.rank(seed: seed, seedProfile: MusicCategorization(), songs: [unknown], profiles: [:], recommended: [RemoteMediaIdentity(unknown.id)!.lyricsIdentity]).map(\.id), [unknown.id])
    }

    func testStorageSettingsOwnSourcesAndLockScreenArtworkDefaultsOn() {
        XCTAssertTrue(SettingsCategory.storage.matches("device library"))
        XCTAssertTrue(SettingsCategory.storage.matches("servers"))
        XCTAssertFalse(SettingsCategory.library.matches("servers"))
        XCTAssertTrue(SettingsCategory.lyrics.matches("translation"))
        let suite = "ArtworkSettings-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(LockScreenArtworkPreferences.isEnabled(defaults: defaults))
        defaults.set(false, forKey: "medio.lockScreen.artworkEnabled")
        XCTAssertFalse(LockScreenArtworkPreferences.isEnabled(defaults: defaults))
    }

    func testRemoteFolderRoutePreservesRealDirectoryAndStableIdentity() {
        let id = UUID()
        let route = RemoteFolderReference(serverID: id, title: "Music / Jazz", location: .path(folderID: "root", path: "Music/Jazz"))
        XCTAssertEqual(route.path, route.path)
        let restored = RemoteFolderReference(route.path)
        XCTAssertEqual(restored?.serverID, id)
        XCTAssertEqual(restored?.title, route.title)
        XCTAssertEqual(restored?.location, route.location)
        XCTAssertNil(RemoteFolderReference("/device/folder"))
    }

    @MainActor
    func testServerRadioPlaylistRetainsTracksWithoutDeviceLibraryEntries() throws {
        let serverID = UUID()
        let song = RemoteCatalogItem(id: UUID().uuidString, title: "Server Radio Seed", artist: "Artist", genre: "Jazz").collectionFileInfo(serverID: serverID)
        defer { UserDefaults.standard.removeObject(forKey: "medio.collection.remote." + song.id) }
        let store = CollectionStore.shared
        let id = store.create(name: "Server Radio Test", songs: [song], radio: true, temporary: true)
        defer { store.delete(id) }
        let restored = store.songs(in: id, library: [])
        XCTAssertEqual(restored.map(\.id), [song.id])
        XCTAssertEqual(restored.first?.genre, "Jazz")
        XCTAssertEqual(restored.first?.author, "Artist")
    }

    private func server() -> ExternalServer { ExternalServer(nickname: "My Server", address: "https://music.example.invalid/prefix", username: "listener") }
    private func fixtureClient(accessAllowed: @escaping @Sendable () async -> Bool = { true }) -> OpenSubsonicClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CatalogFixtureProtocol.self]
        return OpenSubsonicClient(session: URLSession(configuration: config), accessAllowed: accessAllowed)
    }
    private func store() -> (ExternalSourceStore, UserDefaults, String) {
        let suite = "Medio.ExternalSourceTests.\(UUID())"; let defaults = UserDefaults(suiteName: suite)!
        return (ExternalSourceStore(defaults: defaults, credentials: MemoryServerCredentials()), defaults, suite)
    }
    func testNoServersAreAddedAutomaticallyAndDeviceIsDefault() {
        let (store, defaults, suite) = store(); defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(store.useDeviceLibrary); XCTAssertTrue(store.servers.isEmpty)
    }
    func testAutomaticLyricsWalksAllServerPagesWithoutVisibleRowsAndResumesItsCursor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var source = server(); source.address += "/automatic-small"
        let connection = ServerConnection(server: source, secret: "secret")
        let store = LRCLIBAttachmentStore(rootURL: directory.appendingPathComponent("Server"))
        var requests = 0
        let suite = "AutomaticLyrics-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = LRCLIBAttachmentService(repository: BackgroundLyricsEmptyRepository(), associations: UserDefaultsLyricsFileAssociationRepository(defaults: defaults, storageURL: directory.appendingPathComponent("associations.json")), automaticAllowed: { true }, serverStore: store, serverAllowed: { true }, serverLookup: { _ in
            requests += 1
            if requests == 1 { try await Task.sleep(nanoseconds: 80_000_000) }
            return "[00:00]Prepared without opening a row"
        })
        let preparation = AutomaticLyricsPreparation(service: service, client: fixtureClient())
        preparation.update(local: [], connections: [connection], enabled: true)
        for _ in 0..<200 where requests == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        preparation.update(local: [], connections: [connection], enabled: false)
        for _ in 0..<200 where preparation.running { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(requests, 1, "A paused producer must finish only the attachment already started")
        preparation.update(local: [], connections: [connection], enabled: true)
        for _ in 0..<1500 where preparation.running { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(preparation.checked, 205)
        XCTAssertEqual(requests, 205, "Resume must keep its cursor rather than repeating the first page")
        let last = RemoteMediaIdentity(serverID: source.id, songID: "song-204").value
        XCTAssertNotNil(store.loadLyrics(for: last))
    }
    func testServerRootUsesMusicFoldersWithNumericAndStringIDs() async throws {
        let result = try await fixtureClient().directory(connection: .init(server: server(), secret: "secret"))
        XCTAssertEqual(result.items.map(\.title), ["Music", "Concerts"])
        XCTAssertEqual(result.items.map(\.location), [.musicFolder("1"), .musicFolder("second")])
        XCTAssertTrue(result.items.allSatisfy(\.isDirectory))
        XCTAssertFalse(result.hasNext)
    }
    func testSoleServerMusicRootOpensDirectlyAndSearchesItsContents() async throws {
        var single = server(); single.address += "/single-root"
        let connection = ServerConnection(server: single, secret: "secret")
        let root = try await fixtureClient().directory(connection: connection)
        XCTAssertEqual(root.items.first?.title, "Folder")
        XCTAssertFalse(root.items.contains { $0.title == "Redundant Root" })
        let result = try await fixtureClient().directory(connection: connection, query: "Loose Song")
        XCTAssertEqual(result.items.map(\.title), ["Loose Song"])
    }
    func testUnsupportedFilesystemWithoutPathsShowsFilesInsteadOfInventingAlbumFolders() async throws {
        var virtual = server(); virtual.address += "/virtual"
        let connection = ServerConnection(server: virtual, secret: "secret")
        let result = try await fixtureClient().directory(connection: connection)
        XCTAssertEqual(result.items.count, 100)
        XCTAssertEqual(result.items.first?.song?.id, "song-0")
        XCTAssertTrue(result.items.allSatisfy { !$0.isDirectory })
        XCTAssertTrue(result.hasNext)
    }
    func testActualPathsReplaceSimulatedArtistAlbumFoldersAndIncludeEveryCatalogPage() async throws {
        var physical = server(); physical.address += "/single-root/physical-paths"
        let connection = ServerConnection(server: physical, secret: "secret"), client = fixtureClient()
        let root = try await client.directory(connection: connection)
        XCTAssertEqual(root.items.map(\.title), ["Music", "Spotdl"])
        XCTAssertEqual(root.items.map(\.location), [.path(folderID: "1", path: "Music"), .path(folderID: "1", path: "Spotdl")])
        let music = try await client.directory(connection: connection, location: .path(folderID: "1", path: "Music"))
        XCTAssertEqual(music.items.first?.title, "Singles")
        XCTAssertEqual(music.items.filter(\.isDirectory).count, 1)
        XCTAssertTrue(music.hasNext)
        let continuation = try await client.directory(connection: connection, location: .path(folderID: "1", path: "Music"), page: 1)
        XCTAssertEqual(music.items.count + continuation.items.count, 126)
        let singles = try await client.directory(connection: connection, location: .path(folderID: "1", path: "Music/Singles"))
        XCTAssertEqual(singles.items.compactMap { $0.song?.id }, ["physical-250", "physical-251", "physical-252"])
        let spotdl = try await client.directory(connection: connection, location: .path(folderID: "1", path: "Spotdl"))
        XCTAssertEqual(spotdl.items.map(\.title), ["Disc A"])
        let disc = try await client.directory(connection: connection, location: .path(folderID: "1", path: "Spotdl/Disc A"), query: "Track 249")
        XCTAssertEqual(disc.items.compactMap { $0.song?.id }, ["physical-249"])
    }
    func testNavidromeRealPathsHideTheHostPrefixAndRetainMusicAndSpotdl() async throws {
        var physical = server(); physical.address += "/single-root/physical-paths/navidrome/absolute-paths"
        let connection = ServerConnection(server: physical, secret: "secret"), client = fixtureClient()
        let root = try await client.directory(connection: connection)
        XCTAssertEqual(root.items.map(\.title), ["Music", "Spotdl"])
        let music = try XCTUnwrap(root.items.first?.location)
        let contents = try await client.directory(connection: connection, location: music)
        XCTAssertEqual(contents.items.filter(\.isDirectory).map(\.title), ["Singles"])
        XCTAssertFalse(contents.items.compactMap(\.song).isEmpty)
    }
    func testNavidromeGeneratedPathsRequireRealPathsInsteadOfShowingFakeFolders() async {
        var physical = server(); physical.address += "/single-root/physical-paths/navidrome"
        do {
            _ = try await fixtureClient().directory(connection: .init(server: physical, secret: "secret"))
            XCTFail("The server must expose real paths before claiming to mirror its filesystem")
        } catch { XCTAssertEqual(error as? ExternalServerError, .realPathsUnavailable) }
    }
    func testServerSongMetadataIncludesTrackOrderAndAnalysisTags() async throws {
        let item = try await fixtureClient().song(connection: .init(server: server(), secret: "secret"), id: "metadata")
        XCTAssertEqual(item.title, "Analyzed Song")
        XCTAssertEqual(item.trackNumber, 4)
        XCTAssertEqual(item.discNumber, 2)
        XCTAssertEqual(item.musicDetails?["bpm"], "128.5")
        XCTAssertEqual(item.musicDetails?["isrc"], "USABC2400001")
        XCTAssertEqual(item.musicDetails?["mood"], "Happy")
        XCTAssertEqual(item.genre, "Alternative, Rock")
        XCTAssertEqual(RemoteMediaIdentity(item.mediaItem(serverID: UUID()).id)?.songID, "metadata")
    }
    func testRemoteCategoryEditsAndArtistIdentitySurviveArtworkChanges() throws {
        let suite = "Medio.RemoteCategoryIdentity.\(UUID())", serverID = UUID()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = RemoteMediaIdentity(serverID: serverID, songID: "song /+?", coverID: "cover-A").value
        let second = RemoteMediaIdentity(serverID: serverID, songID: "song /+?", coverID: "cover-B").value
        let store = MusicCategorizationStore(defaults: defaults)
        let profile = MusicCategorization(details: [MusicDetail(field: .tags, value: "Personal", source: .user)])
        try store.save(profile, path: first)
        store.registerArtist("Stable Artist", path: first)
        XCTAssertEqual(try store.load(second), profile)
        XCTAssertEqual(store.artist(for: second), "Stable Artist")
        var edited = profile
        edited.details.append(MusicDetail(field: .bpm, value: "123", source: .user))
        try store.save(edited, path: second)
        XCTAssertEqual(try store.load(first), edited)
        let anotherServer = RemoteMediaIdentity(serverID: UUID(), songID: "song /+?", coverID: "cover-A").value
        XCTAssertTrue(try store.load(anotherServer).details.isEmpty)
    }
    func testLegacyRemoteCategoryAndArtistKeysMigrateAcrossDifferentCovers() throws {
        let suite = "Medio.LegacyRemoteCategoryIdentity.\(UUID())", serverID = UUID()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = RemoteMediaIdentity(serverID: serverID, songID: "same-song", coverID: "old-cover").value
        let current = RemoteMediaIdentity(serverID: serverID, songID: "same-song", coverID: "new-cover").value
        let profile = MusicCategorization(details: [MusicDetail(field: .mood, value: "Calm", source: .user)])
        defaults.set(try JSONEncoder().encode(profile), forKey: "medio.music-categories.v1." + old)
        defaults.set("Legacy Artist", forKey: "medio.category-artist." + old)
        let store = MusicCategorizationStore(defaults: defaults)
        XCTAssertEqual(try store.load(current), profile)
        XCTAssertEqual(store.artist(for: current), "Legacy Artist")
        let canonical = RemoteMediaIdentity(serverID: serverID, songID: "same-song").value
        XCTAssertNotNil(defaults.data(forKey: "medio.music-categories.v1." + canonical))
        XCTAssertEqual(defaults.string(forKey: "medio.category-artist." + canonical), "Legacy Artist")
        var edited = profile
        edited.details[0].value = "Joyful"
        try store.save(edited, path: current)
        XCTAssertEqual(try store.load(old), edited, "Migrated legacy keys must not shadow later canonical edits")
    }
    func testVideoClassificationDoesNotRequireOptionalServerVideoFlag() throws {
        for ext in ["mkv", "avi", "webm", "mpeg", "wmv", "flv", "ts", "m2ts", "mov"] {
            let json = Data("{\"id\":\"film\",\"title\":\"Film\",\"suffix\":\"\(ext)\"}".utf8)
            let record = try JSONDecoder().decode(SubsonicRecord.self, from: json)
            XCTAssertTrue(record.catalogItem.mediaItem(serverID: UUID()).isVideo, ext)
        }
        XCTAssertFalse(RemoteMediaFormat.isVideo(extension: "flac", mime: "audio/flac", path: nil))
    }
    func testAudioFingerprintSurvivesTagChangesAndMigratesSavedMeasurements() {
        let id = RemoteMediaIdentity(serverID: UUID(), songID: "one").value
        var song = FileInfo(id: id, isDirectory: false, displayName: "Before", fileModificationDate: Date(timeIntervalSince1970: 123), fileSizeBytes: 456)
        let fingerprint = AudioMusicAnalysis.fingerprint(song)
        song.displayName = "After"; song.genre = "Rock"; song.musicDetails = ["bpm": "120"]
        XCTAssertEqual(AudioMusicAnalysis.fingerprint(song), fingerprint)
        let old = "server-audio-v2:" + ["Before", "", "", "", "", "0", "456", "123.0"].joined(separator: "\u{1f}")
        XCTAssertTrue(AudioMusicAnalysis.matchesFingerprint(old, fingerprint))
        song.fileSizeBytes = 789
        XCTAssertFalse(AudioMusicAnalysis.matchesFingerprint(old, AudioMusicAnalysis.fingerprint(song)))
    }
    func testRemotePreparationAnalyzesAudioAndCachesEstimatesWithoutReplacingUserValues() async throws {
        let suite = "Medio.RemotePreparation.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MusicCategorizationStore(defaults: defaults)
        let client = fixtureClient(), connection = ServerConnection(server: server(), secret: "secret")
        let identity = RemoteMediaIdentity(serverID: connection.server.id, songID: "metadata")
        let file = FileInfo(id: identity.value, isDirectory: false, displayName: "Unscanned Filename", typeIdentifier: "public.audio")
        let old = MusicCategorization(details: [MusicDetail(field: .bpm, value: "100", source: .user),
                                               MusicDetail(field: .tags, value: "Personal", source: .user),
                                               MusicDetail(field: .energy, value: "42", source: .app)],
                                      analysisFingerprint: "old-local-analysis", fileFingerprint: "old-file")
        try store.save(old, path: file.id)
        let analysisCalls = AnalysisCallCounter()
        let coordinator = MusicAnalysisCoordinator(categoryStore: store, remoteMetadata: { remote in
            XCTAssertEqual(remote.songID, "metadata")
            return try await client.song(connection: connection, id: remote.songID)
        }, analyzeAudio: { path in
            XCTAssertNotNil(RemoteMediaIdentity(path))
            await analysisCalls.increment()
            return [MusicDetail(field: .energy, value: "77", source: .app)]
        }, categoryLookupAllowed: { false })
        XCTAssertFalse(coordinator.hasSavedAnalysis(file), "Obsolete local-only markers are not completed server analysis")
        let profile = try await coordinator.prepare(file)
        XCTAssertEqual(profile.effective(.bpm)?.value, "100")
        XCTAssertEqual(profile.details.first { $0.field == .bpm && $0.source == .embedded }?.value, "128.5")
        XCTAssertEqual(profile.effective(.isrc)?.value, "USABC2400001")
        XCTAssertEqual(profile.effective(.genre)?.value, "Alternative, Rock")
        XCTAssertEqual(profile.effective(.tags)?.value, "Personal")
        XCTAssertEqual(profile.analysisFingerprint, profile.fileFingerprint)
        XCTAssertEqual(profile.effective(.energy)?.value, "77")
        XCTAssertTrue(profile.fileFingerprint?.hasPrefix("server-audio-v3:") == true)
        let repeated = try await coordinator.prepare(file)
        XCTAssertEqual(repeated, profile)
        let count = await analysisCalls.value
        XCTAssertEqual(count, 1, "Previously analyzed server audio must not be fetched again")
        XCTAssertEqual(try store.load(file.id), profile)
        let restarted = MusicAnalysisCoordinator(categoryStore: MusicCategorizationStore(defaults: defaults), remoteMetadata: { remote in
            try await client.song(connection: connection, id: remote.songID)
        }, analyzeAudio: { _ in XCTFail("Saved radio analysis must survive a new coordinator"); return [] }, categoryLookupAllowed: { false })
        XCTAssertTrue(restarted.hasSavedAnalysis(file))
        let restored = try await restarted.prepare(file)
        XCTAssertEqual(restored.analysisFingerprint, profile.analysisFingerprint)

        XCTAssertEqual(store.artist(for: file.id), "Server Artist")
    }
    func testAuthenticatedServerAudioBecomesReadableLocalFileForAnalysis() async throws {
        var server = server(); server.authentication = .apiKey
        let connection = ServerConnection(server: server, secret: "analysis-fixture-key")
        let url = try await fixtureClient().analysisAudioFile(connection: connection, songID: "audio")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(url.isFileURL)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 32_000)
        let details = try await AudioMusicAnalysis.analyze(path: url.path)
        XCTAssertNotNil(details.first { $0.field == .energy })
    }

    func testServerAnalysisRejectsDisabledAccessBadLoginAndNonAudioResponses() async throws {
        var server = server(); server.authentication = .apiKey
        let connection = ServerConnection(server: server, secret: "analysis-fixture-key")
        do {
            _ = try await fixtureClient(accessAllowed: { false }).analysisAudioFile(connection: connection, songID: "audio")
            XCTFail("Must honor internet permission")
        } catch { XCTAssertEqual(error as? ExternalServerError, .internetDisabled) }
        do {
            _ = try await fixtureClient().analysisAudioFile(connection: .init(server: server, secret: "wrong"), songID: "audio")
            XCTFail("Must authenticate audio fetching")
        } catch { XCTAssertEqual(error as? ExternalServerError, .authentication) }
        do {
            _ = try await fixtureClient().analysisAudioFile(connection: connection, songID: "html")
            XCTFail("An HTML page is not audio")
        } catch { XCTAssertEqual(error as? ExternalServerError, .audioUnavailable) }
    }

    func testServerAnalysisCapsKnownAndUnknownLengthTransfersAndCleansPartialFiles() async throws {
        var server = server(); server.authentication = .apiKey
        let connection = ServerConnection(server: server, secret: "analysis-fixture-key")
        let directory = FileManager.default.temporaryDirectory
        func files() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("medio-analysis-") })
        }
        let before = try files()
        for song in ["audio", "unknown-length"] {
            do {
                _ = try await fixtureClient().analysisAudioFile(connection: connection, songID: song, maximumBytes: 32)
                XCTFail("Transfer must be bounded")
            } catch { XCTAssertEqual(error as? ExternalServerError, .analysisTooLarge) }
        }
        XCTAssertEqual(try files(), before)
    }

    func testLibraryPrefersDeviceDuplicateEvenWhenServerRowArrivesFirstOrDurationIsUnknown() {
        let device = FileInfo(id: "/device/recording.mp3", isDirectory: false, displayName: "Song", author: "Artist", album: "Album")
        let remote = UnifiedRemoteEntry(serverID: UUID(), kind: .songs,
            item: RemoteCatalogItem(id: "song", title: "SONG", artist: "artist", album: "album", duration: 180))
        let rows = LibraryDisplayEntry.unified([.remote(remote), .song(device)])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.mediaItem?.id, device.id)
    }

    func testRadioPreparesSeedServerBeforeAnUnanalyzedLargeDeviceLibrary() {
        let server = UUID()
        let seed = FileInfo(id: RemoteMediaIdentity(serverID: server, songID: "seed", coverID: "cover").value,
                            isDirectory: false, displayName: "Seed", author: "Artist", album: "Album", typeIdentifier: "public.audio")
        let device = (0..<100).map { FileInfo(id: "/device/\($0).mp3", isDirectory: false, displayName: "Device \($0)") }
        let remote = (0..<3).map { FileInfo(id: RemoteMediaIdentity(serverID: server, songID: "song-\($0)").value,
                                           isDirectory: false, displayName: "Server \($0)", typeIdentifier: "public.audio") }
        let sameSeed = FileInfo(id: RemoteMediaIdentity(serverID: server, songID: "seed").value,
                               isDirectory: false, displayName: "Seed", typeIdentifier: "public.audio")
        let localSeed = FileInfo(id: "/device/seed.mp3", isDirectory: false, displayName: "Seed", author: "Artist", album: "Album")
        let result = SimilarMusicRadio.preparationCandidates(seed: seed, songs: device + [sameSeed, localSeed] + remote)
        XCTAssertEqual(result.count, 50)
        XCTAssertEqual(Array(result.prefix(3)).map(\.id), remote.map(\.id))
        XCTAssertFalse(result.contains { $0.id == sameSeed.id })
        XCTAssertFalse(result.contains { $0.id == localSeed.id }, "Another source's copy of the seed is not a new recommendation")
    }

    func testPlaybackResolvesOnlyAnAvailableMatchingDeviceRecording() {
        let device = FileInfo(id: "/device/recording.mp3", isDirectory: false, displayName: "Song", author: "Artist", album: "Album", durationMs: 180_000)
        let remote = MediaItem(id: RemoteMediaIdentity(serverID: UUID(), songID: "song").value,
            title: "song", artist: "ARTIST", album: "Album", isVideo: false, durationMs: 181_000)
        XCTAssertEqual(MusicIdentity.preferredPlaybackItem(remote, deviceSongs: [device], isAvailable: { _ in true }).id, device.id)
        XCTAssertEqual(MusicIdentity.preferredPlaybackItem(remote, deviceSongs: [device], isAvailable: { _ in false }).id, remote.id)
        var otherVersion = device; otherVersion.album = "Live Album"
        XCTAssertEqual(MusicIdentity.preferredPlaybackItem(remote, deviceSongs: [otherVersion], isAvailable: { _ in true }).id, remote.id)
        otherVersion = device; otherVersion.durationMs = 230_000
        XCTAssertEqual(MusicIdentity.preferredPlaybackItem(remote, deviceSongs: [otherVersion], isAvailable: { _ in true }).id, remote.id)
    }

    func testPlaybackOpensDeviceAudioWithoutContactingDisconnectedServer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        buffer.frameLength = 32_000
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let device = FileInfo(id: url.path, isDirectory: false, displayName: "Song", author: "Artist", album: "Album", durationMs: 4000)
        let remote = MediaItem(id: RemoteMediaIdentity(serverID: UUID(), songID: "disconnected").value,
            title: "Song", artist: "Artist", album: "Album", isVideo: false, durationMs: 4000)
        let service = AudioPlaybackService(deviceSongs: { [device] })
        await service.setQueue([remote], startAt: 0)
        let asset = try XCTUnwrap(service.videoPlayer.currentItem?.asset as? AVURLAsset)
        XCTAssertEqual(asset.url, url, "Playback must use the real file even when the server no longer exists")
    }

    func testServerLyricsPreferStructuredTimingAndApplyMillisecondOffset() async throws {
        let lyrics = try await fixtureClient().lyrics(connection: .init(server: server(), secret: "secret"), songID: "synced")
        XCTAssertEqual(lyrics, "[00:00.900]Server line\n[00:02.400]Next line")
    }
    func testServerLyricsSupportLegacyFallbackAndMetadataEnrichment() async throws {
        let connection = ServerConnection(server: server(), secret: "secret")
        let legacy = try await fixtureClient().lyrics(connection: connection, songID: "legacy", title: "Legacy", artist: "Singer")
        XCTAssertEqual(legacy, "[00:01.00]Legacy text")
        let enriched = try await fixtureClient().lyrics(connection: connection, songID: "metadata")
        XCTAssertEqual(enriched, "Enriched metadata lyrics")
        let missing = try await fixtureClient().lyrics(connection: connection, songID: "no-lyrics", title: "Missing")
        XCTAssertNil(missing)
    }
    func testServerLyricsPreserveAuthenticationFailure() async {
        do {
            _ = try await fixtureClient().lyrics(connection: .init(server: server(), secret: "secret"), songID: "denied", title: "Legacy")
            XCTFail("Expected authentication failure")
        } catch { XCTAssertEqual(error as? ExternalServerError, .authentication) }
    }
    func testArtistSongPagesUseAlbumCountsAndPreserveOriginalOrder() async throws {
        let connection = ServerConnection(server: server(), secret: "secret")
        let first = try await fixtureClient().artistSongs(connection: connection, artistID: "counted")
        XCTAssertEqual(first.items.count, 100)
        XCTAssertEqual(first.items.first?.id, "counted-song-0")
        XCTAssertTrue(first.hasNext)
        let last = try await fixtureClient().artistSongs(connection: connection, artistID: "counted", page: 1)
        XCTAssertEqual(last.items.count, 20)
        XCTAssertEqual(last.items.first?.id, "counted-song-100")
        XCTAssertEqual(last.items.first?.trackNumber, 5)
        XCTAssertFalse(last.hasNext)
    }
    func testMusicFolderIndexesKeepDirectoryIDsAndLooseTracks() async throws {
        let result = try await fixtureClient().directory(connection: .init(server: server(), secret: "secret"), location: .musicFolder("1"))
        XCTAssertEqual(result.items.count, 2, "Shortcut and indexed duplicates should be shown once")
        XCTAssertEqual(result.items.first?.location, .directory("folder/with+special?"))
        XCTAssertEqual(result.items.last?.song?.id, "loose-song")
        XCTAssertFalse(result.items.last?.isDirectory ?? true)
    }
    func testDirectoryPagesContainFoldersAndStablePlayableSongs() async throws {
        let connection = ServerConnection(server: server(), secret: "secret")
        let first = try await fixtureClient().directory(connection: connection, location: .directory("folder/with+special?"))
        XCTAssertEqual(first.items.count, 100)
        XCTAssertEqual(first.items.first?.location, .directory("nested"))
        XCTAssertTrue(first.hasNext)
        XCTAssertTrue(first.items.contains { $0.title == "Movie" && $0.song?.isVideo == true })
        let last = try await fixtureClient().directory(connection: connection, location: .directory("folder/with+special?"), page: 2)
        XCTAssertEqual(last.items.count, 52)
        XCTAssertEqual(last.items.last?.song?.id, "directory-song-249")
        XCTAssertFalse(last.hasNext)
        let song = try XCTUnwrap(last.items.last?.song)
        let identity = try XCTUnwrap(RemoteMediaIdentity(song.mediaItem(serverID: connection.server.id).id))
        XCTAssertEqual(identity.songID, "directory-song-249")
        XCTAssertEqual(identity.coverID, "original-cover")
    }
    func testDirectorySearchFiltersBeforePagingAndRootSupportsOlderServers() async throws {
        var old = server(); old.address += "/without-folders"
        let root = try await fixtureClient().directory(connection: .init(server: old, secret: "secret"))
        XCTAssertEqual(root.items.first?.location, .directory("folder/with+special?"))
        let match = try await fixtureClient().directory(connection: .init(server: server(), secret: "secret"), location: .directory("folder"), query: "Track 249")
        XCTAssertEqual(match.items.map(\.title), ["Track 249"])
        XCTAssertFalse(match.hasNext)
    }
    func testDirectoryProtocolErrorsArePreserved() async {
        do {
            _ = try await fixtureClient().directory(connection: .init(server: server(), secret: "secret"), location: .directory("missing"))
            XCTFail("Expected missing directory")
        } catch { XCTAssertEqual(error as? ExternalServerError, .notFound) }
    }
    func testContinuousLibraryAppendsOnlyTheRequestedCategoryAndKeepsEarlierRows() async {
        let connection = ServerConnection(server: server(), secret: "secret")
        let model = UnifiedLibraryModel()
        await model.load(connections: [connection], query: "", kind: .songs, client: fixtureClient())
        let originalIDs = model.entries.map(\.id)
        XCTAssertEqual(originalIDs.count, 100)
        XCTAssertTrue(model.hasMore(.songs))
        XCTAssertFalse(model.hasMore(.albums))
        await model.loadMore(.songs)
        XCTAssertEqual(model.entries.count, 200)
        XCTAssertEqual(Array(model.entries.prefix(100)).map(\.id), originalIDs)
        XCTAssertEqual(model.entries.last?.item.id, "song-199")
        XCTAssertEqual(Set(model.entries.map(\.id)).count, 200)
        XCTAssertTrue(model.entries.allSatisfy { $0.kind == .songs })
        XCTAssertFalse(model.loading)
    }
    func testContinuousLibraryNewQueryReplacesItsAppendCursor() async {
        let connection = ServerConnection(server: server(), secret: "secret")
        let model = UnifiedLibraryModel()
        await model.load(connections: [connection], query: "", kind: .songs, client: fixtureClient())
        await model.loadMore(.songs)
        await model.load(connections: [connection], query: "replacement", page: 7, kind: .songs, client: fixtureClient())
        await model.loadMore(.songs)
        XCTAssertEqual(model.entries.count, 200)
        XCTAssertEqual(model.entries.first?.item.id, "song-700")
        XCTAssertEqual(model.entries.last?.item.id, "song-899")
        XCTAssertFalse(model.entries.contains { $0.item.id == "song-0" })
    }
    func testRemoteCollectionFilesPreserveTrackNumbersAndAnalysisMetadata() async throws {
        let source = server()
        let remote = try await fixtureClient().song(connection: .init(server: source, secret: "secret"), id: "metadata")
        let file = remote.collectionFileInfo(serverID: source.id)
        XCTAssertEqual(file.trackNumber, "4")
        XCTAssertEqual(file.discNumber, "2")
        XCTAssertEqual(file.musicDetails?["bpm"], "128.5")
        XCTAssertEqual(file.fileType, .music)
        XCTAssertEqual(RemoteMediaIdentity(file.id)?.songID, "metadata")
    }
    func testUnifiedLibraryKeepsServersDistinctAndDeepPagesBounded() async {
        let first = ServerConnection(server: server(), secret: "first")
        let second = ServerConnection(server: server(), secret: "second")
        let model = UnifiedLibraryModel()
        await model.load(connections: [first, second], query: "", page: 19_999, client: fixtureClient())
        XCTAssertFalse(model.loading)
        XCTAssertTrue(model.errors.isEmpty)
        XCTAssertEqual(Set(model.entries.map(\.id)).count, model.entries.count)
        XCTAssertEqual(Set(model.entries.map(\.serverID)), [first.server.id, second.server.id])
        XCTAssertEqual(model.entries.filter { $0.kind == .songs }.count, 200)
        XCTAssertTrue(model.entries.contains { $0.item.id == "song-1999999" })
        XCTAssertLessThanOrEqual(model.entries.count, 600)
    }
    func testUnifiedLibraryReplacedSearchCannotClearTheNewPage() async throws {
        let connection = ServerConnection(server: server(), secret: "secret")
        let model = UnifiedLibraryModel()
        let old = Task { await model.load(connections: [connection], query: "denied", page: 0, client: fixtureClient()) }
        try await Task.sleep(nanoseconds: 30_000_000)
        await model.load(connections: [connection], query: "", page: 1, client: fixtureClient())
        await old.value
        XCTAssertTrue(model.errors.isEmpty)
        XCTAssertTrue(model.entries.contains { $0.item.id == "song-100" })
        XCTAssertFalse(model.entries.contains { $0.item.id == "song-0" })
    }
    func testRemoteFavoriteMetadataPersistsWithoutIndexingTheCatalog() {
        let suite = "remote-favorite-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = RemoteMediaIdentity(serverID: UUID(), songID: "long song", coverID: "full-cover")
        let item = MediaItem(id: identity.value, title: "A Long Remote Song", artist: "Artist", album: "Album", isVideo: false, durationMs: 123_000)
        let store = RemoteFavoriteStore(defaults: defaults)
        store.remember(item); store.remember(item)
        let restored = RemoteFavoriteStore(defaults: defaults)
        XCTAssertEqual(restored.songs.count, 1)
        XCTAssertEqual(restored.songs.first?.id, identity.value)
        XCTAssertEqual(restored.songs.first?.displayName, item.title)
        XCTAssertEqual(restored.songs.first?.fileType, .music)
        XCTAssertEqual(restored.songs.first?.durationMs, 123_000)
        restored.remove(item.id)
        XCTAssertTrue(RemoteFavoriteStore(defaults: defaults).songs.isEmpty)
    }
    func testHomeServerIdentityAndArtworkResolutions() {
        let id = UUID()
        XCTAssertEqual(HomeServerIdentity.id(HomeServerIdentity.path(id)), id)
        XCTAssertNil(HomeServerIdentity.id("/folder/server"))
        XCTAssertEqual(RemoteArtworkMemory.thumbnailSize(1024), 1024)
        XCTAssertEqual(RemoteArtworkMemory.thumbnailSize(450), 640)
        XCTAssertEqual(RemoteArtworkMemory.thumbnailSize(9000), 1536)
    }
    func testProfilesPersistWithoutPasswordAndVisibilityIsIndependent() throws {
        let (store, defaults, suite) = store(); defer { defaults.removePersistentDomain(forName: suite) }
        var first = server(); try store.save(first, secret: "never-put-this-in-json")
        XCTAssertEqual(store.activeServers.count, 1); XCTAssertTrue(store.libraryServers.isEmpty)
        first.showInLibrary = true; try store.save(first, secret: "never-put-this-in-json")
        var second = server(); second.nickname = "Second"; try store.save(second, secret: "other-secret")
        store.useDeviceLibrary = false
        let restored = ExternalSourceStore(defaults: defaults, credentials: store.credentials)
        XCTAssertEqual(restored.activeServers.count, 2); XCTAssertEqual(restored.libraryServers.map(\.id), [first.id]); XCTAssertFalse(restored.useDeviceLibrary)
        let json = String(data: defaults.data(forKey: "medio.sources.servers")!, encoding: .utf8)!
        XCTAssertFalse(json.contains("never-put")); XCTAssertFalse(json.contains("other-secret"))
        try restored.remove(first)
        XCTAssertNil(try store.credentials.read(first.id)); XCTAssertEqual(restored.servers.count, 1)
    }
    func testDisabledProfilesStaySavedButCannotConnect() throws {
        let (store, defaults, suite) = store(); defer { defaults.removePersistentDomain(forName: suite) }
        var value = server(); value.enabled = false; value.showInLibrary = true
        try store.save(value, secret: "secret")
        XCTAssertTrue(store.activeServers.isEmpty); XCTAssertTrue(store.libraryServers.isEmpty); XCTAssertEqual(store.servers.count, 1)
        XCTAssertThrowsError(try store.connection(value.id))
    }
    func testAddressesRejectEmbeddedSecretsQueriesAndInsecureDefaults() {
        for address in ["music.example", "ftp://music.example", "https://user:secret@music.example", "https://music.example/?token=secret", "https://music.example/#secret", "http://music.example"] {
            var value = server(); value.address = address
            XCTAssertThrowsError(try value.baseURL(), address)
        }
        var local = server(); local.address = "http://192.168.1.5:4533"; local.allowHTTP = true
        XCTAssertNoThrow(try local.baseURL())
    }
    func testTokenAuthenticationEscapesIDsAndPreservesBasePath() throws {
        let connection = ServerConnection(server: server(), secret: "sesame")
        let url = try connection.url("stream", parameters: [.init(name: "id", value: "song /?&+é")], salt: "c19b2d")
        XCTAssertEqual(url.path, "/prefix/rest/stream.view")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "t" }?.value, "26719a1196d2a940705a59634eb18eab")
        XCTAssertEqual(query.first { $0.name == "id" }?.value, "song /?&+é")
        XCTAssertTrue(url.absoluteString.contains("%2B"), "A form parser must not turn a literal plus into a space")
        XCTAssertFalse(url.absoluteString.contains("sesame")); XCTAssertFalse(query.contains { $0.name == "p" })
    }
    func testAPIKeyAuthenticationDoesNotAlsoSendUsername() throws {
        var value = server(); value.authentication = .apiKey; value.address += "/rest/"
        let url = try ServerConnection(server: value, secret: "my-key").url("ping")
        XCTAssertEqual(url.path, "/prefix/rest/ping.view")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "apiKey" }?.value, "my-key")
        XCTAssertFalse(query.contains { ["u", "t", "s", "p"].contains($0.name) })
    }
    func testStableTrackIdentityContainsNoCredentialsAndSeparatesServers() {
        let first = RemoteMediaIdentity(serverID: UUID(), songID: "song /?&+é", coverID: "cover/?")
        XCTAssertEqual(RemoteMediaIdentity(first.value), first)
        XCTAssertNotEqual(first.value, RemoteMediaIdentity(serverID: UUID(), songID: first.songID).value)
        XCTAssertNil(RemoteMediaIdentity("https://example.invalid/song"))
    }
    func testTwoMillionSongCatalogUsesOnlyOneHundredRowsAtDeepOffsets() async throws {
        let client = fixtureClient(); let connection = ServerConnection(server: server(), secret: "secret")
        let first = try await client.page(connection: connection, kind: .songs, query: "", page: 0)
        XCTAssertEqual(first.items.count, 100); XCTAssertEqual(first.items.first?.id, "song-0"); XCTAssertTrue(first.hasNext)
        let last = try await client.page(connection: connection, kind: .songs, query: "", page: 19_999)
        XCTAssertEqual(last.items.count, 100); XCTAssertEqual(last.items.first?.id, "song-1999900")
        XCTAssertFalse(last.hasNext, "The last full page must not offer another empty page")
        let after = try await client.page(connection: connection, kind: .songs, query: "", page: 20_000)
        XCTAssertTrue(after.items.isEmpty); XCTAssertFalse(after.hasNext)
        XCTAssertEqual(RemoteCatalogPage.offset(for: Int.max), RemoteCatalogPage.maximumPage * 100)
        XCTAssertEqual(RemoteCatalogPage.offset(for: Int.min), 0)
    }
    func testAlbumPagesPreserveServerOrderAndRemainBounded() async throws {
        let result = try await fixtureClient().page(connection: .init(server: server(), secret: "secret"), kind: .songs, query: "", page: 2, albumID: "album")
        XCTAssertEqual(result.items.count, 50); XCTAssertEqual(result.items.first?.id, "album-song-200"); XCTAssertFalse(result.hasNext)
    }
    func testAlbumSearchFiltersBeforePaging() async throws {
        let result = try await fixtureClient().page(connection: .init(server: server(), secret: "secret"), kind: .songs, query: "Track 249", page: 0, albumID: "album")
        XCTAssertEqual(result.items.map(\.id), ["album-song-249"])
        XCTAssertFalse(result.hasNext)
    }
    func testServerAuthenticationErrorNeverReflectsCredentials() async {
        do { _ = try await fixtureClient().page(connection: .init(server: server(), secret: "secret"), kind: .songs, query: "denied", page: 0); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? ExternalServerError, .authentication); XCTAssertFalse(error.localizedDescription.contains("reflected")) }
    }
    func testOversizedResponseIsRejectedBeforeDecode() async {
        do { _ = try await fixtureClient().data("ping", connection: .init(server: server(), secret: "secret"), maximumBytes: 4); XCTFail("Expected size limit") }
        catch { XCTAssertEqual(error as? ExternalServerError, .responseTooLarge) }
    }
    func testServerMissingPermissionAndLoginMethodFailuresAreDistinct() async {
        let cases: [(String, ExternalServerError)] = [("missing", .notFound), ("blocked", .permissionDenied), ("auth-method", .authenticationUnsupported), ("failure", .serverFailure)]
        for (query, expected) in cases {
            do { _ = try await fixtureClient().page(connection: .init(server: server(), secret: "secret"), kind: .songs, query: query, page: 0); XCTFail("Expected server error") }
            catch { XCTAssertEqual(error as? ExternalServerError, expected) }
        }
    }
    func testCatalogModelReplacesPagesInsteadOfAccumulatingCatalog() async {
        let model = RemoteCatalogModel(); let connection = ServerConnection(server: server(), secret: "secret")
        for page in [0, 1, 19_999] {
            await model.load(connection: connection, kind: .songs, query: "", page: page, albumID: nil, client: fixtureClient())
            XCTAssertEqual(model.rows.count, 100); XCTAssertFalse(model.loading); XCTAssertNil(model.error)
        }
        XCTAssertEqual(model.rows.first?.id, "song-1999900")
    }
    func testCatalogLoadMoreAppendsWithoutReplacingVisibleRowsAndDeduplicatesOverlap() async {
        var overlapping = server(); overlapping.address += "/overlap"
        let connection = ServerConnection(server: overlapping, secret: "secret"), client = fixtureClient()
        let model = RemoteCatalogModel()
        await model.load(connection: connection, kind: .songs, query: "", page: 0, albumID: nil, client: client)
        let visible = model.rows
        await model.loadMore(connection: connection, client: client)
        XCTAssertEqual(Array(model.rows.prefix(visible.count)), visible)
        XCTAssertEqual(model.rows.count, 199)
        XCTAssertEqual(Set(model.rows.map(\.id)).count, model.rows.count)
        XCTAssertEqual(model.rows.last?.id, "song-198")
        XCTAssertFalse(model.loadingMore)
        XCTAssertTrue(model.hasNext)
    }
    func testCatalogLoadMoreStopsWhenServerRepeatsTheSamePage() async {
        var repeated = server(); repeated.address += "/repeat-page"
        let connection = ServerConnection(server: repeated, secret: "secret"), client = fixtureClient()
        let model = RemoteCatalogModel()
        await model.load(connection: connection, kind: .songs, query: "", page: 0, albumID: nil, client: client)
        await model.loadMore(connection: connection, client: client)
        XCTAssertEqual(model.rows.count, 100)
        XCTAssertFalse(model.hasNext)
        XCTAssertNil(model.error)
    }
    func testCatalogSearchChangeDiscardsInFlightAppend() async throws {
        let control = CatalogRequestControl()
        let client = fixtureClient { await control.accessAllowed() }
        let connection = ServerConnection(server: server(), secret: "secret"), model = RemoteCatalogModel()
        await model.load(connection: connection, kind: .songs, query: "", page: 0, albumID: nil, client: client)
        await control.delayOneRequest()
        let append = Task { await model.loadMore(connection: connection, client: client) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await model.load(connection: connection, kind: .songs, query: "new search", page: 0, albumID: nil, client: client)
        await append.value
        XCTAssertEqual(model.rows.count, 100)
        XCTAssertEqual(model.rows.last?.id, "song-99")
        XCTAssertFalse(model.loadingMore)
    }
    func testDirectoryLoadMoreKeepsFolderAndTrackRowsInOneContinuousList() async {
        let connection = ServerConnection(server: server(), secret: "secret"), client = fixtureClient()
        let model = RemoteDirectoryModel()
        await model.load(connection: connection, location: .directory("folder"), query: "", page: 0, client: client)
        let visible = model.rows
        await model.loadMore(connection: connection, client: client)
        XCTAssertEqual(Array(model.rows.prefix(visible.count)), visible)
        XCTAssertEqual(model.rows.count, 200)
        XCTAssertEqual(model.rows.first?.location, .directory("nested"))
        XCTAssertEqual(Set(model.rows.map(\.id)).count, model.rows.count)
        await model.loadMore(connection: connection, client: client)
        XCTAssertEqual(model.rows.count, 252)
        XCTAssertEqual(model.rows.last?.song?.id, "directory-song-249")
        XCTAssertFalse(model.hasNext)
    }
    func testDirectorySearchChangeResetsRowsAndDiscardsInFlightAppend() async throws {
        let control = CatalogRequestControl()
        let client = fixtureClient { await control.accessAllowed() }
        let connection = ServerConnection(server: server(), secret: "secret"), model = RemoteDirectoryModel()
        await model.load(connection: connection, location: .directory("folder"), query: "", page: 0, client: client)
        await control.delayOneRequest()
        let append = Task { await model.loadMore(connection: connection, client: client) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await model.load(connection: connection, location: .directory("folder"), query: "Track 249", page: 0, client: client)
        await append.value
        XCTAssertEqual(model.rows.map(\.title), ["Track 249"])
        XCTAssertFalse(model.loadingMore)
        XCTAssertFalse(model.hasNext)
    }
    func testFailedLoadMorePreservesAlreadyVisibleCatalogAndDirectoryRows() async {
        let control = CatalogRequestControl()
        let client = fixtureClient { await control.accessAllowed() }
        let connection = ServerConnection(server: server(), secret: "secret")
        let catalog = RemoteCatalogModel(), directory = RemoteDirectoryModel()
        await catalog.load(connection: connection, kind: .songs, query: "", page: 0, albumID: nil, client: client)
        await directory.load(connection: connection, location: .directory("folder"), query: "", page: 0, client: client)
        let catalogRows = catalog.rows, directoryRows = directory.rows
        await control.deny()
        await catalog.loadMore(connection: connection, client: client)
        await directory.loadMore(connection: connection, client: client)
        XCTAssertEqual(catalog.rows, catalogRows)
        XCTAssertEqual(directory.rows, directoryRows)
        XCTAssertNotNil(catalog.error)
        XCTAssertNotNil(directory.error)
        XCTAssertFalse(catalog.loadingMore)
        XCTAssertFalse(directory.loadingMore)
    }
    func testCatalogFailureClearsOldRowsAndFinishesLoading() async {
        let model = RemoteCatalogModel(); let connection = ServerConnection(server: server(), secret: "secret")
        await model.load(connection: connection, kind: .songs, query: "", page: 0, albumID: nil, client: fixtureClient())
        await model.load(connection: connection, kind: .songs, query: "denied", page: 1, albumID: nil, client: fixtureClient())
        XCTAssertTrue(model.rows.isEmpty); XCTAssertNotNil(model.error); XCTAssertFalse(model.loading); XCTAssertFalse(model.hasNext)
    }
    func testInternetGatePreventsStartingARequest() async {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CatalogFixtureProtocol.self]
        let client = OpenSubsonicClient(session: URLSession(configuration: config), accessAllowed: { false })
        do { try await client.ping(.init(server: server(), secret: "secret")); XCTFail("Expected disabled gate") }
        catch { XCTAssertEqual(error as? ExternalServerError, .internetDisabled) }
    }
    func testKeychainRoundTripUsesAnIsolatedProfileID() throws {
        let storage = KeychainServerCredentials(); let id = UUID()
        defer { try? storage.remove(id) }
        try storage.write("test-only-one", id: id)
        XCTAssertEqual(try storage.read(id), "test-only-one")
        try storage.write("test-only-two", id: id)
        XCTAssertEqual(try storage.read(id), "test-only-two")
        try storage.remove(id); XCTAssertNil(try storage.read(id))
    }
    func testNativePlayerBuildsHTTPSAssetFromCredentialFreeTrackIdentity() async throws {
        let sources = ExternalSourceStore.shared
        let previousInternet = OnlineAccessStore.shared.masterEnabled
        OnlineAccessStore.shared.masterEnabled = true
        var profile = server(); profile.authentication = .anonymous
        try sources.save(profile, secret: "")
        defer { try? sources.remove(profile); OnlineAccessStore.shared.masterEnabled = previousInternet }
        let item = RemoteCatalogItem(id: "track /&é", title: "Remote Track").mediaItem(serverID: profile.id)
        let playback = AudioPlaybackService()
        await playback.setQueue([item], startAt: 0)
        let native = try XCTUnwrap(playback.videoPlayer.currentItem)
        let url = try XCTUnwrap((native.asset as? AVURLAsset)?.url)
        XCTAssertEqual(url.scheme, "https"); XCTAssertFalse(url.isFileURL)
        XCTAssertEqual(url.path, "/prefix/rest/stream.view")
        XCTAssertTrue(item.id.hasPrefix("medio-server://"))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value, "track /&é")
    }

    func testArtistUsesItsStableIDAndPagesItsAlbums() async throws {
        let result = try await fixtureClient().page(connection: .init(server: server(), secret: "secret"), kind: .albums, query: "", page: 1, artistID: "stable-artist-id")
        XCTAssertEqual(result.items.count, 100); XCTAssertEqual(result.items.first?.id, "artist-album-100"); XCTAssertTrue(result.hasNext)
    }
    func testReplacedSearchCannotOverwriteTheNewPage() async {
        let model = RemoteCatalogModel(); let connection = ServerConnection(server: server(), secret: "secret")
        let old = Task { await model.load(connection: connection, kind: .songs, query: "denied", page: 0, albumID: nil, client: fixtureClient()) }
        await Task.yield()
        await model.load(connection: connection, kind: .songs, query: "", page: 1, albumID: nil, client: fixtureClient())
        old.cancel(); await old.value
        XCTAssertEqual(model.rows.first?.id, "song-100"); XCTAssertNil(model.error); XCTAssertFalse(model.loading)
    }

}

@MainActor
final class CombinedLibrarySortTests: XCTestCase {
    private let serverID = UUID()
    private func remote(_ item: RemoteCatalogItem, kind: RemoteCatalogKind = .songs) -> LibraryDisplayEntry {
        .remote(UnifiedRemoteEntry(serverID: serverID, kind: kind, item: item))
    }
    private func titles(_ entries: [LibraryDisplayEntry], sort: HomeSortBy, ascending: Bool) -> [String] {
        LibraryDisplayOrdering.sorted(entries, by: sort, ascending: ascending).map(\.title)
    }
    func testNameSortHonorsDescendingAcrossDeviceAndServer() {
        let entries: [LibraryDisplayEntry] = [
            .song(FileInfo(id: "/music/Zulu.mp3", isDirectory: false, displayName: "Zulu")),
            remote(RemoteCatalogItem(id: "alpha", title: "Alpha")),
            remote(RemoteCatalogItem(id: "middle", title: "Middle"))
        ]
        XCTAssertEqual(titles(entries, sort: .name, ascending: true), ["Alpha", "Middle", "Zulu"])
        XCTAssertEqual(titles(entries, sort: .name, ascending: false), ["Zulu", "Middle", "Alpha"])
    }
    func testReleaseDateUsesServerYearAndKeepsUnknownDatesAfterKnownDates() {
        let entries: [LibraryDisplayEntry] = [
            remote(RemoteCatalogItem(id: "missing-z", title: "Unknown Z")),
            .song(FileInfo(id: "/music/older.mp3", isDirectory: false, displayName: "Zulu Older", year: "2020")),
            remote(RemoteCatalogItem(id: "recent", title: "Alpha Recent", year: 2024)),
            remote(RemoteCatalogItem(id: "missing-a", title: "Unknown A"))
        ]
        XCTAssertEqual(titles(entries, sort: .releaseDate, ascending: true), ["Zulu Older", "Alpha Recent", "Unknown Z", "Unknown A"])
        XCTAssertEqual(titles(entries, sort: .releaseDate, ascending: false), ["Alpha Recent", "Zulu Older", "Unknown Z", "Unknown A"])
        XCTAssertFalse(LibraryDisplayOrdering.supports(.dateModified, entries: entries))
    }
    func testSizeSortUsesKnownServerSizeAndDoesNotInventZeroForMissingSizes() {
        let entries: [LibraryDisplayEntry] = [
            remote(RemoteCatalogItem(id: "missing-z", title: "Unknown Z")),
            .song(FileInfo(id: "/music/local.mp3", isDirectory: false, displayName: "Local Large", fileSizeBytes: 500)),
            remote(RemoteCatalogItem(id: "small", title: "Remote Small", fileSizeBytes: 100)),
            remote(RemoteCatalogItem(id: "missing-a", title: "Unknown A"))
        ]
        XCTAssertEqual(titles(entries, sort: .size, ascending: true), ["Remote Small", "Local Large", "Unknown Z", "Unknown A"])
        XCTAssertEqual(titles(entries, sort: .size, ascending: false), ["Local Large", "Remote Small", "Unknown Z", "Unknown A"])
        XCTAssertFalse(LibraryDisplayOrdering.supports(.size, entries: [entries[0], entries[3]]))
    }
    func testModifiedSortDoesNotTreatServerCatalogCreationAsModification() {
        let entries: [LibraryDisplayEntry] = [
            remote(RemoteCatalogItem(id: "created", title: "Created Only", catalogCreationDate: Date(timeIntervalSince1970: 900))),
            .song(FileInfo(id: "/music/new.mp3", isDirectory: false, displayName: "Local New", fileModificationDate: Date(timeIntervalSince1970: 300))),
            remote(RemoteCatalogItem(id: "modified", title: "Remote Old", fileModificationDate: Date(timeIntervalSince1970: 100)))
        ]
        XCTAssertEqual(titles(entries, sort: .dateModified, ascending: true), ["Remote Old", "Local New", "Created Only"])
        XCTAssertEqual(titles(entries, sort: .dateModified, ascending: false), ["Local New", "Remote Old", "Created Only"])
    }
    func testCollectionSizeAggregatesLocalTracksAndUsesAvailableRemoteAlbumSize() {
        let songs = [100, 300].enumerated().map { index, size in FileInfo(id: "/\(index).mp3", isDirectory: false, displayName: "Track", fileSizeBytes: size) }
        let local = LibraryDisplayEntry.album(ShadowAlbum(name: "Local Album", songs: songs))
        let remoteAlbum = remote(RemoteCatalogItem(id: "album", title: "Remote Album", fileSizeBytes: 200), kind: .albums)
        XCTAssertEqual(titles([local, remoteAlbum], sort: .size, ascending: true), ["Remote Album", "Local Album"])
        XCTAssertFalse(LibraryDisplayOrdering.supports(.kind, entries: [remoteAlbum]))
    }
    func testSubsonicSortFieldsPreserveKnownSizeModificationAndCreationSeparately() throws {
        let json = Data(#"{"id":"track","title":"Track","size":1024,"modified":"2026-10-20T12:00:00Z","created":"2026-09-01T09:00:00.000Z","suffix":"flac","contentType":"audio/flac","songCount":10}"#.utf8)
        let item = try JSONDecoder().decode(SubsonicRecord.self, from: json).catalogItem
        XCTAssertEqual(item.fileSizeBytes, 1024)
        XCTAssertNotNil(item.fileModificationDate)
        XCTAssertNotNil(item.catalogCreationDate)
        XCTAssertNotEqual(item.fileModificationDate, item.catalogCreationDate)
        XCTAssertEqual(item.fileExtension, "flac")
        XCTAssertEqual(item.songCount, 10)
    }
}

final class DownloadHTTPFixture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Medio.DownloadFixture")
    private let listener: NWListener
    private let bytes: Data
    private let mime: String
    private let cover: Data?
    private let interruptFirst: Bool
    private var interrupted = false
    private let lock = NSLock()
    private var boundPort: UInt16?
    private var connections: [NWConnection] = []
    private(set) var requests = 0
    init(bytes: Data, mime: String = "audio/mpeg", cover: Data? = nil, interruptFirst: Bool = false) throws { self.bytes = bytes; self.mime = mime; self.cover = cover; self.interruptFirst = interruptFirst; listener = try NWListener(using: .tcp, on: .any) }
    func start(ready: @escaping @Sendable () -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            self.lock.lock(); self.boundPort = self.listener.port?.rawValue; self.lock.unlock(); ready()
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection); connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
                guard let self, error == nil, let data else { return }
                self.requests += 1
                let request = String(decoding: data, as: UTF8.self)
                let payload = request.contains("getCoverArt") ? (self.cover ?? self.bytes) : self.bytes
                let mime = request.contains("getCoverArt") ? "image/png" : self.mime
                let line = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range: bytes=") }
                let range = line?.components(separatedBy: "=").last?.split(separator: "-", omittingEmptySubsequences: false)
                let start = range?.first.flatMap { Int($0) } ?? 0
                let end = min(payload.count - 1, range?.last.flatMap { Int($0) } ?? (payload.count - 1))
                guard start >= 0, start <= end else { connection.cancel(); return }
                let partial = line != nil
                let contentRange = partial ? "Content-Range: bytes \(start)-\(end)/\(payload.count)\r\n" : ""
                let header = Data("HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(mime)\r\nAccept-Ranges: bytes\r\nETag: \"medio-fixture\"\r\nLast-Modified: Sun, 01 Nov 2026 10:00:00 GMT\r\n\(contentRange)Content-Length: \(end - start + 1)\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: header, completion: .contentProcessed { [weak self] _ in
                    if request.hasPrefix("HEAD ") { connection.cancel() }
                    else { self?.send(connection, offset: start, end: end + 1, payload: payload) }
                })
            }
        }
        listener.start(queue: queue)
    }
    func port() -> UInt16? { lock.lock(); defer { lock.unlock() }; return boundPort }
    private func send(_ connection: NWConnection, offset: Int, end limit: Int, payload: Data) {
        if interruptFirst, !interrupted, offset >= 65536 { interrupted = true; connection.cancel(); return }
        guard offset < limit else { connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() }); return }
        let end = min(limit, offset + 32768)
        connection.send(content: payload.subdata(in: offset..<end), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            self.queue.asyncAfter(deadline: .now() + 0.025) { self.send(connection, offset: end, end: limit, payload: payload) }
        })
    }
    func stop() { listener.cancel(); queue.async { self.connections.forEach { $0.cancel() }; self.connections.removeAll() } }
}

@MainActor
final class RemoteDownloadTests: XCTestCase {
    func testDownloadReportsProgressAndSpeedThenPersistsAndRemovesCopy() async throws {
        let bytes = Data(repeating: 31, count: 2 * 1_024 * 1_024)
        let fixture = try DownloadHTTPFixture(bytes: bytes)
        let ready = expectation(description: "Download server")
        fixture.start { ready.fulfill() }; defer { fixture.stop() }
        await fulfillment(of: [ready], timeout: 10)
        var server = ExternalServer(); server.address = "http://127.0.0.1:\(try XCTUnwrap(fixture.port()))"; server.allowHTTP = true; server.authentication = .anonymous
        let connection = ServerConnection(server: server, secret: "")
        let song = RemoteCatalogItem(id: UUID().uuidString, title: "Download fixture", fileSizeBytes: bytes.count, fileExtension: "mp3", serverPath: "/Music/\(UUID().uuidString).mp3")
        let identity = song.mediaItem(serverID: server.id).id
        let key = RemoteDownloadState.key(identity)
        let job = Task { try await RemoteDownloads.shared.download(song, connection: connection) }
        var observed: RemoteDownloadProgress?
        for _ in 0..<80 {
            if let value = RemoteDownloadState.shared.transfers[key], value.received > 0 { observed = value; break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertGreaterThan(try XCTUnwrap(observed).bytesPerSecond, 0)
        XCTAssertGreaterThan(try XCTUnwrap(observed?.fraction), 0)
        XCTAssertLessThan(try XCTUnwrap(observed?.fraction), 1)
        try await job.value
        let file = try XCTUnwrap(RemoteDownloads.localURL(identity))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(RemoteDownloadState.shared.downloaded.contains(key))
        XCTAssertNil(RemoteDownloadState.shared.transfers[key])
        XCTAssertTrue(RemoteDownloadState().downloaded.contains(key), "Completion must survive UI recreation")
        try await RemoteDownloads.shared.remove(identity)
        XCTAssertNil(RemoteDownloads.localURL(identity))
        XCTAssertFalse(RemoteDownloadState.shared.downloaded.contains(key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    func testMovieRetriesInterruptedTransferAndKeepsArtworkAndMetadataOffline() async throws {
        let internet = OnlineAccessStore.shared.masterEnabled
        OnlineAccessStore.shared.masterEnabled = true
        defer { OnlineAccessStore.shared.masterEnabled = internet }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 1024))
        let cover = renderer.image { context in UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024)) }.pngData()!
        let bytes = Data(repeating: 42, count: 512 * 1024)
        let fixture = try DownloadHTTPFixture(bytes: bytes, mime: "video/x-matroska", cover: cover, interruptFirst: true)
        let ready = expectation(description: "Movie download server")
        fixture.start { ready.fulfill() }; defer { fixture.stop() }
        await fulfillment(of: [ready], timeout: 10)
        var server = ExternalServer(); server.address = "http://127.0.0.1:\(try XCTUnwrap(fixture.port()))"; server.allowHTTP = true; server.authentication = .anonymous
        let song = RemoteCatalogItem(id: UUID().uuidString, title: "Offline Movie", artist: "Director", album: "Collection", coverID: "cover", duration: 7200, year: 2020, fileSizeBytes: bytes.count, fileExtension: "mkv", contentType: "video/x-matroska", serverPath: "/Movies/Film.mkv", isVideo: true)
        let id = song.mediaItem(serverID: server.id).id
        defer { try? FileManager.default.removeItem(at: RemoteDownloadMetadata.artworkURL(serverID: server.id, coverID: "cover")) }
        try await RemoteDownloads.shared.download(song, connection: ServerConnection(server: server, secret: ""))
        let file = try XCTUnwrap(RemoteDownloads.localURL(id))
        XCTAssertEqual(try Data(contentsOf: file), bytes, "Retry must never save a truncated movie")
        XCTAssertGreaterThanOrEqual(fixture.requests, 3, "Interrupted transfer, retry and artwork request")
        XCTAssertEqual(RemoteDownloadMetadata().record(file.path)?.song.title, "Offline Movie", "Saved metadata survives a fresh index")
        let info = await FileMetadataReader.fileInfo(for: file)
        XCTAssertEqual(info.id, file.path); XCTAssertEqual(info.displayName, "Offline Movie")
        XCTAssertEqual(info.author, "Director"); XCTAssertEqual(info.year, "2020")
        XCTAssertEqual(info.fileType, .video)
        XCTAssertEqual(info.embeddedMetadataFields, ["title", "artist", "album", "year"])
        XCTAssertEqual(RemoteDownloadMetadata.artworkData(id), cover)
        XCTAssertEqual(RemoteDownloadMetadata.artworkData(file.path), cover)
        XCTAssertTrue(RemoteDownloadMetadata.shared.folderHasDownload(RemoteFolderReference(serverID: server.id, title: "Movies", location: .path(folderID: nil, path: "Movies"))))
        let opaqueFolder = RemoteFolderReference(serverID: server.id, title: "Movies", location: .directory("opaque-server-folder-id"))
        try RemoteDownloadMetadata.shared.saveFolders([opaqueFolder.location: [RemoteDownloadState.key(id)]], serverID: server.id)
        XCTAssertTrue(RemoteDownloadMetadata().folderHasDownload(opaqueFolder), "Opaque server directories retain their offline content membership")
        fixture.stop()
        let offlineArtwork = await ArtworkCache.extractArtwork(for: file.path)
        XCTAssertNotNil(offlineArtwork, "Offline artwork must not require the server")
        let thumbnail = await ArtworkCache.extractArtwork(for: file.path, preparingThumbnail: true)
        XCTAssertEqual(thumbnail?.cgImage?.width, 160, "Offline lists must not decode full-resolution covers")
        let remoteThumbnail = await RemoteArtworkMemory.shared.image(serverID: server.id, coverID: "cover", pixelSize: 160)
        XCTAssertEqual(remoteThumbnail?.cgImage?.width, 160)
        try await RemoteDownloads.shared.remove(id)
        XCTAssertNil(RemoteDownloadMetadata.shared.record(file.path))
        XCTAssertFalse(RemoteDownloadMetadata.shared.folderHasDownload(opaqueFolder), "An empty offline folder becomes unavailable after its download is removed")
    }

    func testSiblingDownloadsHaveIndependentIdentityEvenWithDuplicateServerPaths() async throws {
        let bytes = Data(repeating: 12, count: 32_768)
        let fixture = try DownloadHTTPFixture(bytes: bytes)
        let ready = expectation(description: "Sibling download server")
        fixture.start { ready.fulfill() }; defer { fixture.stop() }
        await fulfillment(of: [ready], timeout: 10)
        var server = ExternalServer(); server.address = "http://127.0.0.1:\(try XCTUnwrap(fixture.port()))"; server.allowHTTP = true; server.authentication = .anonymous
        let first = RemoteCatalogItem(id: "first", title: "First", coverID: "shared-cover", fileSizeBytes: bytes.count, fileExtension: "mp3", serverPath: "Album/track.mp3")
        let second = RemoteCatalogItem(id: "second", title: "Second", coverID: "shared-cover", fileSizeBytes: bytes.count, fileExtension: "mp3", serverPath: "Album/track.mp3")
        let firstID = first.mediaItem(serverID: server.id).id, secondID = second.mediaItem(serverID: server.id).id
        let connection = ServerConnection(server: server, secret: "")
        try await RemoteDownloads.shared.download(first, connection: connection)
        XCTAssertNil(RemoteDownloads.localURL(secondID))
        XCTAssertFalse(RemoteDownloadState.shared.downloaded.contains(RemoteDownloadState.key(secondID)))
        try await RemoteDownloads.shared.download(second, connection: connection)
        let firstURL = try XCTUnwrap(RemoteDownloads.localURL(firstID)), secondURL = try XCTUnwrap(RemoteDownloads.localURL(secondID))
        XCTAssertNotEqual(firstURL, secondURL, "Distinct IDs must never alias one disk file")
        try await RemoteDownloads.shared.remove(firstID)
        XCTAssertNil(RemoteDownloads.localURL(firstID))
        XCTAssertEqual(try Data(contentsOf: secondURL), bytes, "Removing one download must retain its sibling")
        XCTAssertTrue(RemoteDownloadState.shared.downloaded.contains(RemoteDownloadState.key(secondID)))
        try await RemoteDownloads.shared.remove(secondID)
    }

    func testLateProgressDoesNotRestoreCompletedTransfer() {
        let state = RemoteDownloadState()
        let id = RemoteMediaIdentity(serverID: UUID(), songID: "one").value
        state.begin(id, .init(received: 0, expected: 100, bytesPerSecond: 0))
        state.finish(id, saved: true)
        state.update(id, .init(received: 100, expected: 100, bytesPerSecond: 10))
        XCTAssertNil(state.transfers[RemoteDownloadState.key(id)])
        XCTAssertTrue(state.downloaded.contains(RemoteDownloadState.key(id)))
    }
}

final class MovieSidecarMatcherTests: XCTestCase {
    func testReleaseTaggedMovieAcceptsLanguageAndCleanSidecarNames() {
        let movie = "party.monster.2003.internal.web.h264-elevate.mkv"
        for name in ["party.monster.2003.internal.web.h264-elevate.en.srt", "party.monster.2003.internal.web.h264-elevate.eng.srt", "Party Monster (2003).en.srt", "Party.Monster.2003.srt", "Party Monster lyrics.en.srt", "Party Monster (2003).cs.m4a"] {
            XCTAssertTrue(MovieSidecarMatcher.matches(movie: movie, sidecar: name), name)
        }
        for name in ["Party Monster (1995).en.srt", "Party Monster 2.en.srt", "Monster (2003).en.srt"] {
            XCTAssertFalse(MovieSidecarMatcher.matches(movie: movie, sidecar: name), name)
        }
        XCTAssertEqual(MovieSidecarMatcher.signature("1917 (2019).en.srt").title, "1917")
        XCTAssertTrue(MovieSidecarMatcher.matches(movie: "It (2017).mkv", sidecar: "It (2017).en.srt"))
        XCTAssertTrue(MovieSidecarMatcher.matches(movie: "Let It.mkv", sidecar: "Let It.en.srt"))
        XCTAssertTrue(MovieSidecarMatcher.matches(movie: "Let It.mkv", sidecar: "Let It.srt"))
    }
    func testPreferredSidecarRespectsLanguageAndExactRelease() {
        let movie = "Party.Monster.2003.internal.web.h264-elevate.mkv"
        let clean = URL(fileURLWithPath: "/tmp/Party Monster (2003).en.srt")
        let exact = URL(fileURLWithPath: "/tmp/Party.Monster.2003.internal.web.h264-elevate.eng.srt")
        let czech = URL(fileURLWithPath: "/tmp/Party Monster (2003).cs.srt")
        XCTAssertEqual(MovieSidecarMatcher.preferred([clean, exact, czech], movie: movie, language: "en"), exact)
        XCTAssertEqual(MovieSidecarMatcher.preferred([clean, exact, czech], movie: movie, language: "cs"), czech)
    }
}
