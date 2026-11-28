import Foundation
import Combine
import CryptoKit
import Security
import ImageIO

/// A Home entry is a server connection, never a writable local directory.
enum HomeServerIdentity {
    static func path(_ id: UUID) -> String { "medio://server/" + id.uuidString.lowercased() }
    static func id(_ path: String) -> UUID? {
        guard path.hasPrefix("medio://server/") else { return nil }
        return UUID(uuidString: String(path.dropFirst("medio://server/".count)))
    }
}

/// Only favorited remote metadata is retained; server catalogs remain paged.
@MainActor
final class RemoteFavoriteStore: ObservableObject {
    static let shared = RemoteFavoriteStore()
    @Published private(set) var songs: [FileInfo]
    private let defaults: UserDefaults
    private let key = "medio.sources.favoriteSongs"
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        songs = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([FileInfo].self, from: $0) } ?? []
        songs = songs.filter { RemoteMediaIdentity($0.id) != nil }
    }
    func remember(_ item: MediaItem) {
        guard RemoteMediaIdentity(item.id) != nil else { return }
        let record = FileInfo(id: item.id, isDirectory: false, displayName: item.title, author: item.artist,
            album: item.album, durationMs: item.durationMs, genre: item.genre, year: item.year, typeIdentifier: item.isVideo ? "public.movie" : "public.audio")
        songs.removeAll { $0.id == item.id }; songs.append(record)
        defaults.set(try? JSONEncoder().encode(songs), forKey: key)
    }
    func remove(_ id: String) {
        songs.removeAll { $0.id == id }
        defaults.set(try? JSONEncoder().encode(songs), forKey: key)
    }
}

struct ExternalServer: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var nickname = ""
    var address = ""
    var username = ""
    var authentication: Authentication = .password
    var enabled = true
    var showInLibrary = false
    var allowHTTP = false
    enum Authentication: String, Codable, CaseIterable, Sendable { case password, apiKey, anonymous }

    var title: String { nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (URL(string: address)?.host ?? String(localized: "External Server")) : nickname }
    func baseURL() throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw ExternalServerError.invalidAddress }
        guard scheme == "https" || allowHTTP else { throw ExternalServerError.httpDisabled }
        return url
    }
}

enum ExternalServerError: LocalizedError, Equatable {
    case invalidAddress, httpDisabled, credentials, keychain, offline, responseTooLarge, analysisTooLarge, audioUnavailable, invalidResponse, authentication, unsupported, http(Int), missingServer, internetDisabled, notFound, permissionDenied, authenticationUnsupported, serverFailure, realPathsUnavailable
    var errorDescription: String? {
        switch self {
        case .analysisTooLarge: String(localized: "The server audio is too large to analyze. Enable MP3 transcoding on your server and retry.")
        case .audioUnavailable: String(localized: "The server did not return playable audio. Check its streaming settings and retry.")
        case .invalidAddress: String(localized: "Enter a complete server address without a query, fragment or embedded login.")
        case .httpDisabled: String(localized: "Use HTTPS, or enable Allow Unencrypted HTTP for this server.")
        case .credentials: String(localized: "Enter the server login or API key.")
        case .keychain: String(localized: "The server login could not be saved securely. Try again after unlocking your device.")
        case .offline: String(localized: "Cannot reach this server. Check the address, network and server status, then retry.")
        case .responseTooLarge: String(localized: "The server response is too large. Search the server or open a smaller folder.")
        case .invalidResponse: String(localized: "This address did not return a supported music library. Use an OpenSubsonic-compatible server address.")
        case .authentication: String(localized: "The server rejected the login. Check your username, password or API key.")
        case .unsupported: String(localized: "This server does not support the requested music-library operation.")
        case .http(let code): String(localized: "The server returned an HTTP error.") + " (\(code))"
        case .missingServer: String(localized: "This server is disabled or has been removed.")
        case .internetDisabled: String(localized: "Internet access is off. Enable it in Privacy & Internet to connect to your servers.")
        case .notFound: String(localized: "This item is no longer available on the server. Refresh the library or try another search.")
        case .permissionDenied: String(localized: "This server does not allow your account to access this content. Contact the server owner.")
        case .authenticationUnsupported: String(localized: "The server does not support this login method. Check which authentication method it requires.")
        case .serverFailure: String(localized: "The server could not complete this request. Try again or contact the server owner.")
        case .realPathsUnavailable: String(localized: "This server is sending virtual album paths. In Navidrome, enable Report Real Path for the Medio player, then refresh.")
        }
    }
}

protocol ServerCredentialStorage: Sendable {
    func read(_ id: UUID) throws -> String?
    func write(_ value: String, id: UUID) throws
    func remove(_ id: UUID) throws
}

struct KeychainServerCredentials: ServerCredentialStorage {
    private let service = "com.medio.external-server"
    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
    }
    func read(_ id: UUID) throws -> String? {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else { throw ExternalServerError.keychain }
        return value
    }
    func write(_ value: String, id: UUID) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query(id)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw ExternalServerError.keychain }
        } else if status != errSecSuccess { throw ExternalServerError.keychain }
    }
    func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ExternalServerError.keychain }
    }
}

@MainActor
final class ExternalSourceStore: ObservableObject {
    static let shared = ExternalSourceStore()
    @Published private(set) var servers: [ExternalServer]
    @Published private(set) var revision = UUID()
    @Published var useDeviceLibrary: Bool { didSet { defaults.set(useDeviceLibrary, forKey: "medio.sources.deviceEnabled") } }
    private let defaults: UserDefaults
    let credentials: any ServerCredentialStorage
    init(defaults: UserDefaults = .standard, credentials: any ServerCredentialStorage = KeychainServerCredentials()) {
        self.defaults = defaults; self.credentials = credentials
        servers = defaults.data(forKey: "medio.sources.servers").flatMap { try? JSONDecoder().decode([ExternalServer].self, from: $0) } ?? []
        useDeviceLibrary = defaults.object(forKey: "medio.sources.deviceEnabled") as? Bool ?? true
    }
    var activeServers: [ExternalServer] { servers.filter(\.enabled) }
    var libraryServers: [ExternalServer] { activeServers.filter(\.showInLibrary) }
    func save(_ server: ExternalServer, secret: String) throws {
        var server = server
        server.nickname = server.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        server.address = server.address.trimmingCharacters(in: .whitespacesAndNewlines)
        server.username = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try server.baseURL()
        if server.authentication == .password && server.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ExternalServerError.credentials }
        if server.authentication != .anonymous && secret.isEmpty { throw ExternalServerError.credentials }
        var updated = servers
        if let index = updated.firstIndex(where: { $0.id == server.id }) { updated[index] = server }
        else { updated.append(server) }
        let data = try JSONEncoder().encode(updated)
        if server.authentication == .anonymous {
            if servers.contains(where: { $0.id == server.id }) { try credentials.remove(server.id) }
        }
        else { try credentials.write(secret, id: server.id) }
        defaults.set(data, forKey: "medio.sources.servers")
        servers = updated
        revision = UUID()
        RemoteArtworkMemory.shared.clear()
    }
    func remove(_ server: ExternalServer) throws {
        try credentials.remove(server.id)
        let updated = servers.filter { $0.id != server.id }
        defaults.set(try JSONEncoder().encode(updated), forKey: "medio.sources.servers")
        servers = updated
        revision = UUID()
        RemoteArtworkMemory.shared.clear()
    }
    func connection(_ id: UUID) throws -> ServerConnection {
        guard let server = servers.first(where: { $0.id == id && $0.enabled }) else { throw ExternalServerError.missingServer }
        guard OnlineAccessStore.shared.masterEnabled else { throw ExternalServerError.internetDisabled }
        let secret = server.authentication == .anonymous ? "" : try credentials.read(id) ?? ""
        return ServerConnection(server: server, secret: secret)
    }
}

struct RemoteMediaIdentity: Equatable, Sendable {
    let serverID: UUID
    let songID: String
    let coverID: String?
    let isStems: Bool
    var value: String {
        var parts = URLComponents()
        parts.scheme = "medio-server"; parts.host = serverID.uuidString.lowercased(); parts.path = "/song"
        parts.queryItems = [URLQueryItem(name: "id", value: songID)] + (coverID.map { [URLQueryItem(name: "cover", value: $0)] } ?? [])
            + (isStems ? [URLQueryItem(name: "stems", value: "1")] : [])
        return parts.string!
    }
    init(serverID: UUID, songID: String, coverID: String? = nil, isStems: Bool = false) {
        self.serverID = serverID; self.songID = songID; self.coverID = coverID; self.isStems = isStems
    }
    init?(_ value: String) {
        guard let parts = URLComponents(string: value), parts.scheme == "medio-server", parts.path == "/song",
              let host = parts.host, let id = UUID(uuidString: host),
              let song = parts.queryItems?.first(where: { $0.name == "id" })?.value, !song.isEmpty else { return nil }
        serverID = id; songID = song; coverID = parts.queryItems?.first(where: { $0.name == "cover" })?.value
        isStems = parts.queryItems?.first(where: { $0.name == "stems" })?.value == "1"
    }
}

struct ServerConnection: Sendable {
    var server: ExternalServer
    var secret: String
    func url(_ endpoint: String, parameters: [URLQueryItem] = [], salt: String = UUID().uuidString) throws -> URL {
        var base = try server.baseURL()
        // Accept either a server base address or its /rest address.
        if base.lastPathComponent.lowercased() != "rest" { base.appendPathComponent("rest") }
        base.appendPathComponent(endpoint + ".view")
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw ExternalServerError.invalidAddress }
        var auth: [URLQueryItem] = []
        switch server.authentication {
        case .anonymous: break
        case .apiKey:
            guard !secret.isEmpty else { throw ExternalServerError.credentials }
            auth = [URLQueryItem(name: "apiKey", value: secret)]
        case .password:
            guard !secret.isEmpty, !server.username.isEmpty else { throw ExternalServerError.credentials }
            let token = Insecure.MD5.hash(data: Data((secret + salt).utf8)).map { String(format: "%02x", $0) }.joined()
            auth = [URLQueryItem(name: "u", value: server.username), URLQueryItem(name: "t", value: token), URLQueryItem(name: "s", value: salt)]
        }
        parts.queryItems = [URLQueryItem(name: "v", value: "1.16.1"), URLQueryItem(name: "c", value: "Medio"), URLQueryItem(name: "f", value: "json")] + auth + parameters
        // Subsonic servers commonly use form-style query parsers, where a bare + means space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw ExternalServerError.invalidAddress }
        return url
    }
}

enum RemoteCatalogKind: String, CaseIterable, Identifiable, Sendable { case albums, artists, songs; var id: String { rawValue } }
enum RemoteMediaFormat {
    static func isVideo(extension suffix: String?, mime: String?, path: String?) -> Bool {
        if mime?.lowercased().hasPrefix("video/") == true { return true }
        let ext = (suffix ?? path.map { URL(fileURLWithPath: $0).pathExtension } ?? "").lowercased()
        return FileMetadataReader.videoExtensions.contains(ext)
    }
}

@MainActor
enum ServerConnectionDetails {
    static func values(_ id: UUID) -> [String: String] { UserDefaults.standard.dictionary(forKey: "medio.server.details." + id.uuidString) as? [String: String] ?? [:] }
    static func record(_ id: UUID, response: SubsonicResponse) {
        var data = values(id)
        let now = Date().ISO8601Format()
        if data["First Connected"] == nil { data["First Connected"] = now }
        if data["Last Connected"].flatMap({ ISO8601DateFormatter().date(from: $0) }).map({ Date().timeIntervalSince($0) >= 30 }) ?? true { data["Last Connected"] = now }
        if let type = response.type { data["Server Software"] = type }
        if let version = response.serverVersion { data["Server Version"] = version }
        if let version = response.version { data["API Version"] = version }
        if let open = response.openSubsonic { data["OpenSubsonic"] = open ? "Yes" : "No" }
        if let folders = response.musicFolders?.musicFolder { data["Music Folders"] = folders.map(\.name).joined(separator: ", ") }
        if data != values(id) { UserDefaults.standard.set(data, forKey: "medio.server.details." + id.uuidString) }
    }
}

struct RemoteCatalogItem: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var title: String
    var artist: String?
    var album: String?
    var coverID: String?
    var duration: Int?
    var genre: String?
    var year: Int?
    var trackNumber: Int?
    var discNumber: Int?
    var musicDetails: [String: String]?
    var isStems: Bool?
    var fileSizeBytes: Int?
    var fileModificationDate: Date?
    var catalogCreationDate: Date?
    var fileExtension: String?
    var contentType: String?
    var songCount: Int?
    var artistID: String?
    var serverPath: String?
    var isVideo: Bool?
    var playbackTracks: [RemotePlaybackTrack]?
    func mediaItem(serverID: UUID) -> MediaItem {
        MediaItem(id: RemoteMediaIdentity(serverID: serverID, songID: id, coverID: coverID, isStems: isStems == true).value, title: title, artist: artist, album: album, genre: genre, year: year.map(String.init), isVideo: isVideo == true || (isStems != true && RemoteMediaFormat.isVideo(extension: fileExtension, mime: contentType, path: serverPath)),
                  durationMs: duration.flatMap { (1...86_400).contains($0) ? $0 * 1000 : nil })
    }
}
struct RemotePlaybackTrack: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var kind: ImportedPlaybackTrack.Kind
    var suffix: String
    var language: String?
}

struct RemoteCatalogPage: Equatable, Sendable {
    var items: [RemoteCatalogItem]
    var hasNext: Bool
    var page: Int
    static let size = 100
    static let maximumPage = 20_000_000 // Checked arithmetic; no catalog-sized allocations.
    static func offset(for page: Int) -> Int { min(max(0, page), maximumPage) * size }
}

/// Directory locations are opaque server IDs, never paths on this device.
enum RemoteDirectoryLocation: Hashable, Codable, Sendable {
    case root
    case musicFolder(String)
    case directory(String)
    case album(String)
    case path(folderID: String?, path: String)
}

struct RemoteDirectoryItem: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var title: String
    var location: RemoteDirectoryLocation?
    var song: RemoteCatalogItem?
    var isDirectory: Bool { location != nil }
}

struct RemoteDirectoryPage: Equatable, Sendable {
    var items: [RemoteDirectoryItem]
    var hasNext: Bool
    var page: Int
}

struct UnifiedRemoteEntry: Identifiable, Equatable, Sendable {
    var serverID: UUID
    var kind: RemoteCatalogKind
    var item: RemoteCatalogItem
    var id: String { serverID.uuidString + "/" + kind.rawValue + "/" + item.id }
}

/// Loads small batches as their Library section comes into view. Remote records
/// never enter the device index, and fetching stops when the user stops scrolling.
@MainActor
final class UnifiedLibraryModel: ObservableObject {
    @Published private(set) var entries: [UnifiedRemoteEntry] = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var loading = false
    @Published private(set) var hasNext = false
    @Published private(set) var revision = UUID()
    private var generation = 0
    private var connections: [ServerConnection] = []
    private var query = ""
    private var client = OpenSubsonicClient.shared
    private var nextPages: [String: Int] = [:]
    private var seen = Set<String>()
    private struct Request: Sendable {
        var connection: ServerConnection
        var kind: RemoteCatalogKind
        var page: Int
        var key: String { connection.server.id.uuidString + "/" + kind.rawValue }
    }
    private struct Result: Sendable {
        var request: Request
        var page: RemoteCatalogPage?
        var error: String?
    }
    func hasMore(_ kind: RemoteCatalogKind) -> Bool {
        connections.contains { nextPages[$0.server.id.uuidString + "/" + kind.rawValue] != nil }
    }
    func load(connections: [ServerConnection], connectionErrors: [UUID: String] = [:], query: String,
              page: Int = 0, kind: RemoteCatalogKind? = nil, client: OpenSubsonicClient = .shared) async {
        generation += 1
        let current = generation
        self.connections = connections; self.query = query; self.client = client
        entries = []; errors = connectionErrors; nextPages = [:]; seen = []; hasNext = false
        loading = true
        defer { if generation == current { loading = false; revision = UUID() } }
        if !query.isEmpty {
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
        }
        guard !Task.isCancelled, generation == current else { return }
        let kinds = kind.map { [$0] } ?? RemoteCatalogKind.allCases
        let requests = connections.flatMap { connection in kinds.map { Request(connection: connection, kind: $0, page: page) } }
        await fetch(requests, generation: current)
    }
    func loadMore(_ kind: RemoteCatalogKind) async {
        guard !loading, hasMore(kind), !Task.isCancelled else { return }
        let current = generation
        let requests = connections.compactMap { connection -> Request? in
            guard let page = nextPages[connection.server.id.uuidString + "/" + kind.rawValue] else { return nil }
            return Request(connection: connection, kind: kind, page: page)
        }
        loading = true
        defer { if generation == current { loading = false; revision = UUID() } }
        await fetch(requests, generation: current)
    }
    private func fetch(_ requests: [Request], generation current: Int) async {
        let client = client, query = query
        let results = await withTaskGroup(of: Result.self, returning: [Result].self) { group in
            var next = 0
            func addRequest(_ index: Int) {
                let request = requests[index]
                group.addTask {
                    do {
                        let page = try await client.page(connection: request.connection, kind: request.kind, query: query, page: request.page)
                        return Result(request: request, page: page)
                    } catch { return Result(request: request, error: error.localizedDescription) }
                }
            }
            while next < min(3, requests.count) { addRequest(next); next += 1 }
            var result: [Result] = []
            for await item in group {
                result.append(item)
                if !Task.isCancelled, next < requests.count { addRequest(next); next += 1 }
            }
            return result
        }
        guard !Task.isCancelled, generation == current else { return }
        var additions: [UnifiedRemoteEntry] = []
        for result in results {
            if let page = result.page {
                var advanced = false
                for item in page.items {
                    let entry = UnifiedRemoteEntry(serverID: result.request.connection.server.id, kind: result.request.kind, item: item)
                    if seen.insert(entry.id).inserted { additions.append(entry); advanced = true }
                }
                nextPages[result.request.key] = page.hasNext && advanced && page.page < RemoteCatalogPage.maximumPage ? page.page + 1 : nil
            } else {
                errors[result.request.connection.server.id] = result.error
                nextPages[result.request.key] = nil
            }
        }
        entries.append(contentsOf: additions)
        hasNext = !nextPages.isEmpty
    }
}

/// Refuse cross-origin redirects before forwarding authentication parameters.
final class ServerRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = task.originalRequest?.url, let to = request.url,
              from.scheme == to.scheme, from.host?.lowercased() == to.host?.lowercased(), from.port == to.port else { completionHandler(nil); return }
        completionHandler(request)
    }
}

/// An index of file paths, not album tags. Audio payloads are never downloaded.
private struct RemotePathDirectoryIndex: Sendable {
    var children: [String: [RemoteDirectoryItem]] = ["": []]
    private(set) var root = ""
    private var folders = Set<String>()
    private var commonParent: [String]?
    private var hasRelativePaths = false
    static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("\\") || path.range(of: #"^[A-Za-z]:[/\\]"#, options: .regularExpression) != nil
    }
    mutating func add(_ record: SubsonicRecord, folderID: String?) {
        guard let path = record.path, path.utf8.count <= 16_384 else {
            hasRelativePaths = true
            children["", default: []].append(RemoteDirectoryItem(id: "song/" + record.id, title: record.catalogItem.title, song: record.catalogItem))
            return
        }
        let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return }
        if Self.isAbsolute(path) {
            let parent = Array(parts.dropLast())
            if let commonParent {
                self.commonParent = Array(zip(commonParent, parent).prefix(while: { $0.0 == $0.1 }).map { $0.0 })
            } else { commonParent = parent }
        } else { hasRelativePaths = true }
        var parent = ""
        for part in parts.dropLast() {
            let next = parent.isEmpty ? part : parent + "/" + part
            if folders.insert(next).inserted {
                children[parent, default: []].append(RemoteDirectoryItem(id: "path/" + next, title: part,
                    location: .path(folderID: folderID, path: next)))
                children[next] = []
            }
            parent = next
        }
        children[parent, default: []].append(RemoteDirectoryItem(id: "song/" + record.id,
            title: record.title ?? parts.last!, song: record.catalogItem))
    }
    mutating func sort() {
        // Hide the server-host prefix (/srv/audio, for example), retaining Music/Spotdl.
        if !hasRelativePaths, let commonParent { root = commonParent.joined(separator: "/") }
        for path in children.keys {
            children[path]?.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }
}

private actor RemotePathDirectoryCache {
    private struct Entry { var index: RemotePathDirectoryIndex?; var date: Date }
    private var entries: [String: Entry] = [:]
    private var flights: [String: Task<RemotePathDirectoryIndex?, Error>] = [:]
    private var generation = 0
    func index(key: String, load: @escaping @Sendable () async throws -> RemotePathDirectoryIndex?) async throws -> RemotePathDirectoryIndex? {
        if let entry = entries[key], Date().timeIntervalSince(entry.date) < 300 { return entry.index }
        if let flight = flights[key] { return try await flight.value }
        let current = generation
        let flight = Task { try await load() }
        flights[key] = flight
        defer { if generation == current { flights[key] = nil } }
        let index = try await flight.value
        guard generation == current else { throw CancellationError() }
        if entries.count >= 3, let oldest = entries.min(by: { $0.value.date < $1.value.date })?.key { entries[oldest] = nil }
        entries[key] = Entry(index: index, date: Date())
        return index
    }
    func invalidate() {
        generation += 1
        entries = [:]
        for flight in flights.values { flight.cancel() }
        flights = [:]
    }
}

struct OpenSubsonicClient: Sendable {
    static let shared = OpenSubsonicClient()
    let session: URLSession
    let accessAllowed: @Sendable () async -> Bool
    private let pathDirectories = RemotePathDirectoryCache()
    init(session: URLSession? = nil, accessAllowed: @escaping @Sendable () async -> Bool = { await OnlineAccessStore.shared.masterEnabled }) {
        self.accessAllowed = accessAllowed
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20; configuration.timeoutIntervalForResource = 45
            configuration.httpMaximumConnectionsPerHost = 3; configuration.urlCache = nil
            configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
            #if targetEnvironment(simulator)
            if AppRuntime.isUITesting && ProcessInfo.processInfo.arguments.contains("-medioUITestRemoteCatalog") {
                configuration.protocolClasses = [ExternalCatalogUITestProtocol.self]
            }
            #endif
            self.session = URLSession(configuration: configuration, delegate: ServerRedirectPolicy(), delegateQueue: nil)
        }
    }
    func data(_ endpoint: String, connection: ServerConnection, parameters: [URLQueryItem] = [], maximumBytes: Int = 4_194_304) async throws -> Data {
        guard await accessAllowed() else { throw ExternalServerError.internetDisabled }
        var request = URLRequest(url: try connection.url(endpoint, parameters: parameters))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw ExternalServerError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else {
                throw [401, 403].contains(http.statusCode) ? ExternalServerError.authentication : ExternalServerError.http(http.statusCode)
            }
            guard response.expectedContentLength <= maximumBytes else { throw ExternalServerError.responseTooLarge }
            var data = Data(); data.reserveCapacity(min(maximumBytes, 65_536))
            for try await byte in bytes {
                if data.count >= maximumBytes { throw ExternalServerError.responseTooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            await RemoteServerAvailability.shared.record(connection.server.id, online: true)
            return data
        } catch is CancellationError { throw CancellationError() }
        catch let error as ExternalServerError { throw error }
        catch { if Task.isCancelled { throw CancellationError() }; await RemoteServerAvailability.shared.record(connection.server.id, online: false); throw ExternalServerError.offline }
    }
    func response(_ endpoint: String, connection: ServerConnection, parameters: [URLQueryItem] = [], maximumBytes: Int = 4_194_304) async throws -> SubsonicResponse {
        let bytes = try await data(endpoint, connection: connection, parameters: parameters, maximumBytes: maximumBytes)
        guard let envelope = try? JSONDecoder().decode(SubsonicEnvelope.self, from: bytes) else { throw ExternalServerError.invalidResponse }
        let result = envelope.response
        guard result.status == "ok" else {
            switch result.error?.code {
            case 40, 44: throw ExternalServerError.authentication
            case 41, 42, 43: throw ExternalServerError.authenticationUnsupported
            case 10, 20, 30: throw ExternalServerError.unsupported
            case 50, 60: throw ExternalServerError.permissionDenied
            case 70: throw ExternalServerError.notFound
            default: throw ExternalServerError.serverFailure
            }
        }
        await MainActor.run { ServerConnectionDetails.record(connection.server.id, response: result) }
        return result
    }
    func ping(_ connection: ServerConnection) async throws { _ = try await response("ping", connection: connection) }
    /// AVAudioFile requires a real local file. Fetch authenticated audio to disk,
    /// with a hard byte limit even when a server ignores the transcode request.
    /// The caller owns removal after analysis; this is not an offline download.
    func analysisAudioFile(connection: ServerConnection, songID: String, maximumBytes: Int = 67_108_864) async throws -> URL {
        guard await accessAllowed() else { throw ExternalServerError.internetDisabled }
        let url = try connection.url("stream", parameters: [.init(name: "id", value: songID),
            .init(name: "format", value: "mp3"), .init(name: "maxBitRate", value: "128")])
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw ExternalServerError.invalidResponse }
        guard http.statusCode == 200 else {
            throw [401, 403].contains(http.statusCode) ? ExternalServerError.authentication : ExternalServerError.http(http.statusCode)
        }
        let mime = (response.mimeType ?? "").lowercased()
        guard !["json", "xml", "html"].contains(where: mime.contains) else { throw ExternalServerError.audioUnavailable }
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw ExternalServerError.analysisTooLarge }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("medio-analysis-" + UUID().uuidString + ".audio")
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw ExternalServerError.invalidResponse }
        do {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var chunk = Data(), count = 0
            chunk.reserveCapacity(65_536)
            for try await byte in bytes {
                if chunk.isEmpty { try Task.checkCancellation() }
                guard count < maximumBytes else { throw ExternalServerError.analysisTooLarge }
                chunk.append(byte); count += 1
                if chunk.count == 65_536 { try output.write(contentsOf: chunk); chunk.removeAll(keepingCapacity: true) }
            }
            try output.write(contentsOf: chunk)
            try Task.checkCancellation()
            guard count > 0 else { throw ExternalServerError.audioUnavailable }
            guard await accessAllowed() else { throw ExternalServerError.internetDisabled }
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
    /// Enrich one visible/playing song using the server's scanned tags. This
    /// never downloads the audio file or starts local signal analysis.
    func song(connection: ServerConnection, id: String) async throws -> RemoteCatalogItem {
        let result = try await response("getSong", connection: connection, parameters: [.init(name: "id", value: id)])
        guard let song = result.song, song.id == id else { throw ExternalServerError.invalidResponse }
        let metadata = song.catalogItem
        let identity = metadata.mediaItem(serverID: connection.server.id).id
        if RemoteDownloads.localURL(identity) != nil {
            Task { try? await RemoteDownloads.shared.refreshSavedMetadata(metadata, connection: connection) }
        }
        return metadata
    }

    func lyrics(connection: ServerConnection, songID: String, title: String? = nil, artist: String? = nil) async throws -> String? {
        do {
            let result = try await response("getLyricsBySongId", connection: connection,
                parameters: [.init(name: "id", value: songID)], maximumBytes: 1_048_576)
            let versions = result.lyricsList?.structuredLyrics ?? []
            if let timed = versions.first(where: { $0.synced == true && $0.text != nil })?.text { return timed }
            if let plain = versions.compactMap(\.text).first { return plain }
        } catch { guard Self.isCompatibilityFailure(error) else { throw error } }
        try Task.checkCancellation()
        var title = title, artist = artist
        if title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            do {
                let metadata = try await song(connection: connection, id: songID)
                title = metadata.title; artist = metadata.artist ?? artist
            } catch { guard Self.isCompatibilityFailure(error) else { throw error } }
        }
        guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var parameters = [URLQueryItem(name: "title", value: title)]
        if let artist, !artist.isEmpty { parameters.append(.init(name: "artist", value: artist)) }
        do {
            let result = try await response("getLyrics", connection: connection, parameters: parameters, maximumBytes: 1_048_576)
            let value = result.lyrics?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        } catch { if Self.isCompatibilityFailure(error) { return nil }; throw error }
    }

    /// The protocol has no exact artist-song paging endpoint. Album song counts
    /// skip unrelated documents; only albums intersecting this song page load.
    func artistSongs(connection: ServerConnection, artistID: String, query: String = "", page: Int = 0) async throws -> RemoteCatalogPage {
        let page = min(max(0, page), RemoteCatalogPage.maximumPage)
        let artist = try await response("getArtist", connection: connection, parameters: [.init(name: "id", value: artistID)])
        guard let albums = artist.artist?.album else { throw ExternalServerError.invalidResponse }
        var skip = RemoteCatalogPage.offset(for: page)
        var selected: [RemoteCatalogItem] = [], seen = Set<String>(), requests = 0
        for album in albums where !album.id.isEmpty {
            try Task.checkCancellation()
            if query.isEmpty, let count = album.songCount, count >= 0, skip >= count { skip -= count; continue }
            // Missing counts or filtered searches can require older album docs.
            // Refuse pathological discographies rather than fetching indefinitely.
            guard requests < 128 else { throw ExternalServerError.responseTooLarge }
            requests += 1
            let result = try await response("getAlbum", connection: connection, parameters: [.init(name: "id", value: album.id)])
            guard let tracks = result.album?.song else { throw ExternalServerError.invalidResponse }
            let matching = tracks.filter {
                !$0.id.isEmpty && (query.isEmpty || ($0.title ?? $0.name ?? "").localizedStandardContains(query) || ($0.album ?? "").localizedStandardContains(query))
            }
            if skip >= matching.count { skip -= matching.count; continue }
            for record in matching.dropFirst(skip) where seen.insert(record.id).inserted {
                selected.append(record.catalogItem)
                if selected.count > RemoteCatalogPage.size {
                    return RemoteCatalogPage(items: Array(selected.prefix(RemoteCatalogPage.size)), hasNext: true, page: page)
                }
            }
            skip = 0
        }
        return RemoteCatalogPage(items: selected, hasNext: false, page: page)
    }
    /// Prefer original file paths: some servers simulate an Artist/Album tree even
    /// for their filesystem endpoints. A sole configured music root opens in place.
    func directory(connection: ServerConnection, location: RemoteDirectoryLocation = .root,
                   query: String = "", page: Int = 0) async throws -> RemoteDirectoryPage {
        let page = min(max(0, page), RemoteCatalogPage.maximumPage)
        let items: [RemoteDirectoryItem]
        do {
            switch location {
            case .root:
                let result = try await response("getMusicFolders", connection: connection)
                guard let folders = result.musicFolders?.musicFolder else { throw ExternalServerError.invalidResponse }
                if folders.count == 1, let only = folders.first {
                    items = try await indexedDirectory(connection: connection, folderID: only.id)
                } else if folders.isEmpty {
                    items = try await indexedDirectory(connection: connection, folderID: nil)
                } else {
                    items = folders.map { folder in
                        RemoteDirectoryItem(id: "folder/" + folder.id, title: folder.name, location: .musicFolder(folder.id))
                    }
                }
            case .musicFolder(let id):
                items = try await indexedDirectory(connection: connection, folderID: id)
            case .directory(let id):
                let result = try await response("getMusicDirectory", connection: connection, parameters: [.init(name: "id", value: id)])
                guard let directory = result.directory else { throw ExternalServerError.invalidResponse }
                items = directoryItems(directory.child ?? [])
            case .album(let id):
                let result = try await self.page(connection: connection, kind: .songs, query: query, page: page, albumID: id)
                return RemoteDirectoryPage(items: result.items.map { RemoteDirectoryItem(id: "song/" + $0.id, title: $0.title, song: $0) }, hasNext: result.hasNext, page: page)
            case .path(let folderID, let path):
                guard let index = try await pathDirectory(connection: connection, folderID: folderID) else { throw ExternalServerError.notFound }
                return directoryDisplayPage(index.children[path] ?? [], query: query, page: page)
            }
        } catch {
            guard Self.isCompatibilityFailure(error) else { throw error }
            switch location {
            case .root, .musicFolder:
                if case .root = location {
                    do {
                        let indexed = try await indexedDirectory(connection: connection, folderID: nil)
                        if !indexed.isEmpty { return directoryDisplayPage(indexed, query: query, page: page) }
                    } catch { guard Self.isCompatibilityFailure(error) else { throw error } }
                }
                if let index = try await pathDirectory(connection: connection, folderID: nil) {
                    return directoryDisplayPage(index.children[index.root] ?? [], query: query, page: page)
                }
                return try await flatSongDirectory(connection: connection, query: query, page: page)
            case .directory(let id):
                // Index entries can be ID3 artists on servers with a virtual tree.
                do {
                    let result = try await response("getArtist", connection: connection, parameters: [.init(name: "id", value: id)])
                    if let albums = result.artist?.album {
                        let folders = albums.filter { !$0.id.isEmpty }.map {
                            RemoteDirectoryItem(id: "album/" + $0.id, title: $0.name ?? $0.title ?? String(localized: "Unknown Album"), location: .album($0.id))
                        }
                        return directoryDisplayPage(folders, query: query, page: page)
                    }
                } catch { guard Self.isCompatibilityFailure(error) else { throw error } }
                let result = try await self.page(connection: connection, kind: .songs, query: query, page: page, albumID: id)
                return RemoteDirectoryPage(items: result.items.map { RemoteDirectoryItem(id: "song/" + $0.id, title: $0.title, song: $0) }, hasNext: result.hasNext, page: page)
            case .album, .path: throw error
            }
        }
        try Task.checkCancellation()
        // Some ID3-oriented servers return an empty filesystem index despite
        // having catalog music. Their album API remains bounded and browsable.
        if items.isEmpty {
            switch location {
            case .root, .musicFolder: return try await flatSongDirectory(connection: connection, query: query, page: page)
            default: break
            }
        }
        return directoryDisplayPage(items, query: query, page: page)
    }
    private func directoryDisplayPage(_ items: [RemoteDirectoryItem], query: String, page: Int) -> RemoteDirectoryPage {
        var seen = Set<String>()
        let filtered = items.filter {
            !$0.id.isEmpty && seen.insert($0.id).inserted &&
            (query.isEmpty || $0.title.localizedStandardContains(query) || ($0.song?.artist ?? "").localizedStandardContains(query))
        }
        let offset = RemoteCatalogPage.offset(for: page)
        return RemoteDirectoryPage(items: Array(filtered.dropFirst(offset).prefix(RemoteCatalogPage.size)),
                                   hasNext: filtered.count > offset + RemoteCatalogPage.size, page: page)
    }
    private func flatSongDirectory(connection: ServerConnection, query: String, page: Int) async throws -> RemoteDirectoryPage {
        let result = try await self.page(connection: connection, kind: .songs, query: query, page: page)
        return RemoteDirectoryPage(items: result.items.map { RemoteDirectoryItem(id: "song/" + $0.id, title: $0.title, song: $0) },
                                   hasNext: result.hasNext, page: page)
    }
    func invalidateDirectoryCache() async { await pathDirectories.invalidate() }

    private func pathDirectory(connection: ServerConnection, folderID: String?) async throws -> RemotePathDirectoryIndex? {
        guard await accessAllowed() else { throw ExternalServerError.internetDisabled }
        let fingerprint = [connection.server.id.uuidString, connection.server.address, connection.server.username,
                           String(describing: connection.server.authentication), connection.secret, folderID ?? ""].joined(separator: "\u{1f}")
        let key = SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", $0) }.joined()
        return try await pathDirectories.index(key: key) { [self] in
            var index = RemotePathDirectoryIndex(), seen = Set<String>(), offset = 0
            while true {
                try Task.checkCancellation()
                var parameters = [URLQueryItem(name: "query", value: ""), .init(name: "songCount", value: "500"),
                                  .init(name: "songOffset", value: String(offset)), .init(name: "artistCount", value: "0"), .init(name: "albumCount", value: "0")]
                if let folderID { parameters.append(.init(name: "musicFolderId", value: folderID)) }
                let response: SubsonicResponse
                do { response = try await self.response("search3", connection: connection, parameters: parameters) }
                catch { if Self.isCompatibilityFailure(error) { return nil }; throw error }
                guard let rows = response.searchResult3?.song else { return nil }
                if response.type?.lowercased() == "navidrome", !rows.isEmpty,
                   !rows.contains(where: { $0.path.map(RemotePathDirectoryIndex.isAbsolute) == true }) {
                    throw ExternalServerError.realPathsUnavailable
                }
                // Without actual paths the catalog cannot reconstruct a physical tree.
                if offset == 0, !rows.contains(where: { $0.path?.isEmpty == false }) { return nil }
                var added = 0
                for row in rows where !row.id.isEmpty {
                    guard seen.insert(row.id).inserted else { continue }
                    added += 1; index.add(row, folderID: folderID)
                }
                // Servers can cap songCount below 500. Only an empty/repeated page
                // ends the scan; using a short page would silently lose later folders.
                if rows.isEmpty || added == 0 { break }
                offset += rows.count
            }
            index.sort()
            return index
        }
    }
    private static func isCompatibilityFailure(_ error: Error) -> Bool {
        guard let error = error as? ExternalServerError else { return false }
        return switch error {
        case .unsupported, .notFound, .invalidResponse, .http(404), .http(405), .http(501): true
        default: false
        }
    }
    private func indexedDirectory(connection: ServerConnection, folderID: String?) async throws -> [RemoteDirectoryItem] {
        if let index = try await pathDirectory(connection: connection, folderID: folderID) { return index.children[index.root] ?? [] }
        let parameters = folderID.map { [URLQueryItem(name: "musicFolderId", value: $0)] } ?? []
        let result = try await response("getIndexes", connection: connection, parameters: parameters)
        guard let indexes = result.indexes else { throw ExternalServerError.invalidResponse }
        let folders = (indexes.shortcut ?? []) + (indexes.index ?? []).flatMap { $0.artist ?? [] }
        return folders.filter { !$0.id.isEmpty }.map {
            RemoteDirectoryItem(id: "directory/" + $0.id, title: $0.name ?? $0.title ?? String(localized: "Folder"), location: .directory($0.id))
        } + directoryItems(indexes.child ?? [])
    }
    private func directoryItems(_ records: [SubsonicRecord]) -> [RemoteDirectoryItem] {
        records.compactMap { record in
            guard !record.id.isEmpty else { return nil }
            if record.isDir == true {
                return RemoteDirectoryItem(id: "directory/" + record.id,
                    title: record.title ?? record.name ?? String(localized: "Folder"), location: .directory(record.id))
            }
            let song = record.catalogItem
            return RemoteDirectoryItem(id: "song/" + record.id, title: song.title, song: song)
        }
    }
    func page(connection: ServerConnection, kind: RemoteCatalogKind, query: String, page: Int, albumID: String? = nil, artistID: String? = nil) async throws -> RemoteCatalogPage {
        let page = min(max(0, page), RemoteCatalogPage.maximumPage)
        let offset = RemoteCatalogPage.offset(for: page)
        var records: [SubsonicRecord]
        if let artistID {
            let response = try await response("getArtist", connection: connection, parameters: [.init(name: "id", value: artistID)])
            let albums = (response.artist?.album ?? []).filter { query.isEmpty || ($0.name ?? $0.title ?? "").localizedStandardContains(query) }
            records = Array(albums.dropFirst(offset).prefix(RemoteCatalogPage.size + 1))
        } else if let albumID {
            let response = try await response("getAlbum", connection: connection, parameters: [.init(name: "id", value: albumID)])
            let songs = (response.album?.song ?? []).filter {
                query.isEmpty || ($0.title ?? $0.name ?? "").localizedStandardContains(query) || ($0.artist ?? "").localizedStandardContains(query)
            }
            records = Array(songs.dropFirst(offset).prefix(RemoteCatalogPage.size + 1))
        } else if kind == .albums && query.isEmpty {
            let response = try await response("getAlbumList2", connection: connection, parameters: [.init(name: "type", value: "alphabeticalByName"), .init(name: "offset", value: String(offset)), .init(name: "size", value: String(RemoteCatalogPage.size + 1))])
            records = response.albumList2?.album ?? []
        } else {
            var parameters = [URLQueryItem(name: "query", value: query)]
            for (key, selected) in [("artist", kind == .artists), ("album", kind == .albums), ("song", kind == .songs)] {
                parameters.append(.init(name: key + "Count", value: selected ? String(RemoteCatalogPage.size + 1) : "0"))
                parameters.append(.init(name: key + "Offset", value: String(offset)))
            }
            let response = try await response("search3", connection: connection, parameters: parameters)
            switch kind {
            case .albums: records = response.searchResult3?.album ?? []
            case .artists: records = response.searchResult3?.artist ?? []
            case .songs: records = response.searchResult3?.song ?? []
            }
        }
        // Ignore malformed or duplicate IDs without ever forwarding them as row identities.
        var seen = Set<String>()
        let items = records.prefix(RemoteCatalogPage.size).compactMap { record -> RemoteCatalogItem? in
            guard !record.id.isEmpty, seen.insert(record.id).inserted else { return nil }
            return record.catalogItem
        }
        return RemoteCatalogPage(items: items, hasNext: records.count > RemoteCatalogPage.size, page: page)
    }
}

struct SubsonicEnvelope: Decodable { var response: SubsonicResponse; enum CodingKeys: String, CodingKey { case response = "subsonic-response" } }
struct SubsonicResponse: Decodable, Sendable {
    var type: String?
    var version: String?
    var serverVersion: String?
    var openSubsonic: Bool?
    var status: String
    var error: ServerFailure?
    var albumList2: RecordList?
    var searchResult3: RecordList?
    var album: AlbumTracks?
    var artist: ArtistAlbums?
    var musicFolders: MusicFolders?
    var indexes: DirectoryIndexes?
    var directory: MusicDirectory?
    var song: SubsonicRecord?
    var lyricsList: LyricsList?
    var lyrics: LegacyLyrics?
    var similarSongs2: AlbumTracks?
    var randomSongs: AlbumTracks?
    struct ServerFailure: Decodable, Sendable { var code: Int }
    struct RecordList: Decodable, Sendable { var album: [SubsonicRecord]?; var artist: [SubsonicRecord]?; var song: [SubsonicRecord]? }
    struct AlbumTracks: Decodable, Sendable { var song: [SubsonicRecord]? }
    struct ArtistAlbums: Decodable, Sendable { var album: [SubsonicRecord]? }
    struct MusicFolders: Decodable, Sendable { var musicFolder: [MusicFolder]? }
    struct MusicFolder: Decodable, Sendable {
        var id: String
        var name: String
        enum CodingKeys: String, CodingKey { case id, name }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // The protocol defines folder IDs as integers; some servers send strings.
            if let string = try? values.decode(String.self, forKey: .id) { id = string }
            else { id = String(try values.decode(Int.self, forKey: .id)) }
            name = try values.decode(String.self, forKey: .name)
        }
    }
    struct DirectoryIndexes: Decodable, Sendable {
        var shortcut: [SubsonicRecord]?
        var index: [DirectoryIndex]?
        var child: [SubsonicRecord]?
    }
    struct DirectoryIndex: Decodable, Sendable { var artist: [SubsonicRecord]? }
    struct MusicDirectory: Decodable, Sendable { var child: [SubsonicRecord]? }
    struct LyricsList: Decodable, Sendable { var structuredLyrics: [StructuredLyrics]? }
    struct LegacyLyrics: Decodable, Sendable { var value: String? }
    struct StructuredLyrics: Decodable, Sendable {
        var synced: Bool?
        var offset: Double?
        var line: [LyricLine]?
        struct LyricLine: Decodable, Sendable { var start: Double?; var value: String }
        var text: String? {
            guard let line, !line.isEmpty else { return nil }
            let timed = synced == true && line.contains { $0.start != nil }
            let shift = offset.flatMap { $0.isFinite && abs($0) <= 86_400_000 ? $0 : nil } ?? 0
            let lines = line.map { row -> String in
                guard timed, let start = row.start, start.isFinite, (0...86_400_000).contains(start) else { return row.value }
                // OpenSubsonic positive offsets make lyrics appear sooner.
                let ms = max(0, Int((start - shift).rounded()))
                return String(format: "[%02d:%02d.%03d]", ms / 60_000, ms / 1_000 % 60, ms % 1_000) + row.value
            }
            let result = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return result.isEmpty ? nil : result
        }
    }
}
struct SubsonicRecord: Decodable, Sendable {
    var id: String
    var title: String?
    var name: String?
    var artist: String?
    var artistId: String?
    var album: String?
    var coverArt: String?
    var duration: Int?
    var genre: String?
    var year: Int?
    var isVideo: Bool?
    var isDir: Bool?
    var track: Int?
    var discNumber: Int?
    var songCount: Int?
    var bpm: Double?
    var isrc: ServerStrings?
    var moods: [String]?
    var genres: [NamedGenre]?
    var path: String?
    var suffix: String?
    var medioPlaybackTracks: [RemotePlaybackTrack]?
    var size: Int?
    var created: String?
    var modified: String?
    var contentType: String?
    var isStemCandidate: Bool {
        [path, name, title, suffix].compactMap { $0?.lowercased() }.contains {
            $0.hasSuffix(".stem.mp4") || $0.hasSuffix(".stem.m4a") || $0 == "stem.mp4" || $0 == "stem.m4a"
        }
    }
    struct ServerStrings: Decodable, Sendable {
        var values: [String]
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let values = try? value.decode([String].self) { self.values = values }
            else { values = [try value.decode(String.self)] }
        }
    }
    struct NamedGenre: Decodable, Sendable { var name: String }
    var catalogItem: RemoteCatalogItem {
        var details: [String: String] = [:]
        let tags = (genres?.map(\.name) ?? []) + (genre.map { [$0] } ?? [])
        let uniqueTags = Array(Set(tags.filter { !$0.isEmpty })).sorted()
        if !uniqueTags.isEmpty { details["genre"] = uniqueTags.joined(separator: ", ") }
        if let bpm, bpm.isFinite, (20...300).contains(bpm) { details["bpm"] = String(format: "%.1f", bpm) }
        if let isrc, !isrc.values.isEmpty { details["isrc"] = isrc.values.joined(separator: ", ") }
        if let moods, !moods.isEmpty { details["mood"] = moods.joined(separator: ", ") }
        return RemoteCatalogItem(id: id, title: title ?? name ?? album ?? String(localized: "Unknown Title"),
            artist: artist, album: album, coverID: coverArt, duration: duration, genre: uniqueTags.isEmpty ? genre : uniqueTags.joined(separator: ", "),
            year: year, trackNumber: track, discNumber: discNumber, musicDetails: details.isEmpty ? nil : details, isStems: isStemCandidate ? true : nil,
            fileSizeBytes: size.flatMap { $0 >= 0 ? $0 : nil }, fileModificationDate: Self.serverDate(modified), catalogCreationDate: Self.serverDate(created),
            fileExtension: suffix, contentType: contentType, songCount: songCount, artistID: artistId, serverPath: path, isVideo: !isStemCandidate && (isVideo == true || RemoteMediaFormat.isVideo(extension: suffix, mime: contentType, path: path)), playbackTracks: medioPlaybackTracks)
    }
    private static func serverDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}

#if targetEnvironment(simulator)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Explicit UI-test transport only. Production never adds a server or redirects a request here.
final class ExternalCatalogUITestProtocol: URLProtocol, @unchecked Sendable {
    private let stateLock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "medio-test.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private static let analysisWave: Data = {
        let count = 32_000
        var data = Data()
        func number(_ value: Int, _ bytes: Int) {
            for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) }
        }
        data.append(Data("RIFF".utf8)); number(36 + count * 2, 4)
        data.append(Data("WAVEfmt ".utf8)); number(16, 4); number(1, 2); number(1, 2)
        number(8000, 4); number(16000, 4); number(2, 2); number(16, 2)
        data.append(Data("data".utf8)); number(count * 2, 4)
        for index in 0..<count { number(Int(sin(Double(index) * .pi / 20) * 8000), 2) }
        return data
    }()
    override func startLoading() {
        if ProcessInfo.processInfo.arguments.contains("-medioUITestRemoteOffline") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        if url.path.contains("download") {
            let data = Self.analysisWave
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "audio/wav", "Content-Length": String(data.count)])!, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global(qos: .utility).async {
                for start in stride(from: 0, to: data.count, by: 4096) {
                    self.stateLock.lock(); let stopped = self.stopped; self.stateLock.unlock()
                    if stopped { return }
                    self.client?.urlProtocol(self, didLoad: data.subdata(in: start..<min(data.count, start + 4096)))
                    Thread.sleep(forTimeInterval: 0.65)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        if url.path.contains("stream") {
            deliver(Self.analysisWave, url: url, contentType: "audio/wav")
            return
        }
        if url.path.contains("getCoverArt") {
            let number = Int((query["id"] ?? "0").split(separator: "-").last ?? "0") ?? 0
            deliver(ExternalCatalogUITestArtwork.covers[abs(number % 8)], url: url, contentType: "image/png")
            return
        }
        if ProcessInfo.processInfo.arguments.contains("-medioUITestRemoteSlow"),
           !url.path.contains("ping") { Thread.sleep(forTimeInterval: 2) }
        var result: [String: Any] = ["status": "ok"]
        if query["query"] == "denied" { result = ["status": "failed", "error": ["code": 40]] }
        else if ProcessInfo.processInfo.arguments.contains("-medioUITestRemoteLegacy"),
                ["getMusicFolders", "getIndexes", "getMusicDirectory"].contains(where: url.path.contains) {
            result = ["status": "failed", "error": ["code": 20]]
        } else if url.path.contains("getSong") {
            let id = query["id"] ?? "song-0"
            let number = Int(id.split(separator: "-").last ?? "0") ?? 0
            result["song"] = song(number, albumTrack: id.hasPrefix("track-"))
        } else if url.path.contains("getSong.view") {
            let number = Int((query["id"] ?? "song-0").split(separator: "-").last ?? "0") ?? 0
            result["song"] = song(number)
        } else if url.path.contains("getSimilarSongs2") {
            result["similarSongs2"] = ["song": (1..<12).map { song($0) }]
        } else if url.path.contains("getRandomSongs") {
            result["randomSongs"] = ["song": (12..<112).map { song($0) }]
        } else if url.path.contains("getLyricsBySongId") {
            if ProcessInfo.processInfo.arguments.contains("-medioUITestRemoteLyrics") {
                result["lyricsList"] = ["structuredLyrics": [["synced": true, "line": [["start": 0, "value": "Lyrics from the server fixture"]]]]]
            } else { result["lyricsList"] = ["structuredLyrics": []] }
        } else if url.path.contains("getLyrics") {
            result["lyrics"] = ["value": ""]
        } else if url.path.contains("getMusicFolders") {
            result["musicFolders"] = ["musicFolder": [["id": 1, "name": "Music"]]]
        } else if url.path.contains("getIndexes") {
            result["indexes"] = ["index": [["name": "Music", "artist": (0..<250).map { index in
                ["id": "directory-\(index)", "name": Self.albums[index % Self.albums.count] + (index >= Self.albums.count ? " · \(index / Self.albums.count + 1)" : "")]
            }]]]
        } else if url.path.contains("getMusicDirectory") {
            let number = Int((query["id"] ?? "directory-0").split(separator: "-").last ?? "0") ?? 0
            result["directory"] = ["child": (0..<12).map { song(number * 12 + $0, album: number) }]
        } else if url.path.contains("getAlbumList2") {
            let offset = Int(query["offset"] ?? "0") ?? 0
            let count = min(101, Int(query["size"] ?? "0") ?? 0)
            result["albumList2"] = ["album": offset >= 200_000 ? [] : (offset..<min(200_000, offset + count)).map { album($0) }]
        } else if url.path.contains("search3") {
            let empty = query["query"] == "no-matches" || (query["query"] ?? "").localizedCaseInsensitiveContains("Example")
            let songOffset = Int(query["songOffset"] ?? "0") ?? 0
            let songCount = min(101, Int(query["songCount"] ?? "0") ?? 0)
            let albumOffset = Int(query["albumOffset"] ?? "0") ?? 0
            let albumCount = min(101, Int(query["albumCount"] ?? "0") ?? 0)
            let artistOffset = Int(query["artistOffset"] ?? "0") ?? 0
            let artistCount = min(101, Int(query["artistCount"] ?? "0") ?? 0)
            let smallPaginationFixture = ProcessInfo.processInfo.arguments.contains("-medioUITestRemotePaginatedSongs")
            let firstPageSize = RemoteCatalogPage.size
            let songLimit = smallPaginationFixture ? firstPageSize + 3 : (ProcessInfo.processInfo.arguments.contains("-medioUITestRemotePaths") ? 253 : 2_000_000)
            let songs = empty || songOffset >= songLimit ? [] : (songOffset..<min(songLimit, songOffset + songCount)).map { index in
                guard smallPaginationFixture else { return song(index) }
                // Duplicate IDs keep the first response full while the visible list stays small.
                let row = index < firstPageSize ? index % 16 : index
                var record = song(row)
                record["title"] = String(format: "Paged Song %03d", row)
                if index >= firstPageSize { record["id"] = "paging-next-\(index - firstPageSize)" }
                return record
            }
            result["searchResult3"] = [
                "song": songs,
                "album": empty || albumOffset >= 200_000 ? [] : (albumOffset..<min(200_000, albumOffset + albumCount)).map { album($0) },
                "artist": empty || artistOffset >= 20_000 ? [] : (artistOffset..<min(20_000, artistOffset + artistCount)).map { artist($0) },
            ]
        } else if url.path.contains("getAlbum") {
            let number = Int((query["id"] ?? "album-0").split(separator: "-").last ?? "0") ?? 0
            result["album"] = ["song": (0..<12).map { song($0, album: number, albumTrack: true) }]
        } else if url.path.contains("getArtist") {
            let number = Int((query["id"] ?? "artist-0").split(separator: "-").last ?? "0") ?? 0
            result["artist"] = ["album": (0..<4).map { album(number * 4 + $0, artist: number) }]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["subsonic-response": result]) else { return }
        deliver(data, url: url, contentType: "application/json")
    }
    private func deliver(_ data: Data, url: URL, contentType: String) {
        stateLock.lock(); let cancelled = stopped; stateLock.unlock()
        guard !cancelled else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": contentType, "Content-Length": String(data.count)])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private static let albums = ["Midnight Drive", "Soft Focus", "After Hours", "Open Water", "Golden Days", "In Bloom", "Night Swimming", "Quiet Corners", "Paper Moon", "Slow Motion", "Lighthouse", "Blue Sunday", "Wildflower", "Daylight", "Lost & Found", "Echo Park"]
    private static let artists = ["Mara Ellis", "Northbound", "Juniper Club", "The Weather", "Lena Sol", "Nightbird", "Paloma", "Harbor Lights", "Amara", "The Sundays", "Noah Gray", "Glass House", "June & July", "Atlas", "Sofia Vale", "Low Season"]
    private static let tracks = ["Blue Hour", "Stay a Little Longer", "Coastline", "Halfway Home", "Afterglow", "Somewhere New", "Signals", "Close to You", "Night Air", "Golden", "The Long Way", "Until Morning"]
    private func album(_ index: Int, artist: Int? = nil) -> [String: Any] {
        ["id": "album-\(index)", "name": Self.albums[index % Self.albums.count] + (index >= Self.albums.count ? " · \(index / Self.albums.count + 1)" : ""),
         "artist": Self.artists[(artist ?? index) % Self.artists.count], "coverArt": "cover-\(index % 8)", "year": 2025 - index % 5]
    }
    private func artist(_ index: Int) -> [String: Any] {
        ["id": "artist-\(index)", "name": Self.artists[index % Self.artists.count] + (index >= Self.artists.count ? " \(index / Self.artists.count + 1)" : ""), "coverArt": "artist-cover-\(index % 8)"]
    }
    private func song(_ index: Int, album: Int? = nil, albumTrack: Bool = false) -> [String: Any] {
        let albumIndex = album ?? index % Self.albums.count
        var result: [String: Any] = ["id": "\(albumTrack ? "track" : "song")-\(index)", "title": Self.tracks[index % Self.tracks.count], "artist": Self.artists[albumIndex % Self.artists.count],
                "album": Self.albums[albumIndex % Self.albums.count], "coverArt": "cover-\(albumIndex % 8)", "duration": 166 + index % 8 * 19, "year": 2025 - albumIndex % 5, "genre": "Alternative"]
        if ProcessInfo.processInfo.arguments.contains("-medioUITestRemotePaths") {
            result["path"] = (index < 125 ? "Music/" : "Spotdl/Disc A/") + "\(index).mp3"
        }
        return result
    }
    override func stopLoading() { stateLock.lock(); stopped = true; stateLock.unlock() }
}

private enum ExternalCatalogUITestArtwork {
    /// Original geometric covers keep screenshot tests independent of external image services.
    static let covers: [Data] = (0..<8).map { index in
        let palettes: [[CGFloat]] = [
            [0.06, 0.13, 0.24, 0.21, 0.62, 0.69], [0.85, 0.35, 0.28, 0.98, 0.74, 0.49],
            [0.26, 0.12, 0.48, 0.84, 0.48, 0.66], [0.04, 0.27, 0.30, 0.31, 0.66, 0.57],
            [0.84, 0.58, 0.20, 0.98, 0.83, 0.44], [0.12, 0.13, 0.29, 0.68, 0.28, 0.42],
            [0.28, 0.45, 0.40, 0.73, 0.83, 0.66], [0.62, 0.25, 0.37, 0.93, 0.67, 0.69],
        ]
        let p = palettes[index]
        let colors = [CGColor(red: p[0], green: p[1], blue: p[2], alpha: 1), CGColor(red: p[3], green: p[4], blue: p[5], alpha: 1)]
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 1_280, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1]) else { return Data() }
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 320), end: CGPoint(x: 320, y: 0), options: [])
        context.setFillColor(CGColor(red: 1, green: 0.93, blue: 0.80, alpha: 0.82))
        let origin = CGFloat(25 + index % 3 * 28)
        context.fillEllipse(in: CGRect(x: origin, y: CGFloat(100 + index % 2 * 45), width: 170, height: 170))
        context.setFillColor(CGColor(red: p[0] * 0.6, green: p[1] * 0.6, blue: p[2] * 0.6, alpha: 0.82))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: CGFloat(80 + index * 7)))
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.45))
        context.setLineWidth(1.5)
        for line in 0..<7 {
            context.strokeEllipse(in: CGRect(x: CGFloat(105 + line * 11), y: CGFloat(22 + line * 11), width: 150, height: 150))
        }
        guard let image = context.makeImage() else { return Data() }
        guard let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : Data()
    }
}
#endif

/// Saved remote routes retain the actual directory location, not an album alias.
struct RemoteFolderReference: Codable {
    var serverID: UUID
    var title: String
    var location: RemoteDirectoryLocation
    var path: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return "medio://remote-folder/" + (try! encoder.encode(self)).base64EncodedString()
    }
    init(serverID: UUID, title: String, location: RemoteDirectoryLocation) {
        self.serverID = serverID; self.title = title; self.location = location
    }
    init?(_ path: String) {
        guard path.hasPrefix("medio://remote-folder/"), let data = Data(base64Encoded: String(path.dropFirst(22))),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = value
    }
}

/// Observed reachability comes from real requests; browsing never polls each row.
@MainActor
final class RemoteServerAvailability: ObservableObject {
    static let shared = RemoteServerAvailability()
    @Published private(set) var disconnected = Set<UUID>()
    func record(_ id: UUID, online: Bool) {
        if online { if disconnected.contains(id) { disconnected.remove(id) } }
        else if !disconnected.contains(id) { disconnected.insert(id) }
    }
}

struct SavedRemoteMedia: Codable, Sendable {
    var serverID: UUID
    var song: RemoteCatalogItem
    var relativePath: String
}

/// Indexed once per launch, rather than reading the entire manifest for every visible row.
final class RemoteDownloadMetadata: @unchecked Sendable {
    static let shared = RemoteDownloadMetadata()
    private let lock = NSLock()
    private var entries: [String: SavedRemoteMedia]
    private var localKeys: [String: String] = [:]
    private var folders: [String: Set<String>]
    private static var file: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("server-download-metadata.json") }
    private static var folderFile: URL { file.deletingLastPathComponent().appendingPathComponent("server-downloaded-folders.json") }
    static var root: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Server Downloads") }
    init() {
        entries = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode([String: SavedRemoteMedia].self, from: $0) } ?? [:]
        folders = (try? Data(contentsOf: Self.folderFile)).flatMap { try? JSONDecoder().decode([String: Set<String>].self, from: $0) } ?? [:]
        for (key, record) in entries { localKeys[Self.root.appendingPathComponent(record.relativePath).path] = key }
    }
    func record(_ path: String) -> SavedRemoteMedia? {
        lock.lock(); defer { lock.unlock() }
        return entries[RemoteMediaIdentity(path)?.lyricsIdentity ?? localKeys[path] ?? path]
    }
    func save(_ value: SavedRemoteMedia?, identity: String) throws {
        lock.lock(); defer { lock.unlock() }
        if let old = entries[identity] {
            let path = Self.root.appendingPathComponent(old.relativePath).path
            if localKeys[path] == identity { localKeys[path] = nil }
        }
        entries[identity] = value
        if let value { localKeys[Self.root.appendingPathComponent(value.relativePath).path] = identity }
        try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: Self.file, options: .atomic)
    }
    func folderHasDownload(_ folder: RemoteFolderReference) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let identities = folders[Self.folderKey(folder.serverID, folder.location)], identities.contains(where: { key in
            guard let saved = entries[key] else { return false }
            return FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(saved.relativePath).path)
        }) { return true }
        let prefix: String
        switch folder.location {
        case .root, .musicFolder: prefix = ""
        case .path(_, let path): prefix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
        default: return false
        }
        return entries.values.contains { $0.serverID == folder.serverID && ($0.song.serverPath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasPrefix(prefix) && FileManager.default.fileExists(atPath: Self.root.appendingPathComponent($0.relativePath).path) }
    }
    private static func folderKey(_ serverID: UUID, _ location: RemoteDirectoryLocation) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return serverID.uuidString + "/" + ((try? encoder.encode(location).base64EncodedString()) ?? "")
    }
    func saveFolders(_ contents: [RemoteDirectoryLocation: Set<String>], serverID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        for (folder, identities) in contents { folders[Self.folderKey(serverID, folder)] = identities }
        try FileManager.default.createDirectory(at: Self.folderFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(folders).write(to: Self.folderFile, options: .atomic)
    }
    static func artworkURL(serverID: UUID, coverID: String) -> URL {
        let key = SHA256.hash(data: Data((serverID.uuidString + "/" + coverID).utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloaded Artwork").appendingPathComponent(key + ".image")
    }
    static func artworkData(_ path: String) -> Data? {
        if let remote = RemoteMediaIdentity(path), let cover = remote.coverID ?? shared.record(path)?.song.coverID {
            return try? Data(contentsOf: artworkURL(serverID: remote.serverID, coverID: cover))
        }
        guard let record = shared.record(path), let cover = record.song.coverID else { return nil }
        return try? Data(contentsOf: artworkURL(serverID: record.serverID, coverID: cover))
    }

}

struct RemoteDownloadProgress: Equatable, Sendable {
    var received: Int64
    var expected: Int64
    var bytesPerSecond: Double
    var fraction: Double? { expected > 0 ? min(1, Double(received) / Double(expected)) : nil }
}

@MainActor
final class RemoteDownloadState: ObservableObject {
    static let shared = RemoteDownloadState()
    @Published private(set) var transfers: [String: RemoteDownloadProgress] = [:]
    @Published private(set) var downloaded = Set<String>()
    static func key(_ identity: String) -> String { RemoteMediaIdentity(identity)?.lyricsIdentity ?? identity }
    init() { refresh() }
    func refresh() { downloaded = Set(RemoteDownloads.savedIdentities()) }
    func begin(_ identity: String, _ progress: RemoteDownloadProgress) { transfers[Self.key(identity)] = progress }
    func update(_ identity: String, _ progress: RemoteDownloadProgress) {
        let key = Self.key(identity)
        guard transfers[key] != nil else { return }
        transfers[key] = progress
    }
    func finish(_ identity: String, saved: Bool) {
        let key = Self.key(identity)
        transfers[key] = nil
        if saved { downloaded.insert(key) } else { downloaded.remove(key) }
    }
}

/// URLSession streams to disk. Delegate callbacks are serialized and UI updates
/// are limited to four per second, regardless of network packet size.
private final class RemoteDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let identity: String
    let expected: Int64
    private var lastTime = Date()
    private var lastBytes: Int64 = 0
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    func transfer(session: URLSession, url: URL, resumeData: Data? = nil) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url); self.task = task
                lock.unlock(); task.resume()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; let task = self.task; self.lock.unlock(); task?.cancel()
        }
    }
    private func complete(_ result: Result<(URL, URLResponse), Error>) {
        lock.lock(); let continuation = self.continuation; self.continuation = nil; task = nil; lock.unlock()
        continuation?.resume(with: result)
    }
    init(identity: String, expected: Int64) { self.identity = identity; self.expected = expected }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response else { complete(.failure(ExternalServerError.invalidResponse)); return }
        do {
            let saved = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: saved)
            complete(.success((saved, response)))
        } catch { complete(.failure(error)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { if let error { complete(.failure(error)) } }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = Date(), elapsed = now.timeIntervalSince(lastTime)
        guard elapsed >= 0.25 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        let value = RemoteDownloadProgress(received: totalBytesWritten, expected: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expected,
            bytesPerSecond: Double(totalBytesWritten - lastBytes) / max(0.001, elapsed))
        lastTime = now; lastBytes = totalBytesWritten
        Task { @MainActor in RemoteDownloadState.shared.update(identity, value) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = task.originalRequest?.url, let to = request.url,
              from.scheme == to.scheme, from.host?.lowercased() == to.host?.lowercased(), from.port == to.port else { completionHandler(nil); return }
        completionHandler(request)
    }
}

/// The manifest is small relative to a server catalogue, but decoding it per row
/// still causes quadratic work in a large offline library.
private final class RemoteDownloadManifest: @unchecked Sendable {
    static let shared = RemoteDownloadManifest()
    private let lock = NSLock()
    private var paths: [String: String]
    static var file: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("server-downloads.json") }
    init() { paths = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }
    func path(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return paths[key] }
    func snapshot() -> [String: String] { lock.lock(); defer { lock.unlock() }; return paths }
    func replace(_ values: [String: String]) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: Self.file, options: .atomic)
        paths = values
    }
}

actor RemoteDownloads {
    static let shared = RemoteDownloads()
    private static var manifest: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("server-downloads.json") }
    nonisolated static func localURL(_ identity: String) -> URL? {
        guard let path = RemoteDownloadManifest.shared.path(RemoteMediaIdentity(identity)?.lyricsIdentity ?? identity) else { return nil }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Server Downloads").appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Repair old manifests whose entries referenced the same disk path. A
        // physical file belongs to one server item, not every row in its folder.
        if let requested = RemoteMediaIdentity(identity), let owner = RemoteDownloadMetadata.shared.record(url.path),
           owner.serverID != requested.serverID || owner.song.id != requested.songID { return nil }
        return url
    }
    nonisolated static func savedIdentities() -> [String] {
        let paths = RemoteDownloadManifest.shared.snapshot()
        return paths.keys.filter { localURL($0) != nil }
    }
    private var active = Set<String>()
    func remove(_ identity: String) async throws {
        let key = RemoteMediaIdentity(identity)?.lyricsIdentity ?? identity
        guard !active.contains(key) else { return }
        if let url = Self.localURL(identity) { try FileManager.default.removeItem(at: url) }
        var paths = RemoteDownloadManifest.shared.snapshot()
        paths[key] = nil
        try FileManager.default.createDirectory(at: Self.manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try RemoteDownloadManifest.shared.replace(paths)
        try RemoteDownloadMetadata.shared.save(nil, identity: key)
        await RemoteDownloadState.shared.finish(identity, saved: false)
    }
    func download(_ song: RemoteCatalogItem, connection: ServerConnection) async throws {
        let identity = RemoteMediaIdentity(serverID: connection.server.id, songID: song.id).lyricsIdentity
        guard !active.contains(identity), Self.localURL(identity) == nil else { return }
        active.insert(identity)
        defer { active.remove(identity) }
        await RemoteDownloadState.shared.begin(identity, .init(received: 0, expected: Int64(song.fileSizeBytes ?? 0), bytesPerSecond: 0))
        do {
            try await performDownload(song, connection: connection)
            await RemoteDownloadState.shared.finish(identity, saved: true)
        } catch {
            await RemoteDownloadState.shared.finish(identity, saved: false)
            throw error
        }
    }
    private func performDownload(_ song: RemoteCatalogItem, connection: ServerConnection) async throws {
        let identity = RemoteMediaIdentity(serverID: connection.server.id, songID: song.id).lyricsIdentity
        let relative = song.serverPath ?? (song.id + "." + (song.fileExtension ?? "audio"))
        let components = relative.split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains(".."), !components.contains("."), !relative.contains("\\") else { throw ExternalServerError.invalidResponse }
        // Server paths are display metadata, not unique download identifiers. Some
        // servers return the same path (or a folder) for several distinct files.
        // An ID-specific directory prevents one download from aliasing a sibling.
        let token = SHA256.hash(data: Data(song.id.utf8)).map { String(format: "%02x", $0) }.joined()
        let filename = components.last ?? (token + "." + (song.fileExtension ?? "audio"))
        let route = connection.server.id.uuidString + "/Media/" + token + "/" + filename
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Server Downloads")
        let destination = root.appendingPathComponent(route)
        let url = try connection.url("download", parameters: [.init(name: "id", value: song.id)])
        let configuration = URLSessionConfiguration.ephemeral
        #if targetEnvironment(simulator)
        if AppRuntime.isUITesting, ProcessInfo.processInfo.arguments.contains("-medioUITestRemoteCatalog") { configuration.protocolClasses = [ExternalCatalogUITestProtocol.self] }
        #endif
        // Request timeout measures inactivity; resource timeout must allow multi-GB movies.
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.waitsForConnectivity = true
        let (temporary, response) = try await transfer(url: url, identity: identity, expected: Int64(song.fileSizeBytes ?? 0), configuration: configuration)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let response = response as? HTTPURLResponse, (response.statusCode == 200 || response.statusCode == 206),
              !(response.mimeType ?? "").contains("json"), !(response.mimeType ?? "").contains("xml"), !(response.mimeType ?? "").contains("html") else { throw ExternalServerError.invalidResponse }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) { _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary) }
        else { try FileManager.default.moveItem(at: temporary, to: destination) }
        var paths = RemoteDownloadManifest.shared.snapshot()
        paths[RemoteMediaIdentity(serverID: connection.server.id, songID: song.id).lyricsIdentity] = route
        try FileManager.default.createDirectory(at: Self.manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try RemoteDownloadManifest.shared.replace(paths)
        try RemoteDownloadMetadata.shared.save(SavedRemoteMedia(serverID: connection.server.id, song: song, relativePath: route), identity: identity)
        // Cover failures must never discard an otherwise complete media download.
        if let cover = song.coverID {
            let target = RemoteDownloadMetadata.artworkURL(serverID: connection.server.id, coverID: cover)
            if !FileManager.default.fileExists(atPath: target.path),
               let data = try? await OpenSubsonicClient.shared.data("getCoverArt", connection: connection,
                   parameters: [.init(name: "id", value: cover), .init(name: "size", value: "1024")], maximumBytes: 8_388_608), CGImageSourceCreateWithData(data as CFData, nil) != nil {
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: target, options: .atomic)
            }
        }
        await MainActor.run {
            ArtworkCache.shared.invalidate([identity, song.mediaItem(serverID: connection.server.id).id, destination.path])
            RemoteArtworkMemory.shared.clear()
        }
    }
    private func transfer(url: URL, identity: String, expected: Int64, configuration: URLSessionConfiguration) async throws -> (URL, URLResponse) {
        var resumeData: Data?
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let delegate = RemoteDownloadDelegate(identity: identity, expected: expected)
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            do {
                let result = try await delegate.transfer(session: session, url: url, resumeData: resumeData)
                session.finishTasksAndInvalidate()
                await RemoteServerAvailability.shared.record(RemoteMediaIdentity(identity)!.serverID, online: true)
                return result
            } catch {
                session.invalidateAndCancel()
                if Task.isCancelled { throw CancellationError() }
                let failure = error as NSError
                let transient = failure.domain == NSURLErrorDomain && [NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost].contains(failure.code)
                guard transient, attempt < 2 else {
                    if transient, let remote = RemoteMediaIdentity(identity) { await RemoteServerAvailability.shared.record(remote.serverID, online: false) }
                    throw error
                }
                resumeData = failure.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
            }
        }
        throw ExternalServerError.offline
    }
    nonisolated static func identity(forLocalPath path: String) -> String? {
        let root = RemoteDownloadMetadata.root.path + "/"
        guard path.hasPrefix(root) else { return nil }
        let relative = String(path.dropFirst(root.count))
        return RemoteDownloadManifest.shared.snapshot().first { $0.value == relative }?.key
    }
    /// Upgrades downloads made before metadata and external artwork were retained.
    func refreshSavedMetadata(_ song: RemoteCatalogItem, connection: ServerConnection) async throws {
        let identity = RemoteMediaIdentity(serverID: connection.server.id, songID: song.id).lyricsIdentity
        guard let route = RemoteDownloadManifest.shared.path(identity), let local = Self.localURL(identity) else { return }
        let saved = SavedRemoteMedia(serverID: connection.server.id, song: song, relativePath: route)
        if RemoteDownloadMetadata.shared.record(identity)?.song != song { try RemoteDownloadMetadata.shared.save(saved, identity: identity) }
        if let cover = song.coverID {
            let target = RemoteDownloadMetadata.artworkURL(serverID: connection.server.id, coverID: cover)
            guard !FileManager.default.fileExists(atPath: target.path) else { return }
            let data = try await OpenSubsonicClient.shared.data("getCoverArt", connection: connection,
                parameters: [.init(name: "id", value: cover), .init(name: "size", value: "1024")], maximumBytes: 8_388_608)
            guard CGImageSourceCreateWithData(data as CFData, nil) != nil, Self.localURL(identity) == local else { return }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            await MainActor.run {
                RemoteArtworkMemory.shared.clear()
                ArtworkCache.shared.invalidate([song.mediaItem(serverID: connection.server.id).id, identity, local.path])
            }
        }
    }
    func downloadDirectory(connection: ServerConnection, location: RemoteDirectoryLocation) async throws {
        var pending = [location], visited = Set<RemoteDirectoryLocation>()
        var directFiles: [RemoteDirectoryLocation: Set<String>] = [:]
        var children: [RemoteDirectoryLocation: Set<RemoteDirectoryLocation>] = [:]
        while let folder = pending.popLast() {
            guard visited.insert(folder).inserted else { continue }
            var page = 0
            while true {
                try Task.checkCancellation()
                let result = try await OpenSubsonicClient.shared.directory(connection: connection, location: folder, query: "", page: page)
                for entry in result.items {
                    if let song = entry.song {
                        try await download(song, connection: connection)
                        directFiles[folder, default: []].insert(RemoteMediaIdentity(serverID: connection.server.id, songID: song.id).lyricsIdentity)
                    } else if let child = entry.location {
                        pending.append(child); children[folder, default: []].insert(child)
                    }
                }
                if !result.hasNext { break }; page += 1
            }
        }
        var contents: [RemoteDirectoryLocation: Set<String>] = [:]
        for folder in visited {
            var descendants = [folder], seen = Set<RemoteDirectoryLocation>(), identities = Set<String>()
            while let descendant = descendants.popLast() {
                guard seen.insert(descendant).inserted else { continue }
                identities.formUnion(directFiles[descendant] ?? [])
                descendants.append(contentsOf: children[descendant] ?? [])
            }
            contents[folder] = identities
        }
        try RemoteDownloadMetadata.shared.saveFolders(contents, serverID: connection.server.id)
        await RemoteDownloadState.shared.refresh()
    }
}

/// Collection identity is independent of which source supplies its audio.
enum MusicIdentity {
    /// Playback availability is independent of which copy supplied the visible tags.
    /// Prefer a readable device recording before contacting a possibly offline server.
    static func preferredPlaybackItem(_ item: MediaItem, deviceSongs: [FileInfo],
                                      isAvailable: (String) -> Bool = { FileManager.default.isReadableFile(atPath: $0) }) -> MediaItem {
        guard RemoteMediaIdentity(item.id) != nil, !item.isVideo,
              let artist = item.artist, !normalized(artist).isEmpty else { return item }
        let match = deviceSongs.first { song in
            guard RemoteMediaIdentity(song.id) == nil, song.fileType == .music,
                  normalized(song.displayName) == normalized(item.title),
                  normalized(song.author ?? "") == normalized(artist), isAvailable(song.id) else { return false }
            let localAlbum = normalized(song.album ?? ""), remoteAlbum = normalized(item.album ?? "")
            if !localAlbum.isEmpty && !remoteAlbum.isEmpty && localAlbum != remoteAlbum { return false }
            if let a = song.durationMs, let b = item.durationMs, a > 0, b > 0 {
                return abs(a - b) <= 2_000
            }
            return !localAlbum.isEmpty && localAlbum == remoteAlbum
        }
        guard let match else { return item }
        return MediaItem(id: match.id, title: match.displayName, artist: match.author, album: match.album,
                         genre: match.genre ?? item.genre, year: match.year ?? item.year, isVideo: false,
                         durationMs: match.durationMs ?? item.durationMs)
    }
    static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    static func uniqueSongs(_ songs: [FileInfo]) -> [FileInfo] {
        var result: [FileInfo] = [], seen = Set<String>()
        var recordings: [String: [Int?]] = [:]
        for song in songs {
            guard seen.insert(song.id).inserted else { continue }
            if let artist = song.author, !artist.isEmpty, let album = song.album, !album.isEmpty {
                let key = [normalized(song.displayName), normalized(artist), normalized(album)].joined(separator: "\u{1f}")
                let duration = song.durationMs.flatMap { $0 > 0 ? $0 : nil }
                if recordings[key, default: []].contains(where: { previous in
                    guard let previous, let duration else { return true }
                    return abs(previous - duration) <= 2_000
                }) { continue }
                recordings[key, default: []].append(duration)
            }
            result.append(song)
        }
        return result
    }
}

@MainActor
enum UnifiedCollectionLoader {
    /// Searches are bounded and cancellable; no server-wide index is kept in memory.
    static func songs(artist: String?, album: String?, includingServerID: UUID? = nil) async throws -> [FileInfo] {
        var result: [FileInfo] = []
        for server in ExternalSourceStore.shared.activeServers where server.showInLibrary || server.id == includingServerID {
            try Task.checkCancellation()
            guard let connection = try? ExternalSourceStore.shared.connection(server.id) else { continue }
            do {
                for number in 0..<5 {
                    let page = try await OpenSubsonicClient.shared.page(connection: connection, kind: .songs,
                        query: artist ?? album ?? "", page: number)
                    try Task.checkCancellation()
                    result += page.items.filter { item in
                        guard item.isVideo != true else { return false }
                        let artistMatches = artist.map { expected in
                            BuildLibraryIndexUseCase.splitArtistNames(item.artist ?? "").contains { MusicIdentity.normalized($0) == MusicIdentity.normalized(expected) }
                                || MusicIdentity.normalized(item.artist ?? "") == MusicIdentity.normalized(expected)
                        } ?? true
                        return artistMatches && (album.map { MusicIdentity.normalized(item.album ?? "") == MusicIdentity.normalized($0) } ?? true)
                    }.map { $0.collectionFileInfo(serverID: server.id) }
                    if !page.hasNext { break }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { /* One unavailable source must not hide available device music. */ }
        }
        return result
    }
}

extension LibraryDisplayEntry {
    var collectionIdentity: String? {
        switch self {
        case .artist(let artist): return "artist/" + MusicIdentity.normalized(artist.name)
        case .album(let album):
            guard let artist = album.songs.first?.albumArtist ?? album.songs.first?.author, !artist.isEmpty else { return nil }
            return "album/" + MusicIdentity.normalized(album.name) + "/" + MusicIdentity.normalized(artist)
        case .remote(let entry) where entry.kind == .artists: return "artist/" + MusicIdentity.normalized(entry.item.title)
        case .remote(let entry) where entry.kind == .albums:
            guard let artist = entry.item.artist, !artist.isEmpty else { return nil }
            return "album/" + MusicIdentity.normalized(entry.item.title) + "/" + MusicIdentity.normalized(artist)
        default: return nil
        }
    }
    static func unified(_ entries: [Self]) -> [Self] {
        let songs = entries.compactMap { entry -> FileInfo? in
            switch entry {
            case .song(let song): return song
            case .remote(let remote) where remote.kind == .songs: return remote.item.collectionFileInfo(serverID: remote.serverID)
            default: return nil
            }
        }
        let local = songs.filter { RemoteMediaIdentity($0.id) == nil }
        let remote = songs.filter { RemoteMediaIdentity($0.id) != nil }
        let retainedSongs = Set(MusicIdentity.uniqueSongs(local + remote).map(\.id))
        var seen = Set<String>()
        return entries.filter { entry in
            if let media = entry.mediaItem { return retainedSongs.contains(media.id) && seen.insert(media.id).inserted }
            return entry.collectionIdentity.map { seen.insert($0).inserted } ?? true
        }
    }
}

extension OpenSubsonicClient {
    func radioCandidates(connection: ServerConnection, songID: String) async throws -> (songs: [RemoteCatalogItem], recommended: Set<String>) {
        let similar = try? await response("getSimilarSongs2", connection: connection, parameters: [.init(name: "id", value: songID), .init(name: "count", value: "100")])
        try Task.checkCancellation()
        let recommended = (similar?.similarSongs2?.song ?? []).filter { $0.isVideo != true || $0.isStemCandidate }.map(\.catalogItem)
        let random = try? await response("getRandomSongs", connection: connection, parameters: [.init(name: "size", value: "400")])
        try Task.checkCancellation()
        let pool = (random?.randomSongs?.song ?? []).filter { $0.isVideo != true || $0.isStemCandidate }.map(\.catalogItem)
        return (recommended + pool, Set(recommended.map(\.id)))
    }
}
