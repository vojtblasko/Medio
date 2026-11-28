import XCTest
@testable import Medio

private final class MovieMetadataFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let params = Dictionary(URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        func snak(_ value: Any) -> [String: Any] { ["datavalue": ["value": value]] }
        func claim(_ value: Any, qualifiers: [String: Any] = [:]) -> [String: Any] { ["mainsnak": snak(value), "qualifiers": qualifiers, "rank": "normal"] }
        func movie(_ id: String, year: String) -> [String: Any] {
            ["id": id, "labels": ["en": ["value": "Party Monster"]], "claims": [
                "P57": [claim(["id": "Q2"])], "P495": [claim(["id": "Q3"])], "P136": [claim(["id": "Q4"])],
                "P161": [claim(["id": "Q5"], qualifiers: ["P1545": [snak("1")]])],
                "P577": [claim(["time": "+\(year)-09-05T00:00:00Z", "precision": 11])],
                "P444": [claim("29/100", qualifiers: ["P447": [snak(["id": "Q6"])]])]
            ]]
        }
        var node: [String: Any]
        if params["action"] == "wbsearchentities" { node = ["search": [["id": "Q1"], ["id": "Q7"]]] }
        else if params["props"] == "labels" {
            let values = ["Q2": "Fenton Bailey", "Q3": "United States", "Q4": "Drama", "Q5": "Macaulay Culkin", "Q6": "Metacritic"]
            node = ["entities": values.mapValues { ["id": "unused", "labels": ["en": ["value": $0]]] }]
        } else { node = ["entities": ["Q1": movie("Q1", year: "2003"), "Q7": movie("Q7", year: "1995")]] }
        let bytes = try! JSONSerialization.data(withJSONObject: node)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Content-Length": String(bytes.count)])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class MovieMetadataTests: XCTestCase {
    private func client() -> MovieMetadataLookup {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MovieMetadataFixtureProtocol.self]
        return MovieMetadataLookup(session: URLSession(configuration: config))
    }
    func testReleaseFilenameCleaningPreservesNumericFilmTitles() {
        let scene = "party.monster.2003.internal.web.h264-elevate.mkv"
        XCTAssertEqual(MovieFileName.year(scene), 2003)
        XCTAssertEqual(MovieFileName.title(scene, confirmedYear: 2003), "party monster")
        XCTAssertEqual(MovieFileName.title("1917.2019.1080p.BluRay.mkv", confirmedYear: 2019), "1917")
        XCTAssertEqual(MovieFileName.year("2001.A.Space.Odyssey.1968.mkv"), 1968)
        XCTAssertEqual(MovieFileName.title("2001.A.Space.Odyssey.1968.mkv", confirmedYear: 1968), "2001 A Space Odyssey")
        XCTAssertNil(MovieFileName.year("1917.mkv"))
    }
    func testMovieLookupMatchesYearAndLoadsEveryRequestedField() async throws {
        let access = OnlineAccessStore.shared, old = OnlineAccessStore.shared.masterEnabled
        access.masterEnabled = true; defer { access.masterEnabled = old }
        let lookup = try await client().lookup(title: "Party.Monster.2003.internal.web.h264-elevate.mkv", year: 2003)
        let metadata = try XCTUnwrap(lookup)
        XCTAssertEqual(metadata.title, "Party Monster")
        XCTAssertEqual(metadata.releaseDate, "2003-09-05")
        XCTAssertEqual(metadata.countries, ["United States"])
        XCTAssertEqual(metadata.directors, ["Fenton Bailey"])
        XCTAssertEqual(metadata.cast, ["Macaulay Culkin"])
        XCTAssertEqual(metadata.genres, ["Drama"])
        XCTAssertEqual(metadata.ratings, ["Metacritic · 29/100"])
        XCTAssertEqual(metadata.entityID, "Q1")
    }
    func testMovieLookupRefusesAmbiguousRemakesAndWrongYear() async throws {
        let access = OnlineAccessStore.shared, old = OnlineAccessStore.shared.masterEnabled
        access.masterEnabled = true; defer { access.masterEnabled = old }
        let ambiguous = try await client().lookup(title: "Party Monster", year: nil)
        let wrong = try await client().lookup(title: "Party Monster", year: 2020)
        XCTAssertNil(ambiguous); XCTAssertNil(wrong)
    }
    func testMovieLookupHonorsInternetMasterSwitch() async {
        let access = OnlineAccessStore.shared, old = OnlineAccessStore.shared.masterEnabled
        access.masterEnabled = false; defer { access.masterEnabled = old }
        do { _ = try await client().lookup(title: "Party Monster", year: 2003); XCTFail("Internet-disabled lookup should fail before networking") }
        catch { XCTAssertTrue(error is URLError) }
    }
    func testMovieDetailsSurviveRestartAndArtworkIdentityChanges() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = UUID(), first = RemoteMediaIdentity(serverID: server, songID: "movie", coverID: "one").value
        let changedCover = RemoteMediaIdentity(serverID: server, songID: "movie", coverID: "two").value
        let metadata = MovieMetadata(title: "Party Monster", releaseDate: "2003", countries: ["United States"], directors: ["Fenton Bailey"])
        try MovieMetadataStore(directory: folder).save(metadata, path: first)
        let reloaded = MovieMetadataStore(directory: folder)
        XCTAssertEqual(reloaded.load(changedCover), metadata)
        XCTAssertEqual(reloaded.load(RemoteMediaIdentity(serverID: server, songID: "other").value), MovieMetadata())
    }
    func testExplicitLocalOnlyPreparationNeverFetchesServerMetadataOrInternet() async throws {
        let suite = "Medio.LocalOnlyAnalysis.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = MusicAnalysisCoordinator(categoryStore: MusicCategorizationStore(defaults: defaults), remoteMetadata: { _ in
            XCTFail("Computer-only analysis must never request remote metadata")
            throw URLError(.notConnectedToInternet)
        }, analyzeAudio: { _ in
            XCTFail("An online-only or nonlocal pass must not run audio DSP")
            return []
        }, categoryLookupAllowed: { XCTFail("Internet permission must not even be queried for a local-only pass"); return false })
        let song = FileInfo(id: RemoteMediaIdentity(serverID: UUID(), songID: "test").value, isDirectory: false, displayName: "Test", genre: "Rock", typeIdentifier: "public.audio")
        let profile = try await coordinator.prepare(song, local: false, online: false, explicit: true)
        XCTAssertEqual(profile.effective(.genre)?.value, "Rock")
        XCTAssertNil(profile.analysisFingerprint)
        XCTAssertNil(profile.onlineLookupFingerprint)
    }
    func testLargeCatalogAttemptCacheStaysBoundedAndAllowsEvictedRetries() {
        var attempts = AnalysisAttemptCache(capacity: 1024)
        for index in 0..<20_000 { attempts.insert("server/song-\(index)") }
        XCTAssertEqual(attempts.count, 1024, "A full-catalog pass must not retain all song IDs")
        XCTAssertTrue(attempts.contains("server/song-19999"))
        XCTAssertFalse(attempts.contains("server/song-0"), "Old transient failures must become retryable")
        for _ in 0..<2000 { attempts.insert("server/song-19999") }
        XCTAssertEqual(attempts.count, 1024)
        attempts.removeAll()
        XCTAssertEqual(attempts.count, 0)
        attempts.insert("retry")
        XCTAssertTrue(attempts.contains("retry"))
    }

}
