import XCTest
import AVFoundation
@testable import Medio

private struct PresentationLyricsFixture: LyricsRepository {
    func loadLyrics(forMediaPath path: String) async throws -> String? { "[00:01.000][00:05.000]Refrain\n[00:03.000][00:07.000]Next line" }
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {}
    func deleteLyrics(forMediaPath path: String) async throws {}
}

@MainActor
final class PlayerPresentationTests: XCTestCase {
    func testRepeatedLyricFadesAtTheEndOfEachOccurrence() async throws {
        let store = PlaybackStore()
        store.nowPlaying = MediaItem(id: "repeat.mp3", title: "Refrain", isVideo: false)
        store.playback = PlaybackState(positionMs: 2_950, durationMs: 10_000)
        let vm = NowPlayingViewModel(playbackStore: store, playbackService: InMemoryPlaybackService(store: store), lyricsRepository: PresentationLyricsFixture())
        vm.syncFromStore()
        for _ in 0..<100 where vm.lyricsLines.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.activeLyricLineIndex, 0)
        XCTAssertLessThan(vm.lyricVisibilityForLine(0), 0.4)
        store.playback.positionMs = 5_500
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(vm.lyricVisibilityForLine(0), 1, accuracy: 0.01)
        store.playback.positionMs = 6_950
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertLessThan(vm.lyricVisibilityForLine(0), 0.4)
    }
    func testThinLyricsSitBetweenCoverAndTitleBeforeTransport() {
        let placements = PlayerLayoutStore.placements(PlayerLayoutStore.defaults)
        let cover = placements.first { $0.tile.control == .artwork }!
        let title = placements.first { $0.tile.control == .title }!
        let preview = placements.first { $0.tile.control == .shortLyrics }!
        let seek = placements.first { $0.tile.control == .seek }!
        XCTAssertGreaterThanOrEqual(preview.row, cover.row + cover.tile.height)
        XCTAssertGreaterThanOrEqual(title.row, preview.row + preview.tile.height)
        XCTAssertLessThanOrEqual(preview.row + preview.tile.height, seek.row)
        assertNoOverlap(PlayerLayoutStore.defaults)
    }

    func testEnablingPreviewInSavedCustomLayoutDoesNotRewriteItsPositions() {
        var cover = PlayerTile(.artwork); cover.column = 0; cover.row = 2
        var title = PlayerTile(.title); title.column = 0; title.row = 6
        var seek = PlayerTile(.seek); seek.column = 0; seek.row = 7
        var play = PlayerTile(.playPause); play.column = 1; play.row = 8
        let customized = [cover, title, seek, play]
        let original = customized
        let presented = PlayerLayoutStore.presentationTiles(customized, lyricsPreviewEnabled: true, editing: false)
        XCTAssertEqual(customized, original)
        XCTAssertEqual(presented.first { $0.control == .artwork }, cover)
        XCTAssertEqual(presented.first { $0.control == .title }?.row, 7)
        XCTAssertEqual(presented.first { $0.control == .shortLyrics }?.row, 6)
        XCTAssertEqual(presented.first { $0.control == .seek }?.row, 8)
        assertNoOverlap(presented)
        XCTAssertEqual(PlayerLayoutStore.presentationTiles(customized, lyricsPreviewEnabled: true, editing: true), original)
    }

    func testHidingPreviewClosesItsRowWithoutRemovingItFromSavedLayout() {
        let original = PlayerLayoutStore.defaults
        let preview = original.first { $0.control == .shortLyrics }!
        let seek = original.first { $0.control == .seek }!
        let hidden = PlayerLayoutStore.presentationTiles(original, lyricsPreviewEnabled: false, editing: false)
        XCTAssertFalse(hidden.contains { $0.control == .shortLyrics })
        XCTAssertTrue(hidden.contains { $0.control == .lyricsPreview }, "The large lyrics control is independent of the thin line setting")
        XCTAssertEqual(hidden.first { $0.control == .seek }?.row, seek.row! - preview.height)
        XCTAssertTrue(original.contains { $0.control == .shortLyrics })
        XCTAssertEqual(PlayerLayoutStore.presentationTiles(original, lyricsPreviewEnabled: false, editing: true), original)
        XCTAssertEqual(PlayerLayoutStore.presentationTiles(original, lyricsPreviewEnabled: true, editing: false), original)
        assertNoOverlap(hidden)
    }

    func testPlaybackUsesCompactRowsAndPreservesFullSizeLyricsControl() {
        let metrics = PlayerPlaybackMetrics(tiles: PlayerLayoutStore.defaults, width: 345, artworkHeight: 210)
        XCTAssertLessThan(metrics.height, 700)
        let frames = metrics.placements.map { metrics.frame(for: $0) }
        for index in frames.indices {
            for other in frames.indices where other > index { XCTAssertFalse(frames[index].intersects(frames[other])) }
        }
        let lyrics = metrics.placements.first { $0.tile.control == .lyricsPreview }!
        XCTAssertEqual(lyrics.tile.width, 4); XCTAssertEqual(lyrics.tile.height, 2)
        XCTAssertEqual(metrics.frame(for: lyrics).height, 112, accuracy: 0.1)
    }

    func testPortraitCoverUsesAvailableWidthWithOrWithoutShortLyrics() throws {
        for width in [CGFloat(284), 357, 560] {
            for previewEnabled in [true, false] {
                let tiles = PlayerLayoutStore.presentationTiles(PlayerLayoutStore.defaults, lyricsPreviewEnabled: previewEnabled, editing: false)
                let metrics = PlayerPlaybackMetrics(tiles: tiles, width: width)
                let cover = try XCTUnwrap(metrics.placements.first { $0.tile.control == .artwork })
                let title = try XCTUnwrap(metrics.placements.first { $0.tile.control == .title })
                let frame = metrics.frame(for: cover)
                XCTAssertEqual(frame.width, width, accuracy: 0.1)
                XCTAssertEqual(frame.height, width, accuracy: 0.1)
                XCTAssertGreaterThanOrEqual(metrics.frame(for: title).minY, frame.maxY)
            }
        }
    }
    func testWaveformReadsRealAudioIntoBoundedPeaks() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        for index in 0..<16_000 { buffer.floatChannelData![0][index] = Float(sin(Double(index) / 8)) * 0.5 }
        do { let output = try AVAudioFile(forWriting: file, settings: format.settings); try output.write(from: buffer) }
        let waveform = try await MixWaveformReader.read(path: file.path, tail: true)
        XCTAssertEqual(waveform.peaks.count, 720)
        XCTAssertEqual(waveform.duration, 2, accuracy: 0.01)
        XCTAssertGreaterThan(waveform.peaks.max() ?? 0, 0.9)
        XCTAssertEqual(waveform.amplitude(at: 10), 0)
    }

    func testPreviewInsertionDoesNotSplitCustomizedVerticalControls() {
        var cover = PlayerTile(.artwork); cover.column = 0; cover.row = 0
        var title = PlayerTile(.title); title.column = 0; title.row = 4
        var volume = PlayerTile(.volume); volume.column = 3; volume.row = 4; volume.width = 1; volume.height = 2
        var seek = PlayerTile(.seek); seek.column = 0; seek.row = 6
        let presented = PlayerLayoutStore.presentationTiles([cover, title, volume, seek], lyricsPreviewEnabled: true, editing: false)
        XCTAssertEqual(presented.first { $0.control == .shortLyrics }?.row, 4)
        XCTAssertEqual(presented.first { $0.control == .volume }?.row, 5)
        XCTAssertEqual(presented.first { $0.control == .volume }?.height, volume.height)
        assertNoOverlap(presented)
    }

    func testLandscapeClosesArtworkRowsEvenWhenCustomizedIntoMiddle() {
        var title = PlayerTile(.title); title.column = 0; title.row = 0
        var cover = PlayerTile(.artwork); cover.column = 0; cover.row = 1
        var preview = PlayerTile(.shortLyrics); preview.column = 0; preview.row = 5
        var seek = PlayerTile(.seek); seek.column = 0; seek.row = 6
        let customized = [title, cover, preview, seek]
        let landscape = PlayerLayoutStore.presentationTilesExcluding([.artwork], from: customized)
        XCTAssertFalse(landscape.contains { $0.control == .artwork })
        XCTAssertEqual(landscape.first { $0.control == .title }?.row, 0)
        XCTAssertEqual(landscape.first { $0.control == .shortLyrics }?.row, 1)
        XCTAssertEqual(landscape.first { $0.control == .seek }?.row, 2)
        XCTAssertEqual(customized.first { $0.control == .artwork }, cover)
        XCTAssertEqual(PlayerLayoutStore.presentationTilesExcluding([], from: customized), customized)
        assertNoOverlap(landscape)
    }

    func testNativeStemMixNeverSumsTheMasterAndItsParts() {
        let container = StemsContainer(masterTrackID: 1, parts: (2...5).map { StemPart(trackID: Int32($0), name: "Part \($0)", colorHex: "#9972CF") })
        var settings = NativeStemSettings()
        XCTAssertEqual(settings.masterVolume, 1)
        XCTAssertEqual((0..<4).map { settings.volume(part: $0) }, [0, 0, 0, 0])
        settings.mode = .stems; settings.levels = [0.5, 0.7, 1, 0.9]; settings.solo = [1, 2]; settings.muted = [2]
        XCTAssertEqual(settings.masterVolume, 0)
        let mix = NativeStemAudioMix.make(container: container, settings: settings)
        let expected: [Float] = [0, 0, 0.7, 0, 0]
        XCTAssertEqual(mix.inputParameters.count, 5)
        for (index, parameters) in mix.inputParameters.enumerated() {
            var start: Float = -1, end: Float = -1; var range = CMTimeRange.zero
            XCTAssertTrue(parameters.getVolumeRamp(for: .zero, startVolume: &start, endVolume: &end, timeRange: &range))
            XCTAssertEqual(start, expected[index], accuracy: 0.001)
        }
    }
    func testNativeStemPlaybackKeepsOneItemAcrossMixEditsAndSeeking() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "native-five.stem", withExtension: "mp4", subdirectory: "VideoFixtures"))
        let player = AudioPlaybackService()
        let media = MediaItem(id: url.path, title: "Native Stems", isVideo: false)
        await player.setQueue([media, media], startAt: 0)
        for _ in 0..<100 where player.nativeStemPlayback == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let item = try XCTUnwrap(player.videoPlayer.currentItem)
        let state = try XCTUnwrap(player.nativeStemPlayback)
        XCTAssertEqual(state.container.parts.count, 4)
        XCTAssertEqual(state.settings.mode, .master)
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 5)
        player.updateNativeStems(path: url.path) { $0.mode = .stems; $0.solo = [2]; $0.levels[2] = 0.4 }
        XCTAssertTrue(player.videoPlayer.currentItem === item)
        XCTAssertEqual(player.nativeStemPlayback?.settings.volume(part: 2), 0.4)
        await player.seek(toMs: 2_000)
        XCTAssertEqual(player.videoPlayer.currentTime().seconds, 2, accuracy: 0.15)
        await player.updateQueue([media, media, media], currentIndex: 0, preservingCurrentItem: true)
        XCTAssertTrue(player.videoPlayer.currentItem === item)
        XCTAssertEqual(player.nativeStemPlayback?.settings.mode, .stems)
        XCTAssertLessThanOrEqual(player.bufferedPlayerItemCount, 3)
        await player.pause()
    }

    func testNativeStemQueueAdvancesWhileLookaheadPreparesAndPauseWinsPendingPlay() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "native-five.stem", withExtension: "mp4", subdirectory: "VideoFixtures"))
        let player = AudioPlaybackService()
        let media = MediaItem(id: url.path, title: "Native Stems", isVideo: false)
        var latest: PlaybackUpdate?
        let observation = player.playbackUpdates.sink { latest = $0 }
        await player.setQueue([media, media, media], startAt: 0)
        await player.play()
        await player.skipNext()
        XCTAssertEqual(latest?.queueIndex, 1)
        XCTAssertEqual(latest?.isPlaying, true)
        XCTAssertNotNil(player.videoPlayer.currentItem)
        XCTAssertLessThanOrEqual(player.bufferedPlayerItemCount, 3)

        let replacement = Task { await player.setQueue([media, media], startAt: 0) }
        await Task.yield()
        var playIssued = false
        let pendingPlay = Task { playIssued = true; await player.play() }
        while !playIssued { await Task.yield() }
        await player.pause()
        await replacement.value
        await pendingPlay.value
        XCTAssertEqual(player.videoPlayer.rate, 0)
        XCTAssertEqual(latest?.isPlaying, false, "An earlier pending Play must not override the later Pause")
        withExtendedLifetime(observation) {}
    }

    private func assertNoOverlap(_ tiles: [PlayerTile], file: StaticString = #filePath, line: UInt = #line) {
        var occupied = Set<Int>()
        for placement in PlayerLayoutStore.placements(tiles) {
            for row in placement.row..<placement.row + placement.tile.height {
                for column in placement.column..<placement.column + placement.tile.width {
                    XCTAssertTrue(occupied.insert(row * 4 + column).inserted, "Player controls must not overlap", file: file, line: line)
                }
            }
        }
    }
}
