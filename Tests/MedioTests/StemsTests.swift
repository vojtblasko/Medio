import XCTest
import AVFoundation
@testable import Medio

@MainActor
final class StemsTests: XCTestCase {
    private func fixture() throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: "native-five.stem", withExtension: "mp4", subdirectory: "VideoFixtures"))
    }
    private func temporary(_ bytes: Data, name: String = "test.stem.mp4") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MedioStems-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try bytes.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return url
    }
    private func u32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { ($0 << 8) | UInt32(data[offset + $1]) }
    }
    private func put(_ value: UInt32, into data: inout Data, at offset: Int) {
        for index in 0..<4 { data[offset + index] = UInt8(truncatingIfNeeded: value >> ((3 - index) * 8)) }
    }
    private func boxes(_ data: Data, in range: Range<Int>) -> [(String, Range<Int>)] {
        var result: [(String, Range<Int>)] = [], cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            let size = Int(u32(data, cursor))
            guard size >= 8, cursor + size <= range.upperBound else { return result }
            result.append((String(decoding: data[(cursor + 4)..<(cursor + 8)], as: UTF8.self), cursor..<(cursor + size)))
            cursor += size
        }
        return result
    }
    func testNativeContainerReadsFiveStereoStreamsAndNamedColoredParts() async throws {
        let url = try fixture()
        let before = try Data(contentsOf: url)
        let parsed = try XCTUnwrap(try StemsFile.readContainer(url: url))
        let validated = try await StemsFile.inspect(url: url)
        XCTAssertEqual(validated, parsed)
        XCTAssertEqual(parsed.masterTrackID, 1)
        XCTAssertEqual(parsed.parts.map(\.trackID), [2, 3, 4, 5])
        XCTAssertEqual(parsed.parts.map(\.name), ["Drums", "Bass", "Music", "Vocals"])
        XCTAssertEqual(parsed.parts.first?.colorHex, "#FF5555")
        XCTAssertTrue(parsed.hasMasteringDSP)
        XCTAssertEqual(try Data(contentsOf: url), before, "Inspection must not rewrite or render the source")
    }
    func testStemMetadataClassifiesAsMusicAndBuildsAudioQueue() async throws {
        let url = try fixture()
        let info = await FileMetadataReader.fileInfo(for: url)
        XCTAssertEqual(info.fileType, .music)
        XCTAssertEqual(info.isAudioOnly, true)
        XCTAssertNotNil(info.stems)
        XCTAssertFalse(info.isMoviePresentation)
        XCTAssertEqual(info.displayName, "Native Stem Fixture")
        XCTAssertEqual(info.author, "Medio Tests")
        XCTAssertEqual(Double(info.durationMs ?? 0), 6_000, accuracy: 100)
        XCTAssertTrue(FileMetadataReader.cacheHasCurrentMetadata(info))
        let queue = BuildPlaybackQueueUseCase().execute(selected: info, context: .explicit(files: [info]), libraryStore: LibraryStore())
        XCTAssertEqual(queue.queue.count, 1)
        XCTAssertFalse(queue.queue[0].isVideo)
        XCTAssertEqual(try JSONDecoder().decode(FileInfo.self, from: JSONEncoder().encode(info)), info)
        XCTAssertTrue(FileMoveService().canMove(url.path, toFolder: "medio://playlist/stems"))
    }
    func testAudioOnlyMP4RemainsMusicWithoutStemFilenameHint() async throws {
        let renamed = try temporary(Data(contentsOf: fixture()), name: "ordinary.mp4")
        let info = await FileMetadataReader.fileInfo(for: renamed)
        XCTAssertEqual(info.fileType, .music)
        XCTAssertFalse(info.isMoviePresentation)
        XCTAssertNotNil(info.stems, "The native stem atom identifies renamed containers")
    }
    func testStemParserRejectsWrongTrackCountVideoAndDuplicateTrackIDs() throws {
        let original = try Data(contentsOf: fixture())
        let movie = try XCTUnwrap(boxes(original, in: 0..<original.count).first { $0.0 == "moov" }?.1)
        let tracks = boxes(original, in: (movie.lowerBound + 8)..<movie.upperBound).filter { $0.0 == "trak" }.map(\.1)
        XCTAssertEqual(tracks.count, 5)
        var missing = original
        missing.removeSubrange(tracks[4])
        put(UInt32(movie.count - tracks[4].count), into: &missing, at: movie.lowerBound)
        XCTAssertNil(try StemsFile.readContainer(url: temporary(missing)))
        var video = original
        let media = try XCTUnwrap(boxes(video, in: (tracks[1].lowerBound + 8)..<tracks[1].upperBound).first { $0.0 == "mdia" }?.1)
        let handler = try XCTUnwrap(boxes(video, in: (media.lowerBound + 8)..<media.upperBound).first { $0.0 == "hdlr" }?.1)
        video.replaceSubrange((handler.lowerBound + 16)..<(handler.lowerBound + 20), with: Data("vide".utf8))
        XCTAssertNil(try StemsFile.readContainer(url: temporary(video)))
        var duplicate = original
        let header = try XCTUnwrap(boxes(duplicate, in: (tracks[4].lowerBound + 8)..<tracks[4].upperBound).first { $0.0 == "tkhd" }?.1)
        put(1, into: &duplicate, at: header.lowerBound + 20)
        XCTAssertNil(try StemsFile.readContainer(url: temporary(duplicate)))
    }
    func testStemJSONBoundsAndFourPartSchema() throws {
        XCTAssertThrowsError(try StemsFile.decodeMetadata(Data(repeating: 32, count: StemsFile.maximumJSONBytes + 1)))
        XCTAssertNil(try StemsFile.decodeMetadata(Data(#"{"version":1,"stems":[{"name":"Only One"}]}"#.utf8)))
        XCTAssertNil(try StemsFile.decodeMetadata(Data(#"{"version":2,"stems":[{},{},{},{}]}"#.utf8)))
        XCTAssertNil(try StemsFile.decodeMetadata(Data("malformed".utf8)))
        let fullBox = Data([0, 0, 0, 0]) + Data(#"{"version":1,"stems":[{},{},{},{}]}"#.utf8)
        XCTAssertNotNil(try StemsFile.decodeMetadata(fullBox))
    }
    func testParserSeeksAcrossLargeMediaDataWithoutReadingIt() throws {
        let original = try Data(contentsOf: fixture())
        let movie = try XCTUnwrap(boxes(original, in: 0..<original.count).first { $0.0 == "moov" }?.1)
        let url = try temporary(Data())
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let mediaSize = UInt32(512 * 1024 * 1024)
        var header = Data(repeating: 0, count: 8)
        put(mediaSize, into: &header, at: 0)
        header.replaceSubrange(4..<8, with: Data("mdat".utf8))
        try handle.write(contentsOf: header)
        try handle.seek(toOffset: UInt64(mediaSize))
        try handle.write(contentsOf: original[movie])
        let parsed = try StemsFile.readContainer(url: url)
        XCTAssertEqual(parsed?.parts.count, 4, "The parser must seek directly over sparse audio payloads")
    }
    func testRemoteStemHintSurvivesCredentialFreeIdentityAndKeepsLyricsStable() throws {
        let id = RemoteMediaIdentity(serverID: UUID(), songID: "song /?+", coverID: "cover", isStems: true)
        XCTAssertEqual(RemoteMediaIdentity(id.value), id)
        XCTAssertTrue(RemoteMediaIdentity(id.value)?.isStems == true)
        XCTAssertEqual(id.lyricsIdentity, RemoteMediaIdentity(serverID: id.serverID, songID: id.songID).value)
        let json = Data(#"{"id":"native","title":"Native","path":"Music/song.stem.mp4","suffix":"mp4","isVideo":true}"#.utf8)
        let record = try JSONDecoder().decode(SubsonicRecord.self, from: json)
        XCTAssertTrue(record.isStemCandidate)
        XCTAssertTrue(RemoteMediaIdentity(record.catalogItem.mediaItem(serverID: id.serverID).id)?.isStems == true)
        XCTAssertFalse(record.catalogItem.mediaItem(serverID: id.serverID).isVideo)
    }
}
