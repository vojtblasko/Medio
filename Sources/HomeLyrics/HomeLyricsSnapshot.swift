import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

struct HomeLyricsCue: Codable, Equatable, Sendable {
    var startMs: Int
    var line: String
    var nextLine: String
}

struct HomeLyricsScheduledEntry: Sendable {
    var date: Date
    var snapshot: HomeLyricsSnapshot
}

/// Small, local-only payload shared with WidgetKit. It never includes library paths or full lyrics.
struct HomeLyricsSnapshot: Codable, Equatable, Sendable {
    var title: String
    var artist: String
    var line: String
    var nextLine: String
    var isPlaying: Bool
    var enabled: Bool
    var updatedAt: Date
    var playbackPositionMs = 0
    var playbackDurationMs: Int? = nil
    var playbackRate: Double = 1
    var timedCues: [HomeLyricsCue] = []

    static func empty(enabled: Bool = true, date: Date = Date()) -> Self {
        Self(title: "", artist: "", line: "", nextLine: "", isPlaying: false, enabled: enabled, updatedAt: date)
    }

    /// A stopped or interrupted app must not leave the Home Screen claiming that a line is live.
    func isRecent(at date: Date) -> Bool { date < expiresAt }

    var expiresAt: Date {
        guard isPlaying, playbackRate.isFinite, playbackRate > 0,
              let duration = playbackDurationMs, duration > playbackPositionMs else { return updatedAt.addingTimeInterval(90) }
        let remaining = Double(duration - playbackPositionMs) / 1_000 / playbackRate
        return updatedAt.addingTimeInterval(min(1_800, max(90, remaining + 2)))
    }

    /// The OS renders known phrase boundaries without launching an app or a new playback timer.
    func scheduledEntries(at now: Date) -> [HomeLyricsScheduledEntry] {
        guard enabled, isPlaying, playbackRate.isFinite, playbackRate > 0, isRecent(at: now) else {
            return [HomeLyricsScheduledEntry(date: now, snapshot: self)]
        }
        let currentMs = Double(playbackPositionMs) + max(0, now.timeIntervalSince(updatedAt)) * 1_000 * playbackRate
        var current = self
        if let cue = timedCues.last(where: { Double($0.startMs) <= currentMs }) { current.line = cue.line; current.nextLine = cue.nextLine }
        var result = [HomeLyricsScheduledEntry(date: now, snapshot: current)]
        for cue in timedCues where Double(cue.startMs) > currentMs {
            guard result.count < 255 else { break }
            let date = updatedAt.addingTimeInterval((Double(cue.startMs) - Double(playbackPositionMs)) / 1_000 / playbackRate)
            guard date < expiresAt else { break }
            var value = self
            value.line = cue.line
            value.nextLine = cue.nextLine
            result.append(HomeLyricsScheduledEntry(date: date, snapshot: value))
        }
        var expired = self
        expired.isPlaying = false
        expired.line = ""
        expired.nextLine = ""
        result.append(HomeLyricsScheduledEntry(date: max(now.addingTimeInterval(1), expiresAt), snapshot: expired))
        return result
    }

    var contentIdentity: String { [title, artist, line, nextLine, String(isPlaying), String(enabled)].joined(separator: "\u{001F}") }
}

enum HomeLyricsSharedStore {
    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "MedioAppGroup") as? String ?? "group.com.medio.app"
    static let widgetKind = "MedioHomeLyrics"
    static let filename = "home-lyrics.json"

    static var snapshotURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appendingPathComponent(filename)
    }

    static func load() -> HomeLyricsSnapshot {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(HomeLyricsSnapshot.self, from: data) else { return .empty() }
        return snapshot
    }

    static func save(_ snapshot: HomeLyricsSnapshot) throws {
        guard let url = snapshotURL else { return }
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Rate limits are applied to content changes, rather than creating another playback timer.
enum HomeLyricsUpdatePolicy {
    static let widgetMinimumInterval: TimeInterval = 30
    static let activityMinimumInterval: TimeInterval = 2

    static func delay(since lastUpdate: Date?, now: Date, minimumInterval: TimeInterval) -> TimeInterval {
        guard let lastUpdate else { return 0 }
        return max(0, minimumInterval - max(0, now.timeIntervalSince(lastUpdate)))
    }
}

#if canImport(ActivityKit)
@available(iOS 16.2, *)
struct MedioLyricsActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        var title: String
        var artist: String
        var line: String
        var nextLine: String
        var isPlaying: Bool
    }
    var sessionID: String
}
#endif
