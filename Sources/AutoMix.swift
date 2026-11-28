import Combine
import Foundation

/// Local, deterministic song blending. No network analysis, tempo conversion or background polling.
enum AutoMixBlendStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case equalPower, linear, cut
    var id: String { rawValue }
    var title: String {
        switch self {
        case .equalPower: String(localized: "Smooth Blend")
        case .linear: String(localized: "Gentle Fade")
        case .cut: String(localized: "Direct Switch")
        }
    }
}

struct AutoMixRule: Codable, Equatable, Sendable {
    var style: AutoMixBlendStyle = .equalPower
    var duration: TimeInterval = 6
    var switchBeforeEnd: TimeInterval = 6
    var nextStart: TimeInterval = 0

    var normalized: Self {
        var result = self
        result.duration = duration.isFinite ? min(30, max(0.25, duration)) : 6
        result.switchBeforeEnd = switchBeforeEnd.isFinite ? min(60, max(0, switchBeforeEnd)) : 6
        result.nextStart = nextStart.isFinite ? min(60, max(0, nextStart)) : 0
        return result
    }
}

struct AutoMixConfiguration: Codable, Equatable, Sendable {
    var enabled = false
    var rule = AutoMixRule()
}

struct AutoMixSession: Codable, Equatable, Sendable {
    var collectionID: String
    var title: String
    var trackIDs: [String]
    var enabled: Bool = true
}

struct AutoMixPairOverride: Codable, Equatable, Identifiable, Sendable {
    var collectionID: String
    var fromID: String
    var toID: String
    var rule: AutoMixRule
    var id: String { "\(collectionID)\u{1f}\(fromID)\u{1f}\(toID)" }
}

struct AutoMixTransitionSnapshot: Equatable {
    let fromItem: MediaItem
    let toItem: MediaItem
    var progress: Double
    let duration: TimeInterval
    let style: AutoMixBlendStyle
}

/// Pure rules are shared by the player and tests, keeping timing decisions independent of AVPlayer.
enum AutoMixRules {
    static func volumes(progress: Double, style: AutoMixBlendStyle) -> (outgoing: Float, incoming: Float) {
        let progress = progress.isFinite ? min(1, max(0, progress)) : 0
        switch style {
        case .cut: return (0, 1)
        case .linear: return (Float(1 - progress), Float(progress))
        case .equalPower:
            return (Float(cos(progress * .pi / 2)), Float(sin(progress * .pi / 2)))
        }
    }

    static func progress(incomingPosition: Double, start: Double, duration: Double) -> Double {
        guard incomingPosition.isFinite, start.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, (incomingPosition - start) / duration))
    }

    static func nextIndex(after index: Int, count: Int, repeatMode: RepeatMode) -> Int? {
        guard count > 1, (0..<count).contains(index), repeatMode != .one else { return nil }
        if index + 1 < count { return index + 1 }
        return repeatMode == .all ? 0 : nil
    }

    static func permits(from: MediaItem, to: MediaItem, session: AutoMixSession?, enabled: Bool,
                        outgoingUsesVocalMix: Bool = false, incomingUsesVocalMix: Bool = false) -> Bool {
        guard enabled, let session, session.enabled, !from.isVideo, !to.isVideo,
              !outgoingUsesVocalMix, !incomingUsesVocalMix else { return false }
        return session.trackIDs.contains(from.id) && session.trackIDs.contains(to.id)
    }

    static func effectiveRule(_ rule: AutoMixRule, outgoingDuration: TimeInterval) -> AutoMixRule? {
        guard outgoingDuration.isFinite, outgoingDuration > 0.5 else { return nil }
        var result = rule.normalized
        // Short songs retain at least half their content before blending begins.
        result.switchBeforeEnd = min(result.switchBeforeEnd, outgoingDuration / 2)
        if result.style != .cut {
            result.switchBeforeEnd = max(0.25, result.switchBeforeEnd)
            result.duration = min(result.duration, result.switchBeforeEnd)
        }
        return result
    }
}

@MainActor
final class AutoMixController: ObservableObject {
    static let shared = AutoMixController()
    static let persistenceKey = "medio.automix.v1"

    @Published var configuration: AutoMixConfiguration { didSet { persistConfiguration() } }
    @Published private(set) var session: AutoMixSession?
    @Published private(set) var overrides: [AutoMixPairOverride]
    @Published private(set) var transition: AutoMixTransitionSnapshot?
    private var collections: [AutoMixSession]
    private enum ScopeSelection {
        case automatic
        case explicit(String?)
    }
    private var pendingScope: ScopeSelection?
    private var currentScope: ScopeSelection = .automatic
    private let defaults: UserDefaults

    private struct Saved: Codable {
        var configuration: AutoMixConfiguration
        var collections: [AutoMixSession]
        var overrides: [AutoMixPairOverride]
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.persistenceKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        var initialConfiguration = defaults.data(forKey: Self.persistenceKey + ".configuration")
            .flatMap { try? JSONDecoder().decode(AutoMixConfiguration.self, from: $0) }
            ?? saved?.configuration ?? AutoMixConfiguration()
        initialConfiguration.rule = initialConfiguration.rule.normalized
        configuration = initialConfiguration
        collections = defaults.data(forKey: Self.persistenceKey + ".collections")
            .flatMap { try? JSONDecoder().decode([AutoMixSession].self, from: $0) }
            ?? saved?.collections ?? []
        overrides = defaults.data(forKey: Self.persistenceKey + ".overrides")
            .flatMap { try? JSONDecoder().decode([AutoMixPairOverride].self, from: $0) }
            ?? saved?.overrides ?? []
    }

    func activate(collectionID: String, title: String, items: [MediaItem]) {
        let audio = items.filter { !$0.isVideo }
        guard audio.count > 1 else { return }
        let next = AutoMixSession(collectionID: collectionID, title: title, trackIDs: audio.map(\.id))
        collections.removeAll { $0.collectionID == collectionID }
        collections.append(next)
        // Enabling another collection must not change the playing collection's identity.
        switch currentScope {
        case .automatic: session = next
        case .explicit(let currentID):
            if currentID == collectionID { session = next }
        }
        configuration.enabled = true
        persistCollections()
    }

    func deactivate(collectionID: String) {
        collections.removeAll { $0.collectionID == collectionID }
        if session?.collectionID == collectionID { session = nil }
        persistCollections()
    }

    func isEnabled(collectionID: String) -> Bool {
        configuration.enabled && collections.contains { $0.collectionID == collectionID && $0.enabled }
    }

    /// A synchronous one-shot hint, consumed before queue setup suspends.
    func selectCollectionForNextQueue(_ collectionID: String?) {
        pendingScope = .explicit(collectionID)
    }

    func selectAutomaticCollectionForNextQueue() {
        pendingScope = .automatic
    }

    /// Explicit identity stays attached during queue edits, including an explicit disabled context.
    func prepare(queue: [MediaItem]) {
        if let pendingScope {
            currentScope = pendingScope
            self.pendingScope = nil
        }
        let ids = queue.filter { !$0.isVideo }.map(\.id)
        let members = Dictionary(ids.map { ($0, 1) }, uniquingKeysWith: +)
        let matches: (AutoMixSession) -> Bool = { candidate in
            candidate.enabled && candidate.trackIDs.count == ids.count && Dictionary(candidate.trackIDs.map { ($0, 1) }, uniquingKeysWith: +) == members
        }
        let next: AutoMixSession?
        switch currentScope {
        case .automatic:
            next = session.flatMap { matches($0) ? $0 : nil } ?? collections.last(where: matches)
        case .explicit(let collectionID):
            if let collectionID, let index = collections.lastIndex(where: { $0.collectionID == collectionID && $0.enabled }) {
                // The caller supplies identity, so edits to a playlist/album refresh its members.
                if collections[index].trackIDs != ids {
                    collections[index].trackIDs = ids
                    persistCollections()
                }
                next = ids.count > 1 ? collections[index] : nil
            } else { next = nil }
        }
        if next != session { session = next }
    }

    func rule(fromID: String, toID: String) -> AutoMixRule {
        overrides.first { $0.collectionID == session?.collectionID && $0.fromID == fromID && $0.toID == toID }?.rule.normalized
            ?? configuration.rule.normalized
    }

    func overrideRule(collectionID: String, fromID: String, toID: String) -> AutoMixRule? {
        overrides.first { $0.collectionID == collectionID && $0.fromID == fromID && $0.toID == toID }?.rule
    }

    func setOverride(_ rule: AutoMixRule?, collectionID: String, fromID: String, toID: String) {
        overrides.removeAll { $0.collectionID == collectionID && $0.fromID == fromID && $0.toID == toID }
        if let rule {
            overrides.append(AutoMixPairOverride(collectionID: collectionID, fromID: fromID, toID: toID, rule: rule.normalized))
        }
        if let data = try? JSONEncoder().encode(overrides) {
            defaults.set(data, forKey: Self.persistenceKey + ".overrides")
        }
    }

    func publishTransition(_ snapshot: AutoMixTransitionSnapshot?) {
        if transition != snapshot { transition = snapshot }
    }

    private func persistConfiguration() {
        // Moving a timing slider writes only a tiny settings record, never the collection's file paths.
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Self.persistenceKey + ".configuration")
        }
    }

    private func persistCollections() {
        if let data = try? JSONEncoder().encode(collections) {
            defaults.set(data, forKey: Self.persistenceKey + ".collections")
        }
    }
}
