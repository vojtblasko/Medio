import Foundation
import CryptoKit

/// Stores managed lyrics files in the app's Documents folder (`Documents/Lyrics/`).
/// This folder is visible to the user if iTunes File Sharing is enabled.
final class FileLyricsRepository: LyricsSearchRepository, @unchecked Sendable {
    private let fileManager: FileManager
    private let associationRepository: LyricsFileAssociationRepository?
    private let internetAttachments: LRCLIBAttachmentStore
    private let serverAttachments: LRCLIBAttachmentStore
    private let migrationLock = NSLock()
    private var didCheckMigration = false

    init(fileManager: FileManager = .default, associationRepository: LyricsFileAssociationRepository? = nil, internetAttachments: LRCLIBAttachmentStore? = nil, serverAttachments: LRCLIBAttachmentStore? = nil) {
        self.fileManager = fileManager
        self.associationRepository = associationRepository
        self.internetAttachments = internetAttachments ?? LRCLIBAttachmentStore(fileManager: fileManager)
        self.serverAttachments = serverAttachments ?? LRCLIBAttachmentStore(fileManager: fileManager, subdirectory: "Servers")
    }

    func assignedLyricsFilePath(forMediaPath path: String) async throws -> String? {
        let loaded = try await loadLyrics(forMediaPath: path)
        if let associated = associationRepository?.getAssociatedLyricsFile(forMediaPath: path), !isDownloadedAttachment(associated) { return associated }
        if let managed = try lyricsFileURLCandidates(forMediaPath: path).first(where: { fileManager.fileExists(atPath: $0.path) }) { return managed.path }
        for ext in Self.supportedLyricsExtensions where RemoteMediaIdentity(path) == nil {
            let sidecar = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension(ext)
            if fileManager.fileExists(atPath: sidecar.path) { return sidecar.path }
        }
        return loaded != nil ? (serverAttachments.lyricsURL(for: path) ?? internetAttachments.lyricsURL(for: path))?.path : nil
    }

    func loadLyrics(forMediaPath path: String) async throws -> String? {
        if let local = try await localLyrics(forMediaPath: path) { return local }
        guard serverAttachments.lyricsURL(for: path) != nil || internetAttachments.lyricsURL(for: path) != nil else { return nil }
        if RemoteMediaIdentity(path) == nil,
           try await DeviceLyricProtection.hasSupplementalContent(path: path) { return nil }
        return await downloadedLyrics(for: path)
    }

    private func isDownloadedAttachment(_ path: String) -> Bool {
        internetAttachments.owns(path: path) || serverAttachments.owns(path: path)
    }

    private func downloadedLyrics(for path: String) async -> String? {
        await Task.detached(priority: .utility) { [internetAttachments, serverAttachments] in
            serverAttachments.loadLyrics(for: path) ?? internetAttachments.loadLyrics(for: path)
        }.value
    }

    private func localLyrics(forMediaPath path: String) async throws -> String? {
        try migrateIfNeeded()

        // First check for associated lyrics file
        if let associationRepository = associationRepository,
           let associatedPath = associationRepository.getAssociatedLyricsFile(forMediaPath: path),
           !isDownloadedAttachment(associatedPath),
           fileManager.fileExists(atPath: associatedPath) {
            return try readTextFile(at: URL(fileURLWithPath: associatedPath))
        }

        // Fall back to standard lyrics files in the Lyrics directory.
        for url in try lyricsFileURLCandidates(forMediaPath: path) where fileManager.fileExists(atPath: url.path) {
            return try readTextFile(at: url)
        }
        // Remote IDs are not filesystem paths. Metadata-aware loading handles matching.
        guard RemoteMediaIdentity(path) == nil else { return nil }
        let mediaURL = URL(fileURLWithPath: path)
        for ext in Self.supportedLyricsExtensions {
            let sidecar = mediaURL.deletingPathExtension().appendingPathExtension(ext)
            if fileManager.fileExists(atPath: sidecar.path) { return try readTextFile(at: sidecar) }
        }

        // Movie sidecars commonly carry a language or scene-release suffix.
        if FileMetadataReader.videoExtensions.contains(mediaURL.pathExtension.lowercased()),
           let candidates = try? fileManager.contentsOfDirectory(at: mediaURL.deletingLastPathComponent(), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
           let matched = MovieSidecarMatcher.preferred(candidates.filter { Self.supportedLyricsExtensions.contains($0.pathExtension.lowercased()) }, movie: mediaURL.lastPathComponent, language: CaptionLanguagePreferences.effectiveLanguage(path: path)) {
            try await associationRepository?.setAssociatedLyricsFile(matched.path, forMediaPath: path)
            return try readTextFile(at: matched)
        }

        // Auto-associate by lyrics tags, then strict filename title+artist matching.
        if let matchedURL = try await autoAssociateLyricsFile(forMediaPath: path) {
            return try readTextFile(at: matchedURL)
        }

        return nil
    }

    func loadLyrics(for item: MediaItem) async throws -> String? {
        guard RemoteMediaIdentity(item.id) != nil else { return try await loadLyrics(forMediaPath: item.id) }
        if let assigned = try await localLyrics(forMediaPath: item.id) { return assigned }
        let metadata = FileInfo(id: item.id, isDirectory: false, displayName: item.title, author: item.artist, album: item.album, durationMs: item.durationMs)
        if let matched = try await autoAssociateLyricsFile(forMediaPath: item.id, metadata: metadata) { return try readTextFile(at: matched) }
        return await downloadedLyrics(for: item.id)
    }

    func loadLyricsForSearch(forMediaPaths paths: [String]) async throws -> [String: String] {
        try await loadLyricsForSearch(for: paths.map {
            FileInfo(id: $0, isDirectory: false, displayName: URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent, author: nil, album: nil)
        })
    }

    func loadLyricsForSearch(for songs: [FileInfo]) async throws -> [String: String] {
        try migrateIfNeeded()
        let worker = Task.detached(priority: .utility) { [self] in
            let directory = try LyricsManagedStorage.lyricsDirectoryURL(fileManager: fileManager)
            let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            var texts: [URL: String] = [:]
            for url in files where Self.supportedLyricsExtensions.contains(url.pathExtension.lowercased()) {
                try Task.checkCancellation()
                if let data = try? Data(contentsOf: url), let text = Self.decodeSearchText(from: data) { texts[url] = text }
            }
            var result = matchSearchLyrics(songs: songs, textsByURL: texts)
            var inspectedFiles = Set(texts.keys)
            func localText(at url: URL) -> String? {
                if let text = texts[url] { return text }
                guard inspectedFiles.insert(url).inserted,
                      let data = try? Data(contentsOf: url),
                      let text = Self.decodeSearchText(from: data) else { return nil }
                texts[url] = text
                return text
            }
            var downloadedTexts: [String: String] = [:]
            var inspectedDownloads: Set<String> = []
            for song in songs {
                try Task.checkCancellation()
                // Match playback's local-file precedence, including a device file
                // supplied after a downloaded attachment was originally assigned.
                if let path = associationRepository?.getAssociatedLyricsFile(forMediaPath: song.id),
                   !isDownloadedAttachment(path), let text = localText(at: URL(fileURLWithPath: path)) {
                    result[song.id] = text
                }
                guard result[song.id] == nil else { continue }
                // Only open the requested song's small cached manifest. Searching
                // never contacts servers/LRCLIB or enumerates the attachment cache.
                let identity = RemoteMediaIdentity(song.id)?.lyricsIdentity ?? PersistedMediaPath.encode(song.id)
                if inspectedDownloads.insert(identity).inserted {
                    downloadedTexts[identity] = serverAttachments.loadLyrics(for: song.id) ?? internetAttachments.loadLyrics(for: song.id)
                }
                guard let downloaded = downloadedTexts[identity] else { continue }
                // Check device sidecars only when an attachment would otherwise
                // be used, avoiding per-extension probes for the entire library.
                if RemoteMediaIdentity(song.id) == nil {
                    let media = URL(fileURLWithPath: song.id)
                    for ext in Self.supportedLyricsExtensions {
                        if let text = localText(at: media.deletingPathExtension().appendingPathExtension(ext)) {
                            result[song.id] = text
                            break
                        }
                    }
                }
                if result[song.id] == nil { result[song.id] = downloaded }
            }
            return result
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Index lyrics once against the existing library metadata; playback is not a prerequisite.
    /// Search never persists associations or reopens every audio file for metadata.
    func matchSearchLyrics(songs: [FileInfo], textsByURL: [URL: String]) -> [String: String] {
        let files = textsByURL.keys.sorted { $0.path < $1.path }
        let byName = Dictionary(grouping: files, by: { $0.lastPathComponent })
        let byBase = Dictionary(grouping: files, by: { normalizeForMatch($0.deletingPathExtension().lastPathComponent) })
        let signatures = textsByURL.mapValues { parseLRCTags(from: $0) }
        let byTitle = Dictionary(grouping: files, by: { signatures[$0]?.title ?? "" })
        var result: [String: String] = [:]
        for song in songs {
            if Task.isCancelled { break }
            let safeName = LyricsManagedStorage.safeName(forMediaPath: song.id)
            var best = Self.supportedLyricsExtensions.lazy.compactMap { byName["\(safeName).\($0)"]?.first }.first
            let signature = LyricsSignature(title: normalizeForMatch(song.displayName), artist: normalizeForMatch(song.author), album: normalizeForMatch(song.album))
            if best == nil, !signature.title.isEmpty {
                best = (byTitle[signature.title] ?? []).compactMap { url -> (URL, Int)? in
                    guard let tags = signatures[url] else { return nil }
                    let score = matchScore(media: signature, lyrics: tags)
                    return score > 0 ? (url, score) : nil
                }.max { $0.1 < $1.1 }?.0
            }
            if best == nil, let artist = song.author, !artist.isEmpty {
                let keys = [normalizeForMatch("\(song.displayName) - \(artist)"), normalizeForMatch("\(artist) - \(song.displayName)")]
                best = keys.flatMap { byBase[$0] ?? [] }.first {
                    LyricsFilenameExactMatcher.matchesExactly(lyricsFilenameBase: $0.deletingPathExtension().lastPathComponent, songTitle: song.displayName, songArtist: artist)
                }
            }
            if best == nil {
                let base = normalizeForMatch(URL(fileURLWithPath: song.id).deletingPathExtension().lastPathComponent)
                best = byBase[signature.title]?.first ?? byBase[base]?.first
            }
            if let best, let text = textsByURL[best] { result[song.id] = text }
        }
        return result
    }

    func saveLyrics(_ lrc: String, forMediaPath path: String) async throws {
        try migrateIfNeeded()
        let url = try lyricsFileURL(forMediaPath: path)
        try ensureLyricsDirectoryExists()
        try lrc.data(using: .utf8)?.write(to: url, options: [.atomic])
        NotificationCenter.default.post(name: .medioLyricsAvailabilityDidChange, object: nil)
    }

    func deleteLyrics(forMediaPath path: String) async throws {
        let url = try lyricsFileURL(forMediaPath: path)
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
        NotificationCenter.default.post(name: .medioLyricsAvailabilityDidChange, object: nil)
    }
}

private extension FileLyricsRepository {
    func migrateIfNeeded() throws {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !didCheckMigration else { return }
        try LyricsManagedStorage.migrateFromApplicationSupportIfNeeded(fileManager: fileManager)
        didCheckMigration = true
    }

    static func decodeSearchText(from data: Data) -> String? {
        let encodings: [String.Encoding] = [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, .isoLatin1]
        for encoding in encodings {
            guard let raw = String(data: data, encoding: encoding) else { continue }
            let cleaned = raw.replacingOccurrences(of: "\u{0000}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    func ensureLyricsDirectoryExists() throws {
        _ = try LyricsManagedStorage.ensureLyricsDirectoryExists(fileManager: fileManager)
    }

    func lyricsDirectoryURL() throws -> URL {
        try LyricsManagedStorage.lyricsDirectoryURL(fileManager: fileManager)
    }

    func lyricsFileURL(forMediaPath path: String) throws -> URL {
        let dir = try lyricsDirectoryURL()
        let safeName = LyricsManagedStorage.safeName(forMediaPath: path)
        return dir.appendingPathComponent("\(safeName).lrc", isDirectory: false)
    }

    func lyricsFileURLCandidates(forMediaPath path: String) throws -> [URL] {
        let dir = try lyricsDirectoryURL()
        let safeName = LyricsManagedStorage.safeName(forMediaPath: path)

        return Self.supportedLyricsExtensions.map { ext in
            dir.appendingPathComponent("\(safeName).\(ext)", isDirectory: false)
        }
    }

    func readTextFile(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let decoded = decodeText(from: data) {
            return decoded
        }

        throw NSError(
            domain: "FileLyricsRepository",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Unsupported text encoding for lyrics file at \(url.lastPathComponent).")]
        )
    }

    func decodeText(from data: Data) -> String? {
        let encodings: [String.Encoding] = [
            .utf8,
            .utf16,
            .utf16LittleEndian,
            .utf16BigEndian,
            .isoLatin1,
        ]

        for encoding in encodings {
            guard let raw = String(data: data, encoding: encoding) else { continue }
            let cleaned = raw.replacingOccurrences(of: "\u{0000}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }

    func autoAssociateLyricsFile(forMediaPath mediaPath: String, metadata: FileInfo? = nil) async throws -> URL? {
        let lyricsDirectory = try lyricsDirectoryURL()
        guard fileManager.fileExists(atPath: lyricsDirectory.path) else { return nil }

        let mediaURL = URL(fileURLWithPath: mediaPath)
        let mediaInfo: FileInfo
        if let metadata { mediaInfo = metadata }
        else {
            guard fileManager.fileExists(atPath: mediaURL.path) else { return nil }
            mediaInfo = await FileMetadataReader.fileInfo(for: mediaURL)
        }
        let mediaSignature = LyricsSignature(
            title: normalizeForMatch(mediaInfo.displayName),
            artist: normalizeForMatch(mediaInfo.author),
            album: normalizeForMatch(mediaInfo.album)
        )
        guard !mediaSignature.title.isEmpty else { return nil }
        let isRemote = RemoteMediaIdentity(mediaPath) != nil

        let candidateURLs = try fileManager.contentsOfDirectory(
            at: lyricsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { Self.supportedLyricsExtensions.contains($0.pathExtension.lowercased()) }

        var bestMatch: (url: URL, score: Int)? = nil

        for candidateURL in candidateURLs {
            guard let text = try? readTextFile(at: candidateURL) else { continue }
            let signature = parseLRCTags(from: text)
            if isRemote && (mediaSignature.artist.isEmpty || signature.artist != mediaSignature.artist) { continue }
            let score = matchScore(media: mediaSignature, lyrics: signature)
            guard score > 0 else { continue }

            if bestMatch == nil || score > bestMatch!.score {
                bestMatch = (candidateURL, score)
            }
        }

        let matchedByTags = bestMatch?.url
        let matchedByFilename = candidateURLs.first {
            LyricsFilenameExactMatcher.matchesExactly(
                lyricsFilenameBase: $0.deletingPathExtension().lastPathComponent,
                songTitle: mediaInfo.displayName,
                songArtist: mediaInfo.author ?? ""
            )
        }

        let mediaBaseName = normalizeForMatch(mediaURL.deletingPathExtension().lastPathComponent)
        let matchedByBaseName = candidateURLs.first {
            guard !isRemote else { return false }
            let lyricBaseName = normalizeForMatch($0.deletingPathExtension().lastPathComponent)
            return !lyricBaseName.isEmpty && (lyricBaseName == mediaSignature.title || lyricBaseName == mediaBaseName)
        }

        let movieMatch: URL?
        if mediaInfo.fileType == .video {
            movieMatch = MovieSidecarMatcher.preferred(candidateURLs, movie: mediaURL.lastPathComponent, language: CaptionLanguagePreferences.effectiveLanguage(path: mediaPath))
        } else { movieMatch = nil }
        guard let bestURL = matchedByTags ?? matchedByFilename ?? matchedByBaseName ?? movieMatch else { return nil }
        if let associationRepository {
            try await associationRepository.setAssociatedLyricsFile(bestURL.path, forMediaPath: mediaPath)
        }
        return bestURL
    }

    func parseLRCTags(from text: String) -> LyricsSignature {
        var title = ""
        var artist = ""
        var album = ""

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("["),
                  let closeBracket = line.firstIndex(of: "]"),
                  closeBracket > line.startIndex else { continue }

            let content = line[line.index(after: line.startIndex)..<closeBracket]
            guard let separator = content.firstIndex(of: ":") else { continue }

            let rawKey = String(content[..<separator]).lowercased()
            let rawValue = String(content[content.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawValue.isEmpty else { continue }

            switch rawKey {
            case "ti", "title":
                if title.isEmpty { title = normalizeForMatch(rawValue) }
            case "ar", "artist":
                if artist.isEmpty { artist = normalizeForMatch(rawValue) }
            case "al", "album":
                if album.isEmpty { album = normalizeForMatch(rawValue) }
            default:
                break
            }
        }

        return LyricsSignature(title: title, artist: artist, album: album)
    }

    func matchScore(media: LyricsSignature, lyrics: LyricsSignature) -> Int {
        guard !lyrics.title.isEmpty, lyrics.title == media.title else { return 0 }
        if !lyrics.artist.isEmpty, !media.artist.isEmpty, lyrics.artist != media.artist { return 0 }

        var score = 10
        if !lyrics.artist.isEmpty, !media.artist.isEmpty {
            score += (lyrics.artist == media.artist) ? 5 : -8
        }
        if !lyrics.album.isEmpty, !media.album.isEmpty, lyrics.album == media.album {
            score += 2
        }
        return max(score, 0)
    }

    func normalizeForMatch(_ value: String?) -> String {
        guard let value else { return "" }
        let folded = value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !folded.isEmpty else { return "" }

        var normalizedScalars: [UnicodeScalar] = []
        normalizedScalars.reserveCapacity(folded.unicodeScalars.count)
        guard let whitespace = UnicodeScalar(32) else { return folded.lowercased() }

        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                normalizedScalars.append(scalar)
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                normalizedScalars.append(whitespace)
            }
        }

        let compact = String(String.UnicodeScalarView(normalizedScalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return compact.lowercased()
    }

    static let supportedLyricsExtensions: [String] = ["lrc", "srt", "vtt", "ttml", "ttlm", "txt", "xml"]
}

private struct LyricsSignature {
    let title: String
    let artist: String
    let album: String
}

// MARK: - Lyrics Storage (visible in Documents)

enum LyricsManagedStorage {
    private static let lyricsFolderName = "Lyrics"

    static func safeName(forMediaPath path: String) -> String {
        if let identity = RemoteMediaIdentity(path) {
            return "Server-" + SHA256.hash(data: Data(identity.lyricsIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return path
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
    }

    /// Returns the URL for `Documents/Lyrics`. Creates the directory if needed.
    static func lyricsDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw NSError(domain: "LyricsManagedStorage", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Documents directory not found.")])
        }
        return documents.appendingPathComponent(lyricsFolderName, isDirectory: true)
    }

    @discardableResult
    static func ensureLyricsDirectoryExists(fileManager: FileManager = .default) throws -> URL {
        let url = try lyricsDirectoryURL(fileManager: fileManager)
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// Migrates lyrics from the old hidden location (`Application Support/Medio/Lyrics`) to the new visible `Documents/Lyrics`.
    /// Call this once on app start to preserve any previously imported lyrics.
    static func migrateFromApplicationSupportIfNeeded(fileManager: FileManager = .default) throws {
        // Old location: Application Support/Medio/Lyrics
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let oldMedioDir = appSupport.appendingPathComponent("Medio", isDirectory: true)
        let oldLyricsDir = oldMedioDir.appendingPathComponent(lyricsFolderName, isDirectory: true)
        guard fileManager.fileExists(atPath: oldLyricsDir.path) else { return }

        let newLyricsDir = try ensureLyricsDirectoryExists(fileManager: fileManager)

        let entries = try fileManager.contentsOfDirectory(at: oldLyricsDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        for fileURL in entries {
            let destination = newLyricsDir.appendingPathComponent(fileURL.lastPathComponent)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: fileURL)
            } else {
                try fileManager.moveItem(at: fileURL, to: destination)
            }
        }

        // Remove the old directory and its parent if empty
        try fileManager.removeItem(at: oldLyricsDir)
        if let remaining = try? fileManager.contentsOfDirectory(at: oldMedioDir, includingPropertiesForKeys: nil),
           remaining.isEmpty {
            try fileManager.removeItem(at: oldMedioDir)
        }
    }
}

// MARK: - Filename Matching

enum LyricsFilenameExactMatcher {
    static func matchesExactly(lyricsFilenameBase: String, songTitle: String, songArtist: String) -> Bool {
        let normalizedFilename = normalizeFilenameBase(lyricsFilenameBase)
        let normalizedTitle = normalizeValue(songTitle)
        let normalizedArtist = normalizeValue(songArtist)
        guard !normalizedTitle.isEmpty, !normalizedArtist.isEmpty else { return false }

        let expectedFormats = [
            "\(normalizedTitle) - \(normalizedArtist)",
            "\(normalizedArtist) - \(normalizedTitle)",
        ]
        return expectedFormats.contains(normalizedFilename)
    }

    private static func normalizeFilenameBase(_ value: String) -> String {
        let withHyphen = value
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
        let normalizedSeparator = withHyphen.replacingOccurrences(
            of: #"\s*-\s*"#,
            with: " - ",
            options: .regularExpression
        )
        return normalizeValue(normalizedSeparator)
    }

    private static func normalizeValue(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .lowercased()
    }
}

extension Notification.Name { static let medioLyricsAvailabilityDidChange = Notification.Name("medioLyricsAvailabilityDidChange") }

/// Compares the actual title and release year, ignoring release-group and track
/// suffixes. No substring/fuzzy match: a sequel or a remake must stay distinct.
enum MovieSidecarMatcher {
    struct Signature: Equatable {
        let title: String
        let year: Int?
        let language: String?
    }
    static let languages = ["eng": "en", "en": "en", "ces": "cs", "cze": "cs", "cs": "cs", "deu": "de", "ger": "de", "de": "de", "fra": "fr", "fre": "fr", "fr": "fr", "slk": "sk", "slo": "sk", "sk": "sk", "spa": "es", "es": "es", "ita": "it", "it": "it", "por": "pt", "pt": "pt", "jpn": "ja", "ja": "ja", "kor": "ko", "ko": "ko", "zho": "zh", "chi": "zh", "zh": "zh", "rus": "ru", "ru": "ru", "ukr": "uk", "uk": "uk", "bul": "bg", "bg": "bg", "ara": "ar", "ar": "ar", "hin": "hi", "hi": "hi", "pol": "pl", "pl": "pl", "nld": "nl", "dut": "nl", "nl": "nl"]
    static func signature(_ filename: String) -> Signature {
        var base = URL(fileURLWithPath: filename).lastPathComponent
        let known = Set(["mkv", "mp4", "mov", "avi", "webm", "m4v", "wmv", "mpeg", "mpg", "flv", "srt", "vtt", "lrc", "txt", "ttml", "xml", "aac", "m4a", "mp3", "flac", "wav", "ac3", "eac3", "dts", "ogg", "opus"])
        if known.contains(URL(fileURLWithPath: base).pathExtension.lowercased()) { base = URL(fileURLWithPath: base).deletingPathExtension().lastPathComponent }
        let words = base.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let release = Set(["internal", "web", "webdl", "webrip", "bluray", "brrip", "bdrip", "dvdrip", "hdtv", "hdrip", "remux", "x264", "h264", "x265", "h265", "hevc", "avc", "1080p", "720p", "2160p", "480p", "hdr", "dv", "proper", "repack", "aac", "ac3", "eac3", "dts"])
        var end = words.count, year: Int?
        for (index, word) in words.enumerated() where index > 0 {
            if word.count == 4, let value = Int(word), (1888...2100).contains(value) { year = value; end = index; break }
            if release.contains(word) { end = index; break }
        }
        let language = words.suffix(3).reversed().compactMap { languages[$0] }.first
        var titleWords = Array(words.prefix(end))
        let extras = Set(["lyrics", "lyric", "subtitles", "subtitle", "captions", "caption", "audio", "dub", "forced", "sdh", "cc"])
        if end == words.count {
            while titleWords.count > 1, let last = titleWords.last, extras.contains(last) { titleWords.removeLast() }
            let codes = languages.keys.joined(separator: "|")
            if titleWords.count > 1, base.range(of: "[._-](?:" + codes + ")(?:[._-](?:forced|sdh|cc))?$", options: [.regularExpression, .caseInsensitive]) != nil,
               let last = titleWords.last, languages[last] != nil { titleWords.removeLast() }
            while titleWords.count > 1, let last = titleWords.last, extras.contains(last) { titleWords.removeLast() }
        }
        return Signature(title: titleWords.joined(separator: " "), year: year, language: language)
    }
    static func matches(movie: String, sidecar: String) -> Bool {
        let lhs = signature(movie), rhs = signature(sidecar)
        guard !lhs.title.isEmpty, lhs.title == rhs.title else { return false }
        return lhs.year == nil || rhs.year == nil || lhs.year == rhs.year
    }
    static func preferred(_ candidates: [URL], movie: String, language: String) -> URL? {
        var ranked: [(url: URL, score: Int)] = []
        let source = signature(movie)
        let movieStem = URL(fileURLWithPath: movie).deletingPathExtension().lastPathComponent.lowercased()
        for url in candidates {
            guard matches(movie: movie, sidecar: url.lastPathComponent) else { continue }
            let value = signature(url.lastPathComponent)
            let sidecarStem = url.deletingPathExtension().lastPathComponent.lowercased()
            let exactRelease = sidecarStem == movieStem || sidecarStem.hasPrefix(movieStem + ".")
            var score = 0
            if value.language == language { score += 20 }
            else if value.language == nil { score += 10 }
            if source.year != nil && value.year == source.year { score += 5 }
            if exactRelease { score += 4 }
            ranked.append((url: url, score: score))
        }
        ranked.sort { lhs, rhs in
            if lhs.score == rhs.score { return lhs.url.path < rhs.url.path }
            return lhs.score > rhs.score
        }
        guard let first = ranked.first, ranked.count == 1 || first.1 > ranked[1].1 else { return nil }
        return first.0
    }
}

/// Discovers only a video's neighbouring files (or the server's supplied list).
/// External audio remains a streaming URL; preparation never downloads a movie
/// or a second full-length audio track.
@MainActor
enum MovieSidecarTracks {
    static func prepare(path: String) async -> VideoFilePreferences {
        var preferences = VideoFilePreferences.load(path)
        guard !Task.isCancelled else { return preferences }
        let associations = AppContainer.shared.lyricsFileAssociationRepository
        var captions: [ImportedPlaybackTrack] = []
        var movieName = URL(fileURLWithPath: path).lastPathComponent
        if let remote = RemoteMediaIdentity(path) {
            guard let connection = try? ExternalSourceStore.shared.connection(remote.serverID),
                  let song = try? await OpenSubsonicClient.shared.song(connection: connection, id: remote.songID) else { return preferences }
            movieName = song.serverPath ?? song.title
            for candidate in (song.playbackTracks ?? []).prefix(32) {
                guard !Task.isCancelled else { return preferences }
                let allowed: Set<String> = candidate.kind == .captions ? ["srt", "vtt", "lrc", "ttml"] : ["m4a", "aac", "mp3", "mp4", "flac", "wav", "ac3", "eac3", "dts", "ogg", "opus"]
                guard allowed.contains(candidate.suffix.lowercased()) else { continue }
                let stable = "Server-" + SHA256.hash(data: Data((remote.lyricsIdentity + "/" + candidate.id).utf8)).map { String(format: "%02x", $0) }.joined() + "." + candidate.suffix
                if let existing = preferences.tracks.first(where: { $0.storedPath == stable }) {
                    if existing.kind == .captions { captions.append(existing) }
                    continue
                }
                guard let url = try? connection.url("getPlaybackTrack", parameters: [.init(name: "id", value: remote.songID), .init(name: "trackId", value: candidate.id)]) else { continue }
                var track = ImportedPlaybackTrack(name: candidate.name, storedPath: stable, kind: candidate.kind)
                if candidate.kind == .audio { track.sourceURL = url }
                else {
                    guard let data = try? await OpenSubsonicClient.shared.data("getPlaybackTrack", connection: connection, parameters: [.init(name: "id", value: remote.songID), .init(name: "trackId", value: candidate.id)], maximumBytes: 8_388_608), !data.isEmpty else { continue }
                    do {
                        try FileManager.default.createDirectory(at: track.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: track.url, options: .atomic)
                    } catch { continue }
                    captions.append(track)
                }
                preferences.tracks.append(track)
            }
        } else {
            let movie = URL(fileURLWithPath: path)
            guard FileMetadataReader.videoExtensions.contains(movie.pathExtension.lowercased()),
                  let siblings = try? FileManager.default.contentsOfDirectory(at: movie.deletingLastPathComponent(), includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return preferences }
            let captionTypes = Set(["srt", "vtt", "lrc", "ttml"])
            let audioTypes = Set(["m4a", "aac", "mp3", "flac", "wav", "ac3", "eac3", "dts", "ogg", "opus"])
            for candidate in siblings where candidate != movie && MovieSidecarMatcher.matches(movie: movie.lastPathComponent, sidecar: candidate.lastPathComponent) {
                let ext = candidate.pathExtension.lowercased()
                guard captionTypes.contains(ext) || audioTypes.contains(ext), (try? candidate.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let kind: ImportedPlaybackTrack.Kind = captionTypes.contains(ext) ? .captions : .audio
                let track: ImportedPlaybackTrack
                if let existing = preferences.tracks.first(where: { $0.url == candidate }) { track = existing }
                else { track = ImportedPlaybackTrack(name: candidate.lastPathComponent, storedPath: "", kind: kind, sourceURL: candidate); preferences.tracks.append(track) }
                if kind == .captions { captions.append(track) }
            }
        }
        // Network discovery can overlap a user's track/language selection.
        // Merge discoveries into the latest preferences instead of overwriting it.
        var latest = VideoFilePreferences.load(path)
        for track in preferences.tracks where !latest.tracks.contains(where: { $0.url == track.url }) { latest.tracks.append(track) }
        preferences = latest
        // Lyrics loading can discover an existing device/server sidecar before
        // this task finishes. Make that association a playable track as well.
        if preferences.captionsDisabled != true, preferences.captionID == nil,
           let associated = associations.getAssociatedLyricsFile(forMediaPath: path) {
            let url = URL(fileURLWithPath: associated)
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > 0, size <= 8_388_608, let text = try? CaptionCue.read(url), !CaptionCue.parse(text).isEmpty {
                let track: ImportedPlaybackTrack
                if let existing = preferences.tracks.first(where: { $0.url == url && $0.kind == .captions }) { track = existing }
                else {
                    track = ImportedPlaybackTrack(name: url.lastPathComponent, storedPath: "", kind: .captions, sourceURL: url)
                    preferences.tracks.append(track)
                }
                preferences.captionID = track.id
            }
        }
        // A matching name alone is insufficient: blank/error-page sidecars must
        // never take over subtitles. Probe only these few nearby track files.
        captions = captions.filter { track in
            guard let size = try? track.url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= 8_388_608, let data = try? Data(contentsOf: track.url) else { return false }
            let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(data: data, encoding: .isoLatin1) ?? ""
            return !CaptionCue.parse(text).isEmpty
        }
        if preferences.captionsDisabled != true, preferences.captionID == nil, associations.getAssociatedLyricsFile(forMediaPath: path) == nil,
           let chosenURL = MovieSidecarMatcher.preferred(captions.map { URL(fileURLWithPath: $0.name) }, movie: movieName, language: CaptionLanguagePreferences.effectiveLanguage(path: path)),
           let track = captions.first(where: { $0.name == chosenURL.lastPathComponent }) {
            preferences.captionID = track.id
            try? await associations.setAssociatedLyricsFile(track.url.path, forMediaPath: path)
        }
        if preferences != VideoFilePreferences.load(path) { try? preferences.save(path) }
        return preferences
    }
}
