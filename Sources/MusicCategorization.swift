import Foundation
import SwiftUI

enum MusicDetailSource: String, Codable, CaseIterable, Sendable {
    case embedded, user, app, online
    var label: String { switch self {
    case .embedded: String(localized: "From File")
    case .user: String(localized: "You")
    case .app: String(localized: "Medio Estimate")
    case .online: String(localized: "Online · MusicBrainz")
    } }
    var icon: String { switch self {
    case .embedded: "doc.text"
    case .user: "person.fill"
    case .app: "cpu"
    case .online: "globe"
    } }
    var color: Color { switch self {
    case .embedded: .secondary
    case .user: .blue
    case .app: .orange
    case .online: .purple
    } }
}

enum MusicDetailField: String, Codable, CaseIterable, Identifiable, Sendable {
    case country, isrc, genre, tags, bpm, key, mood, energy, danceability, vocals, acousticness
    var id: String { rawValue }
    var title: String { switch self {
    case .country: String(localized: "Country")
    case .isrc: String(localized: "ISRC")
    case .genre: String(localized: "Genres")
    case .tags: String(localized: "Other Tags")
    case .bpm: String(localized: "Tempo (BPM)")
    case .key: String(localized: "Musical Key")
    case .mood: String(localized: "Mood")
    case .energy: String(localized: "Energy")
    case .danceability: String(localized: "Danceability")
    case .vocals: String(localized: "Vocals / Instrumentalness")
    case .acousticness: String(localized: "Acousticness")
    } }
    var hint: String { switch self {
    case .country: "Artist country"
    case .isrc: "12 characters, for example USABC2400001"
    case .genre, .tags: "Separate tags with commas"
    case .bpm: "Beats per minute, 20–300"
    case .key: "For example C major or A minor"
    case .mood: "For example calm, joyful, tense"
    case .energy, .danceability, .acousticness: "0–100; leave empty if unknown"
    case .vocals: "Vocals, instrumental, mixed, or unknown"
    } }
    static func metadataField(for key: String) -> Self? {
        let key = key.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        let mappings: [(Self, [String])] = [
            (.isrc, ["isrc", "tsrc"]), (.bpm, ["bpm", "tbpm", "tempo", "tmpo"]),
            (.key, ["initialkey", "tkey", "musicalkey"]), (.genre, ["genre", "tcon", "gen"]),
            (.tags, ["tags", "keywords"]), (.mood, ["mood", "tmoo"]),
            (.energy, ["energy"]), (.danceability, ["danceability"]),
            (.vocals, ["vocals", "instrumentalness"]), (.acousticness, ["acousticness"])
        ]
        return mappings.first { _, names in names.contains { key == $0 || key.hasSuffix($0) } }?.0
    }
    func validated(_ text: String) throws -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard text.count <= 1000 else { throw CategorizationError.invalid("Keep each value under 1,000 characters.") }
        switch self {
        case .isrc:
            let code = text.uppercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
            guard code.range(of: #"^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$"#, options: .regularExpression) != nil else {
                throw CategorizationError.invalid("Enter a valid 12-character ISRC.")
            }
            return code
        case .bpm, .energy, .danceability, .acousticness:
            guard let value = Double(text.replacingOccurrences(of: ",", with: ".")), value.isFinite,
                  (self == .bpm ? 20...300 : 0...100).contains(value) else {
                throw CategorizationError.invalid("\(title): \(hint)")
            }
            return String(format: "%.1f", value)
        default: return text
        }
    }
}

struct MusicDetail: Codable, Equatable, Identifiable, Sendable {
    var field: MusicDetailField
    var value: String
    var source: MusicDetailSource
    var note: String? = nil
    var date = Date()
    var id: String { field.rawValue + ":" + source.rawValue }
}

struct MusicCategorization: Codable, Equatable, Sendable {
    var details: [MusicDetail] = []
    var recordingID: String?
    var analysisFingerprint: String?
    var fileFingerprint: String?
    var onlineLookupFingerprint: String?
    func effective(_ field: MusicDetailField) -> MusicDetail? {
        for source in [MusicDetailSource.user, .embedded, .online, .app] {
            if let value = details.first(where: { $0.field == field && $0.source == source }) { return value }
        }
        return nil
    }
    mutating func replace(_ source: MusicDetailSource, with values: [MusicDetail]) {
        details.removeAll { $0.source == source }
        details.append(contentsOf: values.filter { $0.source == source && !$0.value.isEmpty })
    }
    static func embedded(_ song: FileInfo) -> [MusicDetail] {
        var fields = song.musicDetails ?? [:]
        if fields[MusicDetailField.genre.rawValue] == nil, let genre = song.genre, !genre.isEmpty { fields[MusicDetailField.genre.rawValue] = genre }
        return fields.compactMap { key, value in
            guard let field = MusicDetailField(rawValue: key), !value.isEmpty else { return nil }
            return MusicDetail(field: field, value: value, source: .embedded)
        }
    }
}

enum CategorizationError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { switch self { case .invalid(let message): message } }
}

/// Sidecar data lives in the app's storage; audio files are never opened for writing.
@MainActor
final class MusicCategorizationStore: ObservableObject {
    static let shared = MusicCategorizationStore(storage: .shared)
    @Published private(set) var revision = 0
    private let defaults: UserDefaults
    private let storage: MediaAnalysisStorage?
    private var legacyRemoteKeys: [String: [String]]?
    /// Explicit test/custom preference stores retain their original isolated
    /// behavior. Production's singleton uses indexed disk storage.
    init(defaults: UserDefaults = .standard, storage: MediaAnalysisStorage? = nil) {
        self.defaults = defaults; self.storage = storage
    }
    private func storageIdentity(_ path: String) -> String {
        RemoteMediaIdentity(path)?.lyricsIdentity ?? PersistedMediaPath.encode(path)
    }
    private func key(_ path: String) -> String { "medio.music-categories.v1." + storageIdentity(path) }
    private func legacyData(_ key: String) -> Data? {
        if key.hasPrefix("medio.category-artist.") { return defaults.string(forKey: key)?.data(using: .utf8) }
        return defaults.data(forKey: key)
    }
    /// A source preference is deleted only after its replacement is durable.
    func storedData(forKey key: String) throws -> Data? {
        if let data = try storage?.data(forKey: key) { return data }
        guard let data = legacyData(key) else { return nil }
        if let storage { try storage.set(data, forKey: key); defaults.removeObject(forKey: key) }
        return data
    }
    func saveStoredData(_ data: Data, forKey key: String) throws {
        if let storage { try storage.set(data, forKey: key); defaults.removeObject(forKey: key) }
        else if key.hasPrefix("medio.category-artist.") { defaults.set(String(data: data, encoding: .utf8), forKey: key) }
        else { defaults.set(data, forKey: key) }
    }
    /// Previous versions included the artwork hint in remote keys. Inspect only
    /// legacy preferences once; new catalogue entries never enter UserDefaults.
    func storedData(prefix: String, path: String) throws -> Data? { try storedValue(prefix: prefix, path: path) }
    private func storedValue(prefix: String, path: String) throws -> Data? {
        let primary = prefix + storageIdentity(path)
        if let value = try storedData(forKey: primary) { return value }
        guard RemoteMediaIdentity(path) != nil else { return nil }
        let exactLegacy = prefix + PersistedMediaPath.encode(path)
        if exactLegacy != primary, let value = legacyData(exactLegacy) {
            try saveStoredData(value, forKey: primary)
            if storage != nil { defaults.removeObject(forKey: exactLegacy) }
            return value
        }
        if legacyRemoteKeys == nil {
            var keys: [String: [String]] = [:]
            for candidate in defaults.dictionaryRepresentation().keys {
                for knownPrefix in ["medio.music-categories.v1.", "medio.category-artist.", "medio.radio.v1."] where candidate.hasPrefix(knownPrefix) {
                    let identity = String(candidate.dropFirst(knownPrefix.count))
                    guard let remote = RemoteMediaIdentity(identity), remote.lyricsIdentity != identity else { continue }
                    keys[knownPrefix + remote.lyricsIdentity, default: []].append(candidate)
                }
            }
            legacyRemoteKeys = keys
        }
        let candidates = (legacyRemoteKeys?[primary] ?? []).sorted()
        let selected: Data?
        if prefix == "medio.music-categories.v1." {
            selected = candidates.compactMap { candidate -> (Data, Date)? in
                guard let data = defaults.data(forKey: candidate),
                      let profile = try? JSONDecoder().decode(MusicCategorization.self, from: data) else { return nil }
                return (data, profile.details.map(\.date).max() ?? .distantPast)
            }.max(by: { $0.1 < $1.1 })?.0
        } else { selected = candidates.compactMap { legacyData($0) }.first }
        if let selected {
            try saveStoredData(selected, forKey: primary)
            if storage != nil { for candidate in candidates { defaults.removeObject(forKey: candidate) } }
        }
        return selected
    }
    /// Search workers read one indexed row at a time, without taking a snapshot
    /// of all app preferences or touching the main actor for every song.
    nonisolated static func rawProfileData(for path: String) -> Data? {
        let identity = RemoteMediaIdentity(path)?.lyricsIdentity ?? PersistedMediaPath.encode(path)
        let key = "medio.music-categories.v1." + identity
        return (try? MediaAnalysisStorage.shared.data(forKey: key)) ?? UserDefaults.standard.data(forKey: key)
    }
    func load(_ path: String) throws -> MusicCategorization {
        var profile = try storedValue(prefix: "medio.music-categories.v1.", path: path).map { try JSONDecoder().decode(MusicCategorization.self, from: $0) } ?? MusicCategorization()
        if let artist = artist(for: path) {
            profile.details.removeAll { $0.field == .country }
            profile.details += ArtistCountryStore.shared.details(for: artist)
        }
        return profile
    }
    func registerArtist(_ artist: String?, path: String) {
        guard let artist, !artist.isEmpty else { return }
        do {
            guard try storedValue(prefix: "medio.category-artist.", path: path).flatMap({ String(data: $0, encoding: .utf8) }) != artist else { return }
            try saveStoredData(Data(artist.utf8), forKey: "medio.category-artist." + storageIdentity(path))
        } catch { AppLog.persistence.error("Artist analysis storage failed: \(error.localizedDescription, privacy: .private)") }
    }
    func artist(for path: String) -> String? {
        (try? storedValue(prefix: "medio.category-artist.", path: path)).flatMap { String(data: $0, encoding: .utf8) }
    }
    func save(_ value: MusicCategorization, path: String) throws {
        if let existing = try storedValue(prefix: "medio.music-categories.v1.", path: path),
           let decoded = try? JSONDecoder().decode(MusicCategorization.self, from: existing), decoded == value { return }
        try saveStoredData(JSONEncoder().encode(value), forKey: key(path))
        revision &+= 1
    }
    /// Merge only edits made in this panel, keeping background results obtained meanwhile.
    func commitDraft(_ draft: MusicCategorization, original: MusicCategorization, path: String) throws {
        var latest = try load(path)
        for field in MusicDetailField.allCases {
            for source in MusicDetailSource.allCases {
                let old = original.details.first { $0.field == field && $0.source == source }
                let new = draft.details.first { $0.field == field && $0.source == source }
                guard old?.value != new?.value || old?.note != new?.note else { continue }
                if field == .country, let artist = artist(for: path) {
                    ArtistCountryStore.shared.set(new?.value ?? "", artist: artist, source: source)
                }
                latest.details.removeAll { $0.field == field && $0.source == source }
                if let new { latest.details.append(new) }
            }
        }
        if draft.recordingID != original.recordingID { latest.recordingID = draft.recordingID }
        if draft.analysisFingerprint != original.analysisFingerprint { latest.analysisFingerprint = draft.analysisFingerprint }
        if draft.fileFingerprint != original.fileFingerprint { latest.fileFingerprint = draft.fileFingerprint }
        try save(latest, path: path)
    }
    func transfer(from source: String, to destination: String, copying: Bool) {
        let old = PersistedMediaPath.encode(source), new = PersistedMediaPath.encode(destination)
        guard old != new else { return }
        let dataPrefixes = ["medio.music-categories.v1.", "medio.category-artist.", "medio.radio.v1."]
        do {
            // Legacy folder contents migrate on demand before an indexed move.
            let preferences = defaults.dictionaryRepresentation()
            for prefix in dataPrefixes {
                for key in preferences.keys where key == prefix + old || key.hasPrefix(prefix + old + "/") {
                    if storage != nil { _ = try storedData(forKey: key) }
                }
                if let storage {
                    try storage.transfer(prefix: prefix, from: old, to: new, copying: copying) { data, target in
                        guard prefix == "medio.radio.v1.", let station = try? JSONDecoder().decode(MusicRadioStation.self, from: data) else { return data }
                        return try JSONEncoder().encode(MusicRadioStation(name: station.name, seed: String(target.dropFirst(prefix.count)), fields: station.fields))
                    }
                } else {
                    for (key, value) in preferences where key == prefix + old || key.hasPrefix(prefix + old + "/") {
                        let target = prefix + new + key.dropFirst((prefix + old).count)
                        if prefix == "medio.radio.v1.", let data = value as? Data,
                           let station = try? JSONDecoder().decode(MusicRadioStation.self, from: data) {
                            defaults.set(try JSONEncoder().encode(MusicRadioStation(name: station.name, seed: String(target.dropFirst(prefix.count)), fields: station.fields)), forKey: target)
                        } else { defaults.set(value, forKey: target) }
                        if !copying { defaults.removeObject(forKey: key) }
                    }
                }
            }
            let prefix = "medio.video-file.v1."
            for (key, value) in preferences where key == prefix + old || key.hasPrefix(prefix + old + "/") {
                defaults.set(value, forKey: prefix + new + key.dropFirst((prefix + old).count))
                if !copying { defaults.removeObject(forKey: key) }
            }
            revision &+= 1
        } catch { AppLog.persistence.error("Analysis folder move failed: \(error.localizedDescription, privacy: .private)") }
    }

}

struct MusicBrainzRecording: Decodable, Identifiable, Sendable {
    struct Tag: Decodable, Sendable { let name: String; var count: Int? = nil }
    struct Credit: Decodable, Sendable { let name: String; var artist: EntityReference? }
    struct Release: Decodable, Sendable {
        let id: String
        let title: String
        var date: String?
        var group: Entity?
        enum CodingKeys: String, CodingKey { case id, title, date; case group = "release-group" }
    }
    struct Entity: Decodable, Sendable {
        let id: String
        var title: String?
        var country: String?
        var genres: [Tag]?
        var tags: [Tag]?
        var group: EntityReference?
        enum CodingKeys: String, CodingKey { case id, title, country, genres, tags; case group = "release-group" }
    }
    struct EntityReference: Decodable, Sendable { let id: String; var title: String? }
    struct Relation: Decodable, Sendable { var work: Entity? }
    let id: String
    let title: String
    let disambiguation: String?
    let length: Int?
    let isrcs: [String]?
    let genres: [Tag]?
    let tags: [Tag]?
    let credits: [Credit]?
    var releases: [Release]?
    var firstReleaseDate: String?
    var relations: [Relation]?
    var relatedDetails: [MusicDetail] = []
    var lookupWarnings: [String] = []
    enum CodingKeys: String, CodingKey {
        case id, title, disambiguation, length, isrcs, genres, tags, releases, relations
        case credits = "artist-credit"
        case firstReleaseDate = "first-release-date"
    }
    var artist: String { credits?.map(\.name).joined(separator: ", ") ?? "Unknown Artist" }
    var details: [MusicDetail] {
        var result: [MusicDetail] = []
        if let codes = isrcs, !codes.isEmpty {
            result.append(MusicDetail(field: .isrc, value: codes.joined(separator: ", "), source: .online, note: "MusicBrainz recording: \(title) (\(id))"))
        }
        let direct = Self.tagDetails(genres: genres, tags: tags, origin: "Recording: \(title) (\(id))")
        for field in [MusicDetailField.genre, .tags, .country] {
            let values = (direct + relatedDetails).filter { $0.field == field }
            var seen = Set<String>()
            let names = values.flatMap { $0.value.components(separatedBy: ", ") }.filter { seen.insert($0.lowercased()).inserted }
            if !names.isEmpty {
                result.append(MusicDetail(field: field, value: names.joined(separator: ", "), source: .online,
                    note: values.compactMap { value in value.note.map { "\(value.value) — \($0)" } }.joined(separator: "\n")))
            }
        }
        return result
    }
    static func tagDetails(genres: [Tag]?, tags: [Tag]?, origin: String) -> [MusicDetail] {
        [(MusicDetailField.genre, genres), (.tags, tags)].compactMap { field, values in
            let names = (values ?? []).filter { ($0.count ?? 1) > 0 }.sorted { ($0.count ?? 1) > ($1.count ?? 1) }.map(\.name)
            return names.isEmpty ? nil : MusicDetail(field: field, value: names.joined(separator: ", "), source: .online, note: origin)
        }
    }
}

enum RecordingMatch {
    static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func score(_ recording: MusicBrainzRecording, song: FileInfo) -> Int {
        var score = normalized(recording.title) == normalized(song.displayName) ? 40 : 0
        if let artist = song.author, recording.credits?.contains(where: { normalized($0.name) == normalized(artist) }) == true
            || normalized(recording.artist) == normalized(artist) { score += 30 }
        if let duration = song.durationMs, let length = recording.length {
            let difference = abs(duration - length)
            score += difference <= 2_000 ? 25 : difference <= 5_000 ? 15 : -30
        }
        if let album = song.album, recording.releases?.contains(where: { normalized($0.title) == normalized(album) }) == true { score += 15 }
        if let year = song.year, recording.firstReleaseDate?.hasPrefix(year) == true || recording.releases?.contains(where: { $0.date?.hasPrefix(year) == true }) == true { score += 10 }
        let version = normalized(recording.title + " " + (recording.disambiguation ?? ""))
        let local = normalized(song.displayName + " " + (song.album ?? ""))
        for word in ["live", "remix", "instrumental", "karaoke", "demo"] where version.contains(word) != local.contains(word) { score -= 40 }
        return score
    }
    static func automatic(_ candidates: [MusicBrainzRecording], song: FileInfo, isrc: String?) -> MusicBrainzRecording? {
        let sorted = candidates.sorted { score($0, song: song) > score($1, song: song) }
        guard let first = sorted.first else { return nil }
        if let code = isrc?.replacingOccurrences(of: "-", with: "").uppercased() {
            let exact = sorted.filter { $0.isrcs?.contains(code) == true }
            if exact.count == 1 { return exact[0] }
        }
        guard normalized(first.title) == normalized(song.displayName),
              let artist = song.author, normalized(first.artist) == normalized(artist)
                || first.credits?.contains(where: { normalized($0.name) == normalized(artist) }) == true,
              score(first, song: song) >= 85 else { return nil }
        if sorted.count > 1, score(first, song: song) - score(sorted[1], song: song) < 10 {
            // Multiple releases often point to the same recording. Only collapse that
            // ambiguity when the title, performer and duration identify the same audio.
            let peers = sorted.filter { score(first, song: song) - score($0, song: song) < 10 }
            guard let duration = song.durationMs, peers.allSatisfy({
                normalized($0.title) == normalized(first.title) && normalized($0.artist) == normalized(first.artist)
                && abs(($0.length ?? -100_000) - duration) <= 2_000
                && normalized($0.disambiguation ?? "") == normalized(first.disambiguation ?? "")
            }) else { return nil }
        }
        return first
    }
}

struct RecordingCategoryLookup: Sendable {
    var session: URLSession = PrivateOnlineSession.shared
    var explicitAnalysis = false
    func search(song: FileInfo, isrc: String?) async throws -> [MusicBrainzRecording] {
        let query: String
        if let isrc, let code = try MusicDetailField.isrc.validated(isrc) { query = "isrc:\(code)" }
        else {
            guard let artist = song.author, artist != "Unknown Artist" else {
                throw CategorizationError.invalid("Add an artist or an ISRC before searching MusicBrainz.")
            }
            query = "recording:\"\(Self.escaped(song.displayName))\" AND artist:\"\(Self.escaped(artist))\""
        }
        var url = URLComponents(string: "https://musicbrainz.org/ws/2/recording")!
        url.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "50")]
        struct Response: Decodable { let recordings: [MusicBrainzRecording] }
        var values = try await request(url.url!, as: Response.self).recordings
        if values.isEmpty, isrc != nil { return try await search(song: song, isrc: nil) }
        if values.isEmpty, let artist = song.author {
            let broader = "recording:(\(Self.escaped(RecordingMatch.normalized(song.displayName)))) AND artist:(\(Self.escaped(RecordingMatch.normalized(artist))))"
            url.queryItems?[0] = URLQueryItem(name: "query", value: broader)
            values = try await request(url.url!, as: Response.self).recordings
        }
        return values.sorted { RecordingMatch.score($0, song: song) > RecordingMatch.score($1, song: song) }
    }
    func details(id: String, song: FileInfo? = nil, saveCountries: Bool = true) async throws -> MusicBrainzRecording {
        var recording: MusicBrainzRecording = try await lookup("recording", id: id, include: "genres+tags+isrcs+artist-credits+releases+work-rels")
        // Genres often live on an album/release group, not on the recording itself.
        // Browse the recording's releases so the local album need not be in the first 25.
        struct Releases: Decodable { let releases: [MusicBrainzRecording.Release]; let count: Int
            enum CodingKeys: String, CodingKey { case releases; case count = "release-count" }
        }
        var releases = recording.releases ?? []
        do {
            for offset in stride(from: 0, to: 300, by: 100) {
                var url = URLComponents(string: "https://musicbrainz.org/ws/2/release")!
                url.queryItems = [URLQueryItem(name: "recording", value: id), URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "inc", value: "release-groups"), URLQueryItem(name: "fmt", value: "json")]
                let page = try await request(url.url!, as: Releases.self)
                releases += page.releases
                if offset + 100 >= page.count || releases.contains(where: { RecordingMatch.normalized($0.title) == RecordingMatch.normalized(song?.album ?? "") }) { break }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { recording.lookupWarnings.append("Some album information could not be loaded. Try again to complete the lookup.") }
        func rank(_ release: MusicBrainzRecording.Release) -> Int {
            (RecordingMatch.normalized(release.title) == RecordingMatch.normalized(song?.album ?? "") ? 10 : 0)
                + (song?.year.map { release.date?.hasPrefix($0) == true } == true ? 3 : 0)
        }
        var seen = Set<String>(), groups = Set<String>()
        let unique = releases.sorted { rank($0) > rank($1) }.filter { seen.insert($0.id).inserted }
        let matching = unique.filter { RecordingMatch.normalized($0.title) == RecordingMatch.normalized(song?.album ?? "") }
        // Album tags are contextual evidence. Do not gather arbitrary compilation genres.
        for release in (matching.isEmpty ? Array(unique.prefix(1)) : Array(matching.prefix(3))) {
            do {
                let entity: MusicBrainzRecording.Entity = try await lookup("release", id: release.id, include: "genres+tags+release-groups")
                recording.relatedDetails += MusicBrainzRecording.tagDetails(genres: entity.genres, tags: entity.tags, origin: "Release: \(release.title) (\(release.id))")
                if let groupID = entity.group?.id ?? release.group?.id, groups.insert(groupID).inserted {
                    let group: MusicBrainzRecording.Entity = try await lookup("release-group", id: groupID, include: "genres+tags")
                    recording.relatedDetails += MusicBrainzRecording.tagDetails(genres: group.genres, tags: group.tags, origin: "Album: \(group.title ?? release.title) (\(groupID))")
                }
            } catch is CancellationError { throw CancellationError() }
            catch { recording.lookupWarnings.append("Some album tags could not be loaded. Try again to complete the lookup.") }
        }
        for work in (recording.relations ?? []).compactMap(\.work).prefix(2) {
            do {
                let entity: MusicBrainzRecording.Entity = try await lookup("work", id: work.id, include: "genres+tags")
                recording.relatedDetails += MusicBrainzRecording.tagDetails(genres: entity.genres, tags: entity.tags, origin: "Composition: \(entity.title ?? "") (\(entity.id))")
            } catch is CancellationError { throw CancellationError() }
            catch { recording.lookupWarnings.append("Some composition tags could not be loaded.") }
        }
        let needsArtistGenres = !recording.details.contains(where: { $0.field == .genre })
        for credit in (recording.credits ?? []).prefix(4) {
            guard let artistID = credit.artist?.id else { continue }
            do {
                let artist: MusicBrainzRecording.Entity = try await lookup("artist", id: artistID, include: "genres+tags")
                if let country = artist.country {
                    if (recording.credits?.count ?? 0) == 1 {
                        recording.relatedDetails.append(MusicDetail(field: .country, value: country, source: .online))
                    }
                    if saveCountries {
                    await ArtistCountryStore.shared.set(country, artist: credit.name, source: .online)
                    if (recording.credits?.count ?? 0) == 1, let name = song?.author {
                        await ArtistCountryStore.shared.set(country, artist: name, source: .online)
                    }
                }
                }
                if needsArtistGenres {
                    recording.relatedDetails += MusicBrainzRecording.tagDetails(genres: artist.genres, tags: artist.tags,
                        origin: "Artist style fallback: \(credit.name) (\(artistID)); not a recording-specific classification")
                }
            } catch is CancellationError { throw CancellationError() }
            catch { recording.lookupWarnings.append("Artist information could not be loaded.") }
        }
        return recording
    }
    private func lookup<T: Decodable>(_ kind: String, id: String, include: String) async throws -> T {
        guard UUID(uuidString: id) != nil else { throw CategorizationError.invalid("Invalid recording identifier.") }
        var url = URLComponents(string: "https://musicbrainz.org/ws/2/\(kind)/\(id)")!
        url.queryItems = [URLQueryItem(name: "inc", value: include), URLQueryItem(name: "fmt", value: "json")]
        return try await request(url.url!, as: T.self)
    }
    private func request<T: Decodable>(_ url: URL, as: T.Type) async throws -> T {
        let feature: OnlineFeature = explicitAnalysis ? .mediaAnalysis : .recordingCategories
        guard await OnlineAccessStore.shared.allows(feature) else { throw URLError(.notConnectedToInternet) }
        await MusicBrainzRateLimiter.shared.waitForTurn()
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(MediaServiceUserAgent.value, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await OnlineAccessStore.shared.data(for: request, feature: feature, using: session)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private static func escaped(_ value: String) -> String {
        value.map { "+-&|!(){}[]^\"~*?:\\/".contains($0) ? "\\" + String($0) : String($0) }.joined()
    }
}

struct SimilarMusicMatch: Identifiable {
    let song: FileInfo
    let score: Double
    let reasons: [String]
    var id: String { song.id }
}

enum SimilarMusicRadio {
    static func preparationCandidates(seed: FileInfo, songs: [FileInfo], limit: Int = 50) -> [FileInfo] {
        let seedIdentity = RemoteMediaIdentity(seed.id)?.lyricsIdentity ?? seed.id
        var seen = Set<String>()
        let music = songs.filter { song in
            let identity = RemoteMediaIdentity(song.id)?.lyricsIdentity ?? song.id
            return song.fileType == .music && identity != seedIdentity && seen.insert(identity).inserted
        }
        if let source = RemoteMediaIdentity(seed.id)?.serverID {
            // A large device library must not consume every slot of a server station's pass.
            let sameSource = music.filter { RemoteMediaIdentity($0.id)?.serverID == source }
            let others = music.filter { RemoteMediaIdentity($0.id)?.serverID != source }
            return Array(MusicIdentity.uniqueSongs([seed] + sameSource + others).dropFirst().prefix(max(0, limit)))
        }
        return Array(MusicIdentity.uniqueSongs([seed] + music).dropFirst().prefix(max(0, limit)))
    }
    static func rank(seed: FileInfo, seedProfile: MusicCategorization, songs: [FileInfo], profiles: [String: MusicCategorization], recommended: Set<String> = []) -> [SimilarMusicMatch] {
        songs.filter { $0.id != seed.id }.compactMap { song in
            var profile = profiles[song.id] ?? MusicCategorization()
            if profile.effective(.genre) == nil { profile.details += MusicCategorization.embedded(song) }
            var sum = 0.0, total = 0.0
            var reasons: [String] = []
            for field in [MusicDetailField.genre, .tags, .mood, .key, .vocals] {
                let left: Set<String>, right: Set<String>
                if field == .genre || field == .tags || field == .mood {
                    left = seedProfile.details.filter { $0.field == field }.reduce(into: Set<String>()) { $0.formUnion(tokens($1.value)) }
                    right = profile.details.filter { $0.field == field }.reduce(into: Set<String>()) { $0.formUnion(tokens($1.value)) }
                    guard !left.isEmpty, !right.isEmpty else { continue }
                } else {
                    guard let a = seedProfile.effective(field), let b = profile.effective(field) else { continue }
                    left = tokens(a.value); right = tokens(b.value)
                }
                let union = left.union(right).count
                guard union > 0 else { continue }
                let similarity = Double(left.intersection(right).count) / Double(union)
                let weight = field == .genre ? 3.0 : 1.0
                sum += similarity * weight; total += weight
                if similarity > 0 { reasons.append(field.title) }
            }
            for field in [MusicDetailField.bpm, .energy, .danceability, .acousticness] {
                guard let a = seedProfile.effective(field).flatMap({ Double($0.value) }),
                      let b = profile.effective(field).flatMap({ Double($0.value) }) else { continue }
                let distance = abs(a - b) / (field == .bpm ? 50 : 100)
                let similarity = max(0, 1 - distance)
                sum += similarity; total += 1
                if similarity >= 0.75 { reasons.append(field.title) }
            }
            if total == 0 {
                if recommended.contains(RemoteMediaIdentity(song.id)?.lyricsIdentity ?? song.id) {
                    return SimilarMusicMatch(song: song, score: 0.5, reasons: [String(localized: "Recommended by your music server")])
                }
                if let artist = seed.author, !artist.isEmpty, MusicIdentity.normalized(artist) == MusicIdentity.normalized(song.author ?? "") {
                    return SimilarMusicMatch(song: song, score: 0.45, reasons: [String(localized: "Same artist")])
                }
            }
            // Missing measurements are never treated as zero. No evidence means no recommendation.
            guard total > 0, sum / total >= 0.45, !reasons.isEmpty else { return nil }
            return SimilarMusicMatch(song: song, score: sum / total, reasons: reasons)
        }.sorted { $0.score == $1.score ? $0.song.id < $1.song.id : $0.score > $1.score }
    }
    private static func tokens(_ value: String) -> Set<String> {
        Set(value.lowercased().split(whereSeparator: { ",;/".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
}

/// Recent transient failures suppress repeated requests without retaining a
/// catalog-sized set. FIFO eviction uses fixed slots rather than array shifts.
struct AnalysisAttemptCache {
    private let capacity: Int
    private var values = Set<String>()
    private var slots: [String] = []
    private var next = 0
    init(capacity: Int) { self.capacity = max(1, capacity) }
    var count: Int { values.count }
    func contains(_ key: String) -> Bool { values.contains(key) }
    mutating func insert(_ key: String) {
        guard !values.contains(key) else { return }
        if slots.count < capacity { slots.append(key) }
        else {
            values.remove(slots[next]); slots[next] = key
            next = (next + 1) % capacity
        }
        values.insert(key)
    }
    mutating func removeAll() { values.removeAll(keepingCapacity: true); slots.removeAll(keepingCapacity: true); next = 0 }
}

/// Serial, resumable preparation. User edits are reloaded before every save.
@MainActor
final class MusicAnalysisCoordinator: ObservableObject {
    @Published private(set) var activeSongTitle: String?
    static let shared = MusicAnalysisCoordinator()
    private var backgroundTask: Task<Void, Never>?
    private var jobs: [String: Task<MusicCategorization, Error>] = [:]
    private var attemptedOnline = AnalysisAttemptCache(capacity: 1024)
    private var failedFiles = AnalysisAttemptCache(capacity: 128)
    private var remotePreparationTimes: [String: Date] = [:]
    private let categoryStore: MusicCategorizationStore
    private let remoteMetadata: @MainActor (RemoteMediaIdentity) async throws -> RemoteCatalogItem
    private let analyzeAudio: @Sendable (String) async throws -> [MusicDetail]
    private let categoryLookupAllowed: @MainActor () -> Bool

    init(categoryStore: MusicCategorizationStore = .shared,
         remoteMetadata: @escaping @MainActor (RemoteMediaIdentity) async throws -> RemoteCatalogItem = { identity in
             let connection = try ExternalSourceStore.shared.connection(identity.serverID)
             return try await OpenSubsonicClient.shared.song(connection: connection, id: identity.songID)
         },
         analyzeAudio: @escaping @Sendable (String) async throws -> [MusicDetail] = { try await AudioMusicAnalysis.analyze(path: $0) },
         categoryLookupAllowed: @escaping @MainActor () -> Bool = { OnlineAccessStore.shared.allows(.recordingCategories) }) {
        self.categoryStore = categoryStore; self.remoteMetadata = remoteMetadata
        self.analyzeAudio = analyzeAudio; self.categoryLookupAllowed = categoryLookupAllowed
    }

    private var scheduledSignature: String?
    private var suspended = false
    var pendingJobCount: Int { jobs.count }
    func stop() { backgroundTask?.cancel(); backgroundTask = nil; scheduledSignature = nil }
    func suspend() async { suspended = true; let old = backgroundTask; stop(); await old?.value }
    func resume() { suspended = false }
    func retryFailures() { attemptedOnline.removeAll(); failedFiles.removeAll(); remotePreparationTimes.removeAll() }

    /// Visible-song callers share their concurrency slots with lyric requests.
    /// This adds a small retry window without retaining a remote catalog index.
    func prepareRemoteInBackground(_ song: FileInfo) async {
        guard song.fileType == .music, RemoteMediaIdentity(song.id) != nil, !suspended, !AppRuntime.isUITesting,
              !Task.isCancelled, !MediaBackgroundPolicy.isRestricted,
              OnlineAccessStore.shared.masterEnabled, OnlineAccessStore.shared.backgroundAnalysisEnabled,
              jobs[song.id] == nil else { return }
        if let previous = remotePreparationTimes[song.id], Date().timeIntervalSince(previous) < 60 { return }
        if remotePreparationTimes.count >= 128,
           let oldest = remotePreparationTimes.min(by: { $0.value < $1.value })?.key { remotePreparationTimes[oldest] = nil }
        remotePreparationTimes[song.id] = Date()
        do { _ = try await prepare(song) }
        catch is CancellationError { remotePreparationTimes[song.id] = nil }
        catch { /* Keep the visible row; explicit analysis can retry immediately. */ }
    }

    func schedule(_ songs: [FileInfo]) {
        guard !suspended, !MediaBackgroundPolicy.isRestricted else { return }
        let access = OnlineAccessStore.shared
        let signature = songs.filter { $0.fileType == .music }.map { $0.id + AudioMusicAnalysis.fingerprint($0) }.sorted().joined(separator: "|") + String(access.allows(.recordingCategories))
        guard signature != scheduledSignature else { return }
        let previous = backgroundTask
        stop()
        guard access.backgroundAnalysisEnabled, !AppRuntime.isUITesting else { return }
        scheduledSignature = signature
        backgroundTask = Task(priority: .utility) { @MainActor in
            await previous?.value
            defer { activeSongTitle = nil }
            for song in songs where song.fileType == .music {
                guard !Task.isCancelled, !MediaBackgroundPolicy.isRestricted,
                      OnlineAccessStore.shared.backgroundAnalysisEnabled else { return }
                let key = song.id + AudioMusicAnalysis.fingerprint(song)
                guard !failedFiles.contains(key) else { continue }
                guard !hasSavedAnalysis(song) else { continue }
                activeSongTitle = song.displayName
                do { _ = try await prepare(song) }
                catch is CancellationError { return }
                catch { failedFiles.insert(key) }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    func hasSavedAnalysis(_ song: FileInfo) -> Bool {
        guard let saved = try? categoryStore.load(song.id), let fingerprint = saved.analysisFingerprint else { return false }
        if RemoteMediaIdentity(song.id) != nil {
            // Catalog listings can omit size/date that getSong supplies. Preserve a
            // completed measurement until the server actually reports a changed file.
            if song.fileSizeBytes == nil && song.fileModificationDate == nil { return fingerprint.hasPrefix("server-audio-v2:") || fingerprint.hasPrefix("server-audio-v3:") }
        }
        return AudioMusicAnalysis.matchesFingerprint(fingerprint, AudioMusicAnalysis.fingerprint(song))
    }

    func prepare(_ song: FileInfo, local: Bool = true, online: Bool = true, explicit: Bool = false) async throws -> MusicCategorization {
        try Task.checkCancellation()
        let jobKey = explicit ? song.id + ":manual:\(local):\(online)" : song.id
        let allowOnline = { @MainActor in online && (explicit ? OnlineAccessStore.shared.masterEnabled : self.categoryLookupAllowed()) }
        if let job = jobs[jobKey] { return try await job.value }
        let job = Task { @MainActor () throws -> MusicCategorization in
            try Task.checkCancellation()
            let started = Date()
            defer { DiagnosticsCenter.shared.recordPerformance("Song preparation", elapsed: Date().timeIntervalSince(started)) }
            let store = categoryStore
            var song = song
            let remote = RemoteMediaIdentity(song.id)
            if let remote, online {
                do {
                    let metadata = try await remoteMetadata(remote)
                    try Task.checkCancellation()
                    song.displayName = metadata.title
                    song.author = metadata.artist ?? song.author; song.album = metadata.album ?? song.album
                    song.genre = metadata.genre ?? song.genre; song.year = metadata.year.map(String.init) ?? song.year
                    song.durationMs = metadata.duration.flatMap { (1...86_400).contains($0) ? $0 * 1000 : nil } ?? song.durationMs
                    song.trackNumber = metadata.trackNumber.map(String.init) ?? song.trackNumber
                    song.discNumber = metadata.discNumber.map(String.init) ?? song.discNumber
                    song.fileSizeBytes = metadata.fileSizeBytes ?? song.fileSizeBytes
                    song.fileModificationDate = metadata.fileModificationDate ?? song.fileModificationDate
                    song.musicDetails = (song.musicDetails ?? [:]).merging(metadata.musicDetails ?? [:], uniquingKeysWith: { _, server in server })
                } catch let error as ExternalServerError {
                    // Older servers can omit getSong; the loaded catalog tags
                    // still support categorization without opening a local URL.
                    switch error {
                    case .unsupported, .notFound, .invalidResponse, .http(404), .http(405), .http(501), .internetDisabled: break
                    default: throw error
                    }
                }
            }
            store.registerArtist(song.author, path: song.id)
            let fingerprint = AudioMusicAnalysis.fingerprint(song)
            var profile = try store.load(song.id)
            if profile.fileFingerprint != nil && !AudioMusicAnalysis.matchesFingerprint(profile.fileFingerprint, fingerprint) {
                profile.replace(.app, with: []); profile.replace(.online, with: [])
                profile.analysisFingerprint = nil; profile.recordingID = nil; profile.onlineLookupFingerprint = nil
            }
            let before = profile
            profile.fileFingerprint = fingerprint
            var embedded = MusicCategorization.embedded(song)
            if remote != nil {
                embedded = embedded.map { value in
                    var value = value; value.note = String(localized: "From your music server's scanned tags."); return value
                }
            }
            if Dictionary(profile.details.filter { $0.source == .embedded && $0.field != .country }.map { ($0.field, $0.value) }, uniquingKeysWith: { _, new in new }) != Dictionary(embedded.filter { $0.field != .country }.map { ($0.field, $0.value) }, uniquingKeysWith: { _, new in new }) {
                profile.replace(.embedded, with: embedded)
            }
            if profile != before { try store.save(profile, path: song.id) }
            if AudioMusicAnalysis.matchesFingerprint(profile.analysisFingerprint, fingerprint) {
                profile.analysisFingerprint = fingerprint
                try store.save(profile, path: song.id)
            } else if local {
                let measurements = try await analyzeAudio(song.id)
                try Task.checkCancellation()
                profile = try store.load(song.id)
                profile.replace(.app, with: measurements)
                profile.analysisFingerprint = fingerprint
                try store.save(profile, path: song.id)
            }
            let lookupKey = song.id + fingerprint
            if allowOnline(), profile.onlineLookupFingerprint != fingerprint + ":country-v1", !attemptedOnline.contains(lookupKey) {
                let lookup = RecordingCategoryLookup(explicitAnalysis: explicit)
                do {
                    let isrc = profile.effective(.isrc)?.value.components(separatedBy: ",").first
                    var lookupSong = song
                    let overrides = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: song.id)
                    lookupSong.displayName = overrides?.title ?? song.displayName
                    lookupSong.author = overrides?.artist ?? song.author
                    lookupSong.album = overrides?.album ?? song.album
                    lookupSong.year = overrides?.year ?? song.year
                    let candidates = try await lookup.search(song: lookupSong, isrc: isrc)
                    var complete = true
                    if let match = RecordingMatch.automatic(candidates, song: lookupSong, isrc: isrc) {
                        let recording = try await lookup.details(id: match.id, song: lookupSong)
                        complete = recording.lookupWarnings.isEmpty
                        try Task.checkCancellation()
                        guard allowOnline() else { return try store.load(song.id) }
                        profile = try store.load(song.id)
                        let fields = Set(recording.details.map(\.field))
                        let retained = profile.details.filter { $0.source == .online && !fields.contains($0.field) }
                        profile.replace(.online, with: recording.details + retained)
                        profile.recordingID = recording.id
                        try store.save(profile, path: song.id)
                    }
                    profile = try store.load(song.id)
                    profile.onlineLookupFingerprint = complete ? fingerprint + ":country-v1" : nil
                    try store.save(profile, path: song.id)
                    attemptedOnline.insert(lookupKey)
                } catch is CancellationError { throw CancellationError() }
                catch { attemptedOnline.insert(lookupKey) /* Explicit Reload Data retries failed requests. */ }
            }
            return try store.load(song.id)
        }
        jobs[jobKey] = job
        defer { jobs[jobKey] = nil }
        return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }
}

/// Presentation aliases never overwrite a provider's original country identifier.
enum CountryNaming {
    static func code(_ raw: String) -> String {
        let key = RecordingMatch.normalized(raw)
        if ["il", "israel", "ps", "palestine", "palestinian territory", "palestinian territories"].contains(key) { return "PS" }
        if key == "czech republic" { return "CZ" }
        if raw.count == 2 { return raw.uppercased() }
        return Locale.isoRegionCodes.first { code in
            [Locale.current, Locale(identifier: "en_US")].contains { locale in
                locale.localizedString(forRegionCode: code).map { RecordingMatch.normalized($0) == key } ?? false
            }
        } ?? raw
    }
    static func display(_ raw: String) -> String {
        let code = code(raw)
        if code == "PS" { return String(localized: "Palestine") }
        return Locale.current.localizedString(forRegionCode: code) ?? raw
    }
    static func searchText(_ raw: String) -> String {
        let code = code(raw)
        return [display(raw), code == "PS" ? "Palestine" : Locale(identifier: "en_US").localizedString(forRegionCode: code) ?? raw, code].joined(separator: " ")
    }
}

@MainActor
final class ArtistCountryStore: ObservableObject {
    static let shared = ArtistCountryStore()
    @Published private(set) var revision = 0
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private func key(_ artist: String) -> String { "medio.artist-country.v1." + RecordingMatch.normalized(artist) }
    private func rawDetails(for artist: String) -> [MusicDetail] {
        guard let data = defaults.data(forKey: key(artist)), let raw = try? JSONDecoder().decode([MusicDetail].self, from: data) else { return [] }
        return raw
    }
    func details(for artist: String) -> [MusicDetail] {
        let direct = rawDetails(for: artist)
        if !direct.isEmpty { return direct.map { value in var result = value; result.value = CountryNaming.display(value.value); return result } }
        let names = BuildLibraryIndexUseCase.splitArtistNames(artist)
        guard names.count > 1 else { return [] }
        let values = names.flatMap { rawDetails(for: $0) }
        return MusicDetailSource.allCases.compactMap { source in
            let countries = Set(values.filter { $0.source == source }.map { CountryNaming.display($0.value) }).sorted()
            return countries.isEmpty ? nil : MusicDetail(field: .country, value: countries.joined(separator: ", "), source: source)
        }
    }
    func set(_ country: String, artist: String, source: MusicDetailSource) {
        guard !artist.isEmpty, !["unknown", "unknown artist"].contains(RecordingMatch.normalized(artist)) else { return }
        let data = defaults.data(forKey: key(artist)) ?? Data()
        var values = (try? JSONDecoder().decode([MusicDetail].self, from: data)) ?? []
        let country = country.trimmingCharacters(in: .whitespacesAndNewlines)
        if values.first(where: { $0.source == source })?.value == country { return }
        values.removeAll { $0.source == source }
        if !country.isEmpty { values.append(MusicDetail(field: .country, value: country, source: source)) }
        if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: key(artist)); revision &+= 1 }
    }
    func searchText(for artist: String?) -> String {
        guard let artist else { return "" }
        let names = [artist] + BuildLibraryIndexUseCase.splitArtistNames(artist)
        return names.compactMap { name -> MusicDetail? in
            let values = rawDetails(for: name)
            return values.first { $0.source == .user } ?? values.first { $0.source == .online } ?? values.first
        }.map { CountryNaming.searchText($0.value) }.joined(separator: " ")
    }
}

struct AlbumOnlineInfo: Codable, Identifiable, Equatable, Sendable {
    struct Credit: Codable, Equatable, Sendable { var role: String; var names: [String] }
    var id: String
    var title: String
    var artist: String
    var date: String?
    var country: String?
    var releaseType: String?
    var trackCount: Int?
    var credits: [Credit] = []
    var aboutTitle: String {
        switch releaseType?.lowercased() {
        case "single": return String(localized: "About Single")
        case "ep": return String(localized: "About EP")
        default: return String(localized: "About Album")
        }
    }
    static func parse(_ node: [String: Any]) throws -> Self {
        guard let id = node["id"] as? String, UUID(uuidString: id) != nil, let title = node["title"] as? String else { throw URLError(.cannotParseResponse) }
        func artistNames(_ raw: Any?) -> [String] {
            (raw as? [[String: Any]] ?? []).compactMap { $0["name"] as? String ?? ($0["artist"] as? [String: Any])?["name"] as? String }
        }
        let media = node["media"] as? [[String: Any]] ?? []
        let counts = media.compactMap { $0["track-count"] as? Int }
        var grouped: [String: Set<String>] = [:]
        func collect(_ entity: [String: Any]) {
            for relation in entity["relations"] as? [[String: Any]] ?? [] {
                if let artist = relation["artist"] as? [String: Any], let name = artist["name"] as? String, let role = relation["type"] as? String {
                    let attributes = relation["attributes"] as? [String] ?? []
                    let roleName = role == "vocal" ? "Singers" : role == "composer" ? "Composers" : ["writer", "lyricist"].contains(role) ? "Writers" : role == "instrument" ? "Musicians" : role.capitalized
                    grouped[roleName, default: []].insert(attributes.isEmpty ? name : "\(name) (\(attributes.joined(separator: ", ")))")
                }
                if let work = relation["work"] as? [String: Any] { collect(work) }
            }
        }
        collect(node)
        for medium in media {
            for track in medium["tracks"] as? [[String: Any]] ?? [] {
                if let recording = track["recording"] as? [String: Any] { collect(recording) }
            }
        }
        let artists = artistNames(node["artist-credit"])
        if !artists.isEmpty { grouped["Release Artists"] = Set(artists) }
        return Self(id: id, title: title, artist: artists.joined(separator: ", "), date: node["date"] as? String,
                    country: node["country"] as? String, releaseType: (node["release-group"] as? [String: Any])?["primary-type"] as? String,
                    trackCount: !counts.isEmpty && counts.count == media.count ? counts.reduce(0, +) : nil,
                    credits: grouped.keys.sorted().map { Credit(role: $0, names: grouped[$0]!.sorted()) })
    }
}

@MainActor
final class AlbumInformationStore: ObservableObject {
    static let shared = AlbumInformationStore()
    @Published private(set) var revision = 0
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private func key(_ album: String, _ artist: String) -> String { "medio.album-info.v1." + RecordingMatch.normalized(artist) + "|" + RecordingMatch.normalized(album) }
    func load(album: String, artist: String) -> AlbumOnlineInfo? {
        defaults.data(forKey: key(album, artist)).flatMap { try? JSONDecoder().decode(AlbumOnlineInfo.self, from: $0) }
    }
    func save(_ info: AlbumOnlineInfo, album: String, artist: String) throws {
        guard load(album: album, artist: artist) != info else { return }
        defaults.set(try JSONEncoder().encode(info), forKey: key(album, artist)); revision &+= 1
    }
}

struct AlbumInformationLookup: Sendable {
    var session: URLSession = PrivateOnlineSession.shared
    func search(album: String, artist: String) async throws -> [AlbumOnlineInfo] {
        func escaped(_ value: String) -> String { value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        var url = URLComponents(string: "https://musicbrainz.org/ws/2/release")!
        url.queryItems = [.init(name: "query", value: "release:\"\(escaped(album))\" AND artist:\"\(escaped(artist))\""), .init(name: "limit", value: "50"), .init(name: "fmt", value: "json")]
        let node = try await request(url.url!)
        let releases = try (node["releases"] as? [[String: Any]] ?? []).map(AlbumOnlineInfo.parse)
        return releases.filter { RecordingMatch.normalized($0.title) == RecordingMatch.normalized(album) && RecordingMatch.normalized($0.artist) == RecordingMatch.normalized(artist) }
    }
    func details(id: String) async throws -> AlbumOnlineInfo {
        guard UUID(uuidString: id) != nil else { throw URLError(.badURL) }
        var url = URLComponents(string: "https://musicbrainz.org/ws/2/release/\(id)")!
        url.queryItems = [.init(name: "inc", value: "artist-credits+release-groups+recordings+artist-rels+recording-level-rels+work-rels+work-level-rels"), .init(name: "fmt", value: "json")]
        return try AlbumOnlineInfo.parse(await request(url.url!))
    }
    private func request(_ url: URL) async throws -> [String: Any] {
        guard await OnlineAccessStore.shared.allows(.albumInformation) else { throw URLError(.notConnectedToInternet) }
        await MusicBrainzRateLimiter.shared.waitForTurn()
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue(MediaServiceUserAgent.value, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await OnlineAccessStore.shared.data(for: request, feature: .albumInformation, using: session)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8_000_000,
              let node = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.badServerResponse) }
        return node
    }
}
