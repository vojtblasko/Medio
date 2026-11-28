import XCTest
import AVFoundation
import UIKit
@testable import Medio

final class HomeLyricsTests: XCTestCase {
    func testContentDeduplicationIgnoresWallClock() {
        var first = HomeLyricsSnapshot(title: "Song", artist: "Artist", line: "One line", nextLine: "Next line", isPlaying: true, enabled: true, updatedAt: Date(timeIntervalSince1970: 10))
        var later = first
        later.updatedAt = Date(timeIntervalSince1970: 20)
        XCTAssertEqual(first.contentIdentity, later.contentIdentity)
        first.line = "A new line"
        XCTAssertNotEqual(first.contentIdentity, later.contentIdentity)
    }

    func testInactiveWidgetDoesNotKeepShowingLiveLyrics() {
        let snapshot = HomeLyricsSnapshot.empty(date: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(snapshot.isRecent(at: Date(timeIntervalSince1970: 189)))
        XCTAssertFalse(snapshot.isRecent(at: Date(timeIntervalSince1970: 190)))
    }

    func testPhraseUpdatesCoalesceAndPlaybackChangesCanBypassLimit() {
        let last = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(HomeLyricsUpdatePolicy.delay(since: last, now: Date(timeIntervalSince1970: 110), minimumInterval: 30), 20)
        XCTAssertEqual(HomeLyricsUpdatePolicy.delay(since: last, now: Date(timeIntervalSince1970: 140), minimumInterval: 30), 0)
        XCTAssertEqual(HomeLyricsUpdatePolicy.delay(since: nil, now: Date(), minimumInterval: 30), 0)
    }

    func testAnimatedArtworkRejectsInvalidOrIncompatibleAspectRatios() {
        XCTAssertTrue(AnimatedArtworkStore.isSupportedAspectRatio(1))
        XCTAssertTrue(AnimatedArtworkStore.isSupportedAspectRatio(0.75))
        XCTAssertFalse(AnimatedArtworkStore.isSupportedAspectRatio(16.0 / 9))
        XCTAssertFalse(AnimatedArtworkStore.isSupportedAspectRatio(.nan))
        XCTAssertFalse(AnimatedArtworkStore.isSupportedAspectRatio(.infinity))
        XCTAssertFalse(AnimatedArtworkStore.isSupportedAspectRatio(0))
    }

    func testTimelineAdvancesPhrasesAtPlaybackRateAndExpires() {
        var snapshot = HomeLyricsSnapshot(title: "Song", artist: "Artist", line: "First", nextLine: "Second", isPlaying: true, enabled: true, updatedAt: Date(timeIntervalSince1970: 100))
        snapshot.playbackPositionMs = 10_000
        snapshot.playbackDurationMs = 120_000
        snapshot.playbackRate = 2
        snapshot.timedCues = [HomeLyricsCue(startMs: 10_000, line: "First", nextLine: "Second"), HomeLyricsCue(startMs: 20_000, line: "Second", nextLine: "")]
        let entries = snapshot.scheduledEntries(at: snapshot.updatedAt)
        XCTAssertEqual(entries[1].date, Date(timeIntervalSince1970: 105))
        XCTAssertEqual(entries[1].snapshot.line, "Second")
        XCTAssertFalse(entries.last!.snapshot.isPlaying)
        XCTAssertEqual(snapshot.scheduledEntries(at: Date(timeIntervalSince1970: 106)).first?.snapshot.line, "Second")
    }

    func testPausedTimelineDoesNotAdvanceKnownPhrases() {
        var snapshot = HomeLyricsSnapshot.empty(date: Date(timeIntervalSince1970: 100))
        snapshot.timedCues = [HomeLyricsCue(startMs: 10, line: "Later", nextLine: "")]
        XCTAssertEqual(snapshot.scheduledEntries(at: Date(timeIntervalSince1970: 101)).count, 1)
    }

    @MainActor
    func testLateSeekKeepsFutureLyricsBeyondFirst256Phrases() async throws {
        let lyrics = (0..<400).map { index in
            let seconds = index * 2
            return String(format: "[%02d:%02d.00]Phrase %d", seconds / 60, seconds % 60, index)
        }.joined(separator: "\n")
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        let item = MediaItem(id: "/isolated-library/long-song.mp3", title: "Long Song", artist: nil, album: nil, isVideo: false)
        await service.setQueue([item], startAt: 0)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: HomeLyricsTestRepository(text: lyrics))
        vm.syncFromStore()
        let deadline = Date().addingTimeInterval(3)
        while vm.lyricsLines.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(vm.lyricsLines.isEmpty)
        await service.seek(toMs: 700_000)
        while vm.playback.positionMs != 700_000 && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let cues = vm.homeLyricsTimedCues()
        XCTAssertLessThanOrEqual(cues.count, 256)
        XCTAssertTrue(cues.contains { $0.startMs == 700_000 && $0.line == "Phrase 350" })
        XCTAssertTrue(cues.contains { $0.startMs == 702_000 && $0.line == "Phrase 351" })
        XCTAssertGreaterThan(try XCTUnwrap(cues.first?.startMs), 0)
    }

    @MainActor
    func testAnimatedCoverImportsRealVideoAndPreviewAndPersistsAssociation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "MedioAnimatedArtworkTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cover.mov")
        try await makeCoverVideo(at: source, width: 64, height: 64)
        let managed = root.appendingPathComponent("Managed", isDirectory: true)
        let store = AnimatedArtworkStore(defaults: defaults, directory: managed)
        let song = "/isolated-library/song.m4a"
        try await store.importVideo(from: source, forMediaPath: song)
        let asset = try XCTUnwrap(store.asset(forMediaPath: song))
        let video = try XCTUnwrap(store.videoURL(forMediaPath: song))
        let preview = try XCTUnwrap(store.previewURL(forMediaPath: song))
        XCTAssertNotEqual(video, source)
        XCTAssertTrue(video.isFileURL)
        XCTAssertEqual(try Data(contentsOf: video), try Data(contentsOf: source))
        let image = try XCTUnwrap(UIImage(contentsOfFile: preview.path))
        XCTAssertEqual(image.size.width / image.size.height, 1, accuracy: 0.01)
        try FileManager.default.removeItem(at: source)
        let reopened = AnimatedArtworkStore(defaults: defaults, directory: managed)
        XCTAssertEqual(reopened.asset(forMediaPath: song)?.id, asset.id)
        XCTAssertTrue(reopened.hasArtwork(forMediaPath: song))
        store.remove(forMediaPath: song)
        XCTAssertFalse(store.hasArtwork(forMediaPath: song))
        XCTAssertNil(store.videoURL(forMediaPath: song))
        // An already published native artwork may still request these files until the next launch.
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
        _ = AnimatedArtworkStore(defaults: defaults, directory: managed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
    }

    @MainActor
    func testInstrumentalGapsNeverPublishInternalPauseMarkers() async throws {
        let lyrics = "1\n00:00:01,000 --> 00:00:03,000\nBefore the gap\n\n2\n00:00:07,000 --> 00:00:09,000\nAfter the gap\n"
        let store = PlaybackStore()
        let service = InMemoryPlaybackService(store: store)
        await service.setQueue([MediaItem(id: "/isolated-library/gap.mp3", title: "Song", artist: nil, album: nil, isVideo: false)], startAt: 0)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: service, lyricsRepository: HomeLyricsTestRepository(text: lyrics))
        vm.syncFromStore()
        let deadline = Date().addingTimeInterval(3)
        while vm.lyricsLines.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        await service.seek(toMs: 4_000)
        while vm.playback.positionMs != 4_000 && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let display = vm.homeLyricsCurrentDisplayLines()
        XCTAssertEqual(display.line, String(localized: "Instrumental"))
        XCTAssertEqual(display.nextLine, "After the gap")
        let cues = vm.homeLyricsTimedCues()
        XCTAssertTrue(cues.contains { $0.line == String(localized: "Instrumental") })
        XCTAssertFalse(cues.contains { $0.line.contains("⟪pause:") || $0.nextLine.contains("⟪pause:") })
    }

    @MainActor
    func testAnimatedCoverRejectsWideVideoAndEmptyFilesWithoutAssociation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "MedioAnimatedArtworkTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AnimatedArtworkStore(defaults: defaults, directory: root.appendingPathComponent("Managed"))
        let wide = root.appendingPathComponent("wide.mov")
        try await makeCoverVideo(at: wide, width: 64, height: 36)
        do { try await store.importVideo(from: wide, forMediaPath: "wide"); XCTFail("Wide artwork should be rejected") }
        catch AnimatedArtworkStore.ImportError.unsupportedAspect {}
        catch { XCTFail("Unexpected error: \(error)") }
        let empty = root.appendingPathComponent("empty.mov")
        try Data().write(to: empty)
        do { try await store.importVideo(from: empty, forMediaPath: "empty"); XCTFail("An empty asset should be rejected") }
        catch {}
        XCTAssertFalse(store.hasArtwork(forMediaPath: "wide"))
        XCTAssertFalse(store.hasArtwork(forMediaPath: "empty"))
    }

    @MainActor
    private func makeCoverVideo(at url: URL, width: Int, height: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32ARGB, nil, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let bytes = CVPixelBufferGetBaseAddress(buffer) { memset(bytes, 120, CVPixelBufferGetDataSize(buffer)) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for second in 0..<2 {
            let deadline = Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(second), preferredTimescale: 600)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 2, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}

private struct HomeLyricsTestRepository: LyricsRepository {
    let text: String
    func loadLyrics(forMediaPath path: String) async throws -> String? { text }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {}
    func deleteLyrics(forMediaPath path: String) async throws {}
}
