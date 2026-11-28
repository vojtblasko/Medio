@preconcurrency import AVFoundation
import Combine
import Accelerate
import CoreGraphics
@preconcurrency import Foundation
import UIKit

@MainActor
protocol PlaybackVideoProviding: AnyObject {
    var videoPlayer: AVPlayer { get }
}

@MainActor
final class AudioPlaybackService: NSObject, ObservableObject, PlaybackService, PlaybackServicePublishing, PlaybackVideoProviding {
    private let session: AVAudioSession
    private let player: AVQueuePlayer
    let directVideo = DirectVideoPlayback()
    private func resumeTransport() { if directVideo.identity != nil { directVideo.play() } else { player.play() } }
    private func pauseTransport() { player.pause(); directVideo.pause() }

    private let deviceSongs: @MainActor () -> [FileInfo]

    nonisolated(unsafe) private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var currentItemObservation: NSKeyValueObservation?
    private var durationObservation: NSKeyValueObservation?
    private var remoteItemObservation: NSKeyValueObservation?
    private var didPlayToEndObserver: NSObjectProtocol?
    private var vocalCacheObservation: AnyCancellable?
    private var resourceObservations: Set<AnyCancellable> = []
    private var isInBackground = false
    private var isPowerSaving = false
    private(set) var playbackObservationInterval: TimeInterval = 0

    private var queue: [MediaItem] = []
    private var originalQueue: [MediaItem] = []
    private var order: [Int] = [] // maps visible queue index -> originalQueue index
    private var currentIndex: Int? = nil
    private var isPlaying: Bool = false
    private var positionMs: Int = 0
    private var durationMs: Int? = nil
    private var audioLevels: [Double] = PlaybackAudioLevels.resting
    private var repeatMode: RepeatMode = .off
    private var shuffleEnabled: Bool = false
    private var shuffleSeed: UInt64? = nil
    private var requestedPlaying: Bool? = nil
    private let playerWindowSize = 3
    private var playerItemIndices: [ObjectIdentifier: Int] = [:]
    private var queueRevision: UInt64 = 0
    private var lastPublishedQueueRevision: UInt64 = 0
    private var seekGeneration: UInt64 = 0
    private var playbackIntentGeneration: UInt64 = 0
    private var playerWindowPreparation: Task<Void, Never>?
    private var playerWindowPreparationGeneration: UInt64 = 0
    private let spectrumReader = AudioSpectrumReader()
    private var spectrumTask: Task<Void, Never>?
    private var spectrumRequestID: UUID?
    private var spectrumPath: String?
    private var spectrumPositionMs: Int?

    private let autoMix: AutoMixController
    private var autoMixObservation: AnyCancellable?
    private var autoMixTail: AVPlayer?
    private var autoMixPreparation: Task<Void, Never>?
    private var autoMixFade: Task<Void, Never>?
    private var autoMixGeneration: UInt64 = 0
    private var autoMixPreparedItem: ObjectIdentifier?
    private var autoMixIncomingDuration: Double?
    private var autoMixSuppressedItem: ObjectIdentifier?
    private var autoMixPreparationFailedItem: ObjectIdentifier?
    private var autoMixActive: ActiveAutoMix?
    private struct ActiveAutoMix {
        var snapshot: AutoMixTransitionSnapshot
        var incomingStart: Double
    }

    @Published private(set) var preparingVideos = Set<String>()
    @Published var videoPreparationError: String?
    var isPreparingCurrentVideo: Bool { preparingVideos.contains(currentItemID ?? "") }
    private var videoPreparationTasks: [UUID: Task<AVPlayerItem, Error>] = [:]
    private weak var preparedVideoItem: AVPlayerItem?
    private var videoSelectionGeneration = 0
    private var sidecarDiscoveryTask: Task<Void, Never>?
    private func discoverMovieSidecars(path: String, appliedPreferences: VideoFilePreferences? = nil) {
        sidecarDiscoveryTask?.cancel()
        sidecarDiscoveryTask = Task { [weak self] in
            let preferences = await MovieSidecarTracks.prepare(path: path)
            guard let self, !Task.isCancelled, self.currentItemID == path else { return }
            if self.directVideo.identity == path { self.directVideo.apply(preferences) }
            else if let appliedPreferences, preferences != appliedPreferences,
                    let current = self.player.currentItem,
                    self.playerItemIndices[ObjectIdentifier(current)] == self.currentIndex {
                do { try await self.applyVideoPreferences(path: path, preferences: preferences) }
                catch { AppLog.files.notice("Movie sidecars: \(error.localizedDescription, privacy: .private)") }
            }
        }
    }
    private var preparingVideoItem: ObjectIdentifier?
    func applyVideoPreferences(path: String, preferences: VideoFilePreferences) async throws {
        if directVideo.identity == path { directVideo.apply(preferences); return }
        guard let index = currentIndex, queue.indices.contains(index), queue[index].id == path,
              queue[index].isVideo, let previous = player.currentItem else { return }
        cancelAutoMix()
        videoSelectionGeneration += 1
        let generation = videoSelectionGeneration
        let sourceURL: URL?
        if let local = RemoteDownloads.localURL(path) { sourceURL = local }
        else if let original = previous.asset as? AVURLAsset { sourceURL = original.url }
        else if let remote = RemoteMediaIdentity(path) {
            let connection = try ExternalSourceStore.shared.connection(remote.serverID)
            sourceURL = try connection.url("stream", parameters: [URLQueryItem(name: "id", value: remote.songID)])
        } else { sourceURL = nil }
        let replacement = try await VideoPlaybackItem.item(path: path, preferences: preferences, sourceURL: sourceURL)
        try Task.checkCancellation()
        guard generation == videoSelectionGeneration, player.currentItem === previous, currentIndex == index else { return }
        let time = player.currentTime().isNumeric ? player.currentTime() : .zero, rate = player.rate
        let shouldResume = requestedPlaying ?? isPlaying
        let intentGeneration = playbackIntentGeneration
        preparedVideoItem = replacement
        guard player.canInsert(replacement, after: previous) else { throw CategorizationError.invalid("Unable to select this track") }
        playerItemIndices[ObjectIdentifier(replacement)] = index
        player.pause()
        player.insert(replacement, after: previous)
        player.advanceToNextItem()
        await replacement.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        guard player.currentItem === replacement else { return }
        if shouldResume, playbackIntentGeneration == intentGeneration { player.playImmediately(atRate: rate > 0 ? rate : 1) }
        publishUpdate()
    }

    @Published private(set) var nativeStemPlayback: NativeStemPlayback?
    @Published private(set) var nativeStemLoading: Set<String> = []
    private var nativeStemItems: [ObjectIdentifier: (path: String, container: StemsContainer)] = [:]
    private var nativeStemSettings: [String: NativeStemSettings] = [:]
    private var pendingStemItems = Set<ObjectIdentifier>()
    private var autoMixWrapPreparation: Task<Void, Never>?

    func updateNativeStems(path: String, _ edit: (inout NativeStemSettings) -> Void) {
        guard let item = player.currentItem, let record = nativeStemItems[ObjectIdentifier(item)], record.path == path else { return }
        var settings = nativeStemSettings[path] ?? NativeStemSettings()
        edit(&settings)
        settings.normalize()
        nativeStemSettings[path] = settings
        // A user edit ends an active outgoing blend before changing this song's mix.
        cancelAutoMix()
        item.audioMix = NativeStemAudioMix.make(container: record.container, settings: settings)
        nativeStemPlayback = NativeStemPlayback(path: path, container: record.container, settings: settings)
    }
    private func synchronizeNativeStems() {
        guard let item = player.currentItem, let record = nativeStemItems[ObjectIdentifier(item)] else {
            if nativeStemPlayback != nil { nativeStemPlayback = nil }
            return
        }
        let settings = nativeStemSettings[record.path] ?? NativeStemSettings()
        item.audioMix = NativeStemAudioMix.make(container: record.container, settings: settings)
        nativeStemPlayback = NativeStemPlayback(path: record.path, container: record.container, settings: settings)
    }

    private weak var vocalMixItem: AVPlayerItem?
    private var vocalMixPath: String?
    private var vocalTrackIDs: [CMPersistentTrackID] = []
    func hasVocalMix(path: String) -> Bool { vocalMixPath == path && vocalMixItem === player.currentItem && vocalMixItem != nil }
    func installVocalMix(path: String, stems: VocalStems) async throws {
        guard let previous = player.currentItem, let index = currentIndex, queue.indices.contains(index), queue[index].id == path else { throw VocalMixError.invalid("The playing song changed. Open this song again to use its prepared mix.") }
        cancelAutoMix()
        let composition = AVMutableComposition()
        var trackIDs: [CMPersistentTrackID] = []
        for url in [stems.vocals, stems.music] {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw VocalMixError.invalid("Unable to load the prepared audio.") }
            let duration = try await asset.load(.duration)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: .zero)
            trackIDs.append(track.trackID)
        }
        try Task.checkCancellation()
        guard player.currentItem === previous, currentIndex == index else { throw VocalMixError.invalid("The playing song changed. Its prepared mix is saved for next time.") }
        let replacement = AVPlayerItem(asset: composition)
        let time = player.currentTime().isNumeric ? player.currentTime() : .zero
        let rate = player.rate, resume = requestedPlaying ?? isPlaying
        let intentGeneration = playbackIntentGeneration
        guard player.canInsert(replacement, after: previous) else { throw VocalMixError.invalid("Unable to switch to the prepared mix.") }
        // Map the replacement before advancing so queue observers retain the same song.
        playerItemIndices[ObjectIdentifier(replacement)] = index
        vocalMixItem = replacement; vocalMixPath = path; vocalTrackIDs = trackIDs
        player.pause(); player.insert(replacement, after: previous); player.advanceToNextItem()
        await replacement.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        guard player.currentItem === replacement else { return }
        if resume, playbackIntentGeneration == intentGeneration { player.playImmediately(atRate: rate > 0 ? rate : 1) }
        publishUpdate()
    }
    func setVocalMix(path: String, vocals: Float, music: Float) {
        guard hasVocalMix(path: path), let item = vocalMixItem else { return }
        let mix = AVMutableAudioMix()
        mix.inputParameters = zip(vocalTrackIDs, [vocals, music]).map { trackID, level in
            let parameters = AVMutableAudioMixInputParameters()
            parameters.trackID = trackID
            parameters.setVolume(min(1, max(0, level)), at: .zero)
            return parameters
        }
        item.audioMix = mix
    }

    // Serialize player operations to avoid races when commands arrive rapidly.
    private var lastOperation: Task<Void, Never>? = nil

    private let updatesSubject: CurrentValueSubject<PlaybackUpdate, Never>
    var playbackUpdates: AnyPublisher<PlaybackUpdate, Never> { updatesSubject.eraseToAnyPublisher() }
    var videoPlayer: AVPlayer { player }

    #if targetEnvironment(simulator)
    @Published var simulatorVolume: Double = 1 {
        didSet {
            let levels = autoMixActive.map { transition in
                AutoMixRules.volumes(progress: transition.snapshot.progress, style: transition.snapshot.style)
            }
            player.volume = (levels?.incoming ?? 1) * playbackVolumeScale
            autoMixTail?.volume = (levels?.outgoing ?? 0) * playbackVolumeScale
            directVideo.simulatorVolume = Int32((simulatorVolume * 100).rounded())
        }
    }
    #endif

    private var playbackVolumeScale: Float {
        #if targetEnvironment(simulator)
        Float(simulatorVolume)
        #else
        1
        #endif
    }

    var bufferedPlayerItemCount: Int { player.items().count }
    var mappedPlayerItemCount: Int { playerItemIndices.count }
    var hasAutoMixTail: Bool { autoMixTail != nil }
    var isAutoMixTailPlaying: Bool { (autoMixTail?.rate ?? 0) > 0 }

    private func updatePositionFromPlayer(suppressMinorRegression: Bool) {
        guard directVideo.identity == nil else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        let updatedPositionMs = Int((seconds * 1000.0).rounded())
        let isMinorRegression = updatedPositionMs < positionMs
            && positionMs - updatedPositionMs <= 1_000
        if !suppressMinorRegression || !isPlaying || !isMinorRegression {
            positionMs = updatedPositionMs
        }
    }

    init(session: AVAudioSession = .sharedInstance(), autoMix: AutoMixController = .shared,
         deviceSongs: @escaping @MainActor () -> [FileInfo] = { [] }) {
        self.deviceSongs = deviceSongs
        self.autoMix = autoMix
        self.session = session
        self.player = AVQueuePlayer()
        self.updatesSubject = CurrentValueSubject(
            PlaybackUpdate(
                item: nil,
                queue: [],
                isPlaying: false,
                positionMs: 0,
                durationMs: nil,
                queueIndex: nil,
                repeatMode: .off,
                shuffleEnabled: false,
                audioLevels: PlaybackAudioLevels.resting
            )
        )
        super.init()
        directVideo.changed = { [weak self] in
            guard let self, self.directVideo.identity != nil else { return }
            self.positionMs = self.directVideo.positionMs; self.durationMs = self.directVideo.durationMs
            self.isPlaying = self.directVideo.playing
            if let error = self.directVideo.error { RemotePlaybackState.shared.state = .failed(error) }
            else { RemotePlaybackState.shared.state = .idle }
            self.publishUpdate(refreshSpectrum: false)
        }
        directVideo.ended = { [weak self] in Task { await self?.handleItemDidEnd() } }
        // Handle end-of-track behavior ourselves so repeat/queue logic is deterministic.
        player.actionAtItemEnd = .none
        configureAudioSession()
        wirePlayerObservers()
        ExternalSourceStore.shared.$servers.dropFirst().sink { [weak self] servers in
            guard let self, let index = self.currentIndex, self.queue.indices.contains(index),
                  let remote = RemoteMediaIdentity(self.queue[index].id),
                  !servers.contains(where: { $0.id == remote.serverID && $0.enabled }) else { return }
            self.cancelAutoMix(); self.directVideo.stop(); self.pauseTransport(); self.player.removeAllItems()
            self.requestedPlaying = false; self.isPlaying = false
            RemotePlaybackState.shared.state = .failed(String(localized: "This server is disabled or has been removed."))
            self.publishUpdate()
        }.store(in: &resourceObservations)
        OnlineAccessStore.shared.$masterEnabled.dropFirst().sink { [weak self] enabled in
            guard !enabled, let self, let index = self.currentIndex, self.queue.indices.contains(index), RemoteMediaIdentity(self.queue[index].id) != nil else { return }
            self.cancelAutoMix(); self.directVideo.stop(); self.pauseTransport(); self.player.removeAllItems()
            self.requestedPlaying = false; self.isPlaying = false
            RemotePlaybackState.shared.state = .failed(ExternalServerError.internetDisabled.localizedDescription)
            self.publishUpdate()
        }.store(in: &resourceObservations)
        autoMixObservation = autoMix.$configuration
            .combineLatest(autoMix.$session, autoMix.$overrides)
            .dropFirst()
            .sink { [weak self] _ in self?.cancelAutoMix() }
        vocalCacheObservation = NotificationCenter.default.publisher(for: .medioVocalStemsReady)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                let path = notification.userInfo?["path"] as? String
                Task { @MainActor [weak self] in
                    guard let self, let index = self.currentIndex, self.queue.indices.contains(index), self.queue[index].id == path else { return }
                    VocalMixController.shared.restoreCached(path: self.queue[index].id, player: self)
                }
            }
        publishUpdate()
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        statusObservation?.invalidate()
        currentItemObservation?.invalidate()
        durationObservation?.invalidate()
        if let didPlayToEndObserver { NotificationCenter.default.removeObserver(didPlayToEndObserver) }
        spectrumTask?.cancel()
        autoMixPreparation?.cancel()
        autoMixWrapPreparation?.cancel()
        autoMixFade?.cancel()
        playerWindowPreparation?.cancel()
    }

    // MARK: - PlaybackService

    func setQueue(_ items: [MediaItem], startAt index: Int) async {
        autoMix.selectAutomaticCollectionForNextQueue()
        let operation = configureQueue(items, startAt: index)
        await operation.value
    }

    func setQueue(_ items: [MediaItem], startAt index: Int, autoMixCollectionID: String?) async {
        autoMix.selectCollectionForNextQueue(autoMixCollectionID)
        let operation = configureQueue(items, startAt: index)
        await operation.value
    }

    /// Selection and its consumption stay synchronous, before either public entry point suspends.
    private func configureQueue(_ items: [MediaItem], startAt index: Int) -> Task<Void, Never> {
        directVideo.stop()
        videoPreparationTasks.values.forEach { $0.cancel() }
        videoPreparationTasks.removeAll()
        let availableSongs = deviceSongs()
        let items = items.map { MusicIdentity.preferredPlaybackItem($0, deviceSongs: availableSongs) }
        cancelAutoMix()
        autoMixSuppressedItem = nil
        autoMix.prepare(queue: items)
        let originalStartIndex = items.isEmpty ? nil : min(max(index, 0), items.count - 1)

        originalQueue = items
        if shuffleEnabled, items.count > 1 {
            let seed = UInt64(Date().timeIntervalSince1970 * 1_000)
            shuffleSeed = seed
            applyShuffle(seed: seed)
        } else {
            order = Array(0..<items.count)
        }
        rebuildVisibleQueue()
        currentIndex = originalStartIndex.flatMap { order.firstIndex(of: $0) }
        positionMs = 0
        durationMs = nil

        // Publish immediately so UI can render current track metadata without waiting
        // for AVQueuePlayer to finish rebuilding internal items.
        publishUpdate()

        // Ensure player updates are serialized.
        let operation = enqueueOperation { @MainActor in
            self.player.removeAllItems()
            self.playerItemIndices.removeAll()

            guard let start = self.currentIndex else {
                self.requestedPlaying = false
                self.isPlaying = false
                self.publishUpdate()
                return
            }

            await self.fillPlayerWindow(startingAt: start)
            self.publishUpdate()
        }
        return operation
    }

    /// Edits the visible queue without seeking or replacing the retained current player item.
    func updateQueue(_ items: [MediaItem], currentIndex index: Int, preservingCurrentItem: Bool) async {
        cancelAutoMix()
        autoMix.prepare(queue: items)
        let operation = enqueueOperation { @MainActor in
            let start = items.isEmpty ? nil : min(max(index, 0), items.count - 1)
            let activeItem = self.player.currentItem
            let oldIndex = self.currentIndex.flatMap { self.queue.indices.contains($0) ? $0 : nil }
            let sameTrack = start.flatMap { newIndex in oldIndex.map { self.queue[$0].id == items[newIndex].id } } ?? false
            let retainsCurrent = preservingCurrentItem && sameTrack && activeItem != nil
            let shouldPlay = self.requestedPlaying ?? self.isPlaying
            let intentGeneration = self.playbackIntentGeneration

            // Keep the displayed order, including duplicate occurrences, during manual edits.
            self.applyQueueEdit(items, retainedCurrentIndex: preservingCurrentItem && sameTrack ? start : nil)
            self.queue = items
            self.queueRevision &+= 1
            self.currentIndex = start
            self.playerItemIndices.removeAll()
            if retainsCurrent, let activeItem, let start {
                for item in self.player.items() where item !== activeItem { self.player.remove(item) }
                self.playerItemIndices[ObjectIdentifier(activeItem)] = start
            } else {
                self.player.removeAllItems()
                self.positionMs = 0
                self.durationMs = nil
            }
            if let start {
                await self.fillPlayerWindow(startingAt: start)
                if shouldPlay, self.playbackIntentGeneration == intentGeneration { self.resumeTransport() }
            } else {
                self.pauseTransport()
            }
            if self.playbackIntentGeneration == intentGeneration {
                self.requestedPlaying = shouldPlay && start != nil
                self.isPlaying = shouldPlay && start != nil
            }
            self.publishUpdate()
        }
        await operation.value
    }

    private func applyQueueEdit(_ items: [MediaItem], retainedCurrentIndex: Int?) {
        guard shuffleEnabled else {
            originalQueue = items
            order = Array(items.indices)
            return
        }
        // Retain the original order for Shuffle Off, reserving the active duplicate occurrence.
        let activeOriginal = currentIndex.flatMap { order.indices.contains($0) ? order[$0] : nil }
        var available: [MediaItem: [Int]] = [:]
        for index in originalQueue.indices.reversed() {
            if retainedCurrentIndex != nil && index == activeOriginal { continue }
            available[originalQueue[index], default: []].append(index)
        }
        var originals = originalQueue
        let identities = items.enumerated().map { index, item -> Int in
            if index == retainedCurrentIndex, let activeOriginal { return activeOriginal }
            if let existing = available[item]?.popLast() { return existing }
            originals.append(item)
            return originals.count - 1
        }
        let retained = identities.sorted()
        let positions = Dictionary(uniqueKeysWithValues: retained.enumerated().map { ($0.element, $0.offset) })
        originalQueue = retained.map { originals[$0] }
        order = identities.compactMap { positions[$0] }
    }

    func play() async {
        activateSessionIfNeeded()
        playbackIntentGeneration &+= 1
        let intentGeneration = playbackIntentGeneration
        let operation = enqueueOperation { @MainActor in
            guard self.playbackIntentGeneration == intentGeneration else { return }
            if self.directVideo.identity == nil, self.player.currentItem == nil || self.player.currentItem?.status == .failed, let index = self.currentIndex {
                await self.rebuildQueueStarting(at: index, preservePlaying: false)
            }
            guard self.playbackIntentGeneration == intentGeneration else { return }
            self.requestedPlaying = true
            self.resumeTransport()
            self.isPlaying = true
            self.resumeAutoMix()
            self.publishUpdate()
        }
        await operation.value

    }

    func pause() async {
        // A network probe or asynchronous seek must never delay a pause command.
        playbackIntentGeneration &+= 1
        requestedPlaying = false
        pauseTransport()
        autoMixTail?.pause()
        autoMixFade?.cancel()
        autoMixFade = nil
        isPlaying = false
        let seconds = player.currentTime().seconds
        if directVideo.identity == nil, seconds.isFinite {
            positionMs = Int((seconds * 1000.0).rounded())
        }
        publishUpdate()
    }

    func seek(toMs: Int) async {
        if directVideo.identity != nil { directVideo.seek(toMs); return }
        suppressAutoMixForCurrentItem()
        guard let item = player.currentItem else { return }
        seekGeneration &+= 1
        let generation = seekGeneration
        let ms = max(0, toMs)
        let t = CMTime(milliseconds: ms)
        let completed = await withCheckedContinuation { cont in
            player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { completed in
                cont.resume(returning: completed)
            }
        }
        guard completed, seekGeneration == generation, player.currentItem === item else { return }
        positionMs = ms
        publishUpdate()
    }

    func skipNext() async {
        suppressAutoMixForCurrentItem()
        let operation = enqueueOperation { @MainActor in
            guard let idx = self.currentIndex else { return }

            // Repeat one always restarts current track instead of advancing.
            if self.repeatMode == .one {
                await self.seek(toMs: 0)
                if self.isPlaying {
                    self.activateSessionIfNeeded()
                    self.requestedPlaying = true
                    self.resumeTransport()
                    self.publishUpdate()
                }
                return
            }

            // At end of queue
            if idx + 1 >= self.order.count {
                switch self.repeatMode {
                case .all:
                    // wrap to first
                    if !self.order.isEmpty {
                        self.currentIndex = 0
                        await self.rebuildQueueStarting(at: 0, preservePlaying: true)
                    }
                    return
                case .off, .one:
                    self.requestedPlaying = false
                    self.pauseTransport()
                    self.isPlaying = false
                    self.publishUpdate()
                    return
                }
            }

            // Normal advance
            let shouldPlay = self.requestedPlaying ?? self.isPlaying
            let intentGeneration = self.playbackIntentGeneration
            self.currentIndex = idx + 1
            self.player.advanceToNextItem()
            await self.fillPlayerWindow(startingAt: idx + 1)
            if shouldPlay, self.playbackIntentGeneration == intentGeneration {
                self.requestedPlaying = true
                self.resumeTransport()
                self.isPlaying = true
            }
            self.positionMs = 0
            self.durationMs = nil
            self.publishUpdate()
        }
        await operation.value
    }

    func skipPrevious() async {
        suppressAutoMixForCurrentItem()
        let operation = enqueueOperation { @MainActor in
            guard let idx = self.currentIndex else { return }

            // If we're a few seconds in, "previous" means restart.
            if self.positionMs > 3_000 {
                await self.seek(toMs: 0)
                return
            }

            // If at first item and repeat all, go to last
            if idx == 0 {
                if self.repeatMode == .all, !self.order.isEmpty {
                    let lastIndex = self.order.count - 1
                    self.currentIndex = lastIndex
                    await self.rebuildQueueStarting(at: lastIndex, preservePlaying: self.isPlaying)
                    return
                } else {
                    // At first item and not repeating all -> restart
                    await self.seek(toMs: 0)
                    return
                }
            }

            let prevIndex = idx - 1
            self.currentIndex = prevIndex
            await self.rebuildQueueStarting(at: prevIndex, preservePlaying: self.isPlaying)
        }
        await operation.value
    }

    func toggleShuffle() async {
        cancelAutoMix()
        let operation = enqueueOperation { @MainActor in
            let currentOriginalIndex = self.currentIndex.flatMap { index in
                self.order.indices.contains(index) ? self.order[index] : nil
            }
            self.shuffleEnabled.toggle()
            if self.shuffleEnabled {
                // generate a seed and shuffle order deterministically
                let seed = UInt64(Date().timeIntervalSince1970 * 1000.0)
                self.shuffleSeed = seed
                self.applyShuffle(seed: seed)
            } else {
                // restore original order
                self.order = Array(0..<(self.originalQueue.count))
            }
            self.rebuildVisibleQueue()

            self.currentIndex = currentOriginalIndex.flatMap { originalIndex in
                self.order.firstIndex(of: originalIndex)
            } ?? (self.queue.isEmpty ? nil : 0)

            if let idx = self.currentIndex {
                await self.rebuildQueueStarting(at: idx, preservePlaying: self.isPlaying)
            } else {
                self.player.removeAllItems()
                self.publishUpdate()
            }
        }
        await operation.value
    }

    func cycleRepeatMode() async {
        cancelAutoMix()
        switch repeatMode {
        case .off: repeatMode = .one
        case .one: repeatMode = .all
        case .all: repeatMode = .off
        }
        publishUpdate()
    }
}

// MARK: - Wiring / observers

private extension AudioPlaybackService {
    func configureAudioSession() {
        do {
            try session.setCategory(.playback, mode: .default, options: [])
        } catch {
            // Best-effort; playback may still work without session configuration.
        }
    }

    func activateSessionIfNeeded() {
        do { try session.setActive(true, options: []) } catch {}
    }

    func wirePlayerObservers() {
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.directVideo.identity == nil else { return }
                if self.fallBackToDirectVideo() { return }
                self.updateRemotePlaybackStatus()
                if player.currentItem?.status == .failed {
                    self.cancelAutoMix(); self.requestedPlaying = false; self.isPlaying = false; self.publishUpdate(); return
                }
                let playerReportsPlaying = player.timeControlStatus == .playing
                if let requestedPlaying = self.requestedPlaying {
                    if requestedPlaying {
                        self.isPlaying = true
                        if playerReportsPlaying {
                            self.requestedPlaying = nil
                        }
                    } else {
                        if playerReportsPlaying {
                            self.pauseTransport()
                        } else {
                            self.requestedPlaying = nil
                        }
                        self.isPlaying = false
                    }
                } else {
                    self.isPlaying = playerReportsPlaying
                }
                self.publishUpdate()
            }
        }

        currentItemObservation = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.directVideo.identity == nil else { return }
                // Keep internal index in sync with player's currentItem
                self.syncCurrentIndexWithPlayerCurrentItem()
                self.observePlaybackDuration()
                self.observeRemotePlaybackItem()
                self.publishUpdate()
                if let current = self.player.currentItem, self.preparedVideoItem !== current,
                   self.preparingVideoItem != ObjectIdentifier(current), let index = self.currentIndex,
                   self.queue.indices.contains(index), self.queue[index].isVideo {
                    let path = self.queue[index].id
                    let preferences = VideoFilePreferences.load(path)
                    if preferences.audioID != nil || preferences.captionID != nil || preferences.embeddedAudioName != nil || preferences.embeddedCaptionName != nil || preferences.captionsDisabled == true {
                        self.preparingVideoItem = ObjectIdentifier(current)
                        defer { if self.preparingVideoItem == ObjectIdentifier(current) { self.preparingVideoItem = nil } }
                        do { try await self.applyVideoPreferences(path: path, preferences: preferences) }
                        catch {
                            AppLog.files.error("Video tracks: \(error.localizedDescription, privacy: .private)")
                            if self.player.currentItem === current { await self.pause() }
                        }
                    }
                }
            }
        }

        isInBackground = UIApplication.shared.applicationState == .background
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
                     .NSProcessInfoPowerStateDidChange, UserDefaults.didChangeNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] notification in
                    guard let self else { return }
                    if notification.name == UIApplication.didEnterBackgroundNotification { self.isInBackground = true }
                    if notification.name == UIApplication.willEnterForegroundNotification { self.isInBackground = false }
                    self.updateResourceUsage()
                }
                .store(in: &resourceObservations)
        }
        updateResourceUsage()
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self,
                      let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
                self.cancelAutoMix()
                self.pauseTransport()
                self.requestedPlaying = false
                self.isPlaying = false
                self.publishUpdate()
            }.store(in: &resourceObservations)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                self.cancelAutoMix()
                if let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                   AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable {
                    self.pauseTransport()
                    self.requestedPlaying = false
                    self.isPlaying = false
                    self.publishUpdate()
                }
            }.store(in: &resourceObservations)

        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let endedItem = notification.object as? AVPlayerItem else { return }
            let endedItemID = ObjectIdentifier(endedItem)
            Task { @MainActor in
                guard self.player.items().contains(where: { ObjectIdentifier($0) == endedItemID }) else { return }
                await self.handleItemDidEnd()
            }
        }
    }

    func updateResourceUsage() {
        let saving = ProcessInfo.processInfo.isLowPowerModeEnabled
            || UserDefaults.standard.bool(forKey: "medio.performance.manualSaver")
        let interval: TimeInterval = isInBackground || saving ? 1 : 0.1
        let spectrumPolicyChanged = isPowerSaving != saving
        isPowerSaving = saving
        if playbackObservationInterval != interval {
            playbackObservationInterval = interval
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: interval, preferredTimescale: 600), queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.directVideo.identity == nil else { return }
                    self.updatePositionFromPlayer(suppressMinorRegression: true)
                    if let duration = self.player.currentItem?.duration, duration.isNumeric, duration.seconds.isFinite {
                        self.durationMs = Int((duration.seconds * 1000).rounded())
                    } else {
                        self.durationMs = nil
                    }
                    self.evaluateAutoMix()
                    self.publishUpdate()
                }
            }
            publishUpdate()
        } else if spectrumPolicyChanged {
            publishUpdate()
        }
    }

    func handleItemDidEnd() async {
        cancelAutoMix()
        let intentGeneration = playbackIntentGeneration
        switch repeatMode {
        case .one:
            await seek(toMs: 0)
            guard playbackIntentGeneration == intentGeneration else { return }
            await play()
            return
        case .all, .off:
            break
        }

        // If we've reached the end of the visible queue
        if let idx = currentIndex, idx + 1 >= order.count {
            if repeatMode == .all, !order.isEmpty {
                let operation = enqueueOperation { @MainActor in
                    guard self.playbackIntentGeneration == intentGeneration else { return }
                    await self.rebuildQueueStarting(at: 0, preservePlaying: true)
                }
                await operation.value
            } else {
                player.pause()
                requestedPlaying = false
                isPlaying = false
                publishUpdate()
            }
            return
        }

        // otherwise normal flow: advance to next
        let operation = enqueueOperation { @MainActor in
            guard self.playbackIntentGeneration == intentGeneration else { return }
            if let idx = self.currentIndex, idx + 1 < self.order.count {
                self.currentIndex = idx + 1
                self.player.advanceToNextItem()
                await self.fillPlayerWindow(startingAt: idx + 1)
                if self.playbackIntentGeneration == intentGeneration {
                    self.requestedPlaying = true
                    self.resumeTransport()
                    self.isPlaying = true
                }
                self.positionMs = 0
                self.durationMs = nil
                self.publishUpdate()
            }
        }
        await operation.value
    }

    func rebuildQueueStarting(at start: Int, preservePlaying: Bool) async {
        cancelAutoMix()
        let intentGeneration = playbackIntentGeneration
        // Rebuild the AVQueuePlayer items from the visible order starting at `start`.
        player.removeAllItems()
        playerItemIndices.removeAll()

        currentIndex = start
        await fillPlayerWindow(startingAt: start)
        positionMs = 0
        durationMs = nil

        if preservePlaying, playbackIntentGeneration == intentGeneration {
            activateSessionIfNeeded()
            requestedPlaying = true
            resumeTransport()
            isPlaying = true
        } else if playbackIntentGeneration == intentGeneration {
            requestedPlaying = false
            isPlaying = false
        }

        publishUpdate()
    }

    func syncCurrentIndexWithPlayerCurrentItem() {
        guard let playerItem = player.currentItem else { return }
        currentIndex = playerItemIndices[ObjectIdentifier(playerItem)] ?? currentIndex
        prunePlayerItemIndices()
        synchronizeNativeStems()
        if let index = currentIndex, queue.indices.contains(index), !queue[index].isVideo, RemoteMediaIdentity(queue[index].id) == nil,
           !StemsFile.isCandidate(URL(fileURLWithPath: queue[index].id)) {
            VocalMixController.shared.restoreCached(path: queue[index].id, player: self)
        }
    }

    func rebuildVisibleQueue() {
        queue = order.compactMap { index in
            originalQueue.indices.contains(index) ? originalQueue[index] : nil
        }
        queueRevision &+= 1
    }

    /// Keep only the current item and a small look-ahead in AVQueuePlayer. The complete logical
    /// queue stays available to the UI without creating thousands of AVPlayerItems.
    func fillPlayerWindow(startingAt start: Int, deferNativeLookahead: Bool = true) async {
        if deferNativeLookahead {
            playerWindowPreparationGeneration &+= 1
            playerWindowPreparation?.cancel()
            playerWindowPreparation = nil
        }
        guard queue.indices.contains(start), currentIndex == start else { return }
        if queue[start].isVideo {
            let media = queue[start]
            do {
                let url: URL
                var suffix = URL(fileURLWithPath: media.id).pathExtension.lowercased()
                if let local = RemoteDownloads.localURL(media.id) { url = local; suffix = local.pathExtension.lowercased() }
                else if let remote = RemoteMediaIdentity(media.id) {
                    let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                    url = try connection.url("stream", parameters: [.init(name: "id", value: remote.songID)])
                    suffix = (try? await OpenSubsonicClient.shared.song(connection: connection, id: remote.songID))?.fileExtension?.lowercased() ?? ""
                } else { url = URL(fileURLWithPath: media.id) }
                guard !Task.isCancelled, currentIndex == start, queue[start].id == media.id else { return }
                if let remote = RemoteMediaIdentity(media.id), RemoteDownloads.localURL(media.id) == nil { _ = try ExternalSourceStore.shared.connection(remote.serverID) }
                if !["mp4", "m4v", "mov", "qt"].contains(suffix) {
                    directVideo.install(url: url, identity: media.id)
                    discoverMovieSidecars(path: media.id)
                    return
                }
            } catch { RemotePlaybackState.shared.state = .failed(error.localizedDescription); return }
        }
        directVideo.stop()
        let revision = queueRevision
        defer { prunePlayerItemIndices() }
        let desiredCount = min(playerWindowSize, queue.count - start)
        var loadedCount = player.items().count

        while loadedCount < desiredCount {
            let logicalIndex = start + loadedCount
            guard queue.indices.contains(logicalIndex) else { break }
            let media = queue[logicalIndex]
            if media.isVideo && logicalIndex != start { return }
            let nativeStems = !media.isVideo && (StemsFile.isCandidate(URL(fileURLWithPath: media.id)) || RemoteMediaIdentity(media.id)?.isStems == true)
            if loadedCount > 0, deferNativeLookahead, (nativeStems || media.isVideo) {
                let generation = playerWindowPreparationGeneration
                playerWindowPreparation = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.fillPlayerWindow(startingAt: start, deferNativeLookahead: false)
                    if self.playerWindowPreparationGeneration == generation { self.playerWindowPreparation = nil }
                }
                return
            }
            guard !Task.isCancelled else { return }
            let item = await playbackItem(for: media)
            let itemID = ObjectIdentifier(item)
            defer { pendingStemItems.remove(itemID) }
            guard !Task.isCancelled, revision == queueRevision, currentIndex == start,
                  player.items().count == loadedCount else { return }
            let previousItem = player.items().last
            guard player.canInsert(item, after: previousItem) else { break }
            player.insert(item, after: previousItem)
            playerItemIndices[ObjectIdentifier(item)] = logicalIndex
            loadedCount += 1
        }
    }

    func prunePlayerItemIndices() {
        let retainedIDs = Set(player.items().map(ObjectIdentifier.init))
        playerItemIndices = playerItemIndices.filter { retainedIDs.contains($0.key) }
        nativeStemItems = nativeStemItems.filter { retainedIDs.contains($0.key) || pendingStemItems.contains($0.key) }
    }

    func playbackItem(for item: MediaItem) async -> AVPlayerItem {
        let remote = RemoteMediaIdentity(item.id)
        let url: URL
        if let cached = RemoteDownloads.localURL(item.id) { url = cached }
        else if let remote {
            do {
                let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                url = try connection.url("stream", parameters: [.init(name: "id", value: remote.songID)])
            } catch {
                RemotePlaybackState.shared.state = .failed(error.localizedDescription)
                return AVPlayerItem(url: URL(string: "medio-unavailable://server")!)
            }
        } else { url = URL(fileURLWithPath: item.id) }
        if !item.isVideo && (StemsFile.isCandidate(url) || remote?.isStems == true) {
            nativeStemLoading.insert(item.id)
            defer { nativeStemLoading.remove(item.id) }
            do {
                if let container = try await StemsFile.inspect(url: url, declaredStems: remote?.isStems == true) {
                    let asset = AVURLAsset(url: url)
                    let tracks = try await asset.loadTracks(withMediaType: .audio)
                    let composition = AVMutableComposition()
                    for source in tracks {
                        guard let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: source.trackID), target.trackID == source.trackID else {
                            throw VocalMixError.invalid(String(localized: "Unable to load the original stem tracks."))
                        }
                        let range = try await source.load(.timeRange)
                        try target.insertTimeRange(range, of: source, at: range.start)
                    }
                    try Task.checkCancellation()
                    let result = AVPlayerItem(asset: composition)
                    let settings = nativeStemSettings[item.id] ?? NativeStemSettings()
                    result.audioMix = NativeStemAudioMix.make(container: container, settings: settings)
                    let identifier = ObjectIdentifier(result)
                    nativeStemItems[identifier] = (item.id, container)
                    pendingStemItems.insert(identifier)
                    if nativeStemSettings.count >= 32, nativeStemSettings[item.id] == nil, let first = nativeStemSettings.keys.first { nativeStemSettings[first] = nil }
                    nativeStemSettings[item.id] = settings
                    return result
                }
            } catch { AppLog.playback.debug("Native stem controls unavailable: \(error.localizedDescription, privacy: .private)") }
            guard !Task.isCancelled else { return AVPlayerItem(url: URL(string: "medio-unavailable://stems")!) }
            // A transcoded server stream can contain only the original stereo mix.
            // For malformed local containers, select only the first audio track.
            if let safe = try? await nativeMasterItem(url: url) { return safe }
            return AVPlayerItem(url: URL(string: "medio-unavailable://stems")!)
        }
        if item.isVideo {
            videoPreparationError = nil
            do {
                let id = UUID()
                let preferences = VideoFilePreferences.load(item.id)
                let work = Task { @MainActor in try await VideoPlaybackItem.item(path: item.id, preferences: preferences, sourceURL: url) }
                videoPreparationTasks[id] = work
                defer { videoPreparationTasks[id] = nil }
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                preparedVideoItem = result
                discoverMovieSidecars(path: item.id, appliedPreferences: preferences)
                return result
            } catch is CancellationError { return AVPlayerItem(url: URL(string: "medio-unavailable://cancelled-video")!) }
            catch { videoPreparationError = error.localizedDescription; AppLog.playback.error("Video preparation: \(error.localizedDescription, privacy: .private)") }
        }
        let result = AVPlayerItem(url: url)
        if remote != nil { result.preferredForwardBufferDuration = isPowerSaving ? 10 : 20 }
        return result
    }
    private func nativeMasterItem(url: URL) async throws -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        guard let source = try await asset.loadTracks(withMediaType: .audio).first else { throw VocalMixError.invalid(String(localized: "Unable to load the original stem tracks.")) }
        let composition = AVMutableComposition()
        guard let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: source.trackID) else { throw VocalMixError.invalid(String(localized: "Unable to load the original stem tracks.")) }
        let range = try await source.load(.timeRange)
        try target.insertTimeRange(range, of: source, at: range.start)
        return AVPlayerItem(asset: composition)
    }

    /// Paused items still become ready asynchronously. Publish their duration
    /// without waiting for playback's periodic clock to start ticking.
    private func observePlaybackDuration() {
        durationObservation?.invalidate()
        durationObservation = nil
        guard let item = player.currentItem else { return }
        durationObservation = item.observe(\.duration, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.publishUpdate(refreshSpectrum: false)
            }
        }
    }

    func observeRemotePlaybackItem() {
        remoteItemObservation?.invalidate(); remoteItemObservation = nil
        guard let index = currentIndex, queue.indices.contains(index), RemoteMediaIdentity(queue[index].id) != nil else { RemotePlaybackState.shared.state = .idle; return }
        guard let item = player.currentItem else { return }
        remoteItemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.directVideo.identity == nil else { return }
                if self.fallBackToDirectVideo() { return }
                self.updateRemotePlaybackStatus()
                if self.player.currentItem?.status == .failed {
                    self.cancelAutoMix(); self.requestedPlaying = false; self.isPlaying = false; self.publishUpdate()
                }
            }
        }
    }

    private func fallBackToDirectVideo() -> Bool {
        guard directVideo.identity == nil, let index = currentIndex, queue.indices.contains(index), queue[index].isVideo,
              player.currentItem?.status == .failed else { return false }
        let media = queue[index]
        do {
            let url: URL
            if let local = RemoteDownloads.localURL(media.id) { url = local }
            else if let remote = RemoteMediaIdentity(media.id) {
                let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                url = try connection.url("stream", parameters: [.init(name: "id", value: remote.songID)])
            } else { url = URL(fileURLWithPath: media.id) }
            let resume = requestedPlaying ?? isPlaying
            player.pause(); player.removeAllItems(); playerItemIndices.removeAll()
            directVideo.install(url: url, identity: media.id)
            discoverMovieSidecars(path: media.id)
            if resume { directVideo.play() }
            return true
        } catch { RemotePlaybackState.shared.state = .failed(error.localizedDescription); return false }
    }

    func updateRemotePlaybackStatus() {
        guard let index = currentIndex, queue.indices.contains(index), RemoteMediaIdentity(queue[index].id) != nil else {
            RemotePlaybackState.shared.state = .idle; return
        }
        if player.currentItem?.status == .failed {
            RemotePlaybackState.shared.state = .failed(videoPreparationError ?? (queue[index].isVideo
                ? String(localized: "This video could not be played. Its format may be unsupported, or the server may not permit video streaming.")
                : String(localized: "Unable to stream this audio. Check the connection and server login, then tap Play to retry.")))
        } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            RemotePlaybackState.shared.state = .loading
        } else { RemotePlaybackState.shared.state = .idle }
    }

    func enqueueOperation(_ op: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let prev = lastOperation
        let task = Task { @MainActor in
            if let p = prev { _ = await p.value }
            await op()
        }
        lastOperation = task
        return task
    }

    // Fisher-Yates deterministic shuffle using a uint64 RNG
    func applyShuffle(seed: UInt64) {
        guard originalQueue.count > 1 else {
            order = Array(0..<originalQueue.count)
            return
        }
        var rng = seed
        func next() -> UInt64 {
            rng &+= 0x9e3779b97f4a7c15
            var z = rng
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }

        var arr = Array(0..<originalQueue.count)
        var i = arr.count - 1
        while i > 0 {
            let r = Int(next() % UInt64(i + 1))
            arr.swapAt(i, r)
            i -= 1
        }
        order = arr
    }

    func publishUpdate(refreshSpectrum: Bool = true) {
        if directVideo.identity == nil, let duration = player.currentItem?.duration, duration.isNumeric,
           duration.seconds.isFinite, duration.seconds > 0,
           duration.seconds < Double(Int.max) / 1_000 {
            durationMs = Int((duration.seconds * 1_000).rounded())
        }
        let item: MediaItem? = {
            guard let idx = currentIndex, queue.indices.contains(idx) else { return nil }
            return queue[idx]
        }()
        if refreshSpectrum { refreshAudioLevels(for: item) }

        let previous = updatesSubject.value
        guard queueRevision != lastPublishedQueueRevision || previous.item != item
            || previous.isPlaying != isPlaying || previous.positionMs != positionMs
            || previous.durationMs != durationMs || previous.queueIndex != currentIndex
            || previous.repeatMode != repeatMode || previous.shuffleEnabled != shuffleEnabled
            || previous.audioLevels != audioLevels else { return }
        lastPublishedQueueRevision = queueRevision
        updatesSubject.send(
            PlaybackUpdate(
                item: item,
                queue: queue,
                isPlaying: isPlaying,
                positionMs: positionMs,
                durationMs: durationMs,
                queueIndex: currentIndex,
                repeatMode: repeatMode,
                shuffleEnabled: shuffleEnabled,
                audioLevels: audioLevels
            )
        )
    }

    func suppressAutoMixForCurrentItem() {
        let itemID = player.currentItem.map(ObjectIdentifier.init)
        cancelAutoMix()
        autoMixSuppressedItem = itemID
    }

    func cancelAutoMix() {
        autoMixGeneration &+= 1
        autoMixPreparation?.cancel()
        autoMixPreparation = nil
        autoMixWrapPreparation?.cancel()
        autoMixWrapPreparation = nil
        autoMixFade?.cancel()
        autoMixFade = nil
        autoMixTail?.pause()
        autoMixTail?.cancelPendingPrerolls()
        autoMixTail = nil
        autoMixPreparedItem = nil
        autoMixPreparationFailedItem = nil
        autoMixIncomingDuration = nil
        autoMixActive = nil
        player.volume = playbackVolumeScale
        player.automaticallyWaitsToMinimizeStalling = true
        autoMix.publishTransition(nil)
    }

    /// Reuses the regular position observer; nothing runs for disabled AutoMix or distant tracks.
    func evaluateAutoMix() {
        guard autoMixActive == nil, isPlaying, player.timeControlStatus == .playing,
              autoMix.configuration.enabled, let index = currentIndex, queue.indices.contains(index),
              let next = AutoMixRules.nextIndex(after: index, count: queue.count, repeatMode: repeatMode),
              AutoMixRules.permits(from: queue[index], to: queue[next], session: autoMix.session, enabled: true,
                outgoingUsesVocalMix: hasVocalMix(path: queue[index].id),
                incomingUsesVocalMix: VocalMixController.shared.preparedPath == queue[next].id
                    || VocalMixController.shared.preparingPath == queue[next].id),
              let current = player.currentItem, current.status == .readyToPlay,
              autoMixPreparationFailedItem != ObjectIdentifier(current),
              let durationMs, let rule = AutoMixRules.effectiveRule(
                autoMix.rule(fromID: queue[index].id, toID: queue[next].id),
                outgoingDuration: Double(durationMs) / 1_000)
        else { return }
        let remaining = Double(durationMs - positionMs) / 1_000
        if autoMixSuppressedItem == ObjectIdentifier(current) {
            // Seeking out of the blend window permits the next normal boundary again.
            guard remaining > rule.switchBeforeEnd + 0.5 else { return }
            autoMixSuppressedItem = nil
        }
        guard remaining > 0, remaining <= rule.switchBeforeEnd + 4 else { return }
        if next == 0, player.items().count == 1 {
            if autoMixWrapPreparation == nil {
                let generation = autoMixGeneration
                let media = queue[0]
                autoMixWrapPreparation = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let wrapItem = await self.playbackItem(for: media)
                    let identifier = ObjectIdentifier(wrapItem)
                    defer {
                        self.pendingStemItems.remove(identifier)
                        self.prunePlayerItemIndices()
                        if self.autoMixGeneration == generation { self.autoMixWrapPreparation = nil }
                    }
                    guard !Task.isCancelled, generation == self.autoMixGeneration,
                          self.player.currentItem === current, self.player.items().count == 1 else { return }
                    if self.player.canInsert(wrapItem, after: current) {
                        self.playerItemIndices[identifier] = 0
                        self.player.insert(wrapItem, after: current)
                        self.evaluateAutoMix()
                    }
                }
            }
            return
        }
        guard let incoming = player.items().dropFirst().first,
              playerItemIndices[ObjectIdentifier(incoming)] == next else { return }
        if autoMixPreparedItem != ObjectIdentifier(current), autoMixPreparation == nil {
            prepareAutoMixTail(for: current, incoming: incoming, requiresTail: rule.style != .cut)
        }
        guard remaining <= max(0.06, rule.switchBeforeEnd), autoMixPreparedItem == ObjectIdentifier(current) else { return }
        if rule.style != .cut, autoMixTail?.currentItem?.status != .readyToPlay { return }
        beginAutoMix(from: index, to: next, rule: rule, duration: rule.style == .cut ? 0 : min(rule.duration, remaining))
    }

    func prepareAutoMixTail(for item: AVPlayerItem, incoming: AVPlayerItem, requiresTail: Bool) {
        let generation = autoMixGeneration
        let identifier = ObjectIdentifier(item)
        // Reuse the exact local asset and any ordinary audio mix.
        let tailItem = AVPlayerItem(asset: item.asset)
        tailItem.audioMix = item.audioMix
        let tail = AVPlayer(playerItem: tailItem)
        tail.automaticallyWaitsToMinimizeStalling = false
        tail.volume = 0
        tail.actionAtItemEnd = .pause
        let preparationTime = player.currentTime()
        autoMixPreparation = Task { @MainActor [weak self] in
            // Queued AVPlayerItems intentionally stay .unknown until they become current.
            // Preflight the incoming asset instead of waiting for an impossible ready status.
            let playable = (try? await incoming.asset.load(.isPlayable)) == true
            let incomingDuration = try? await incoming.asset.load(.duration)
            let incomingUsesCachedMix: Bool
            if let url = (incoming.asset as? AVURLAsset)?.url {
                incomingUsesCachedMix = await VocalSeparator.shared.cachedStems(source: url) != nil
            } else { incomingUsesCachedMix = false }
            let ready = requiresTail ? await tail.seek(to: preparationTime, toleranceBefore: .zero, toleranceAfter: .zero) : true
            guard !Task.isCancelled, let self, self.autoMixGeneration == generation,
                  self.player.currentItem === item else { tail.pause(); return }
            self.autoMixPreparation = nil
            guard playable, !incomingUsesCachedMix, ready, !requiresTail || tailItem.status == .readyToPlay else {
                // An unreadable tail should fall back to ordinary queue playback without retry work.
                self.autoMixPreparationFailedItem = identifier
                return
            }
            self.autoMixPreparedItem = identifier
            let seconds = incomingDuration?.seconds
            self.autoMixIncomingDuration = seconds.flatMap { $0.isFinite ? $0 : nil }
            self.autoMixTail = requiresTail ? tail : nil
            self.evaluateAutoMix()
        }
    }

    func beginAutoMix(from index: Int, to next: Int, rule: AutoMixRule, duration: Double) {
        guard currentIndex == index, queue.indices.contains(next), let outgoingItem = player.currentItem else { return }
        // The queue item is preflighted asynchronously before reaching this point.
        let incoming: AVPlayerItem
        if let queued = player.items().dropFirst().first, queued.status != .failed,
           playerItemIndices[ObjectIdentifier(queued)] == next {
            incoming = queued
        } else { return }
        let requestedStart = rule.nextStart
        let incomingDuration = autoMixIncomingDuration ?? incoming.duration.seconds
        let start = incomingDuration.isFinite ? min(requestedStart, max(0, incomingDuration - 0.25)) : requestedStart
        let fadeDuration = incomingDuration.isFinite ? min(duration, max(0, incomingDuration - start)) : duration
        let tail = fadeDuration > 0 ? autoMixTail : nil
        if fadeDuration > 0, tail == nil { return }
        let outgoingTime = player.currentTime()
        let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
        let outgoing = queue[index], destination = queue[next]
        autoMixSuppressedItem = ObjectIdentifier(outgoingItem)
        player.volume = fadeDuration > 0 ? 0 : playbackVolumeScale
        // AVPlayer synchronizes the warmed tail to the host clock before the queue advances.
        if let tail {
            tail.volume = playbackVolumeScale
            tail.setRate(1, time: outgoingTime, atHostTime: hostTime)
        }
        player.advanceToNextItem()
        currentIndex = next
        Task { @MainActor [weak self] in await self?.fillPlayerWindow(startingAt: next) }
        positionMs = Int((start * 1_000).rounded())
        durationMs = incomingDuration.isFinite ? Int((incomingDuration * 1_000).rounded()) : nil
        requestedPlaying = true
        isPlaying = true
        // Both local items use the same host clock; the stable player remains bound to system controls.
        player.automaticallyWaitsToMinimizeStalling = false
        player.setRate(1, time: CMTime(seconds: start, preferredTimescale: 600), atHostTime: hostTime)
        if fadeDuration > 0 {
            autoMixActive = ActiveAutoMix(snapshot: AutoMixTransitionSnapshot(
                fromItem: outgoing, toItem: destination, progress: 0,
                duration: fadeDuration, style: rule.style), incomingStart: start)
            autoMix.publishTransition(autoMixActive?.snapshot)
            resumeAutoMix()
        } else {
            cancelAutoMix()
        }
        publishUpdate()
    }

    func resumeAutoMix() {
        guard autoMixActive != nil, autoMixFade == nil else { return }
        autoMixTail?.playImmediately(atRate: 1)
        let generation = autoMixGeneration
        autoMixFade = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.autoMixGeneration == generation,
                      var active = self.autoMixActive, self.isPlaying,
                      self.currentItemID == active.snapshot.toItem.id else { return }
                if self.player.currentItem?.status == .failed || self.autoMixTail?.currentItem?.status == .failed {
                    self.cancelAutoMix(); return
                }
                let incomingTime = self.player.currentTime().seconds
                let progress = AutoMixRules.progress(incomingPosition: incomingTime,
                    start: active.incomingStart, duration: active.snapshot.duration)
                let levels = AutoMixRules.volumes(progress: progress, style: active.snapshot.style)
                self.player.volume = levels.incoming * self.playbackVolumeScale
                self.autoMixTail?.volume = levels.outgoing * self.playbackVolumeScale
                active.snapshot.progress = progress
                self.autoMixActive = active
                self.autoMix.publishTransition(active.snapshot)
                if progress >= 1 { self.cancelAutoMix(); return }
                let interval: UInt64 = self.isInBackground || self.isPowerSaving ? 200_000_000 : 50_000_000
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
            }
        }
    }

    func refreshAudioLevels(for item: MediaItem?) {
        guard isPlaying, !isInBackground, !isPowerSaving, !MediaBackgroundPolicy.isRestricted, let item, !item.isVideo, RemoteMediaIdentity(item.id) == nil else {
            spectrumTask?.cancel()
            spectrumTask = nil
            spectrumRequestID = nil
            spectrumPositionMs = nil
            audioLevels = PlaybackAudioLevels.resting
            return
        }

        if spectrumPath != item.id {
            spectrumTask?.cancel()
            spectrumTask = nil
            spectrumPositionMs = nil
            spectrumPath = item.id
            audioLevels = PlaybackAudioLevels.resting
        }
        guard spectrumTask == nil else { return }
        if let previousPosition = spectrumPositionMs, abs(positionMs - previousPosition) < 175 { return }

        let path = item.id
        let sampledPosition = positionMs
        let requestID = UUID()
        spectrumPositionMs = sampledPosition
        spectrumRequestID = requestID
        let reader = spectrumReader
        spectrumTask = Task { [weak self] in
            let levels = await reader.levels(for: path, atMs: sampledPosition)
            guard !Task.isCancelled, let self, self.spectrumRequestID == requestID else { return }
            self.spectrumTask = nil
            guard self.isPlaying, self.currentItemID == path,
                  abs(self.positionMs - sampledPosition) < 250 else { return }
            self.audioLevels = levels
            self.publishUpdate(refreshSpectrum: false)
        }
    }

    var currentItemID: String? {
        guard let idx = currentIndex, queue.indices.contains(idx) else { return nil }
        return queue[idx].id
    }
}

private extension CMTime {
    init(milliseconds: Int) {
        self = CMTime(seconds: Double(milliseconds) / 1000.0, preferredTimescale: 600)
    }
}

/// Reads only a short window at the playhead. Work and memory stay bounded even for long tracks.
actor AudioSpectrumReader {
    private var path: String?
    private var file: AVAudioFile?
    private var buffer: AVAudioPCMBuffer?
    private lazy var analyzer = AudioSpectrumAnalyzer()

    func levels(for path: String, atMs positionMs: Int) -> [Double] {
        guard !Task.isCancelled else { return PlaybackAudioLevels.resting }
        if self.path != path {
            self.path = path
            file = try? AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
            buffer = file.flatMap {
                AVAudioPCMBuffer(pcmFormat: $0.processingFormat, frameCapacity: AVAudioFrameCount(AudioSpectrumAnalyzer.sampleCount))
            }
        }
        guard let file, let buffer, file.length > 0 else { return PlaybackAudioLevels.resting }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { return PlaybackAudioLevels.resting }
        let targetFrame = AVAudioFramePosition(Double(max(0, positionMs)) * sampleRate / 1_000)
        guard targetFrame < file.length else { return PlaybackAudioLevels.resting }
        do {
            file.framePosition = targetFrame
            try file.read(into: buffer, frameCount: AVAudioFrameCount(AudioSpectrumAnalyzer.sampleCount))
            guard !Task.isCancelled, let samples = buffer.floatChannelData else { return PlaybackAudioLevels.resting }
            let channels = (0..<Int(buffer.format.channelCount)).map { channel in
                Array(UnsafeBufferPointer(start: samples[channel], count: Int(buffer.frameLength)))
            }
            return analyzer.levels(channels: channels, sampleRate: sampleRate)
        } catch {
            // Unsupported or corrupt media should not trigger repeated reads on every UI tick.
            self.file = nil
            self.buffer = nil
            return PlaybackAudioLevels.resting
        }
    }
}

/// Seven low-to-high frequency bands from a Hann-windowed Fourier transform, not time samples.
final class AudioSpectrumAnalyzer {
    static let sampleCount = 4_096
    static let bandEdges: [Double] = [20, 100, 250, 630, 1_600, 4_000, 10_000, 24_000]
    private let transform = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(sampleCount), .FORWARD)
    private let window: [Float] = (0..<sampleCount).map {
        Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(sampleCount - 1)))
    }

    deinit {
        if let transform { vDSP_DFT_DestroySetup(transform) }
    }

    func levels(channels: [[Float]], sampleRate: Double) -> [Double] {
        guard let transform, sampleRate.isFinite, sampleRate > 0, !channels.isEmpty else {
            return PlaybackAudioLevels.resting
        }
        let count = Self.sampleCount
        var powers = [Double](repeating: 0, count: count / 2 + 1)
        let imaginaryInput = [Float](repeating: 0, count: count)
        var realOutput = imaginaryInput
        var imaginaryOutput = imaginaryInput
        for channel in channels {
            var input = imaginaryInput
            for index in 0..<min(count, channel.count) {
                input[index] = channel[index].isFinite ? channel[index] * window[index] : 0
            }
            vDSP_DFT_Execute(transform, input, imaginaryInput, &realOutput, &imaginaryOutput)
            for index in powers.indices {
                let real = Double(realOutput[index])
                let imaginary = Double(imaginaryOutput[index])
                powers[index] += real * real + imaginary * imaginary
            }
        }
        // Combine channel power, so opposite-phase stereo channels cannot cancel each other.
        let windowSum = Double(window.reduce(0, +))
        let normalization = 4 / (windowSum * windowSum * Double(channels.count))
        let resolution = sampleRate / Double(count)
        return (0..<PlaybackAudioLevels.barCount).map { band in
            let lower = max(1, Int(ceil(Self.bandEdges[band] / resolution)))
            let upper = min(powers.count, Int(ceil(min(Self.bandEdges[band + 1], sampleRate / 2) / resolution)))
            guard lower < upper else { return 0.15 }
            let power = powers[lower..<upper].reduce(0, +) * normalization
            let decibels = 10 * log10(max(power, 1e-12))
            return 0.15 + 0.85 * min(1, max(0, (decibels + 65) / 65))
        }
    }
}
