import Foundation

protocol LyricsRepository: Sendable {
    func loadLyrics(forMediaPath path: String) async throws -> String?
    func loadLyrics(for item: MediaItem) async throws -> String?
    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws
    func deleteLyrics(forMediaPath path: String) async throws
}

extension LyricsRepository {
    func loadLyrics(for item: MediaItem) async throws -> String? {
        try await loadLyrics(forMediaPath: item.id)
    }
}

extension RemoteMediaIdentity {
    /// Artwork may change while a server's song ID stays the same.
    var lyricsIdentity: String { RemoteMediaIdentity(serverID: serverID, songID: songID).value }
}

/// Optional batch capability used by library search. It intentionally avoids expensive
/// per-song metadata matching when thousands of songs are searched at once.
protocol LyricsSearchRepository: LyricsRepository {
    func loadLyricsForSearch(forMediaPaths paths: [String]) async throws -> [String: String]
    func loadLyricsForSearch(for songs: [FileInfo]) async throws -> [String: String]
}

extension LyricsSearchRepository {
    func loadLyricsForSearch(for songs: [FileInfo]) async throws -> [String: String] {
        try await loadLyricsForSearch(forMediaPaths: songs.map(\.id))
    }
}
