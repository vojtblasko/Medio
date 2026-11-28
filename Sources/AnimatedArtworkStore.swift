import Foundation
import AVFoundation
import UIKit
import MediaPlayer

extension Notification.Name {
    static let medioAnimatedArtworkDidChange = Notification.Name("MedioAnimatedArtworkDidChange")
}

/// Imported cover videos stay in managed local storage for MediaPlayer's asynchronous requests.
@MainActor
final class AnimatedArtworkStore {
    static let shared = AnimatedArtworkStore()
    private let defaults: UserDefaults
    private let storageDirectory: URL
    private let key = "medio.player.animatedArtworkAssets.v1"

    struct Asset: Codable, Equatable, Sendable {
        let id: String
        let videoFilename: String
        let previewFilename: String
        let aspectRatio: Double
    }

    enum ImportError: LocalizedError {
        case invalidVideo, unsupportedAspect, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalidVideo: String(localized: "Choose a playable cover video between 1 and 30 seconds long.")
            case .unsupportedAspect: String(localized: "Animated artwork must be square (1:1) or portrait (3:4).")
            case .tooLarge: String(localized: "Choose an animated cover smaller than 100 MB.")
            }
        }
    }

    init(defaults: UserDefaults = .standard, directory: URL? = nil) {
        self.defaults = defaults
        self.storageDirectory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AnimatedArtwork", isDirectory: true)
        // At process start no MediaPlayer artwork object exists yet; previous replacements can now be removed.
        let retained = Set(assets.values.flatMap { [$0.videoFilename, $0.previewFilename] })
        if let files = try? FileManager.default.contentsOfDirectory(at: storageDirectory, includingPropertiesForKeys: nil) {
            for file in files where !retained.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
        }
    }
    private var assets: [String: Asset] {
        get { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Asset].self, from: $0) } ?? [:] }
        set { if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: key) } }
    }
    private var directory: URL {
        storageDirectory
    }
    func asset(forMediaPath path: String) -> Asset? {
        guard let asset = assets[path], FileManager.default.fileExists(atPath: directory.appendingPathComponent(asset.videoFilename).path),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(asset.previewFilename).path) else { return nil }
        return asset
    }
    func hasArtwork(forMediaPath path: String) -> Bool { asset(forMediaPath: path) != nil }
    func videoURL(forMediaPath path: String) -> URL? { asset(forMediaPath: path).map { directory.appendingPathComponent($0.videoFilename) } }
    func previewURL(forMediaPath path: String) -> URL? { asset(forMediaPath: path).map { directory.appendingPathComponent($0.previewFilename) } }
    func remove(forMediaPath path: String) {
        var saved = assets
        saved.removeValue(forKey: path)
        assets = saved
        // Existing MediaPlayer artwork instances may still request their URLs. Files are intentionally retained.
        NotificationCenter.default.post(name: .medioAnimatedArtworkDidChange, object: nil, userInfo: ["path": path])
    }

    func importVideo(from source: URL, forMediaPath path: String) async throws {
        guard source.isFileURL else { throw ImportError.invalidVideo }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 100_000_000 else { throw ImportError.tooLarge }
        let movie = AVURLAsset(url: source)
        let duration = try await movie.load(.duration).seconds
        let tracks = try await movie.loadTracks(withMediaType: .video)
        guard duration.isFinite, (1...30).contains(duration), let track = tracks.first else { throw ImportError.invalidVideo }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let dimensions = naturalSize.applying(transform)
        let ratio = Double(abs(dimensions.width) / max(1, abs(dimensions.height)))
        guard Self.isSupportedAspectRatio(ratio) else { throw ImportError.unsupportedAspect }
        let generator = AVAssetImageGenerator(asset: movie)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_024, height: 1_024)
        let cgImage: CGImage
        if #available(iOS 16.0, *) {
            cgImage = try await generator.image(at: .zero).image
        } else {
            cgImage = try generator.copyCGImage(at: .zero, actualTime: nil)
        }
        guard let preview = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.9) else { throw ImportError.invalidVideo }
        let id = UUID().uuidString
        let asset = Asset(id: id, videoFilename: id + "." + (source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased()), previewFilename: id + ".jpg", aspectRatio: ratio)
        let targetDirectory = directory
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let videoURL = targetDirectory.appendingPathComponent(asset.videoFilename)
        let previewURL = targetDirectory.appendingPathComponent(asset.previewFilename)
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: source, to: videoURL)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: videoURL.path)
                try preview.write(to: previewURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }.value
        } catch {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: previewURL)
            throw error
        }
        var saved = assets
        saved[path] = asset
        assets = saved
        NotificationCenter.default.post(name: .medioAnimatedArtworkDidChange, object: nil, userInfo: ["path": path])
    }

    nonisolated static func isSupportedAspectRatio(_ ratio: Double) -> Bool {
        ratio.isFinite && (abs(ratio - 1) <= 0.025 || abs(ratio - 0.75) <= 0.025)
    }

    @available(iOS 26.0, *)
    func nativeArtwork(forMediaPath path: String) -> (key: String, artwork: MPMediaItemAnimatedArtwork)? {
        guard let asset = asset(forMediaPath: path) else { return nil }
        let videoURL = directory.appendingPathComponent(asset.videoFilename)
        let previewURL = directory.appendingPathComponent(asset.previewFilename)
        guard let image = UIImage(contentsOfFile: previewURL.path)?.cgImage else { return nil }
        let artworkKey = abs(asset.aspectRatio - 1) <= 0.025 ? MPNowPlayingInfoProperty1x1AnimatedArtwork : MPNowPlayingInfoProperty3x4AnimatedArtwork
        guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(artworkKey) else { return nil }
        let artwork = MPMediaItemAnimatedArtwork(artworkID: asset.id, previewImageRequestHandler: { _, completion in
            completion(UIImage(cgImage: image))
        }, videoAssetFileURLRequestHandler: { _, completion in completion(videoURL) })
        return (artworkKey, artwork)
    }
}
