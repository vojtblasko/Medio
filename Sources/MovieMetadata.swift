import Foundation
import SwiftUI
import CryptoKit
@preconcurrency import AVFoundation

/// Dates retain the precision supplied by the source; a year is never invented into a day.
struct MovieMetadata: Codable, Equatable, Sendable {
    var title: String?
    var releaseDate: String?
    var countries: [String] = []
    var directors: [String] = []
    var cast: [String] = []
    var genres: [String] = []
    var ratings: [String] = []
    var entityID: String?
    var analyzedOnDevice: Bool = false
    var onlineCheckedAt: Date?
    var fileFingerprint: String?
}

@MainActor
final class MovieMetadataStore: ObservableObject {
    static let shared = MovieMetadataStore()
    @Published private(set) var revision = 0
    private let directory: URL
    private var cache: [String: MovieMetadata] = [:]
    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Medio/Movie Metadata", isDirectory: true)
    }
    private func key(_ path: String) -> String { RemoteMediaIdentity(path)?.lyricsIdentity ?? PersistedMediaPath.encode(path) }
    private func url(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }
    func load(_ path: String) -> MovieMetadata {
        let key = key(path)
        if let value = cache[key] { return value }
        let value = (try? Data(contentsOf: url(key))).flatMap { try? JSONDecoder().decode(MovieMetadata.self, from: $0) } ?? MovieMetadata()
        if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
        cache[key] = value
        return value
    }
    func save(_ value: MovieMetadata, path: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = key(path)
        try JSONEncoder().encode(value).write(to: url(key), options: .atomic)
        if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
        cache[key] = value; revision &+= 1
    }
}

/// Scene tags are considered only after a title and/or release-year boundary.
/// Numeric film names such as 1917 and 2001 are retained.
enum MovieFileName {
    static func year(_ value: String) -> Int? {
        let words = value.replacingOccurrences(of: #"[._()\[\]-]+"#, with: " ", options: .regularExpression).split(separator: " ")
        return words.dropFirst().compactMap { word -> Int? in
            guard word.count == 4, let year = Int(word), (1888...2100).contains(year) else { return nil }
            return year
        }.first
    }
    static func title(_ value: String, confirmedYear: Int? = nil) -> String {
        var text = value
        if let dot = text.lastIndex(of: "."), FileMetadataReader.videoExtensions.contains(String(text[text.index(after: dot)...]).lowercased()) { text = String(text[..<dot]) }
        text = text.replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
        if let confirmedYear, let range = text.range(of: #"[\s(\[]+"# + String(confirmedYear) + #"(?:[\s)\]]|$)"#, options: .regularExpression) { text = String(text[..<range.lowerBound]) }
        if let range = text.range(of: #"(?i)\s+(?:internal|proper|repack|extended|unrated|remux|web[ -]?dl|web[ -]?rip|bluray|blu[ -]?ray|brrip|hdtv|dvdrip|[48]k|\d{3,4}p|[hx][ -]?26[45]|hevc|avc|xvid|aac|dts|ddp)(?:[\s-]|$)"#, options: .regularExpression) { text = String(text[..<range.lowerBound]) }
        return text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-([")))
    }
}

private actor MovieMetadataRateLimiter {
    static let shared = MovieMetadataRateLimiter()
    private var next = Date.distantPast
    func wait() async throws {
        let now = Date(), delay = max(0, next.timeIntervalSinceNow)
        next = max(now, next).addingTimeInterval(0.3)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
    }
}

struct MovieMetadataLookup: Sendable {
    var session: URLSession = PrivateOnlineSession.shared
    private struct SearchResponse: Decodable { var search: [Hit] }
    private struct Hit: Decodable { var id: String }
    private struct EntityResponse: Decodable { var entities: [String: Entity] }
    private struct Label: Decodable { var value: String }
    private struct Entity: Decodable {
        var id: String
        var labels: [String: Label]?
        var aliases: [String: [Label]]?
        var claims: [String: [Claim]]?
        var title: String? { labels?[Locale.current.languageCode ?? "en"]?.value ?? labels?["en"]?.value ?? labels?.values.first?.value }
        func values(_ property: String) -> [Value] { (claims?[property] ?? []).filter { $0.rank != "deprecated" }.compactMap { $0.mainsnak.datavalue?.value } }
        func ids(_ property: String) -> [String] { values(property).compactMap(\.id) }
    }
    private struct Claim: Decodable {
        var mainsnak: Snak
        var qualifiers: [String: [Snak]]?
        var rank: String?
        func strings(_ property: String) -> [String] { (qualifiers?[property] ?? []).compactMap { $0.datavalue?.value.string } }
        func ids(_ property: String) -> [String] { (qualifiers?[property] ?? []).compactMap { $0.datavalue?.value.id } }
    }
    private struct Snak: Decodable { var datavalue: DataValue? }
    private struct DataValue: Decodable { var value: Value }
    private enum Value: Decodable {
        case text(String), item(String), time(String, Int), other
        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let text = try? single.decode(String.self) { self = .text(text); return }
            struct Object: Decodable { var id: String?; var time: String?; var precision: Int? }
            if let object = try? single.decode(Object.self) {
                if let id = object.id { self = .item(id); return }
                if let time = object.time { self = .time(time, object.precision ?? 9); return }
            }
            self = .other
        }
        var id: String? { if case .item(let id) = self { return id }; return nil }
        var string: String? { if case .text(let text) = self { return text }; return nil }
        var date: String? {
            if case .time(let text, let precision) = self {
                let text = text.hasPrefix("+") ? String(text.dropFirst()) : text
                return String(text.prefix(precision >= 11 ? 10 : precision == 10 ? 7 : 4))
            }
            return nil
        }
    }
    private func request<T: Decodable>(_ params: [URLQueryItem], as: T.Type) async throws -> T {
        try Task.checkCancellation()
        try await MovieMetadataRateLimiter.shared.wait()
        guard await OnlineAccessStore.shared.masterEnabled else { throw URLError(.notConnectedToInternet) }
        var parts = URLComponents(string: "https://www.wikidata.org/w/api.php")!
        parts.queryItems = params + [.init(name: "format", value: "json"), .init(name: "maxlag", value: "5")]
        var request = URLRequest(url: parts.url!, timeoutInterval: 25)
        request.setValue(MediaServiceUserAgent.value, forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request, delegate: OnlineUsageTaskDelegate(feature: .mediaAnalysis))
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= 8_388_608 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard await OnlineAccessStore.shared.masterEnabled else { throw CancellationError() }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func entities(_ ids: [String], labelsOnly: Bool = false) async throws -> [String: Entity] {
        guard !ids.isEmpty else { return [:] }
        return try await request([.init(name: "action", value: "wbgetentities"), .init(name: "ids", value: ids.prefix(50).joined(separator: "|")), .init(name: "props", value: labelsOnly ? "labels" : "labels|aliases|claims"), .init(name: "languages", value: (Locale.current.languageCode ?? "en") + "|en"), .init(name: "languagefallback", value: "1")], as: EntityResponse.self).entities
    }
    func lookup(title raw: String, year: Int?) async throws -> MovieMetadata? {
        let query = MovieFileName.title(raw, confirmedYear: year)
        guard !query.isEmpty else { return nil }
        let hits = try await request([.init(name: "action", value: "wbsearchentities"), .init(name: "search", value: query), .init(name: "language", value: "en"), .init(name: "type", value: "item"), .init(name: "limit", value: "10")], as: SearchResponse.self).search
        let candidates = try await entities(hits.map(\.id))
        let normalized = RecordingMatch.normalized(query)
        let matches = hits.compactMap { candidates[$0.id] }.filter { entity in
            let titles = (entity.labels?.values.map(\.value) ?? []) + (entity.aliases?.values.flatMap { $0.map(\.value) } ?? [])
            guard titles.contains(where: { RecordingMatch.normalized($0) == normalized }), !entity.ids("P57").isEmpty || entity.ids("P31").contains("Q11424") else { return false }
            if let year { return entity.values("P577").compactMap(\.date).contains { $0.hasPrefix(String(year)) } }
            return true
        }
        // Refuse ambiguous remakes and unrelated same-name works.
        guard matches.count == 1, let movie = matches.first else { return nil }
        let castClaims = (movie.claims?["P161"] ?? []).filter { $0.rank != "deprecated" }.sorted {
            (Int($0.strings("P1545").first ?? "") ?? Int.max) < (Int($1.strings("P1545").first ?? "") ?? Int.max)
        }
        let castIDs = Array(castClaims.compactMap { $0.mainsnak.datavalue?.value.id }.prefix(6))
        let ratingClaims = (movie.claims?["P444"] ?? []).filter { $0.rank != "deprecated" }.sorted {
            ($0.qualifiers?["P585"]?.first?.datavalue?.value.date ?? "") > ($1.qualifiers?["P585"]?.first?.datavalue?.value.date ?? "")
        }
        let related = movie.ids("P495") + movie.ids("P57") + castIDs + movie.ids("P136") + ratingClaims.flatMap { $0.ids("P447") }
        let names = try await entities(Array(Set(related)).sorted(), labelsOnly: true)
        func labels(_ ids: [String]) -> [String] { ids.compactMap { names[$0]?.title } }
        var seenRatings = Set<String>()
        let ratings: [String] = ratingClaims.compactMap { claim in
            guard let value = claim.mainsnak.datavalue?.value.string else { return nil }
            let source = labels(claim.ids("P447")).joined(separator: ", ")
            guard seenRatings.insert(source).inserted else { return nil }
            return source.isEmpty ? value : source + " · " + value
        }
        let dates = movie.values("P577").compactMap(\.date).filter { !$0.hasPrefix("0000") }.sorted()
        return MovieMetadata(title: movie.title ?? query, releaseDate: dates.first, countries: labels(movie.ids("P495")), directors: labels(movie.ids("P57")), cast: labels(castIDs), genres: labels(movie.ids("P136")), ratings: Array(ratings.prefix(3)), entityID: movie.id, onlineCheckedAt: Date())
    }
    static func local(url: URL, previous: MovieMetadata) async throws -> MovieMetadata {
        var result = previous
        let asset = AVURLAsset(url: url)
        let formats = (try? await asset.load(.availableMetadataFormats)) ?? []
        for format in formats {
            try Task.checkCancellation()
            for item in (try? await asset.loadMetadata(for: format)) ?? [] {
                let key = (item.identifier?.rawValue ?? item.commonKey?.rawValue ?? item.key.map { String(describing: $0) } ?? "").lowercased()
                guard ["director", "cast", "actor", "country", "genre", "creationdate", "releasedate"].contains(where: key.contains), let text = try? await item.load(.stringValue), !text.isEmpty, text.count < 2000 else { continue }
                if key.contains("director"), result.directors.isEmpty { result.directors = [text] }
                else if key.contains("cast") || key.contains("actor"), result.cast.isEmpty { result.cast = Array(text.components(separatedBy: ",").prefix(6)) }
                else if key.contains("country"), result.countries.isEmpty { result.countries = [text] }
                else if key.contains("genre"), result.genres.isEmpty { result.genres = [text] }
                else if result.releaseDate == nil { result.releaseDate = String(text.prefix(10)) }
            }
        }
        result.analyzedOnDevice = true
        return result
    }
}

struct MovieMetadataSection: View {
    let path: String
    let item: FileInfo?
    @ObservedObject private var store = MovieMetadataStore.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        let metadata = store.load(path)
        Section("Movie Information") {
            if let title = metadata.title { row("Title", title) }
            row("Release Date", metadata.releaseDate)
            row("Country of Origin", metadata.countries.isEmpty ? nil : metadata.countries.joined(separator: ", "))
            row("Director", metadata.directors.isEmpty ? nil : metadata.directors.joined(separator: ", "))
            row("Main Cast", metadata.cast.isEmpty ? nil : metadata.cast.joined(separator: ", "))
            row("Genre", metadata.genres.isEmpty ? nil : metadata.genres.joined(separator: ", "))
            row("Online Rating", metadata.ratings.isEmpty ? nil : metadata.ratings.joined(separator: "\n"))
            if let id = metadata.entityID, let url = URL(string: "https://www.wikidata.org/wiki/" + id) { Link("Source · Wikidata", destination: url) }
            Button {
                busy = true; error = nil
                Task { @MainActor in
                    defer { busy = false }
                    do {
                        let raw = item?.displayName ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                        let year = item?.year.flatMap(Int.init) ?? MovieFileName.year(raw)
                        guard var found = try await MovieMetadataLookup().lookup(title: raw, year: year) else { error = String(localized: "No unambiguous movie match was found. Check the title and release year."); return }
                        found.analyzedOnDevice = metadata.analyzedOnDevice; found.fileFingerprint = metadata.fileFingerprint
                        try store.save(found, path: path)
                        MediaAnalysisCoordinator.applyMovieTitle(found, path: path)
                    } catch { self.error = error.localizedDescription }
                }
            } label: { if busy { HStack { ProgressView(); Text("Looking Up Movie…") } } else { Label("Find Movie Information", systemImage: "globe") } }
                .disabled(busy || !online.masterEnabled).accessibilityIdentifier("movie_find_information")
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            Text("Saved metadata remains available offline. Wikidata may not have every detail or rating.").font(.caption).foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private func row(_ title: LocalizedStringKey, _ value: String?) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title); Spacer(); Text(value ?? String(localized: "Unknown")).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
    }
}
