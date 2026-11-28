import SwiftUI
@preconcurrency import UIKit
import ImageIO

@MainActor
final class RemoteArtworkMemory: NSObject {
    static let shared = RemoteArtworkMemory()

    private struct Key: Hashable, Sendable {
        let serverID: UUID
        let coverID: String
        let pixels: Int
        var cacheKey: NSString { "\(serverID.uuidString)/\(pixels)/\(coverID)" as NSString }
    }
    private struct Request {
        let key: Key
        let generation: Int
        var waiters: [UUID: CheckedContinuation<UIImage?, Never>]
    }

    private let cache = NSCache<NSString, UIImage>()
    private var requests: [UUID: Request] = [:]
    private var lookup: [Key: UUID] = [:]
    private var queue: [UUID] = []
    private var active: [UUID: Task<Void, Never>] = [:]
    private var misses: [Key: Date] = [:]
    private var generation = 0

    override init() {
        super.init()
        cache.countLimit = 72
        cache.totalCostLimit = 24 * 1_024 * 1_024
        NotificationCenter.default.addObserver(self, selector: #selector(memoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    /// Configuration changes cancel old credentials and prevent stale covers entering the cache.
    func clear() {
        generation &+= 1
        cache.removeAllObjects()
        misses.removeAll()
        for task in active.values { task.cancel() }
        for request in requests.values {
            for waiter in request.waiters.values { waiter.resume(returning: nil) }
        }
        requests.removeAll()
        lookup.removeAll()
        queue.removeAll()
        // Cancelled tasks keep their slots until completion, bounding work during rapid changes.
    }

    @objc private func memoryWarning() { clear() }

    func image(serverID: UUID, coverID: String, pixelSize: Int = 320) async -> UIImage? {
        guard !Task.isCancelled, !coverID.isEmpty else { return nil }
        let key = Key(serverID: serverID, coverID: coverID, pixels: Self.thumbnailSize(pixelSize))
        if let image = cache.object(forKey: key.cacheKey) { return image }
        if let previous = misses[key], Date().timeIntervalSince(previous) < 20 { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if let id = lookup[key], var request = requests[id] {
                    request.waiters[waiterID] = continuation
                    requests[id] = request
                } else {
                    let id = UUID()
                    requests[id] = Request(key: key, generation: generation, waiters: [waiterID: continuation])
                    lookup[key] = id
                    queue.append(id)
                }
                startPending()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(waiterID: waiterID, key: key) }
        }
    }

    private func cancel(waiterID: UUID, key: Key) {
        guard let id = lookup[key], var request = requests[id], let waiter = request.waiters.removeValue(forKey: waiterID) else { return }
        waiter.resume(returning: nil)
        if request.waiters.isEmpty {
            requests[id] = nil
            lookup[key] = nil
            queue.removeAll { $0 == id }
            active[id]?.cancel()
        } else { requests[id] = request }
    }

    private func startPending() {
        let limit = MediaBackgroundPolicy.isRestricted || UIApplication.shared.applicationState != .active ? 1 : 3
        while active.count < limit, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let request = requests[id] else { continue }
            active[id] = Task { [weak self] in
                guard let self else { return }
                let image = await self.fetch(request.key)
                self.finish(id: id, image: image, cancelled: Task.isCancelled)
            }
        }
    }

    private func fetch(_ key: Key) async -> UIImage? {
        let data: Data
        if let saved = try? Data(contentsOf: RemoteDownloadMetadata.artworkURL(serverID: key.serverID, coverID: key.coverID)) { data = saved }
        else {
        guard let connection = try? ExternalSourceStore.shared.connection(key.serverID),
              let received = try? await OpenSubsonicClient.shared.data("getCoverArt", connection: connection,
                  parameters: [.init(name: "id", value: key.coverID), .init(name: "size", value: String(key.pixels))], maximumBytes: 2_097_152),
              !Task.isCancelled else { return nil }
        data = received
        }
        return await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: key.pixels,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { return nil as UIImage? }
            return UIImage(cgImage: thumbnail)
        }.value
    }

    private func finish(id: UUID, image: UIImage?, cancelled: Bool) {
        active[id] = nil
        defer { startPending() }
        guard let request = requests.removeValue(forKey: id) else { return }
        if lookup[request.key] == id { lookup[request.key] = nil }
        let current = request.generation == generation && !cancelled
        if current, let image {
            cache.setObject(image, forKey: request.key.cacheKey, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
        } else if current, OnlineAccessStore.shared.masterEnabled {
            if misses.count >= 128, let oldest = misses.min(by: { $0.value < $1.value })?.key { misses[oldest] = nil }
            misses[request.key] = Date()
        }
        for waiter in request.waiters.values { waiter.resume(returning: current ? image : nil) }
    }

    nonisolated static func thumbnailSize(_ pixels: Int) -> Int {
        [160, 320, 640, 1024, 1536].first { $0 >= pixels } ?? 1536
    }
}

enum RemoteArtworkShape: Equatable, Sendable { case rounded, circle }

enum RemoteArtworkPalette {
    /// Stable across launches, with no catalog-sized palette index or artwork analysis.
    static func colors(for seed: String) -> [Color] {
        let palettes: [[Color]] = [
            [Color(red: 0.34, green: 0.40, blue: 0.68), Color(red: 0.12, green: 0.17, blue: 0.32)],
            [Color(red: 0.43, green: 0.33, blue: 0.56), Color(red: 0.22, green: 0.13, blue: 0.29)],
            [Color(red: 0.32, green: 0.53, blue: 0.49), Color(red: 0.10, green: 0.25, blue: 0.24)],
            [Color(red: 0.65, green: 0.43, blue: 0.31), Color(red: 0.31, green: 0.18, blue: 0.18)],
            [Color(red: 0.55, green: 0.33, blue: 0.43), Color(red: 0.27, green: 0.12, blue: 0.22)],
            [Color(red: 0.44, green: 0.51, blue: 0.37), Color(red: 0.18, green: 0.26, blue: 0.17)]
        ]
        let hash = seed.utf8.prefix(256).reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return palettes[Int(hash % UInt64(palettes.count))]
    }
}

private struct RemoteArtworkMask: Shape {
    var style: RemoteArtworkShape
    var cornerRadius: CGFloat
    func path(in rect: CGRect) -> Path {
        style == .circle ? Circle().path(in: rect) : RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: rect)
    }
}

/// An adaptive square for album grids and heroes. Use `pixelSize: 640` for a large hero.
struct RemoteArtworkTile: View {
    let serverID: UUID
    let coverID: String?
    var title = ""
    var shape: RemoteArtworkShape = .rounded
    var cornerRadius: CGFloat = 12
    var pixelSize = 640
    var fallbackSystemImage: String? = nil
    @ObservedObject private var sources = ExternalSourceStore.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @State private var image: UIImage?
    @State private var artworkRevision = UUID()
    @ObservedObject private var availability = RemoteServerAvailability.shared
    private var seed: String { serverID.uuidString + "/" + (coverID ?? title) }
    private var mask: RemoteArtworkMask { RemoteArtworkMask(style: shape, cornerRadius: cornerRadius) }
    private var requestID: String { seed + "/\(pixelSize)/\(sources.revision)/\(online.masterEnabled)/\(availability.disconnected.contains(serverID))/\(artworkRevision)" }

    var body: some View {
        Rectangle()
            .fill(Color.black)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    if let image {
                        Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    } else {
                        ZStack {
                            Image(systemName: fallbackSystemImage ?? (shape == .circle ? "person.fill" : "music.note"))
                                .font(.system(size: max(18, min(88, geometry.size.width * 0.29)), weight: .medium))
                                .foregroundStyle(.white.opacity(0.76))
                        }.frame(width: geometry.size.width, height: geometry.size.height)
                    }
                }
            }
            .clipShape(mask)
            .overlay(mask.stroke(.white.opacity(0.06), lineWidth: 0.5))
            .accessibilityHidden(true)
            .onReceive(NotificationCenter.default.publisher(for: .medioArtworkCacheDidChange)) { notification in
                guard let path = notification.userInfo?["path"] as? String else { artworkRevision = UUID(); return }
                let remote = RemoteMediaIdentity(path)
                let saved = RemoteDownloadMetadata.shared.record(path)
                if (remote?.serverID ?? saved?.serverID) == serverID,
                   (remote?.coverID ?? saved?.song.coverID) == coverID { artworkRevision = UUID() }
            }
            .task(id: requestID) {
                image = nil
                guard let coverID else { return }
                let savedCover = FileManager.default.fileExists(atPath: RemoteDownloadMetadata.artworkURL(serverID: serverID, coverID: coverID).path)
                if (!online.masterEnabled || availability.disconnected.contains(serverID)) && !savedCover { return }
                let loaded = await RemoteArtworkMemory.shared.image(serverID: serverID, coverID: coverID, pixelSize: pixelSize)
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }
}

/// A fixed-size cover for song rows; the two original initializer arguments remain valid.
struct RemoteCover: View {
    let serverID: UUID
    let coverID: String?
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 8
    var shape: RemoteArtworkShape = .rounded
    var fallbackTitle = ""
    var fallbackSystemImage: String? = nil
    @Environment(\.displayScale) private var displayScale
    var body: some View {
        RemoteArtworkTile(serverID: serverID, coverID: coverID, title: fallbackTitle, shape: shape,
                          cornerRadius: cornerRadius, pixelSize: Int(min(640, max(160, size * displayScale))), fallbackSystemImage: fallbackSystemImage)
            .frame(width: size, height: size)
    }
}
