import Foundation
import UIKit
import SwiftUI

struct ListeningSession: Codable, Hashable, Identifiable {
    let id: UUID
    let mediaID: String
    let title: String
    let artist: String?
    let album: String?
    let genre: String?
    let year: String?
    let startedAt: Date
    let endedAt: Date
    let listenedMs: Int
    let durationMs: Int?
    let completed: Bool
}

protocol ListeningHistoryRepository: Sendable {
    func loadSessions() async throws -> [ListeningSession]
    func appendSession(_ session: ListeningSession) async throws
    func clearSessions() async throws
}

struct MedioReCappedReportExporter {
    private struct SongSummary {
        let id: String
        var title: String
        var artist: String
        var album: String
        var genre: String
        var year: String
        var path: String
        var plays: Int = 0
        var completedPlays: Int = 0
        var listenedMs: Int = 0
    }

    private struct CategorySummary {
        let name: String
        var plays: Int = 0
        var completedPlays: Int = 0
        var listenedMs: Int = 0
    }

    private let historyRepository: ListeningHistoryRepository
    private let fileManager: FileManager
    private let outputRoot: URL?

    init(
        historyRepository: ListeningHistoryRepository,
        fileManager: FileManager = .default,
        outputRoot: URL? = nil
    ) {
        self.historyRepository = historyRepository
        self.fileManager = fileManager
        self.outputRoot = outputRoot
    }

    @MainActor
    func export(libraryStore: LibraryStore, generatedAt: Date = Date()) async throws -> URL {
        let sessions = try await historyRepository.loadSessions()
        let root = try reportsRootURL()
        let reportDirectory = root.appendingPathComponent("Medio ReCapped \(Self.fileSafeDate(generatedAt))", isDirectory: true)
        try fileManager.createDirectory(at: reportDirectory, withIntermediateDirectories: true)

        let libraryByID = Dictionary(uniqueKeysWithValues: libraryStore.librarySongs.map { ($0.id, $0) })
        let songSummaries = makeSongSummaries(sessions: sessions, libraryByID: libraryByID)
        let artistSummaries = makeCategorySummaries(songs: songSummaries) { summary in
            let names = BuildLibraryIndexUseCase.splitArtistNames(summary.artist)
            return names.isEmpty ? ["Unknown Artist"] : names
        }
        let albumSummaries = makeCategorySummaries(songs: songSummaries) { [$0.album] }
        let genreSummaries = makeCategorySummaries(songs: songSummaries) { [$0.genre] }

        try write(summaryReport(
            generatedAt: generatedAt,
            sessions: sessions,
            songs: songSummaries,
            artists: artistSummaries,
            albums: albumSummaries,
            genres: genreSummaries,
            libraryStore: libraryStore
        ), named: "summary.txt", in: reportDirectory)
        try write(rankedSongsReport(title: "Top Songs", songs: songSummaries), named: "top-songs.txt", in: reportDirectory)
        try write(rankedCategoriesReport(title: "Top Artists", categories: artistSummaries), named: "top-artists.txt", in: reportDirectory)
        try write(rankedCategoriesReport(title: "Top Albums", categories: albumSummaries), named: "top-albums.txt", in: reportDirectory)
        try write(rankedCategoriesReport(title: "Top Genres", categories: genreSummaries), named: "top-genres.txt", in: reportDirectory)
        try write(librarySnapshotReport(libraryStore: libraryStore), named: "library-snapshot.txt", in: reportDirectory)
        try write(rawLogReport(sessions: sessions, libraryByID: libraryByID), named: "raw-listening-log.txt", in: reportDirectory)

        var hero: UIImage?
        if let artist = artistSummaries.first?.name {
            hero = await UserDefaultsArtistProfileRepository.shared.loadImage(for: artist)
        }
        if hero == nil, let path = songSummaries.first?.path {
            hero = VisualArtworkOverrideStore.image(at: UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: path)?.coverArtworkPath)
            if hero == nil { hero = await ArtworkCache.extractArtwork(for: path) }
        }
        let poster = MedioRecapPoster(generatedAt: generatedAt, artists: artistSummaries.prefix(5).map(\.name), songs: songSummaries.prefix(5).map(\.title), minutes: sessions.reduce(0) { $0 + max(0, $1.listenedMs) } / 60_000, genre: genreSummaries.first?.name ?? "No listening yet", artwork: hero).render()
        if let png = poster.pngData() { try png.write(to: reportDirectory.appendingPathComponent("Medio ReCapped.png"), options: .atomic) }
        return reportDirectory
    }

    private func reportsRootURL() throws -> URL {
        if let outputRoot { return outputRoot }
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw NSError(domain: "MedioReCappedReportExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Missing Documents directory.")])
        }
        let currentRoot = documents.appendingPathComponent("Medio ReCapped", isDirectory: true)
        migratePreviousReportDirectory(to: currentRoot, in: documents)
        return currentRoot
    }

    private func migratePreviousReportDirectory(to currentRoot: URL, in documents: URL) {
        let previousBrand = ["Medio", "Wrap" + "ped"].joined(separator: " ")
        let previousRoot = documents.appendingPathComponent(previousBrand, isDirectory: true)
        if !fileManager.fileExists(atPath: currentRoot.path), fileManager.fileExists(atPath: previousRoot.path) {
            do {
                try fileManager.moveItem(at: previousRoot, to: currentRoot)
            } catch {
                AppLog.persistence.error("ReCapped directory migration failed: \(error.localizedDescription, privacy: .private)")
            }
        }

        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(at: currentRoot, includingPropertiesForKeys: nil)
        } catch {
            guard fileManager.fileExists(atPath: currentRoot.path) else { return }
            AppLog.persistence.error("ReCapped directory migration could not enumerate files: \(error.localizedDescription, privacy: .private)")
            return
        }
        let previousPrefix = "Wrap" + "ped "
        for child in children where child.lastPathComponent.hasPrefix(previousPrefix) {
            let suffix = child.lastPathComponent.dropFirst(previousPrefix.count)
            let renamed = currentRoot.appendingPathComponent("Medio ReCapped \(suffix)", isDirectory: true)
            guard !fileManager.fileExists(atPath: renamed.path) else { continue }
            do {
                try fileManager.moveItem(at: child, to: renamed)
            } catch {
                AppLog.persistence.error("ReCapped report rename failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func write(_ text: String, named filename: String, in directory: URL) throws {
        try text.write(to: directory.appendingPathComponent(filename, isDirectory: false), atomically: true, encoding: .utf8)
    }

    private func makeSongSummaries(
        sessions: [ListeningSession],
        libraryByID: [String: FileInfo]
    ) -> [SongSummary] {
        var summaries: [String: SongSummary] = [:]
        for session in sessions where session.listenedMs > 0 {
            let libraryItem = libraryByID[session.mediaID]
            var summary = summaries[session.mediaID] ?? SongSummary(
                id: session.mediaID,
                title: firstNonEmpty(session.title, libraryItem?.displayName, fallback: URL(fileURLWithPath: session.mediaID).deletingPathExtension().lastPathComponent),
                artist: firstNonEmpty(session.artist, libraryItem?.author, fallback: "Unknown Artist"),
                album: firstNonEmpty(session.album, libraryItem?.album, fallback: "Unknown Album"),
                genre: firstNonEmpty(session.genre, libraryItem?.genre, fallback: "Unknown Genre"),
                year: firstNonEmpty(session.year, libraryItem?.year, fallback: "Unknown Year"),
                path: session.mediaID
            )
            summary.plays += 1
            summary.completedPlays += session.completed ? 1 : 0
            summary.listenedMs += session.listenedMs
            summaries[session.mediaID] = summary
        }
        return summaries.values.sorted(by: summarySort)
    }

    private func makeCategorySummaries(
        songs: [SongSummary],
        namesForSong: (SongSummary) -> [String]
    ) -> [CategorySummary] {
        var summaries: [String: CategorySummary] = [:]
        for song in songs {
            let names = namesForSong(song)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for name in names.isEmpty ? ["Unknown"] : names {
                var summary = summaries[name] ?? CategorySummary(name: name)
                summary.plays += song.plays
                summary.completedPlays += song.completedPlays
                summary.listenedMs += song.listenedMs
                summaries[name] = summary
            }
        }
        return summaries.values.sorted {
            if $0.listenedMs != $1.listenedMs { return $0.listenedMs > $1.listenedMs }
            if $0.plays != $1.plays { return $0.plays > $1.plays }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    @MainActor
    private func summaryReport(
        generatedAt: Date,
        sessions: [ListeningSession],
        songs: [SongSummary],
        artists: [CategorySummary],
        albums: [CategorySummary],
        genres: [CategorySummary],
        libraryStore: LibraryStore
    ) -> String {
        let totalMs = sessions.reduce(0) { $0 + max(0, $1.listenedMs) }
        let completed = sessions.filter(\.completed).count
        let firstDate = sessions.map(\.startedAt).min()
        let lastDate = sessions.map(\.endedAt).max()
        var lines: [String] = [
            "Medio ReCapped",
            "Generated: \(Self.displayDateTime(generatedAt))",
            "",
            "Listening Summary",
            "Total listening time: \(Self.durationText(totalMs))",
            "Recorded plays: \(sessions.count)",
            "Completed plays: \(completed)",
            "Unique songs played: \(songs.count)",
            "First recorded play: \(firstDate.map(Self.displayDateTime) ?? "No listening history yet")",
            "Last recorded play: \(lastDate.map(Self.displayDateTime) ?? "No listening history yet")",
            "",
            "Top Picks",
            "Top song: \(songs.first.map { "\($0.title) - \($0.artist) (\(Self.durationText($0.listenedMs)))" } ?? "No listening history yet")",
            "Top artist: \(artists.first.map { "\($0.name) (\(Self.durationText($0.listenedMs)))" } ?? "No listening history yet")",
            "Top album: \(albums.first.map { "\($0.name) (\(Self.durationText($0.listenedMs)))" } ?? "No listening history yet")",
            "Top genre: \(genres.first.map { "\($0.name) (\(Self.durationText($0.listenedMs)))" } ?? "No listening history yet")",
            "",
            "Library Snapshot",
            "Songs in library: \(libraryStore.librarySongs.count)",
            "Albums in library: \(libraryStore.albums.count)",
            "Artists in library: \(libraryStore.artists.count)",
            "Favorite songs: \(libraryStore.favorites.count)"
        ]
        if sessions.isEmpty {
            lines += [
                "",
                "Note",
                "Listening history starts after this version records playback. Export again after listening for a while to fill the ranked reports."
            ]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func rankedSongsReport(title: String, songs: [SongSummary]) -> String {
        var lines = [title, ""]
        if songs.isEmpty {
            lines.append("No listening history yet.")
        } else {
            for (index, song) in songs.enumerated() {
                lines += [
                    "\(index + 1). \(song.title)",
                    "Artist: \(song.artist)",
                    "Album: \(song.album)",
                    "Genre: \(song.genre)",
                    "Year: \(song.year)",
                    "Plays: \(song.plays)",
                    "Completed plays: \(song.completedPlays)",
                    "Listening time: \(Self.durationText(song.listenedMs))",
                    "Path: \(song.path.appRelativeDisplayPath)",
                    ""
                ]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func rankedCategoriesReport(title: String, categories: [CategorySummary]) -> String {
        var lines = [title, ""]
        if categories.isEmpty {
            lines.append("No listening history yet.")
        } else {
            for (index, category) in categories.enumerated() {
                lines += [
                    "\(index + 1). \(category.name)",
                    "Listening time: \(Self.durationText(category.listenedMs))",
                    "Plays: \(category.plays)",
                    "Completed plays: \(category.completedPlays)",
                    ""
                ]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @MainActor
    private func librarySnapshotReport(libraryStore: LibraryStore) -> String {
        var lines: [String] = [
            "Library Snapshot",
            "",
            "Songs: \(libraryStore.librarySongs.count)",
            "Albums: \(libraryStore.albums.count)",
            "Artists: \(libraryStore.artists.count)",
            "Favorites: \(libraryStore.favorites.count)",
            "",
            "Songs"
        ]
        for song in libraryStore.librarySongs.sorted(by: { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }) {
            lines += [
                "",
                "Title: \(song.displayName)",
                "Artist: \(song.author ?? "Unknown Artist")",
                "Album: \(song.album ?? "Unknown Album")",
                "Genre: \(song.genre ?? "Unknown Genre")",
                "Year: \(song.year ?? "Unknown Year")",
                "Duration: \(song.durationMs.map(Self.durationText) ?? "Unknown")",
                "Favorite: \(libraryStore.favorites.contains(song.id) ? "Yes" : "No")",
                "Path: \(song.id.appRelativeDisplayPath)"
            ]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func rawLogReport(sessions: [ListeningSession], libraryByID: [String: FileInfo]) -> String {
        var lines: [String] = ["Raw Listening Log", ""]
        if sessions.isEmpty {
            lines.append("No listening history yet.")
        } else {
            for session in sessions.sorted(by: { $0.startedAt < $1.startedAt }) {
                let libraryItem = libraryByID[session.mediaID]
                lines += [
                    "Session: \(session.id.uuidString)",
                    "Started: \(Self.displayDateTime(session.startedAt))",
                    "Ended: \(Self.displayDateTime(session.endedAt))",
                    "Title: \(firstNonEmpty(session.title, libraryItem?.displayName, fallback: URL(fileURLWithPath: session.mediaID).deletingPathExtension().lastPathComponent))",
                    "Artist: \(firstNonEmpty(session.artist, libraryItem?.author, fallback: "Unknown Artist"))",
                    "Album: \(firstNonEmpty(session.album, libraryItem?.album, fallback: "Unknown Album"))",
                    "Genre: \(firstNonEmpty(session.genre, libraryItem?.genre, fallback: "Unknown Genre"))",
                    "Year: \(firstNonEmpty(session.year, libraryItem?.year, fallback: "Unknown Year"))",
                    "Listening time: \(Self.durationText(session.listenedMs))",
                    "Duration: \(session.durationMs.map(Self.durationText) ?? "Unknown")",
                    "Completed: \(session.completed ? "Yes" : "No")",
                    "Path: \(session.mediaID.appRelativeDisplayPath)",
                    ""
                ]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func firstNonEmpty(_ values: String?..., fallback: String) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return fallback
    }

    private func summarySort(_ lhs: SongSummary, _ rhs: SongSummary) -> Bool {
        if lhs.listenedMs != rhs.listenedMs { return lhs.listenedMs > rhs.listenedMs }
        if lhs.plays != rhs.plays { return lhs.plays > rhs.plays }
        return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
    }

    static func durationText(_ ms: Int) -> String {
        let totalSeconds = max(0, ms) / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m \(seconds)s"
        }
        if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        }
        return "\(seconds)s"
    }

    private static func displayDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    private static func fileSafeDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: date)
    }
}


/// A shareable poster rendered from the same history as the detailed reports.
struct MedioRecapPoster {
    let generatedAt: Date
    let artists: [String]
    let songs: [String]
    let minutes: Int
    let genre: String
    var artwork: UIImage?

    @MainActor func render() -> UIImage {
        let size = CGSize(width: 600, height: 1020)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let ink = UIColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        let paper = UIColor(red: 0.96, green: 0.95, blue: 0.91, alpha: 1)
        let accent = UIColor(red: 0.67, green: 0.62, blue: 1, alpha: 1)
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            accent.setFill(); context.fill(CGRect(origin: .zero, size: size))
            let card = CGRect(x: 28, y: 28, width: 544, height: 964)
            context.saveGState()
            UIBezierPath(roundedRect: card, cornerRadius: 30).addClip()
            paper.setFill(); context.fill(card)
            // A graphic checkerboard frame, with a colored date ribbon at the left.
            ink.setFill(); context.fill(CGRect(x: 28, y: 28, width: 544, height: 462))
            for row in 0..<17 {
                for column in 0..<20 where (row + column).isMultiple(of: 2) {
                    paper.setFill()
                    context.fill(CGRect(x: 28 + column * 30, y: 28 + row * 30, width: 30, height: 30))
                }
            }
            accent.setFill(); context.fill(CGRect(x: 28, y: 28, width: 103, height: 462))
            let year = String(Calendar.current.component(.year, from: generatedAt))
            context.saveGState()
            context.translateBy(x: 118, y: 475)
            context.rotate(by: -.pi / 2)
            draw("\(year) / \(year)", rect: CGRect(x: 0, y: -89, width: 448, height: 100), font: .systemFont(ofSize: 65, weight: .black), color: ink)
            context.restoreGState()
            let hero = CGRect(x: 134, y: 62, width: 404, height: 394)
            context.saveGState()
            UIBezierPath(roundedRect: hero, cornerRadius: 8).addClip()
            ink.setFill(); context.fill(hero)
            if let artwork {
                let scale = max(hero.width / max(1, artwork.size.width), hero.height / max(1, artwork.size.height))
                let fitted = CGSize(width: artwork.size.width * scale, height: artwork.size.height * scale)
                artwork.draw(in: CGRect(x: hero.midX - fitted.width / 2, y: hero.midY - fitted.height / 2, width: fitted.width, height: fitted.height))
            } else {
                accent.setStroke(); context.setLineWidth(20)
                for index in 0..<6 {
                    context.strokeEllipse(in: CGRect(x: hero.midX - CGFloat(30 + index * 42), y: hero.midY - CGFloat(30 + index * 42), width: CGFloat(60 + index * 84), height: CGFloat(60 + index * 84)))
                }
                draw("YOUR\nSOUND.", rect: hero.insetBy(dx: 26, dy: 110), font: .systemFont(ofSize: 52, weight: .black), color: paper, lines: 2)
            }
            context.restoreGState()
            // Fine curves bridge the date ribbon and artwork like a printed sleeve.
            context.setStrokeColor(paper.withAlphaComponent(0.85).cgColor)
            context.setLineWidth(1.5)
            for index in 0..<3 {
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 12, y: 80 + index * 135))
                path.addCurve(to: CGPoint(x: 176, y: 160 + index * 95), controlPoint1: CGPoint(x: 190, y: 5 + index * 120), controlPoint2: CGPoint(x: -45, y: 215 + index * 100))
                path.stroke()
            }
            draw("TOP ARTISTS", rect: CGRect(x: 58, y: 530, width: 225, height: 22), font: .systemFont(ofSize: 13, weight: .medium), color: ink)
            draw("TOP SONGS", rect: CGRect(x: 314, y: 530, width: 225, height: 22), font: .systemFont(ofSize: 13, weight: .medium), color: ink)
            for index in 0..<5 {
                let y = CGFloat(565 + index * 29)
                draw(artists.indices.contains(index) ? "\(index + 1)  \(artists[index])" : "—", rect: CGRect(x: 58, y: y, width: 221, height: 28), font: .systemFont(ofSize: 19, weight: .bold), color: ink)
                draw(songs.indices.contains(index) ? "\(index + 1)  \(songs[index])" : "—", rect: CGRect(x: 314, y: y, width: 228, height: 28), font: .systemFont(ofSize: 19, weight: .bold), color: ink)
            }
            draw("MINUTES LISTENED", rect: CGRect(x: 58, y: 758, width: 225, height: 22), font: .systemFont(ofSize: 13, weight: .medium), color: ink)
            draw("TOP GENRE", rect: CGRect(x: 314, y: 758, width: 225, height: 22), font: .systemFont(ofSize: 13, weight: .medium), color: ink)
            draw(minutes.formatted(), rect: CGRect(x: 58, y: 789, width: 235, height: 60), font: .systemFont(ofSize: 43, weight: .black), color: ink)
            draw(genre, rect: CGRect(x: 314, y: 794, width: 228, height: 84), font: .systemFont(ofSize: 28, weight: .black), color: ink, lines: 2)
            draw("MEDIO", rect: CGRect(x: 58, y: 903, width: 140, height: 30), font: .systemFont(ofSize: 25, weight: .black), color: ink)
            draw("RE:CAPPED", rect: CGRect(x: 314, y: 903, width: 228, height: 30), font: .systemFont(ofSize: 25, weight: .black), color: ink)
            draw("ALL-TIME · GENERATED \(generatedAt.formatted(date: .abbreviated, time: .omitted).uppercased())", rect: CGRect(x: 58, y: 950, width: 484, height: 20), font: .systemFont(ofSize: 10, weight: .semibold), color: ink)
            context.restoreGState()
        }
    }

    private func draw(_ text: String, rect: CGRect, font: UIFont, color: UIColor, lines: Int = 1) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph], context: nil)
    }
}

struct MedioRecapPreview: View {
    let imageURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var sharing = false
    @State private var image: UIImage?
    var body: some View {
        CompatibleNavigationStack {
            ScrollView {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 24)).padding(20)
                        .accessibilityLabel("Your Medio ReCapped listening poster")
                }
            }.background(Color(red: 0.67, green: 0.62, blue: 1)).navigationTitle("Medio ReCapped")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Share", systemImage: "square.and.arrow.up") { sharing = true } }
                }
                .medioTopFade()
                .task { image = UIImage(contentsOfFile: imageURL.path) }
                .sheet(isPresented: $sharing) { MedioRecapShareSheet(url: imageURL) }
        }
    }
}

private struct MedioRecapShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}
