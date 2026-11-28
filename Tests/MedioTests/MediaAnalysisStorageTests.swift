import XCTest
@testable import Medio

@MainActor
final class MediaAnalysisStorageTests: XCTestCase {
    private func fixture() throws -> (URL, UserDefaults, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MediaAnalysisTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "MedioTests.analysis-disk." + UUID().uuidString
        return (root, UserDefaults(suiteName: suite)!, suite)
    }
    func testProfileArtistAndRadioSurviveRestartWithoutPerSongPreferences() throws {
        let (root, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("analysis.sqlite3")
        let profile = MusicCategorization(details: [MusicDetail(field: .bpm, value: "123", source: .app), MusicDetail(field: .genre, value: "Rock", source: .user)], analysisFingerprint: "saved-fingerprint")
        let path = "/Music/An Album/Song.mp3"
        do {
            let store = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: database))
            store.registerArtist("Restart Artist", path: path)
            try store.save(profile, path: path)
            try store.saveStation(MusicRadioStation(name: "Saved Radio", seed: path, fields: [.genre]))
        }
        let restarted = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: database))
        XCTAssertEqual(try restarted.load(path), profile)
        XCTAssertEqual(restarted.artist(for: path), "Restart Artist")
        XCTAssertEqual(try restarted.station(for: path)?.name, "Saved Radio")
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("medio.music-categories.") || $0.hasPrefix("medio.category-artist.") || $0.hasPrefix("medio.radio.") })
    }
    func testLegacyCoverKeysMigrateLazilyAndRemoveTheirSourcePreferences() throws {
        let (root, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let server = UUID()
        let old = RemoteMediaIdentity(serverID: server, songID: "song/with+special?", coverID: "old-cover").value
        let current = RemoteMediaIdentity(serverID: server, songID: "song/with+special?", coverID: "new-cover").value
        let profile = MusicCategorization(details: [MusicDetail(field: .tags, value: "Keep my edit", source: .user)])
        let profileKey = "medio.music-categories.v1." + old, artistKey = "medio.category-artist." + old, stationKey = "medio.radio.v1." + old
        defaults.set(try JSONEncoder().encode(profile), forKey: profileKey)
        defaults.set("Legacy Disk Artist", forKey: artistKey)
        defaults.set(try JSONEncoder().encode(MusicRadioStation(name: "Legacy Radio", seed: old, fields: [.tags])), forKey: stationKey)
        let database = root.appendingPathComponent("analysis.sqlite3")
        do {
            let store = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: database))
            XCTAssertEqual(try store.load(current), profile)
            XCTAssertEqual(store.artist(for: current), "Legacy Disk Artist")
            XCTAssertEqual(try store.station(for: current)?.name, "Legacy Radio")
        }
        XCTAssertNil(defaults.object(forKey: profileKey)); XCTAssertNil(defaults.object(forKey: artistKey)); XCTAssertNil(defaults.object(forKey: stationKey))
        let restarted = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: database))
        XCTAssertEqual(try restarted.load(current), profile)
        XCTAssertEqual(try restarted.station(for: current)?.name, "Legacy Radio")
    }
    func testFolderMoveAndCopyRetainIndexedArtistsProfilesAndRadioSeeds() throws {
        let (root, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: root.appendingPathComponent("analysis.sqlite3")))
        let old = "/Music/100%_Folder/Song.mp3", moved = "/Music/Renamed/Song.mp3", copied = "/Music/Copy/Song.mp3"
        let sibling = "/Music/100%_Folder Extra/Song.mp3"
        let profile = MusicCategorization(details: [MusicDetail(field: .tags, value: "Move safely", source: .user)])
        for path in [old, sibling] { try store.save(profile, path: path); store.registerArtist("Moving Artist", path: path) }
        try store.saveStation(MusicRadioStation(name: "Moved Radio", seed: old, fields: [.tags]))
        store.transfer(from: "/Music/100%_Folder", to: "/Music/Renamed", copying: false)
        XCTAssertTrue(try store.load(old).details.isEmpty)
        XCTAssertNil(store.artist(for: old)); XCTAssertNil(try store.station(for: old))
        XCTAssertEqual(try store.load(moved), profile)
        XCTAssertEqual(store.artist(for: moved), "Moving Artist")
        XCTAssertEqual(try store.station(for: moved)?.seed, moved)
        XCTAssertEqual(try store.load(sibling), profile, "Prefix lookups must not move a similarly named sibling folder")
        store.transfer(from: "/Music/Renamed", to: "/Music/Copy", copying: true)
        XCTAssertEqual(try store.load(moved), profile); XCTAssertEqual(try store.load(copied), profile)
        XCTAssertEqual(store.artist(for: copied), "Moving Artist")
        XCTAssertEqual(try store.station(for: copied)?.seed, copied)
    }
    func testThousandsOfProfilesRemainOnDiskAndDoNotFillPreferences() throws {
        let (root, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("analysis.sqlite3")
        let server = UUID()
        do {
            let store = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: database))
            for index in 0..<2_000 {
                let path = RemoteMediaIdentity(serverID: server, songID: String(index)).value
                store.registerArtist("Artist \(index % 20)", path: path)
                try store.save(MusicCategorization(details: [MusicDetail(field: .bpm, value: String(90 + index % 70), source: .app)], analysisFingerprint: "fingerprint-\(index)"), path: path)
            }
        }
        XCTAssertNil(defaults.dictionaryRepresentation().keys.first { $0.hasPrefix("medio.music-categories.") || $0.hasPrefix("medio.category-artist.") })
        let restarted = MusicCategorizationStore(defaults: defaults, storage: MediaAnalysisStorage(databaseURL: database))
        for index in [0, 999, 1999] {
            let path = RemoteMediaIdentity(serverID: server, songID: String(index)).value
            XCTAssertEqual(try restarted.load(path).analysisFingerprint, "fingerprint-\(index)")
            XCTAssertEqual(restarted.artist(for: path), "Artist \(index % 20)")
        }
    }
}
