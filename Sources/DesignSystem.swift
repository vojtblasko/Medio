@preconcurrency import SwiftUI
import AVFoundation
import UIKit

enum MedioLayoutMetrics {
    static let pageControlHorizontalInset: CGFloat = 20
}

@available(iOS 26.0, *)
extension View {
    @ViewBuilder
    func glassButtonStyle() -> some View {
        self
            .buttonStyle(.glassProminent)
            .glassEffect(.regular)
    }
}

extension View {
    func medioAppChrome() -> some View {
        tint(.primary)
    }
    
    @ViewBuilder
    func `if`<Content: View>(_ condition: Bool, transform: (Self) -> Content) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
    
    @ViewBuilder
    func glassButtonStyleFallback() -> some View {
        self
            .buttonStyle(.borderedProminent)
            .tint(.white.opacity(0.82))
    }
    
    @ViewBuilder
    func glassButtonStyleCompat() -> some View {
        if #available(iOS 26.0, *) {
            self.glassButtonStyle()
        } else {
            self.glassButtonStyleFallback()
        }
    }
    
    @ViewBuilder
    func glassMiniplayer() -> some View {
        if #available(iOS 26.0, *) {
            self
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            self
        }
    }

    @ViewBuilder
    func liquidGlassCard(cornerRadius: CGFloat = 16, tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            self
                .glassEffect(.regular.tint(tint), in: shape)
        } else {
            self
                .background(.thinMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 1))
        }
    }
}

// MARK: - Artwork Cache

@MainActor
final class ArtworkCache: ObservableObject {
    static let shared = ArtworkCache()

    private let images = NSCache<NSString, UIImage>()
    private var misses: [String: Date] = [:]
    private var inFlight: [String: UUID] = [:]
    private var preloadQueue: [String] = []
    private var preloadQueued: Set<String> = []
    private var visibleRequests: Set<String> = []
    private var activePreloadCount = 0
    private var accessOrder: [String] = []
    private var folderPreviewIndexInitialized = false
    private var folderPreviewPaths: [String: [String]] = [:]
    var performanceSummary: String { "Artwork cached: \(accessOrder.count); queued: \(preloadQueue.count); decoding: \(activePreloadCount)" }
    private let maxCachedImages = 72
    private let maxConcurrentPreloads = 2
    private var memoryWarningObserver: NSObjectProtocol?
    private var lowPowerMode: Bool = false
    private var isActive = true
    private let artworkLoader: @MainActor (String) async -> UIImage?

    init(artworkLoader: @escaping @MainActor (String) async -> UIImage? = {
        await ArtworkCache.extractArtwork(for: $0, preparingThumbnail: true)
    }) {
        self.artworkLoader = artworkLoader
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.trimCache(to: 16)
            }
        }
        images.countLimit = maxCachedImages
        images.totalCostLimit = 48 * 1_024 * 1_024
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func setLowPowerMode(_ enabled: Bool) {
        guard lowPowerMode != enabled else { return }
        lowPowerMode = enabled
        if enabled {
            trimCache(to: 8)
            // Drop speculative work already queued before the saver was enabled.
            preloadQueue.removeAll { !visibleRequests.contains($0) }
            preloadQueued = Set(preloadQueue)
        }
        startQueuedPreloadsIfNeeded()
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            NotificationCenter.default.post(name: .medioArtworkCacheDidChange, object: self)
            startQueuedPreloadsIfNeeded()
        } else {
            preloadQueue.removeAll()
            preloadQueued.removeAll()
            visibleRequests.removeAll()
        }
    }

    func image(for path: String) -> UIImage? {
        if let cached = images.object(forKey: path as NSString) {
            touch(path)
            return cached
        }
        guard isActive, !hasRecentMiss(for: path), inFlight[path] == nil else { return nil }
        visibleRequests.insert(path)
        if preloadQueued.contains(path) {
            preloadQueue.removeAll { $0 == path }
        } else {
            preloadQueued.insert(path)
        }
        // Visible artwork gets priority but still shares the bounded decode queue.
        preloadQueue.insert(path, at: 0)
        startQueuedPreloadsIfNeeded()
        return nil
    }

    func preload(_ paths: [String]) {
        guard isActive, !lowPowerMode else { return }
        for path in paths {
            if images.object(forKey: path as NSString) != nil
                || hasRecentMiss(for: path)
                || inFlight[path] != nil
                || preloadQueued.contains(path) {
                continue
            }
            preloadQueue.append(path)
            preloadQueued.insert(path)
        }
        startQueuedPreloadsIfNeeded()
    }

    func retry(_ paths: [String]) {
        invalidate(paths)
        preload(paths)
    }

    func folderImages(for folderPath: String, librarySongs: [FileInfo]) -> [UIImage] {
        folderPreviews(for: folderPath, librarySongs: librarySongs).map(\.image)
    }

    func folderPreviews(for folderPath: String, librarySongs: [FileInfo]) -> [(image: UIImage, nested: Bool)] {
        if !folderPreviewIndexInitialized { updateFolderPreviews(for: librarySongs) }
        let parent = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        let children = (folderPreviewPaths[parent] ?? []) + CollectionStore.shared.references(in: folderPath)
        return children.prefix(3).compactMap { childPath in
            guard let cover = image(for: childPath) else { return nil }
            return (cover, URL(fileURLWithPath: childPath).deletingLastPathComponent().standardizedFileURL.path != parent)
        }
    }

    /// Rebuild once when the library changes. Folder cells call `folderImages` frequently as
    /// artwork arrives, so deriving a signature from every song in every cell does not scale.
    private var folderRankingTask: Task<Void, Never>?

    func updateFolderPreviews(for librarySongs: [FileInfo]) {
        folderPreviewIndexInitialized = true
        folderRankingTask?.cancel()
        folderRankingTask = Task { @MainActor [weak self] in
            let initial = await Task.detached(priority: .utility) { Self.folderPreviewIndex(librarySongs: librarySongs) }.value
            guard !Task.isCancelled, let self else { return }
            self.folderPreviewPaths = initial
            NotificationCenter.default.post(name: .medioArtworkCacheDidChange, object: self)
            let sessions = (try? await SQLiteListeningHistoryRepository().loadSessions()) ?? []
            guard !Task.isCancelled else { return }
            let rankedIndex = await Task.detached(priority: .utility) {
                let totals = sessions.reduce(into: [String: Int]()) { $0[$1.mediaID, default: 0] += $1.listenedMs }
                // Normalize each album once, rather than during every sorting comparison.
                let keyed = librarySongs.map { ($0, Self.folderPreviewAlbumKey(for: $0, songPath: $0.id)) }
                let albums = keyed.reduce(into: [String: Int]()) { $0[$1.1, default: 0] += totals[$1.0.id] ?? 0 }
                let ranked = keyed.sorted {
                    let a = albums[$0.1] ?? 0, b = albums[$1.1] ?? 0
                    return a == b ? $0.0.id < $1.0.id : a > b
                }.map { $0.0 }
                return Self.folderPreviewIndex(librarySongs: ranked)
            }.value
            guard !Task.isCancelled else { return }
            self.folderPreviewPaths = rankedIndex
            NotificationCenter.default.post(name: .medioArtworkCacheDidChange, object: self)
        }
    }

    func clear() {
        folderRankingTask?.cancel()
        folderRankingTask = nil
        images.removeAllObjects()
        misses.removeAll()
        inFlight.removeAll()
        preloadQueue.removeAll()
        preloadQueued.removeAll()
        visibleRequests.removeAll()
        accessOrder.removeAll()
        folderPreviewIndexInitialized = false
        folderPreviewPaths.removeAll()
        NotificationCenter.default.post(name: .medioArtworkCacheDidChange, object: self)
    }

    func invalidate(_ paths: [String]) {
        let keys = Set(paths.flatMap { path -> [String] in
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            return path == standardized ? [path] : [path, standardized]
        })
        guard !keys.isEmpty else { return }

        for key in keys {
            images.removeObject(forKey: key as NSString)
            misses.removeValue(forKey: key)
            inFlight.removeValue(forKey: key)
            preloadQueued.remove(key)
            visibleRequests.remove(key)
            accessOrder.removeAll { $0 == key }
            postArtworkChange(for: key)
        }
        preloadQueue.removeAll { keys.contains($0) }
    }

    private func startQueuedPreloadsIfNeeded() {
        guard isActive else { return }
        let concurrency = lowPowerMode ? 1 : maxConcurrentPreloads
        while activePreloadCount < concurrency, !preloadQueue.isEmpty {
            let path = preloadQueue.removeFirst()
            preloadQueued.remove(path)
            visibleRequests.remove(path)
            guard images.object(forKey: path as NSString) == nil, !hasRecentMiss(for: path), inFlight[path] == nil else {
                continue
            }

            activePreloadCount += 1
            let requestID = UUID()
            inFlight[path] = requestID
            Task {
                let image = await self.artworkLoader(path)
                // Clear/invalidate can occur while decoding. An older result must not
                // restore obsolete artwork or erase a newer request for the same path.
                if self.inFlight[path] == requestID {
                    self.inFlight.removeValue(forKey: path)
                    if let image {
                        self.store(image, for: path)
                    } else {
                        self.recordMiss(for: path)
                    }
                }
                self.activePreloadCount -= 1
                self.startQueuedPreloadsIfNeeded()
            }
        }
    }

    nonisolated static func extractArtwork(for path: String, preparingThumbnail: Bool = false) async -> UIImage? {
        if RemoteMediaIdentity(path) != nil || RemoteDownloadMetadata.shared.record(path) != nil,
           let image = await Task.detached(priority: .utility, operation: { () -> UIImage? in
               guard let data = RemoteDownloadMetadata.artworkData(path), let source = CGImageSourceCreateWithData(data as CFData, nil),
                     let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceThumbnailMaxPixelSize: preparingThumbnail ? 160 : 1024,
                         kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
               return UIImage(cgImage: thumbnail)
           }).value { return image }
        if let remote = RemoteMediaIdentity(path) {
            guard let cover = remote.coverID else { return nil }
            return await RemoteArtworkMemory.shared.image(serverID: remote.serverID, coverID: cover,
                pixelSize: preparingThumbnail ? 160 : 1024)
        }
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            guard !Task.isCancelled else { return nil }
            let fileExtension = URL(fileURLWithPath: path).pathExtension.lowercased()
            var image: UIImage?
            if fileExtension == "flac" {
                image = extractFLACArtworkManually(for: path)
            }
            if image == nil { image = await extractAVFoundationArtwork(for: path) }
            guard !Task.isCancelled else { return nil }
            if image == nil, FileMetadataReader.videoExtensions.contains(fileExtension) {
                image = extractVideoFrameArtwork(for: path)
            }
            guard let image else { return nil }
            // Resizing and decompression belong on the decode worker, not the UI actor.
            return preparingThumbnail ? prepareForCache(image) : image
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func extractFLACArtworkManually(for path: String) -> UIImage? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }

        // A FLAC file can have an ID3 prefix. Only inspect the prefix for the marker instead of
        // loading the entire audio file into memory just to read its metadata blocks.
        let prefixLimit = 1_048_576
        guard let prefix = try? handle.read(upToCount: prefixLimit),
              let marker = prefix.range(of: Data("fLaC".utf8)) else {
            return nil
        }

        var offset = UInt64(marker.upperBound)
        var fallbackImageData: Data?
        while true {
            do {
                try handle.seek(toOffset: offset)
            } catch {
                return nil
            }
            guard let headerData = try? handle.read(upToCount: 4), headerData.count == 4 else { break }
            let header = headerData[headerData.startIndex]
            let isLastBlock = (header & 0x80) != 0
            let blockType = header & 0x7F
            let blockLength = (Int(headerData[headerData.startIndex + 1]) << 16)
                | (Int(headerData[headerData.startIndex + 2]) << 8)
                | Int(headerData[headerData.startIndex + 3])
            offset += 4
            if blockType == 6 {
                guard let block = try? handle.read(upToCount: blockLength), block.count == blockLength else {
                    return nil
                }
                if let picture = parseFLACPictureBlock(block[...]) {
                    if picture.type == 3, let image = UIImage(data: picture.data) {
                        return image
                    }
                    fallbackImageData = fallbackImageData ?? picture.data
                }
            }
            offset += UInt64(blockLength)
            if isLastBlock { break }
        }
        if let fallbackImageData {
            return UIImage(data: fallbackImageData)
        }
        return nil
    }

    private nonisolated static func parseFLACPictureBlock(_ block: Data.SubSequence) -> (type: UInt32, data: Data)? {
        var cursor = block.startIndex
        func readUInt32() -> UInt32? {
            guard cursor + 4 <= block.endIndex else { return nil }
            let value = (UInt32(block[cursor]) << 24)
                | (UInt32(block[cursor + 1]) << 16)
                | (UInt32(block[cursor + 2]) << 8)
                | UInt32(block[cursor + 3])
            cursor += 4
            return value
        }
        func skip(_ length: Int) -> Bool {
            guard length >= 0, cursor + length <= block.endIndex else { return false }
            cursor += length
            return true
        }
        guard let pictureType = readUInt32(),
              let mimeLength = readUInt32(),
              skip(Int(mimeLength)),
              let descriptionLength = readUInt32(),
              skip(Int(descriptionLength)),
              skip(16),
              let imageLength = readUInt32(),
              cursor + Int(imageLength) <= block.endIndex else {
            return nil
        }
        return (pictureType, Data(block[cursor..<(cursor + Int(imageLength))]))
    }

    private func store(_ image: UIImage, for path: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        images.setObject(image, forKey: path as NSString, cost: cost)
        misses.removeValue(forKey: path)
        touch(path)
        trimCache(to: lowPowerMode ? 8 : maxCachedImages)
        postArtworkChange(for: path)
    }

    private func recordMiss(for path: String) {
        misses[path] = Date()
    }

    private func hasRecentMiss(for path: String) -> Bool {
        // A missing embedded picture cannot appear until the file changes. The library
        // invalidates changed files; Reload Data explicitly retries all misses.
        misses[path] != nil
    }

    private func touch(_ path: String) {
        if let existingIndex = accessOrder.firstIndex(of: path) {
            accessOrder.remove(at: existingIndex)
        }
        accessOrder.append(path)
    }

    private func trimCache(to targetCount: Int) {
        guard targetCount >= 0 else { return }
        while accessOrder.count > targetCount {
            let evictedPath = accessOrder.removeFirst()
            images.removeObject(forKey: evictedPath as NSString)
        }
    }

    private func postArtworkChange(for path: String) {
        let affectedFolders = folderPreviewPaths.compactMap { folder, children in
            children.contains(path) ? folder : nil
        }
        NotificationCenter.default.post(
            name: .medioArtworkCacheDidChange,
            object: self,
            userInfo: ["path": path, "folders": affectedFolders]
        )
    }

    nonisolated private static func folderPreviewIndex(librarySongs: [FileInfo]) -> [String: [String]] {
        var index: [String: [String]] = [:]
        var albumKeysByFolder: [String: Set<String>] = [:]
        for song in librarySongs where !song.isDirectory {
            let songPath = URL(fileURLWithPath: song.id).standardizedFileURL.path
            let albumKey = folderPreviewAlbumKey(for: song, songPath: songPath)
            var folder = URL(fileURLWithPath: songPath).deletingLastPathComponent().standardizedFileURL
            while !folder.path.isEmpty && folder.path != "/" {
                let folderPath = folder.path
                var previews = index[folderPath] ?? []
                var albumKeys = albumKeysByFolder[folderPath] ?? []
                if previews.count < 3, !albumKeys.contains(albumKey) {
                    previews.append(songPath)
                    albumKeys.insert(albumKey)
                    index[folderPath] = previews
                    albumKeysByFolder[folderPath] = albumKeys
                }
                folder.deleteLastPathComponent()
            }
        }
        return index
    }

    nonisolated private static func folderPreviewAlbumKey(for song: FileInfo, songPath: String) -> String {
        if let album = normalizedFolderPreviewValue(song.album) {
            return "album:\(normalizedFolderPreviewValue(song.albumArtist ?? song.author) ?? "")|\(album)"
        }
        let parentPath = URL(fileURLWithPath: songPath).deletingLastPathComponent().standardizedFileURL.path
        return "folder:\(parentPath)"
    }

    nonisolated private static func normalizedFolderPreviewValue(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    nonisolated private static func prepareForCache(_ image: UIImage) -> UIImage {
        // Square browser frames crop the short edge. Sizing only the long edge
        // made portrait/landscape covers visibly blurry after aspect-fill cropping.
        let longest = max(image.size.width, image.size.height)
        let shortest = min(image.size.width, image.size.height)
        guard shortest > 0 else { return image }
        let scale = min(1, 512 / shortest, 2048 / longest)
        guard scale < 1 else { return image }
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private nonisolated static func extractAVFoundationArtwork(for path: String) async -> UIImage? {
        do {
            let url = URL(fileURLWithPath: path)
            let asset = AVURLAsset(url: url)
            let commonMetadata = try await asset.load(.commonMetadata)
            let formatMetadata = try await asset.load(.metadata)
            for item in commonMetadata + formatMetadata {
                guard isArtworkMetadataItem(item) else { continue }
                if let data = try? await item.load(.dataValue), let img = imageFromArtworkData(data) {
                    return img
                }
                if let value = try? await item.load(.value), let img = imageFromArtworkValue(value) {
                    return img
                }
            }
        } catch {}
        return nil
    }

    private nonisolated static func isArtworkMetadataItem(_ item: AVMetadataItem) -> Bool {
        if item.commonKey == .commonKeyArtwork {
            return true
        }

        let rawValues = [
            item.identifier?.rawValue,
            item.keySpace?.rawValue,
            item.key.map { String(describing: $0) }
        ]
        .compactMap { $0?.lowercased() }

        return rawValues.contains { value in
            value.contains("artwork")
                || value.contains("attachedpicture")
                || value.contains("apic")
                || value.contains("covr")
                || value.contains("pic")
        }
    }

    private nonisolated static func imageFromArtworkValue(_ value: Any?) -> UIImage? {
        switch value {
        case let image as UIImage:
            return image
        case let data as Data:
            return imageFromArtworkData(data)
        case let data as NSData:
            return imageFromArtworkData(data as Data)
        case let string as String:
            guard let data = Data(base64Encoded: string) else { return nil }
            return imageFromArtworkData(data)
        case let dictionary as [String: Any]:
            for nestedValue in dictionary.values {
                if let image = imageFromArtworkValue(nestedValue) {
                    return image
                }
            }
            return nil
        case let array as [Any]:
            for nestedValue in array {
                if let image = imageFromArtworkValue(nestedValue) {
                    return image
                }
            }
            return nil
        default:
            return nil
        }
    }

    private nonisolated static func imageFromArtworkData(_ data: Data) -> UIImage? {
        if let image = UIImage(data: data) {
            return image
        }

        let signatures: [Data] = [
            Data([0xFF, 0xD8, 0xFF]),
            Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        ]

        for signature in signatures {
            if let range = data.range(of: signature) {
                return UIImage(data: Data(data[range.lowerBound..<data.endIndex]))
            }
        }

        if let webpRange = data.range(of: Data("WEBP".utf8)), webpRange.lowerBound >= 8 {
            let riffStart = webpRange.lowerBound - 8
            if riffStart + 4 <= data.count,
               String(data: data[riffStart..<(riffStart + 4)], encoding: .ascii) == "RIFF" {
                return UIImage(data: Data(data[riffStart..<data.endIndex]))
            }
        }

        return nil
    }

    private nonisolated static func extractVideoFrameArtwork(for path: String) -> UIImage? {
        do {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 512, height: 512)
            let image = try generator.copyCGImage(
                at: CMTime(seconds: 0.35, preferredTimescale: 600),
                actualTime: nil
            )
            return UIImage(cgImage: image)
        } catch {
            return nil
        }
    }
}

// MARK: - Reusable Row Components

struct NowPlayingAudioVisualizer: View {
    var isPlaying: Bool
    var levels: [Double]
    var color: Color = .accentColor
    var size = CGSize(width: 24, height: 24)

    private var barSpacing: CGFloat { max(1, size.width * 0.045) }
    private var barWidth: CGFloat {
        max(1, (size.width - CGFloat(PlaybackAudioLevels.barCount - 1) * barSpacing) / CGFloat(PlaybackAudioLevels.barCount))
    }

    var body: some View {
        HStack(alignment: .center, spacing: barSpacing) {
            ForEach(0..<PlaybackAudioLevels.barCount, id: \.self) { index in
                Capsule()
                    .fill(color)
                    .frame(width: barWidth, height: size.height * CGFloat(level(at: index)))
                    .animation(.easeOut(duration: 0.10), value: level(at: index))
            }
        }
        // Each bar's two halves grow equally away from the horizontal centre line.
        .frame(width: size.width, height: size.height, alignment: .center)
        .accessibilityHidden(true)
    }

    private func level(at index: Int) -> Double {
        guard isPlaying, levels.indices.contains(index), levels[index].isFinite else { return 0.15 }
        return min(1, max(0.15, levels[index]))
    }
}

struct NowPlayingAudioVisualizerArtwork: View {
    var isPlaying: Bool
    var levels: [Double] = PlaybackAudioLevels.resting
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 6

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.accentColor.opacity(0.16))
            NowPlayingAudioVisualizer(
                isPlaying: isPlaying,
                levels: levels,
                color: .accentColor,
                size: CGSize(width: size * 0.56, height: size * 0.62)
            )
        }
        .frame(width: size, height: size)
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(Color.accentColor.opacity(0.22), lineWidth: 1)
        )
        .accessibilityLabel(isPlaying ? String(localized: "Now playing") : String(localized: "Paused"))
    }
}

enum PlaybackIndicatorScope: Int, CaseIterable, Identifiable {
    case songs = 1, albums = 2, artists = 4
    static let key = "medio.settings.playbackIndicatorScopes"
    static let all = 7
    var id: Int { rawValue }
    var accessibilityKey: String { switch self { case .songs: "songs"; case .albums: "albums"; case .artists: "artists" } }
    var title: String { switch self { case .songs: String(localized: "Songs"); case .albums: String(localized: "Albums"); case .artists: String(localized: "Artists") } }
}

struct PlaybackIndicatorSettingsSection: View {
    @AppStorage(PlaybackIndicatorScope.key) private var scopes = PlaybackIndicatorScope.all
    var body: some View {
        Section("Playback Indicators") {
            HStack {
                Button("All") { scopes = PlaybackIndicatorScope.all }
                Spacer()
                Button("None") { scopes = 0 }
            }.buttonStyle(.borderless)
            ForEach(PlaybackIndicatorScope.allCases) { scope in
                Button { scopes ^= scope.rawValue } label: {
                    HStack {
                        Text(scope.title).foregroundStyle(.primary)
                        Spacer()
                        if scopes & scope.rawValue != 0 { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityValue(scopes & scope.rawValue != 0 ? "Selected" : "Not selected")
                .accessibilityIdentifier("settings_indicator_\(scope.accessibilityKey)")
            }
            Text("Show the audio spectrum in place of artwork for the current song, its album, or its artist.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct MediaItemRow: View {
    let item: FileInfo
    let librarySongs: [FileInfo]
    @EnvironmentObject private var playbackStore: PlaybackStore
    @State private var visualOverride: VisualMetadataOverride? = nil

    private var displayName: String {
        visualOverride?.title ?? item.displayName
    }

    private var displayArtist: String {
        visualOverride?.artist ?? item.author ?? ""
    }

    @AppStorage(PlaybackIndicatorScope.key) private var indicatorScopes = PlaybackIndicatorScope.all

    private var showsNowPlayingVisualizer: Bool {
        indicatorScopes & PlaybackIndicatorScope.songs.rawValue != 0 && item.fileType == .music && playbackStore.nowPlaying?.id == item.id
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            artworkThumbnail

            VStack(alignment: .leading, spacing: 4) {
                Text(displayName)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if HomeServerIdentity.id(item.id) != nil || (!item.isDirectory && !displayArtist.isEmpty && !(item.fileType == .video && VideoFilePreferences.load(item.id).isMovie(durationMs: item.durationMs))) {
                    Text(displayArtist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onAppear(perform: loadOverride)
        .onReceive(NotificationCenter.default.publisher(for: .medioVisualMetadataOverridesDidChange)) { notification in
            guard let changedPath = notification.userInfo?["path"] as? String else {
                loadOverride()
                return
            }
            if changedPath == item.id {
                loadOverride()
            }
        }
    }

    private func loadOverride() {
        visualOverride = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: item.id)
    }

    @ViewBuilder
    private var artworkThumbnail: some View {
        if MedioShadowFolder.isFavorites(item.id) {
            FavoriteFolderArtworkView()
        } else if item.isDirectory {
            FolderArtworkView(path: item.id, librarySongs: librarySongs)
        } else if showsNowPlayingVisualizer {
            LivePlaybackArtwork(
                isPlaying: playbackStore.isPlaying,
                spectrum: playbackStore.spectrum
            )
        } else if item.fileType == .music || item.fileType == .video {
            SongArtworkView(path: item.id, fallbackSystemImage: item.fileType == .video ? (item.isMoviePresentation ? "film" : "play.rectangle") : "music.note")
        } else {
            Image(systemName: item.fileType == .lyrics ? "doc.text.fill" : "doc")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(item.fileType == .lyrics ? Color.orange : Color.secondary)
                .frame(width: 44, height: 44)
                .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

struct FavoriteFolderArtworkView: View {
    var size: CGFloat = 44
    var body: some View {
        FavoriteSymbolView(selected: true)
            .font(.system(size: size * 0.5, weight: .bold))
            .foregroundStyle(.yellow)
        .frame(width: size, height: size)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(.systemGray5)))
    }
}

struct FavoritePriorityArtworkView: View {
    var size: CGFloat = 44

    var body: some View {
        FavoriteSymbolView(selected: true)
            .font(.system(size: max(17, size * 0.5), weight: .bold))
            .foregroundStyle(.yellow)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(.systemGray5)))
    }
}

/// Core Animation moves only the overflowing label. Playback ticks do not restart it.
struct MarqueeSongTitle: UIViewRepresentable {
    let text: String
    var textStyle: UIFont.TextStyle = .title3
    var color: UIColor = .white
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    func makeUIView(context: Context) -> SongMarqueeLabel { SongMarqueeLabel() }
    func updateUIView(_ view: SongMarqueeLabel, context: Context) {
        let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: textStyle).pointSize, weight: .semibold)
        view.configure(text: text, font: font, color: color, moving: !reduceMotion && !voiceOver && scenePhase == .active)
    }
}

final class SongMarqueeLabel: UIView {
    private let track = UIView()
    private let first = UILabel(), second = UILabel()
    private var moving = false
    private var animationKey = ""
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isAccessibilityElement = true
        addSubview(track); track.addSubview(first); track.addSubview(second)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(text: String, font: UIFont, color: UIColor, moving: Bool) {
        guard first.text != text || first.font != font || first.textColor != color || self.moving != moving else { return }
        for label in [first, second] { label.text = text; label.font = font; label.textColor = color; label.numberOfLines = 1 }
        accessibilityLabel = text
        self.moving = moving
        animationKey = ""
        invalidateIntrinsicContentSize(); setNeedsLayout()
    }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: first.font.lineHeight * 1.15) }
    override func didMoveToWindow() { super.didMoveToWindow(); animationKey = ""; setNeedsLayout() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = first.intrinsicContentSize.width
        let active = width > bounds.width + 1 && bounds.width > 0 && moving && window != nil
        let key = "\(bounds.size)/\(width)/\(active)"
        guard key != animationKey else { return }
        animationKey = key
        track.layer.removeAnimation(forKey: "marquee")
        track.frame = bounds
        first.lineBreakMode = active ? .byClipping : .byTruncatingTail
        first.frame = CGRect(x: 0, y: 0, width: active ? width : bounds.width, height: bounds.height)
        second.isHidden = !active
        guard active else { layer.mask = nil; return }
        let distance = width + 36
        second.frame = CGRect(x: distance, y: 0, width: width, height: bounds.height)
        let fade = CAGradientLayer()
        fade.frame = bounds
        fade.colors = [UIColor.white.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor]
        fade.locations = [0, 0.94, 1]; fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
        let duration = Double(distance / 28) + 2
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, 0, -distance]
        animation.keyTimes = [0, NSNumber(value: 2 / duration), 1]
        animation.duration = duration; animation.repeatCount = .infinity
        animation.calculationMode = .linear
        track.layer.add(animation, forKey: "marquee")
    }
}

/// A small leaf observes playback time, keeping the native tab accessory lightweight.
struct MiniPlaybackProgress: View {
    @ObservedObject var clock: PlaybackClock
    private var fraction: Double {
        guard let duration = clock.value.durationMs, duration > 0 else { return 0 }
        return min(1, max(0, Double(clock.value.positionMs) / Double(duration)))
    }
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.16))
                Capsule().fill(Color.primary).frame(width: geometry.size.width * fraction)
            }
        }.frame(height: 3).allowsHitTesting(false)
            .accessibilityLabel("Playback Progress").accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
            .accessibilityIdentifier("mini_player_progress")
    }
}

struct FavoriteSymbolView: View {
    var selected = false
    @AppStorage(FavoriteSymbolStyle.storageKey) private var style = FavoriteSymbolStyle.like
    var body: some View { Image(systemName: style.symbol(selected: selected)) }
}

/// Preserve the complete source artwork, including portrait and landscape covers.
struct MediaCoverArtwork: View {
    let image: UIImage
    var contentMode: ContentMode = .fit

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: contentMode)
    }
}

struct SongArtworkView: View {
    let path: String
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 6
    var fallbackSystemImage: String = "music.note"
    var artworkCache: ArtworkCache = .shared
    @State private var visualOverride: VisualMetadataOverride? = nil
    @State private var loadedCustomArtwork: UIImage?
    @State private var cachedArtwork: UIImage?
    @State private var loadedPath: String?

    private var customArtwork: UIImage? {
        loadedPath == path ? loadedCustomArtwork : nil
    }

    var body: some View {
        Group {
            if let img = customArtwork {
                MediaCoverArtwork(image: img, contentMode: .fill)
            } else if let remote = RemoteMediaIdentity(path) {
                RemoteCover(serverID: remote.serverID, coverID: remote.coverID ?? RemoteDownloadMetadata.shared.record(path)?.song.coverID, size: size,
                            cornerRadius: cornerRadius, fallbackTitle: "", fallbackSystemImage: fallbackSystemImage)
            } else if HomeServerIdentity.id(path) != nil {
                Image(systemName: "server.rack").resizable().scaledToFit()
                    .padding(size * 0.12).foregroundStyle(.blue)
            } else if path == CollectionStore.savedID {
                Image(systemName: "bookmark.fill").resizable().scaledToFit().padding(size * 0.18).foregroundStyle(.primary)
            } else if path.hasPrefix("medio://playlist/") {
                PlaylistArtwork(id: path, size: size)
            } else if loadedPath == path, let img = cachedArtwork {
                MediaCoverArtwork(image: img, contentMode: .fill)
            } else {
                Image(systemName: fallbackSystemImage)
                    .font(.system(size: max(14, size * 0.32), weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .background(RoundedRectangle(cornerRadius: cornerRadius).fill(RemoteMediaIdentity(path) != nil || RemoteDownloadMetadata.shared.record(path) != nil ? Color.black : Color(.systemGray5)))
        .task(id: path) {
            loadOverride()
            cachedArtwork = artworkCache.image(for: path)
            loadedPath = path
        }
        .onReceive(NotificationCenter.default.publisher(for: .medioArtworkCacheDidChange)) { notification in
            guard notification.userInfo?["path"] == nil || notification.userInfo?["path"] as? String == path else { return }
            cachedArtwork = artworkCache.image(for: path)
            loadedPath = path
        }
        .onReceive(NotificationCenter.default.publisher(for: .medioVisualMetadataOverridesDidChange)) { notification in
            guard let changedPath = notification.userInfo?["path"] as? String else {
                loadOverride()
                return
            }
            if changedPath == path {
                loadOverride()
            }
        }
    }

    private func loadOverride() {
        visualOverride = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: path)
        loadedCustomArtwork = VisualArtworkOverrideStore.image(at: visualOverride?.coverArtworkPath)
    }
}

struct FolderArtworkView: View {
    let path: String
    let librarySongs: [FileInfo]
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 6
    var artworkCache: ArtworkCache = .shared
    @State private var visualOverride: VisualMetadataOverride? = nil
    @State private var loadedCustomArtwork: UIImage?
    @State private var artworkRevision = 0

    private var customArtwork: UIImage? {
        loadedCustomArtwork
    }

    private var folderTint: Color {
        if let rgba = visualOverride?.folderColorRgba {
            return Color(uiColor: UIColor(hexRGBA: rgba).withAlphaComponent(1))
        }
        return .blue
    }

    var body: some View {
        Group {
            if HomeServerIdentity.id(path) != nil {
                Image(systemName: "server.rack").resizable().scaledToFit()
                    .padding(size * 0.12).foregroundStyle(.blue)
            } else if path == CollectionStore.savedID {
                Image(systemName: "bookmark.fill").resizable().scaledToFit().padding(size * 0.18).foregroundStyle(.primary)
            } else if path.hasPrefix("medio://playlist/") {
                PlaylistArtwork(id: path, size: size)
            } else if let img = customArtwork {
                Image(uiImage: img)
                    .interpolation(.high)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                let _ = artworkRevision
                let previews = artworkCache.folderPreviews(for: path, librarySongs: librarySongs)
                if previews.isEmpty {
                    FolderPocketArtwork(images: [], tint: folderTint)
                } else {
                    FolderPocketArtwork(images: previews.map(\.image), tint: folderTint, nestedIndices: Set(previews.indices.filter { previews[$0].nested }))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .background(Color.clear)
        .onAppear(perform: loadOverride)
        .onReceive(NotificationCenter.default.publisher(for: .medioArtworkCacheDidChange)) { notification in
            let folders = notification.userInfo?["folders"] as? [String] ?? []
            if notification.userInfo?["path"] == nil || folders.contains(URL(fileURLWithPath: path).standardizedFileURL.path) {
                artworkRevision &+= 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .medioVisualMetadataOverridesDidChange)) { notification in
            guard let changedPath = notification.userInfo?["path"] as? String else {
                loadOverride()
                return
            }
            if changedPath == path {
                loadOverride()
            }
        }
    }

    private func loadOverride() {
        visualOverride = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: path)
        loadedCustomArtwork = VisualArtworkOverrideStore.image(at: visualOverride?.coverArtworkPath)
    }
}

struct AlbumRow: View {
    let album: ShadowAlbum
    @EnvironmentObject private var playbackStore: PlaybackStore
    @AppStorage(PlaybackIndicatorScope.key) private var indicatorScopes = PlaybackIndicatorScope.all

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if indicatorScopes & PlaybackIndicatorScope.albums.rawValue != 0,
               album.songs.contains(where: { $0.id == playbackStore.nowPlaying?.id }) {
                LivePlaybackArtwork(isPlaying: playbackStore.isPlaying, spectrum: playbackStore.spectrum)
            } else if let firstSong = album.songs.first {
                SongArtworkView(path: firstSong.id)
            } else {
                Image(systemName: "square.stack")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: 6))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(localizedMediaPlaceholder(album.name))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(String(localized: "\(album.songs.count) songs"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct ArtistRow: View {
    let artist: ShadowArtist
    @EnvironmentObject private var playbackStore: PlaybackStore
    @AppStorage(PlaybackIndicatorScope.key) private var indicatorScopes = PlaybackIndicatorScope.all
    var canFetchProfileImage = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if indicatorScopes & PlaybackIndicatorScope.artists.rawValue != 0,
               artist.songs.contains(where: { $0.id == playbackStore.nowPlaying?.id }) {
                LivePlaybackArtwork(isPlaying: playbackStore.isPlaying, spectrum: playbackStore.spectrum)
            } else {
                ArtistProfileArtworkView(artistName: artist.name, canFetchOnline: canFetchProfileImage)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(localizedMediaPlaceholder(artist.name))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(String(localized: "\(artist.songs.count) songs"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct ArtistProfileArtworkView: View {
    let artistName: String
    var canFetchOnline = false
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 6

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: max(16, size * 0.38), weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(Color(.systemGray5), in: Circle())
        .clipShape(Circle())
        .task(id: "\(artistName)|\(canFetchOnline)") {
            await fetchOnlineImageIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .medioArtistProfileImagesDidChange)) { notification in
            guard let changedKey = notification.userInfo?["artistKey"] as? String else {
                Task { await reloadImage() }
                return
            }
            if changedKey == UserDefaultsArtistProfileRepository.storageKey(for: artistName) {
                Task { await reloadImage() }
            }
        }
    }

    private func reloadImage() async {
        image = await ArtistProfileImageLoader.shared.image(for: artistName, canFetchOnline: false)
    }

    @MainActor
    private func fetchOnlineImageIfNeeded() async {
        await reloadImage()
        let hasCachedImage = image != nil
        ArtistProfileDebugLog.write("artwork view artist='\(artistName)' canFetchOnline=\(canFetchOnline) cached=\(hasCachedImage)")
        guard canFetchOnline else {
            ArtistProfileDebugLog.write("artwork view artist='\(artistName)' did-not-fetch reason=internet-disabled")
            return
        }
        guard ArtistProfileLookupPolicy.canFetchOnlineImage(for: artistName) else {
            ArtistProfileDebugLog.write("artwork view artist='\(artistName)' did-not-fetch reason=unknown-artist")
            return
        }
        guard image == nil else {
            ArtistProfileDebugLog.write("artwork view artist='\(artistName)' did-not-fetch reason=cached")
            return
        }
        guard let fetchedImage = await ArtistProfileImageLoader.shared.image(for: artistName, canFetchOnline: canFetchOnline),
              !Task.isCancelled else { return }
        image = fetchedImage
    }
}

/// Localize only Medio's placeholder names; user metadata remains verbatim.
func localizedMediaPlaceholder(_ value: String) -> String {
    switch value {
    case "Unknown Artist": return String(localized: "Unknown Artist")
    case "Unknown Album": return String(localized: "Unknown Album")
    default: return value
    }
}

/// Album-sized artwork that scales to its grid column instead of using phone row dimensions.
struct TabletMediaCard: View {
    let path: String?
    let title: String
    let subtitle: String
    var symbol = "music.note"
    var folder = false
    @EnvironmentObject private var container: AppContainer
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GeometryReader { geometry in
                Group {
                    if let path, folder {
                        FolderArtworkView(path: path, librarySongs: container.libraryStore.librarySongs, size: geometry.size.width, cornerRadius: 16)
                    } else if let path {
                        SongArtworkView(path: path, size: geometry.size.width, cornerRadius: 16, fallbackSystemImage: symbol)
                    } else {
                        RoundedRectangle(cornerRadius: 16).fill(Color.accentColor.opacity(0.10))
                            .overlay(Image(systemName: symbol).font(.system(size: 48, weight: .light)).foregroundStyle(Color.accentColor))
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.08), radius: 10, x: 0, y: 5)
            }
            .aspectRatio(1, contentMode: .fit)
            VStack(alignment: .leading, spacing: 4) {
                if folder { Text(title).font(.headline).lineLimit(2) }
                else { Text(title).font(.headline).lineLimit(2) }
                if !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(.primary)
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .hoverEffect(.highlight)
    }
}

/// Fixed offsets keep the arrangement stable as cells are reused.
/// Exact paths from Resources/Icons/folder-split.svg; the cut follows the user's guide.
private struct SplitFolderShape: Shape {
    var front: Bool
    func path(in rect: CGRect) -> Path {
        var p = Path()
        if front {
            p.move(to: CGPoint(x: 113.455, y: 622.907))
            p.addLine(to: CGPoint(x: 500.654, y: 622.907))
            p.addCurve(to: CGPoint(x: 564.913, y: 553.605), control1: CGPoint(x: 541.507, y: 622.907), control2: CGPoint(x: 564.913, y: 599.3))
            p.addLine(to: CGPoint(x: 564.913, y: 327.462))
            p.addLine(to: CGPoint(x: 43.57, y: 327.462))
            p.addLine(to: CGPoint(x: 43.57, y: 553.605))
            p.addCurve(to: CGPoint(x: 113.455, y: 622.907), control1: CGPoint(x: 43.57, y: 599.502), control2: CGPoint(x: 67.17, y: 622.907))
            p.closeSubpath()
        } else {
            p.move(to: CGPoint(x: 564.913, y: 327.462))
            p.addLine(to: CGPoint(x: 564.913, y: 315.548))
            p.addCurve(to: CGPoint(x: 495.027, y: 246.439), control1: CGPoint(x: 564.913, y: 269.854), control2: CGPoint(x: 541.312, y: 246.439))
            p.addLine(to: CGPoint(x: 262.691, y: 246.439))
            p.addCurve(to: CGPoint(x: 224.476, y: 232.629), control1: CGPoint(x: 245.767, y: 246.439), control2: CGPoint(x: 236.512, y: 242.911))
            p.addLine(to: CGPoint(x: 211.009, y: 221.009))
            p.addCurve(to: CGPoint(x: 161.684, y: 203.865), control1: CGPoint(x: 195.74, y: 207.689), control2: CGPoint(x: 184.656, y: 203.865))
            p.addLine(to: CGPoint(x: 104.689, y: 203.865))
            p.addCurve(to: CGPoint(x: 43.57, y: 269.436), control1: CGPoint(x: 65.553, y: 203.865), control2: CGPoint(x: 43.57, y: 225.562))
            p.addLine(to: CGPoint(x: 43.57, y: 327.462))
            p.addLine(to: CGPoint(x: 82.871, y: 327.462))
            p.addLine(to: CGPoint(x: 82.871, y: 316.971))
            p.addCurve(to: CGPoint(x: 111.516, y: 292.862), control1: CGPoint(x: 82.871, y: 302.358), control2: CGPoint(x: 92.921, y: 292.862))
            p.addLine(to: CGPoint(x: 496.387, y: 292.862))
            p.addCurve(to: CGPoint(x: 524.938, y: 316.971), control1: CGPoint(x: 514.889, y: 292.862), control2: CGPoint(x: 524.938, y: 302.358))
            p.addLine(to: CGPoint(x: 524.938, y: 327.462))
            p.closeSubpath()
        }
        return p.applying(CGAffineTransform(translationX: -43.57, y: -152.7145))
            .applying(CGAffineTransform(scaleX: rect.width / 521.343, y: rect.height / 521.343))
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}

private struct FolderPocketArtwork: View {
    let images: [UIImage]
    let tint: Color
    var nestedIndices: Set<Int> = []
    var body: some View {
        GeometryReader { geometry in
            let side = geometry.size.width
            ZStack {
                SplitFolderShape(front: false).fill(tint.opacity(0.78))
                ForEach(Array(images.prefix(3).enumerated()).reversed(), id: \.offset) { index, image in
                    let width = side * (index == 0 ? 0.69 : index == 1 ? 0.61 : 0.49)
                    Group {
                        if nestedIndices.contains(index) {
                            AnyView(FolderPocketArtwork(images: [image], tint: tint))
                        } else { AnyView(Image(uiImage: image).resizable().scaledToFill()) }
                    }
                        .frame(width: width, height: width)
                        .clipShape(RoundedRectangle(cornerRadius: side * 0.045))
                        .shadow(color: .black.opacity(0.35), radius: side * 0.035, y: side * 0.015)
                        .rotationEffect(.degrees(images.count == 1 ? 0 : index == 0 ? -8 : index == 1 ? 12 : -17))
                        .offset(x: images.count == 1 ? 0 : side * (index == 0 ? -0.055 : index == 1 ? 0.09 : -0.17), y: -side * 0.075)
                }
                SplitFolderShape(front: true).fill(tint)
            }
            .frame(width: side, height: side)
            .clipped()
        }
        .accessibilityHidden(true)
    }
}

extension View {
    @ViewBuilder func medioArtworkListBackground() -> some View {
        if #available(iOS 16, *) { self.scrollContentBackground(.hidden) } else { self }
    }
}

/// Only the visible playing thumbnail observes the fast spectrum stream.
struct LivePlaybackArtwork: View {
    let isPlaying: Bool
    @ObservedObject var spectrum: PlaybackSpectrum
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 6
    var body: some View {
        NowPlayingAudioVisualizerArtwork(isPlaying: isPlaying, levels: spectrum.levels, size: size, cornerRadius: cornerRadius)
    }
}

private struct MedioTopFadeModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *), dynamicTypeSize.isAccessibilitySize {
            content.toolbarBackground(Color(uiColor: .systemBackground), for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else if #available(iOS 26, *) {
            content.toolbarBackground(.hidden, for: .navigationBar).scrollEdgeEffectHidden(true, for: .top)
        } else if #available(iOS 16, *) {
            content.toolbarBackground(.hidden, for: .navigationBar)
        } else { content }
    }
}

extension View {
    func medioTopFade() -> some View { modifier(MedioTopFadeModifier()) }
}

/// Three cards positioned inside a bounded square, like a small pile of records.
struct AlbumStackArtwork: View {
    let paths: [String]
    var size: CGFloat = 180
    var body: some View {
        ZStack {
            if paths.isEmpty {
                Image(systemName: "square.stack.fill").resizable().scaledToFit().padding(size * 0.2)
            } else {
                ForEach(Array(paths.prefix(3).enumerated()), id: \.offset) { index, path in
                    let fraction: CGFloat = index == 0 ? 0.76 : index == 1 ? 0.65 : 0.61
                    SongArtworkView(path: path, size: size * fraction, cornerRadius: max(2, size * 0.035))
                        .overlay(RoundedRectangle(cornerRadius: max(2, size * 0.035)).stroke(.white.opacity(0.18), lineWidth: 0.6))
                        .shadow(color: .black.opacity(index == 0 ? 0.2 : 0.38), radius: size * 0.025, x: size * 0.008, y: size * 0.018)
                        .rotationEffect(.degrees(index == 0 ? -3 : index == 1 ? -11 : 13))
                        .offset(x: size * (index == 0 ? -0.015 : index == 1 ? -0.045 : 0.12),
                                y: size * (index == 0 ? 0.025 : index == 1 ? 0.065 : -0.09))
                }
            }
        }.frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct SearchMetadataFilterActions: View {
    let selected: Set<String>
    let toggle: (String) -> Void
    let clear: () -> Void

    var body: some View {
        ForEach(SmartLibrarySearch.phrases, id: \.self) { phrase in
            let title = Bundle.main.localizedString(forKey: phrase, value: phrase, table: nil)
            Button { toggle(phrase) } label: {
                HStack {
                    Text(title)
                    if selected.contains(phrase) { Image(systemName: "checkmark") }
                }
            }
            .accessibilityValue(selected.contains(phrase) ? String(localized: "On") : String(localized: "Off"))
            .accessibilityIdentifier("search_filter_" + phrase.replacingOccurrences(of: " ", with: "_"))
        }
        if !selected.isEmpty { Button("Clear", systemImage: "xmark.circle", action: clear) }
    }
}

/// A visible scope bar is shared by global and collection searches; each caller
/// supplies only the result types that make sense in its current collection.
struct SearchScopeChips: View {
    @Binding var scope: SearchContentScope
    let scopes: [SearchContentScope]
    var sort: Binding<SearchResultSort>? = nil
    var query = ""
    var activeFilters: Set<String> = []
    var onToggleFilter: ((String) -> Void)? = nil
    var onClearFilters: (() -> Void)? = nil
    var defaultSortTitle: String = String(localized: "Relevance")
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .center, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                Menu {
                    Picker("Search Filters", selection: $scope) {
                        ForEach(scopes) { option in Text(option.title).tag(option) }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(scope.title).font(.headline).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.down").font(.system(size: 18, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 18).padding(.vertical, 8).frame(minHeight: 44)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .background(Color.primary, in: Capsule())
                }
                .accessibilityLabel("Search Filters")
                .accessibilityValue(scope.title)
                .accessibilityIdentifier("search_scope_menu")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(scopes) { option in
                            Button { scope = option } label: {
                                Label(option.title, systemImage: option.symbol)
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .frame(minHeight: 44)
                                    .foregroundStyle(scope == option ? Color(uiColor: .systemBackground) : .primary)
                                    .background(scope == option ? Color.primary : Color.secondary.opacity(0.1), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.title)
                            .accessibilityAddTraits(scope == option ? .isSelected : [])
                            .accessibilityIdentifier("search_scope_" + option.rawValue)
                        }
                    }.padding(.vertical, 2)
                }
            }
            if scope != .lyrics, let onToggleFilter, let onClearFilters {
                Menu {
                    SearchMetadataFilterActions(selected: activeFilters, toggle: onToggleFilter, clear: onClearFilters)
                } label: {
                    Image(systemName: "line.3.horizontal.decrease").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(activeFilters.isEmpty ? Color.primary : Color.accentColor)
                        .background(activeFilters.isEmpty ? Color.secondary.opacity(0.1) : Color.accentColor.opacity(0.12), in: Circle())
                }
                .accessibilityLabel("Search Filters")
                .accessibilityIdentifier("search_metadata_filters")
            }
            if let sort {
                Menu {
                    Picker("Sort", selection: sort) {
                        ForEach(SearchResultSort.allCases) { option in
                            Text(option == .relevance ? defaultSortTitle : option.title).tag(option)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(Color.secondary.opacity(0.1), in: Circle())
                }
                .accessibilityLabel("Sort")
                .accessibilityValue(sort.wrappedValue == .relevance ? defaultSortTitle : sort.wrappedValue.title)
                .accessibilityIdentifier("search_sort")
            }
        }
        if scope != .lyrics && !activeFilters.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SmartLibrarySearch.phrases.filter { activeFilters.contains($0) }, id: \.self) { filter in
                        let title = Bundle.main.localizedString(forKey: filter, value: filter, table: nil)
                        Button { onToggleFilter?(filter) } label: {
                            Label(title, systemImage: "xmark.circle.fill")
                                .font(.subheadline).padding(.horizontal, 12).padding(.vertical, 8)
                                .frame(minHeight: 44)
                                .background(Color.secondary.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Remove") + ": " + title)
                        .accessibilityIdentifier("search_remove_filter_" + filter.replacingOccurrences(of: " ", with: "_"))
                    }
                }
            }
            .accessibilityIdentifier("search_active_filters")
        }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color(uiColor: .systemBackground))
    }
}

/// A lyric result exposes the actual matching line, including in collection searches.
struct SearchLyricSnippet: View {
    let match: LyricSearchMatch
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Lyrics", systemImage: "quote.bubble").font(.caption2.weight(.semibold))
                    excerpt
                }
            } else {
                HStack(alignment: .top, spacing: 6) {
                    Label("Lyrics", systemImage: "quote.bubble").font(.caption2.weight(.semibold))
                    excerpt
                }
            }
        }.foregroundStyle(.secondary)
    }
    private var excerpt: some View {
        Text(highlighted).font(.caption).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }
    private var highlighted: AttributedString {
        var value = AttributedString(match.line)
        if !match.query.isEmpty, let range = value.range(of: match.query, options: [.caseInsensitive, .diacriticInsensitive]) {
            value[range].font = .caption.bold()
            value[range].foregroundColor = .primary
        }
        return value
    }
}
