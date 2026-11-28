import XCTest
import AVFoundation
import Combine
@testable import Medio

@MainActor
final class AutoMixTests: XCTestCase {
    private func item(_ name: String, video: Bool = false) -> MediaItem {
        MediaItem(id: "/music/\(name).\(video ? "mp4" : "mp3")", title: name, isVideo: video)
    }
    private func withController(_ test: (AutoMixController, UserDefaults) throws -> Void) rethrows {
        let suite = "Medio.AutoMixTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try test(AutoMixController(defaults: defaults), defaults)
    }

    func testDisabledUntilCollectionIsActivated() {
        withController { controller, _ in
            let tracks = [item("one"), item("two")]
            XCTAssertFalse(controller.configuration.enabled)
            controller.prepare(queue: tracks)
            XCTAssertNil(controller.session)
            XCTAssertFalse(AutoMixRules.permits(from: tracks[0], to: tracks[1], session: controller.session, enabled: false))
            controller.activate(collectionID: "album", title: "Album", items: tracks)
            XCTAssertTrue(controller.isEnabled(collectionID: "album"))
            XCTAssertTrue(AutoMixRules.permits(from: tracks[0], to: tracks[1], session: controller.session, enabled: true))
        }
    }

    func testDifferentQueueCannotInheritCollectionAndShuffleRetainsScope() {
        withController { controller, _ in
            let tracks = [item("one"), item("two"), item("three")]
            controller.activate(collectionID: "album", title: "Album", items: tracks)
            controller.prepare(queue: [tracks[2], tracks[0], tracks[1]])
            XCTAssertEqual(controller.session?.collectionID, "album")
            controller.prepare(queue: [tracks[0], item("unrelated")])
            XCTAssertNil(controller.session)
            controller.prepare(queue: tracks)
            XCTAssertEqual(controller.session?.collectionID, "album")
        }
    }

    func testDuplicateOccurrencesDoNotMatchDifferentCollection() {
        withController { controller, _ in
            let one = item("one"), two = item("two")
            controller.activate(collectionID: "duplicates", title: "Duplicates", items: [one, one, two])
            controller.prepare(queue: [one, two, two])
            XCTAssertNil(controller.session)
            controller.prepare(queue: [two, one, one])
            XCTAssertEqual(controller.session?.collectionID, "duplicates")
        }
    }

    func testExplicitIdentitySeparatesCollectionsWithIdenticalSongsAndSurvivesQueueEdits() {
        withController { controller, _ in
            let tracks = [item("one"), item("two")]
            controller.activate(collectionID: "first", title: "First", items: tracks)
            controller.activate(collectionID: "second", title: "Second", items: tracks)
            controller.selectCollectionForNextQueue("first")
            controller.prepare(queue: tracks)
            XCTAssertEqual(controller.session?.collectionID, "first")
            controller.selectCollectionForNextQueue("second")
            controller.prepare(queue: tracks)
            XCTAssertEqual(controller.session?.collectionID, "second")
            controller.selectCollectionForNextQueue(nil)
            controller.prepare(queue: tracks)
            XCTAssertNil(controller.session)
            controller.prepare(queue: Array(tracks.reversed()))
            XCTAssertNil(controller.session, "Editing an explicitly unmixed queue cannot activate an identical saved collection.")
            controller.activate(collectionID: "first", title: "First", items: tracks)
            XCTAssertNil(controller.session, "Enabling another collection cannot steal the playing collection's explicit identity.")
            controller.selectCollectionForNextQueue("missing-or-disabled")
            controller.prepare(queue: tracks)
            XCTAssertNil(controller.session)
            controller.selectCollectionForNextQueue("first")
            controller.prepare(queue: Array(tracks.reversed()))
            XCTAssertEqual(controller.session?.collectionID, "first")
            controller.prepare(queue: tracks)
            XCTAssertEqual(controller.session?.collectionID, "first", "Subsequent edits retain the consumed explicit identity.")
            let added = item("new-song")
            controller.prepare(queue: tracks + [added])
            XCTAssertEqual(controller.session?.collectionID, "first")
            XCTAssertTrue(controller.session?.trackIDs.contains(added.id) ?? false)
            controller.prepare(queue: [tracks[0]])
            XCTAssertNil(controller.session, "A one-song queue cannot blend.")
            XCTAssertTrue(controller.isEnabled(collectionID: "first"), "Reducing a queue does not disable its saved collection preference.")
            controller.prepare(queue: tracks + [added])
            XCTAssertEqual(controller.session?.trackIDs.count, 3)
        }
    }

    func testSettingsAndPairOverridesPersistOnlyForTheirCollection() {
        withController { controller, defaults in
            let tracks = [item("one"), item("two")]
            controller.activate(collectionID: "first", title: "First", items: tracks)
            let custom = AutoMixRule(style: .linear, duration: 4, switchBeforeEnd: 8, nextStart: 12)
            controller.setOverride(custom, collectionID: "first", fromID: tracks[0].id, toID: tracks[1].id)
            XCTAssertEqual(controller.rule(fromID: tracks[0].id, toID: tracks[1].id), custom)
            let restored = AutoMixController(defaults: defaults)
            XCTAssertNil(restored.session)
            restored.prepare(queue: tracks)
            XCTAssertEqual(restored.session?.collectionID, "first")
            XCTAssertEqual(restored.rule(fromID: tracks[0].id, toID: tracks[1].id), custom)
            restored.activate(collectionID: "second", title: "Second", items: tracks)
            XCTAssertEqual(restored.rule(fromID: tracks[0].id, toID: tracks[1].id), restored.configuration.rule)
            restored.activate(collectionID: "first", title: "First", items: tracks)
            restored.setOverride(nil, collectionID: "first", fromID: tracks[0].id, toID: tracks[1].id)
            XCTAssertEqual(restored.rule(fromID: tracks[0].id, toID: tracks[1].id), restored.configuration.rule)
        }
    }

    func testDeactivatedCollectionStaysOffAfterQueueReloadAndMasterOffIsRespected() {
        withController { controller, defaults in
            let tracks = [item("one"), item("two")]
            controller.activate(collectionID: "album", title: "Album", items: tracks)
            controller.configuration.enabled = false
            XCTAssertFalse(controller.isEnabled(collectionID: "album"))
            XCTAssertFalse(AutoMixRules.permits(from: tracks[0], to: tracks[1], session: controller.session, enabled: controller.configuration.enabled))
            controller.deactivate(collectionID: "album")
            let restored = AutoMixController(defaults: defaults)
            restored.prepare(queue: tracks)
            XCTAssertNil(restored.session)
            XCTAssertFalse(restored.isEnabled(collectionID: "album"))
        }
    }

    func testVideoAndTracksOutsideScopeNeverMix() {
        let from = item("one"), to = item("two"), video = item("film", video: true)
        let session = AutoMixSession(collectionID: "album", title: "Album", trackIDs: [from.id, to.id, video.id])
        XCTAssertFalse(AutoMixRules.permits(from: from, to: video, session: session, enabled: true))
        XCTAssertFalse(AutoMixRules.permits(from: video, to: to, session: session, enabled: true))
        XCTAssertFalse(AutoMixRules.permits(from: from, to: item("other"), session: session, enabled: true))
        XCTAssertFalse(AutoMixRules.permits(from: from, to: to, session: nil, enabled: true))
        XCTAssertFalse(AutoMixRules.permits(from: from, to: to, session: session, enabled: true, outgoingUsesVocalMix: true))
        XCTAssertFalse(AutoMixRules.permits(from: from, to: to, session: session, enabled: true, incomingUsesVocalMix: true))
    }

    func testRepeatOneAndFinalQueueItemDoNotAdvanceButRepeatAllWraps() {
        XCTAssertNil(AutoMixRules.nextIndex(after: 0, count: 2, repeatMode: .one))
        XCTAssertNil(AutoMixRules.nextIndex(after: 1, count: 2, repeatMode: .off))
        XCTAssertEqual(AutoMixRules.nextIndex(after: 1, count: 2, repeatMode: .all), 0)
        XCTAssertEqual(AutoMixRules.nextIndex(after: 0, count: 2, repeatMode: .off), 1)
        XCTAssertNil(AutoMixRules.nextIndex(after: 0, count: 1, repeatMode: .all))
        XCTAssertNil(AutoMixRules.nextIndex(after: -1, count: 2, repeatMode: .off))
    }

    func testEqualPowerKeepsEnergyConstantAndFadeEndpointsAreExact() {
        for progress in stride(from: 0.0, through: 1.0, by: 0.05) {
            let volume = AutoMixRules.volumes(progress: progress, style: .equalPower)
            XCTAssertEqual(volume.outgoing * volume.outgoing + volume.incoming * volume.incoming, 1, accuracy: 0.00001)
        }
        XCTAssertEqual(AutoMixRules.volumes(progress: 0, style: .equalPower).outgoing, 1)
        XCTAssertEqual(AutoMixRules.volumes(progress: 0, style: .equalPower).incoming, 0)
        XCTAssertEqual(AutoMixRules.volumes(progress: 1, style: .equalPower).outgoing, 0, accuracy: 0.00001)
        XCTAssertEqual(AutoMixRules.volumes(progress: 1, style: .equalPower).incoming, 1)
        XCTAssertEqual(AutoMixRules.volumes(progress: 0.25, style: .linear).outgoing, 0.75)
        XCTAssertEqual(AutoMixRules.volumes(progress: 0.25, style: .linear).incoming, 0.25)
        XCTAssertEqual(AutoMixRules.volumes(progress: 0, style: .cut).incoming, 1)
    }

    func testShortTracksAndInvalidSavedTimingCannotCreateUnboundedTransition() {
        let invalid = AutoMixRule(style: .linear, duration: .infinity, switchBeforeEnd: .nan, nextStart: -10)
        let rule = AutoMixRules.effectiveRule(invalid, outgoingDuration: 4)!
        XCTAssertEqual(rule.switchBeforeEnd, 2)
        XCTAssertEqual(rule.duration, 2)
        XCTAssertEqual(rule.nextStart, 0)
        XCTAssertNil(AutoMixRules.effectiveRule(invalid, outgoingDuration: .nan))
        XCTAssertNil(AutoMixRules.effectiveRule(invalid, outgoingDuration: 0))
        XCTAssertEqual(AutoMixRule(duration: 100, switchBeforeEnd: 100, nextStart: 100).normalized.duration, 30)
    }

    private func makeAudioTracks(in folder: URL) throws -> [MediaItem] {
        return try ["one", "two"].enumerated().map { index, name -> MediaItem in
            let url = folder.appendingPathComponent("\(name).wav")
            let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
            buffer.frameLength = buffer.frameCapacity
            let samples = buffer.floatChannelData![0]
            for frame in 0..<Int(buffer.frameLength) {
                samples[frame] = Float(sin(Double(frame) * 2 * .pi * Double(220 + index * 110) / 22_050) * 0.05)
            }
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return MediaItem(id: url.path, title: name, isVideo: false)
        }
    }

    func testEditingQueueDuringRealBlendCancelsTailAndRetainsCurrentPlayback() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AutoMix-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "Medio.AutoMixQueueTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracks = try makeAudioTracks(in: folder)
        let controller = AutoMixController(defaults: defaults)
        controller.configuration.rule = AutoMixRule(duration: 0.8, switchBeforeEnd: 1, nextStart: 0)
        controller.activate(collectionID: "test", title: "Test", items: tracks)
        let service = AudioPlaybackService(autoMix: controller)
        var latest: PlaybackUpdate?
        let subscription = service.playbackUpdates.sink { latest = $0 }
        defer { subscription.cancel() }
        await service.setQueue(tracks, startAt: 0)
        await service.play()
        let deadline = Date().addingTimeInterval(5)
        while controller.transition == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(controller.transition)
        guard controller.transition != nil else { await service.pause(); return }
        let activeItem = service.videoPlayer.currentItem
        await service.updateQueue([tracks[1]], currentIndex: 0, preservingCurrentItem: true)
        XCTAssertNil(controller.transition)
        XCTAssertFalse(service.hasAutoMixTail)
        XCTAssertTrue(service.videoPlayer.currentItem === activeItem)
        XCTAssertEqual(service.videoPlayer.volume, 1)
        XCTAssertEqual(latest?.item?.id, tracks[1].id)
        XCTAssertEqual(latest?.queueIndex, 0)
        XCTAssertEqual(latest?.queue.count, 1)
        XCTAssertNil(controller.session)
        await service.pause()
    }

    func testRealLocalAudioBlendsAndBothPlayersPauseThenCleanUp() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AutoMix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "Medio.AutoMixAudioTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracks = try makeAudioTracks(in: folder)
        let controller = AutoMixController(defaults: defaults)
        controller.configuration.rule = AutoMixRule(duration: 0.8, switchBeforeEnd: 1, nextStart: 0)
        controller.activate(collectionID: "test", title: "Test", items: tracks)
        let service = AudioPlaybackService(autoMix: controller)
        var latest: PlaybackUpdate?
        let subscription = service.playbackUpdates.sink { latest = $0 }
        defer { subscription.cancel() }
        await service.setQueue(tracks, startAt: 0)
        await service.play()
        let startsBefore = Date().addingTimeInterval(5)
        while controller.transition == nil && Date() < startsBefore {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(controller.transition, "Real AVQueuePlayer should start a local-audio blend before the first track ends.")
        guard controller.transition != nil else { await service.pause(); return }
        XCTAssertEqual(latest?.item?.id, tracks[1].id)
        XCTAssertEqual(latest?.queueIndex, 1)
        XCTAssertEqual(controller.transition?.fromItem.id, tracks[0].id)
        XCTAssertTrue(service.hasAutoMixTail)
        await service.pause()
        // AVPlayer's transport rate can settle after the pause command is accepted.
        let pausesBefore = Date().addingTimeInterval(0.5)
        while service.isAutoMixTailPlaying && Date() < pausesBefore {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(service.isAutoMixTailPlaying)
        XCTAssertFalse(latest?.isPlaying ?? true)
        let pausedProgress = controller.transition?.progress
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(controller.transition?.progress, pausedProgress)
        await service.play()
        let completesBefore = Date().addingTimeInterval(3)
        while controller.transition != nil && Date() < completesBefore {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(controller.transition)
        XCTAssertFalse(service.hasAutoMixTail)
        XCTAssertEqual(latest?.item?.id, tracks[1].id)
        XCTAssertEqual(service.videoPlayer.volume, 1)
        await service.pause()
    }

    func testFadeProgressUsesMediaClockSoPauseDoesNotConsumeBlend() {
        XCTAssertEqual(AutoMixRules.progress(incomingPosition: 12, start: 10, duration: 4), 0.5)
        XCTAssertEqual(AutoMixRules.progress(incomingPosition: 12, start: 10, duration: 4), 0.5)
        XCTAssertEqual(AutoMixRules.progress(incomingPosition: 18, start: 10, duration: 4), 1)
        XCTAssertEqual(AutoMixRules.progress(incomingPosition: 8, start: 10, duration: 4), 0)
        XCTAssertEqual(AutoMixRules.progress(incomingPosition: .nan, start: 10, duration: 4), 0)
    }
}
