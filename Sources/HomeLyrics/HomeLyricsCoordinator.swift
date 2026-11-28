import Foundation
import Combine
import UIKit
import WidgetKit
import ActivityKit

/// Publishes phrase changes while audio is running. WidgetKit still decides when widgets render.
@MainActor
final class HomeLyricsCoordinator {
    private let nowPlaying: NowPlayingViewModel
    private let playbackStore: PlaybackStore
    private var subscriptions = Set<AnyCancellable>()
    private var previousIdentity: String?
    private var previousCues: [HomeLyricsCue] = []
    private var previousTrack: String?
    private var previousPlaying: Bool?
    private var previousEnabled: Bool?
    private var lastWidgetReload: Date?
    private var lastActivityUpdate: Date?
    private var widgetTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    private var activityID: String?
    private var dismissedForSession = false
    private var lastClock: PlaybackState?
    private var lastClockDate: Date?
    private var lastRate: Double = 1

    init(nowPlaying: NowPlayingViewModel, playbackStore: PlaybackStore) {
        self.nowPlaying = nowPlaying
        self.playbackStore = playbackStore
        Publishers.CombineLatest4(nowPlaying.$item, nowPlaying.$lyricsLines, nowPlaying.$activeLyricLineIndex, playbackStore.$isPlaying)
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self] _, _, _, _ in self?.refresh() }
            .store(in: &subscriptions)
        playbackStore.clock.$value
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.clockChanged(value) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh(force: true) }
            .store(in: &subscriptions)
        refresh()
    }

    deinit { widgetTask?.cancel(); activityTask?.cancel() }

    func refresh(force: Bool = false) {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: "medio.lyrics.homeScreenEnabled") as? Bool ?? true
        let item = nowPlaying.item
        let display = nowPlaying.homeLyricsCurrentDisplayLines()
        let playing = playbackStore.isPlaying && item != nil
        var snapshot = enabled ? HomeLyricsSnapshot(title: item?.title ?? "", artist: item?.artist ?? "", line: display.line, nextLine: display.nextLine,
                                                   isPlaying: playing, enabled: true, updatedAt: Date()) : .empty(enabled: false)
        if enabled {
            snapshot.playbackPositionMs = max(0, playbackStore.playback.positionMs)
            snapshot.playbackDurationMs = playbackStore.playback.durationMs
            snapshot.playbackRate = nowPlaying.homeLyricsPlaybackRate
            snapshot.timedCues = nowPlaying.homeLyricsTimedCues()
        }
        let changedTrack = previousTrack != item?.id
        let urgent = changedTrack || previousPlaying != playing || previousEnabled != enabled
        let cuesChanged = previousCues != snapshot.timedCues
        if changedTrack || previousEnabled != enabled { dismissedForSession = false }
        guard force || urgent || cuesChanged || snapshot.contentIdentity != previousIdentity else { return }
        previousIdentity = snapshot.contentIdentity
        previousTrack = item?.id
        previousPlaying = playing
        previousEnabled = enabled
        previousCues = snapshot.timedCues
        if force || urgent || cuesChanged || snapshot.timedCues.isEmpty {
            do { try HomeLyricsSharedStore.save(snapshot) }
            catch { AppLog.persistence.error("Home Screen lyrics could not be saved: \(error.localizedDescription, privacy: .private)") }
            scheduleWidgetReload(urgent: urgent || force)
        }
        if #available(iOS 16.2, *) { scheduleActivity(snapshot, urgent: urgent) }
    }

    private func clockChanged(_ value: PlaybackState) {
        let now = Date()
        let rate = nowPlaying.homeLyricsPlaybackRate
        defer { lastClock = value; lastClockDate = now; lastRate = rate }
        guard let previous = lastClock, let lastDate = lastClockDate else { return }
        let expectedAdvance = previous.isPlaying ? max(0, now.timeIntervalSince(lastDate)) * 1_000 * lastRate : 0
        let drift = abs(Double(value.positionMs) - Double(previous.positionMs) - expectedAdvance)
        if abs(rate - lastRate) > 0.01 || drift > 750 || previous.durationMs != value.durationMs { refresh(force: true) }
    }

    private func scheduleWidgetReload(urgent: Bool) {
        widgetTask?.cancel()
        let delay = urgent ? 0 : HomeLyricsUpdatePolicy.delay(since: lastWidgetReload, now: Date(), minimumInterval: HomeLyricsUpdatePolicy.widgetMinimumInterval)
        widgetTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            self.lastWidgetReload = Date()
            WidgetCenter.shared.reloadTimelines(ofKind: HomeLyricsSharedStore.widgetKind)
            self.widgetTask = nil
        }
    }

    @available(iOS 16.2, *)
    private func scheduleActivity(_ snapshot: HomeLyricsSnapshot, urgent: Bool) {
        guard !AppRuntime.isUITesting else { return }
        activityTask?.cancel()
        let delay = urgent ? 0 : HomeLyricsUpdatePolicy.delay(since: lastActivityUpdate, now: Date(), minimumInterval: HomeLyricsUpdatePolicy.activityMinimumInterval)
        activityTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            self.lastActivityUpdate = Date()
            let activities = Activity<MedioLyricsActivityAttributes>.activities
            let activity = self.activityID.flatMap { id in activities.first { $0.id == id } } ?? activities.first
            if self.activityID != nil, activity == nil { self.dismissedForSession = true }
            guard snapshot.enabled, snapshot.isPlaying else {
                // A paused session ends immediately so a stale lyric never competes with Now Playing.
                for activity in activities { await activity.end(nil, dismissalPolicy: .immediate) }
                self.activityID = nil
                if !snapshot.isPlaying { self.dismissedForSession = false }
                return
            }
            let line = snapshot.line.isEmpty ? String(localized: "Instrumental") : String(snapshot.line.prefix(500))
            let state = MedioLyricsActivityAttributes.ContentState(title: String(snapshot.title.prefix(160)), artist: String(snapshot.artist.prefix(160)),
                                                                   line: line, nextLine: String(snapshot.nextLine.prefix(500)), isPlaying: true)
            let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(90))
            if let activity {
                if activity.activityState == .dismissed || activity.activityState == .ended {
                    self.dismissedForSession = true
                    return
                }
                self.activityID = activity.id
                await Self.updateActivity(id: activity.id, content: content)
            } else if !self.dismissedForSession, !snapshot.line.isEmpty, UIApplication.shared.applicationState == .active,
                      ActivityAuthorizationInfo().areActivitiesEnabled {
                do {
                    let newActivity = try Activity.request(attributes: MedioLyricsActivityAttributes(sessionID: UUID().uuidString), content: content, pushType: nil)
                    self.activityID = newActivity.id
                } catch {
                    AppLog.persistence.error("Live lyrics could not start: \(error.localizedDescription, privacy: .private)")
                }
            }
        }
    }

    /// ActivityKit's handles are not Sendable. Resolve the handle on its update executor,
    /// passing only a Sendable identifier and value across the main-actor boundary.
    @available(iOS 16.2, *)
    @concurrent
    nonisolated private static func updateActivity(id: String, content: ActivityContent<MedioLyricsActivityAttributes.ContentState>) async {
        guard let activity = Activity<MedioLyricsActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.update(content)
    }
}
