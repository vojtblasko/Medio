import Foundation
import Combine
import AVFoundation
import UIKit
import MediaPlayer

// MARK: - Protocols used by AppContainer and elsewhere
@MainActor
protocol NowPlayingService {
    func updateNowPlaying(item: MediaItem?, playback: PlaybackState)
    func updateNowPlaying(item: MediaItem?, playback: PlaybackState, queueCount: Int)
}

extension NowPlayingService {
    func updateNowPlaying(item: MediaItem?, playback: PlaybackState, queueCount: Int) {
        updateNowPlaying(item: item, playback: playback)
    }
}

@MainActor
protocol RemoteCommandsService {
    func connect(playbackService: PlaybackService, playbackStore: PlaybackStore)
    func disconnect()
}

@MainActor
final class NowPlayingViewModel: ObservableObject {
    @Published private(set) var item: MediaItem? = nil
    @Published private(set) var playback: PlaybackState = PlaybackState()
    @Published var artwork: UIImage? = nil
    @Published private(set) var artworkBackgroundColors: [UIColor] = []
    @Published private(set) var lyricsText: String? = nil
    @Published private(set) var lyricsLoading = false
    @Published private(set) var lyricsLookupError: String?
    @Published private(set) var lyricsLines: [String] = []
    @Published private(set) var activeLyricLineIndex: Int? = nil
    @Published private(set) var activeLyricLineProgress: CGFloat = 0

    private let playbackStore: PlaybackStore
    private let playbackService: PlaybackService
    private let lyricsRepository: LyricsRepository?
    private let internetLyrics: LRCLIBAttachmentService?
    private var cancellables: Set<AnyCancellable> = []
    private var lastStableItem: MediaItem? = nil
    private var currentArtworkPath: String? = nil
    private var artworkPaletteGeneration: Int = 0
    private var currentLyricsPath: String? = nil
    private var lyricsGeneration: Int = 0
    private var preparedLyrics: PreparedLyrics? = nil
    private var artworkLoadTask: Task<Void, Never>?
    private var artworkPaletteTask: Task<Void, Never>?
    private var lyricsLoadTask: Task<Void, Never>?
    private var automaticLookupActive = false
    private var serverLookupActive = false

    init(playbackStore: PlaybackStore, playbackService: PlaybackService, lyricsRepository: LyricsRepository? = nil, internetLyrics: LRCLIBAttachmentService? = nil) {
        self.playbackStore = playbackStore
        self.playbackService = playbackService
        self.lyricsRepository = lyricsRepository
        self.internetLyrics = internetLyrics
        if internetLyrics != nil {
            OnlineAccessStore.shared.$automaticLyricsEnabled.combineLatest(OnlineAccessStore.shared.$masterEnabled)
                .dropFirst().receive(on: DispatchQueue.main).sink { [weak self] automatic, internet in
                    guard let self else { return }
                    if internet && (automatic || self.item.flatMap({ RemoteMediaIdentity($0.id) }) != nil) && self.lyricsLines.isEmpty && !self.lyricsLoading { self.refreshLyrics() }
                    else if ((!automatic || !internet) && self.automaticLookupActive) || (!internet && self.serverLookupActive) {
                        self.lyricsLoadTask?.cancel(); self.lyricsGeneration &+= 1; self.lyricsLoading = false
                        self.automaticLookupActive = false
                        self.serverLookupActive = false
                    }
                }.store(in: &cancellables)
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in
                    guard let self, self.lyricsLines.isEmpty, !self.lyricsLoading,
                          OnlineAccessStore.shared.masterEnabled,
                          OnlineAccessStore.shared.automaticLyricsEnabled || self.item.flatMap({ RemoteMediaIdentity($0.id) }) != nil else { return }
                    self.refreshLyrics()
                }.store(in: &cancellables)
        }

        Publishers.CombineLatest3(playbackStore.$nowPlaying, playbackStore.$queue, playbackStore.$isPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newItem, queue, isPlaying in
                guard let self else { return }
                if let newItem {
                    self.lastStableItem = newItem
                    self.applyDisplayedItem(newItem)
                    return
                }
                if let lastStableItem = self.lastStableItem, (isPlaying || !queue.isEmpty) {
                    self.applyDisplayedItem(lastStableItem)
                    return
                }
                self.lastStableItem = nil
                self.applyDisplayedItem(nil)
            }
            .store(in: &cancellables)

        playbackStore.clock.$value
            .receive(on: DispatchQueue.main)
            .removeDuplicates()
            .sink { [weak self] in
                guard let self else { return }
                let durationChanged = self.playback.durationMs != $0.durationMs
                self.playback = $0
                self.updateLyricsForPlaybackPosition()
                if durationChanged, $0.durationMs != nil, self.internetLyrics != nil, self.item.flatMap({ RemoteMediaIdentity($0.id) }) != nil,
                   self.lyricsLines.isEmpty, !self.lyricsLoading, OnlineAccessStore.shared.automaticLyricsEnabled, OnlineAccessStore.shared.masterEnabled {
                    self.refreshLyrics()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .medioVisualMetadataOverridesDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let currentPath = self.item?.id else { return }
                guard let changedPath = notification.userInfo?["path"] as? String else {
                    self.syncFromStore(refreshArtwork: true)
                    return
                }
                if changedPath == currentPath {
                    self.syncFromStore(refreshArtwork: true)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .medioLyricsAvailabilityDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let path = self.item?.id else { return }
                if let changed = notification.userInfo?["path"] as? String {
                    let currentIdentity = RemoteMediaIdentity(path)?.lyricsIdentity ?? path
                    let changedIdentity = RemoteMediaIdentity(changed)?.lyricsIdentity ?? changed
                    guard changedIdentity == currentIdentity else { return }
                }
                // A resolver already rechecks assignments before committing its result.
                if !self.lyricsLoading { self.refreshLyrics() }
            }.store(in: &cancellables)
    }

    deinit {
        artworkLoadTask?.cancel()
        artworkPaletteTask?.cancel()
        lyricsLoadTask?.cancel()
    }

    private func applyDisplayedItem(_ newItem: MediaItem?, forceReload: Bool = false) {
        let oldID = item?.id
        let newID = newItem?.id
        if item != newItem { item = newItem }
        guard forceReload || oldID != newID else { return }
        loadArtwork()
        loadLyrics()
    }

    private func loadArtwork() {
        guard item?.id != currentArtworkPath || item == nil else { return }
        artworkLoadTask?.cancel()
        artworkLoadTask = nil
        artworkPaletteTask?.cancel()
        artworkPaletteTask = nil
        artworkPaletteGeneration += 1
        guard let item else {
            artwork = nil
            artworkBackgroundColors = []
            currentArtworkPath = nil
            return
        }
        currentArtworkPath = item.id
        artwork = nil
        artworkBackgroundColors = []
        let generation = artworkPaletteGeneration
        let path = item.id
        if let customPath = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: path)?.coverArtworkPath,
           let customImage = VisualArtworkOverrideStore.image(at: customPath) {
            setArtwork(customImage, for: path)
            return
        }
        artworkLoadTask = Task { [weak self] in
            let img = await ArtworkCache.extractArtwork(for: path)
            guard !Task.isCancelled, let self, self.currentArtworkPath == path,
                  self.artworkPaletteGeneration == generation else { return }
            self.artworkLoadTask = nil
            self.setArtwork(img, for: path)
        }
    }

    private func setArtwork(_ image: UIImage?, for path: String) {
        artworkPaletteTask?.cancel()
        artworkPaletteTask = nil
        artwork = image
        artworkPaletteGeneration += 1
        let generation = artworkPaletteGeneration
        guard let image else {
            artworkBackgroundColors = []
            return
        }
        artworkPaletteTask = Task { [weak self] in
            let colors = await Self.extractBackgroundColors(from: image)
            guard !Task.isCancelled, let self, self.currentArtworkPath == path,
                  self.artworkPaletteGeneration == generation else { return }
            self.artworkPaletteTask = nil
            self.artworkBackgroundColors = colors
        }
    }

    private func loadLyrics() {
        guard item?.id != currentLyricsPath || item == nil else { return }
        lyricsLoadTask?.cancel()
        lyricsLoadTask = nil
        currentLyricsPath = item?.id
        lyricsGeneration += 1
        let generation = lyricsGeneration
        lyricsText = nil
        lyricsLines = []
        activeLyricLineIndex = nil
        activeLyricLineProgress = 0
        preparedLyrics = nil
        lyricsLoading = false
        lyricsLookupError = nil
        automaticLookupActive = false
        serverLookupActive = false
        guard let item else { return }
        let lyricsRepository = lyricsRepository
        let internetLyrics = internetLyrics
        lyricsLoading = true
        lyricsLoadTask = Task { [weak self] in
            defer {
                if self?.lyricsGeneration == generation {
                    self?.automaticLookupActive = false
                    self?.serverLookupActive = false
                    self?.lyricsLoading = false
                    self?.lyricsLoadTask = nil
                }
            }
            var lookupItem = item
            lookupItem.durationMs = lookupItem.durationMs ?? self?.playback.durationMs
            let text: String?
            var lookupError: String?
            do {
                if let local = try await lyricsRepository?.loadLyrics(for: lookupItem) { text = local }
                else if let internetLyrics {
                    self?.automaticLookupActive = internetLyrics.automaticAllowed()
                    self?.serverLookupActive = RemoteMediaIdentity(item.id) != nil && internetLyrics.serverAllowed()
                    text = try await internetLyrics.resolveLyrics(for: lookupItem)
                } else { text = nil }
            } catch is CancellationError {
                return
            } catch {
                lookupError = (error as? LRCLIBError)?.localizedDescription
                AppLog.persistence.error("Lyrics could not be loaded: \(error.localizedDescription, privacy: .private)")
                text = nil
            }
            guard !Task.isCancelled, let self, self.currentLyricsPath == item.id,
                  self.lyricsGeneration == generation else { return }
            self.lyricsLoadTask = nil
            self.lyricsLoading = false
            self.lyricsLookupError = lookupError
            self.preparedLyrics = Self.prepareLyrics(from: text, for: item)
            self.lyricsLines = self.preparedLyrics?.lines ?? []
            self.lyricsText = self.preparedLyrics?.plainText
            self.updateLyricsForPlaybackPosition()
        }
    }

    private var captionDelayMs: Int {
        guard let item, item.isMoviePresentation else { return 0 }
        return Int((VideoFilePreferences.load(item.id).subtitleOffset ?? 0) * 1000)
    }
    private func updateLyricsForPlaybackPosition() {
        guard let preparedLyrics else {
            if lyricsText != nil { lyricsText = nil }
            if !lyricsLines.isEmpty { lyricsLines = [] }
            if activeLyricLineIndex != nil { activeLyricLineIndex = nil }
            if activeLyricLineProgress != 0 { activeLyricLineProgress = 0 }
            return
        }
        let activeState = preparedLyrics.activeState(atMs: playback.positionMs - captionDelayMs)
        if activeLyricLineIndex != activeState?.lineIndex { activeLyricLineIndex = activeState?.lineIndex }
        let progress = activeState?.progress ?? 0
        if activeLyricLineProgress != progress { activeLyricLineProgress = progress }
    }

    /// Bounded, already parsed phrases used by WidgetKit's precomputed timeline.
    func homeLyricsTimedCues() -> [HomeLyricsCue] {
        guard let preparedLyrics else { return [] }
        // Move in half-window chunks. Long songs and late seeks keep their future phrases,
        // while normal line advances don't rebuild the widget's entire timeline each time.
        let currentSegment = preparedLyrics.timedSegments.lastIndex(where: { $0.startMs <= playback.positionMs }) ?? 0
        let start = max(0, (currentSegment / 128) * 128 - 1)
        return preparedLyrics.timedSegments.dropFirst(start).prefix(256).compactMap { segment in
            guard preparedLyrics.lines.indices.contains(segment.lineIndex) else { return nil }
            let display = Self.homeLyricsDisplayLines(preparedLyrics.lines, at: segment.lineIndex)
            return HomeLyricsCue(startMs: segment.startMs, line: String(display.line.prefix(500)), nextLine: String(display.nextLine.prefix(500)))
        }
    }

    func homeLyricsCurrentDisplayLines() -> (line: String, nextLine: String) {
        Self.homeLyricsDisplayLines(lyricsLines, at: activeLyricLineIndex)
    }

    private static func homeLyricsDisplayLines(_ lines: [String], at index: Int?) -> (line: String, nextLine: String) {
        let current = index.flatMap { lines.indices.contains($0) ? lines[$0] : nil } ?? ""
        let line = current.hasPrefix("⟪pause:") ? String(localized: "Instrumental") : current
        let start = max(0, min(lines.count, (index ?? -1) + 1))
        let next = lines.dropFirst(start).first { !$0.isEmpty && !$0.hasPrefix("⟪pause:") } ?? ""
        return (line, next)
    }

    var homeLyricsPlaybackRate: Double {
        guard playback.isPlaying else { return 0 }
        if let player = (playbackService as? PlaybackVideoProviding)?.videoPlayer {
            return player.timeControlStatus == .playing && player.rate.isFinite ? Double(max(0, player.rate)) : 0
        }
        return 1
    }

    private static func prepareLyrics(from rawLyrics: String?, for item: MediaItem) -> PreparedLyrics? {
        guard let rawLyrics else { return nil }
        let normalizedTitle = normalizeLyricComparableText(item.title)
        let normalizedArtist = normalizeLyricComparableText(item.artist)

        var plainLines: [String] = []
        var timedSegments: [TimedLyricSegment] = []

        let parsedLines = parseStructuredLyrics(rawLyrics)
        for parsed in parsedLines {
            let lyricLine = sanitizeLyricText(parsed.text)
            guard !lyricLine.isEmpty else { continue }
            if shouldHideLyricLine(lyricLine, normalizedTitle: normalizedTitle, normalizedArtist: normalizedArtist) {
                continue
            }
            let lineIndex = plainLines.count
            plainLines.append(lyricLine)
            for startMs in parsed.starts {
                timedSegments.append(TimedLyricSegment(lineIndex: lineIndex, startMs: startMs, endMs: parsed.endMs))
            }
        }

        if plainLines.isEmpty { return nil }

        let resolvedSegments = resolveTimedSegments(timedSegments)
        var linesWithBreaks = plainLines
        var segmentsWithBreaks = resolvedSegments

        if !resolvedSegments.isEmpty {
            for i in (0..<resolvedSegments.count - 1).reversed() {
                let current = resolvedSegments[i]
                let next = resolvedSegments[i + 1]
                let currentEndMs = current.endMs ?? min(next.startMs, current.startMs + 4_000)
                let pauseDurationMs = next.startMs - currentEndMs
                if pauseDurationMs >= 2_000 {
                    let breakLineIndex = current.lineIndex + 1
                    let pausePlaceholder = "⟪pause:\(pauseDurationMs)⟫"
                    linesWithBreaks.insert(pausePlaceholder, at: breakLineIndex)
                    for j in (i + 1)..<segmentsWithBreaks.count {
                        segmentsWithBreaks[j].lineIndex += 1
                    }
                    let pauseSegment = TimedLyricSegment(lineIndex: breakLineIndex, startMs: currentEndMs, endMs: next.startMs)
                    segmentsWithBreaks.insert(pauseSegment, at: i + 1)
                }
            }
        }

        return PreparedLyrics(lines: linesWithBreaks, timedSegments: segmentsWithBreaks)
    }

    private static func parseStructuredLyrics(_ text: String) -> [ParsedLyricLine] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if normalized.localizedCaseInsensitiveContains("-->") {
            return parseSRTLyrics(normalized)
        }

        if normalized.localizedCaseInsensitiveContains("<tt")
            || normalized.localizedCaseInsensitiveContains("<p ") {
            let parsed = parseTTMLLyrics(normalized)
            if !parsed.isEmpty { return parsed }
        }

        return parseLRCLyrics(normalized)
    }

    private static func parseLRCLyrics(_ text: String) -> [ParsedLyricLine] {
        var parsed: [ParsedLyricLine] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            var starts: [Int] = []
            while line.hasPrefix("["),
                  let close = line.firstIndex(of: "]") {
                let token = String(line[line.index(after: line.startIndex)..<close])
                if let start = parseTimestamp(token) {
                    starts.append(start)
                    line = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    continue
                }

                if token.contains(":") {
                    line = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                break
            }

            let cleaned = sanitizeLyricText(line)
            guard !cleaned.isEmpty else { continue }
            parsed.append(ParsedLyricLine(starts: starts.sorted(), endMs: nil, text: cleaned))
        }
        return parsed
    }

    private static func parseSRTLyrics(_ text: String) -> [ParsedLyricLine] {
        let lines = text.components(separatedBy: .newlines)
        var parsed: [ParsedLyricLine] = []
        var index = 0

        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else {
                index += 1
                continue
            }

            guard let cue = parseCueTiming(line) else {
                index += 1
                continue
            }

            index += 1
            var textLines: [String] = []
            while index < lines.count {
                let next = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
                if next.isEmpty {
                    index += 1
                    break
                }
                if parseCueTiming(next) != nil {
                    break
                }
                if !next.allSatisfy(\.isNumber) {
                    textLines.append(next)
                }
                index += 1
            }

            let lyric = sanitizeLyricText(textLines.joined(separator: " "))
            guard !lyric.isEmpty else { continue }
            parsed.append(ParsedLyricLine(starts: [cue.start], endMs: cue.end, text: lyric))
        }

        return parsed
    }

    private static func parseTTMLLyrics(_ text: String) -> [ParsedLyricLine] {
        let pattern = #"<p\b([^>]*)>(.*?)</p>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }

        let nsText = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)).compactMap { match in
            guard match.numberOfRanges >= 3 else { return nil }
            let attributes = nsText.substring(with: match.range(at: 1))
            let body = nsText.substring(with: match.range(at: 2))
            guard let begin = attributeValue(named: "begin", in: attributes).flatMap(parseTimestamp) else {
                return nil
            }
            let end = attributeValue(named: "end", in: attributes).flatMap(parseTimestamp)
            let lyric = sanitizeLyricText(stripTagsAndDecodeEntities(body))
            guard !lyric.isEmpty else { return nil }
            return ParsedLyricLine(starts: [begin], endMs: end, text: lyric)
        }
    }

    private static func parseCueTiming(_ line: String) -> (start: Int, end: Int?)? {
        guard line.contains("-->") else { return nil }
        let parts = line.components(separatedBy: "-->")
        guard parts.count >= 2 else { return nil }
        let startToken = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let endToken = parts[1]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
            .first
            .map(String.init)
        guard let start = parseTimestamp(startToken) else { return nil }
        return (start, endToken.flatMap(parseTimestamp))
    }

    private static func parseTimestamp(_ raw: String) -> Int? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty else { return nil }

        let parts = cleaned.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        let secondsPart = parts.last ?? ""
        let secondPieces = secondsPart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard let seconds = Int(secondPieces.first ?? "") else { return nil }

        let fraction = secondPieces.count > 1 ? secondPieces[1] : ""
        let milliseconds: Int
        if fraction.isEmpty {
            milliseconds = 0
        } else {
            let padded = String(fraction.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0)
            milliseconds = Int(padded) ?? 0
        }

        if parts.count == 3 {
            guard let hours = Int(parts[0]), let minutes = Int(parts[1]) else { return nil }
            return ((hours * 3_600) + (minutes * 60) + seconds) * 1_000 + milliseconds
        }

        guard let minutes = Int(parts[0]) else { return nil }
        return ((minutes * 60) + seconds) * 1_000 + milliseconds
    }

    private static func attributeValue(named name: String, in attributes: String) -> String? {
        let pattern = #"\b\#(name)\s*=\s*['"]([^'"]+)['"]"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let nsAttributes = attributes as NSString
        guard let match = regex.firstMatch(in: attributes, range: NSRange(location: 0, length: nsAttributes.length)),
              match.numberOfRanges >= 2 else { return nil }
        return nsAttributes.substring(with: match.range(at: 1))
    }

    private static func stripTagsAndDecodeEntities(_ raw: String) -> String {
        let noTags = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return noTags
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    private static func sanitizeLyricText(_ raw: String) -> String {
        stripTagsAndDecodeEntities(raw)
            .replacingOccurrences(of: #"\{\\[^}]+\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeLyricComparableText(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func shouldHideLyricLine(_ line: String, normalizedTitle: String, normalizedArtist: String) -> Bool {
        let normalized = normalizeLyricComparableText(line)
        guard !normalized.isEmpty else { return true }
        let hiddenTokens = ["instrumental", "lyrics by", "synced by"]
        if hiddenTokens.contains(where: { normalized == $0 || normalized.hasPrefix($0 + " ") }) {
            return true
        }
        return false
    }

    private static func resolveTimedSegments(_ segments: [TimedLyricSegment]) -> [TimedLyricSegment] {
        segments.sorted {
            if $0.startMs == $1.startMs { return $0.lineIndex < $1.lineIndex }
            return $0.startMs < $1.startMs
        }
    }

    static func extractBackgroundColors(from image: UIImage) async -> [UIColor] {
        let extraction = Task.detached(priority: .utility) { () -> [UIColor] in
            guard !Task.isCancelled else { return [] }
            let sampleSize = CGSize(width: 28, height: 28)
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: sampleSize, format: format)
            guard let cgImage = renderer.image(actions: { context in
                UIColor.black.setFill()
                context.fill(CGRect(origin: .zero, size: sampleSize))
                image.draw(in: CGRect(origin: .zero, size: sampleSize))
            }).cgImage else {
                return []
            }

            let width = cgImage.width
            let height = cgImage.height
            let bytesPerPixel = 4
            let bytesPerRow = width * bytesPerPixel
            var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let context = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return []
            }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            var buckets: [Int: PaletteBucket] = [:]
            for pixelOffset in stride(from: 0, to: bytes.count, by: bytesPerPixel) {
                let red = CGFloat(bytes[pixelOffset]) / 255.0
                let green = CGFloat(bytes[pixelOffset + 1]) / 255.0
                let blue = CGFloat(bytes[pixelOffset + 2]) / 255.0
                let alpha = CGFloat(bytes[pixelOffset + 3]) / 255.0
                guard alpha > 0.8 else { continue }

                let maxComponent = max(red, green, blue)
                let minComponent = min(red, green, blue)
                let brightness = maxComponent
                let saturation = maxComponent == 0 ? 0 : (maxComponent - minComponent) / maxComponent
                guard brightness > 0.035, brightness < 0.92 || saturation > 0.3 else { continue }

                let bucketRed = Int((red * 7).rounded())
                let bucketGreen = Int((green * 7).rounded())
                let bucketBlue = Int((blue * 7).rounded())
                let key = (bucketRed << 8) | (bucketGreen << 4) | bucketBlue
                var bucket = buckets[key] ?? PaletteBucket()
                let weight = 0.35 + saturation + (1 - abs(brightness - 0.55))
                bucket.red += red * weight
                bucket.green += green * weight
                bucket.blue += blue * weight
                bucket.weight += weight
                bucket.score += weight * (0.6 + saturation)
                buckets[key] = bucket
            }

            guard !Task.isCancelled, !buckets.isEmpty else { return [] }

            let ranked = buckets.values.sorted { $0.score > $1.score }
            var selected: [(CGFloat, CGFloat, CGFloat)] = []
            for bucket in ranked where bucket.weight > 0 {
                let rgb = (bucket.red / bucket.weight, bucket.green / bucket.weight, bucket.blue / bucket.weight)
                let separated = selected.allSatisfy { old in
                    let r = rgb.0 - old.0, g = rgb.1 - old.1, b = rgb.2 - old.2
                    return r*r + g*g + b*b > 0.035
                }
                if separated { selected.append(rgb) }
                if selected.count == 6 { break }
            }
            return selected.map { rgb in
                UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
            }

        }
        return await withTaskCancellationHandler {
            await extraction.value
        } onCancel: {
            extraction.cancel()
        }
    }

    func syncFromStore(refreshArtwork: Bool = false) {
        if refreshArtwork { currentArtworkPath = nil }
        applyDisplayedItem(playbackStore.nowPlaying, forceReload: refreshArtwork)
        if playback != playbackStore.playback { playback = playbackStore.playback }
        updateLyricsForPlaybackPosition()
    }

    func playPause() async {
        if playbackStore.playback.isPlaying || playback.isPlaying {
            await playbackService.pause()
        } else {
            await playbackService.play()
        }
        syncFromStore()
    }

    func prev() async {
        await playbackService.skipPrevious()
        syncFromStore()
    }

    func next() async {
        await playbackService.skipNext()
        syncFromStore()
    }

    func toggleRepeat() async {
        await playbackService.cycleRepeatMode()
        syncFromStore()
    }

    func toggleShuffle() async {
        await playbackService.toggleShuffle()
        syncFromStore()
    }

    func seek(toMs: Int) async {
        await playbackService.seek(toMs: toMs)
        syncFromStore()
    }

    func refreshLyrics() {
        currentLyricsPath = nil
        loadLyrics()
    }
    func timestampForLyricLine(_ lineIndex: Int) -> Int? { preparedLyrics?.firstStartTimestamp(for: lineIndex).map { $0 + captionDelayMs } }
    func lyricProgressForLine(_ lineIndex: Int) -> CGFloat {
        guard activeLyricLineIndex == lineIndex else { return 0 }
        return min(max(activeLyricLineProgress, 0), 1)
    }
    func lyricLineHasExplicitEnd(_ lineIndex: Int) -> Bool { preparedLyrics?.hasExplicitEnd(for: lineIndex) ?? false }
    func lyricVisibilityForLine(_ lineIndex: Int) -> CGFloat {
        guard activeLyricLineIndex == lineIndex else { return 0 }
        return preparedLyrics?.visibility(atMs: playback.positionMs - captionDelayMs, durationMs: playback.durationMs) ?? 0
    }
}

private struct PreparedLyrics {
    let lines: [String]
    let plainText: String?
    let timedSegments: [TimedLyricSegment]
    private let firstStartsByLine: [Int: Int]
    private let explicitEndsByLine: [Int: Bool]
    private let segmentEndByLine: [Int: Int]
    private let commaPositionsByLine: [[Double]]

    init(lines: [String], timedSegments: [TimedLyricSegment]) {
        self.lines = lines
        self.plainText = lines.isEmpty ? nil : lines.joined(separator: "\n")
        self.commaPositionsByLine = lines.map { LyricPunctuationTiming.commaPositions(in: $0) }
        self.timedSegments = timedSegments
        var firstStarts: [Int: Int] = [:]
        var explicitEnds: [Int: Bool] = [:]
        var resolvedEnds: [Int: Int] = [:]
        for (index, segment) in timedSegments.enumerated() {
            if firstStarts[segment.lineIndex] == nil || segment.startMs < firstStarts[segment.lineIndex]! {
                firstStarts[segment.lineIndex] = segment.startMs
            }
            if segment.endMs != nil {
                explicitEnds[segment.lineIndex] = true
            }
            let inferredEnd = timedSegments.indices.contains(index + 1) ? timedSegments[index + 1].startMs : nil
            let candidateEnd = segment.endMs ?? inferredEnd
            if let candidateEnd, candidateEnd > segment.startMs {
                resolvedEnds[segment.lineIndex] = max(resolvedEnds[segment.lineIndex] ?? 0, candidateEnd)
            }
        }
        self.firstStartsByLine = firstStarts
        self.explicitEndsByLine = explicitEnds
        self.segmentEndByLine = resolvedEnds
    }

    func firstStartTimestamp(for lineIndex: Int) -> Int? { firstStartsByLine[lineIndex] }
    func hasExplicitEnd(for lineIndex: Int) -> Bool { explicitEndsByLine[lineIndex] ?? false }
    func visibility(atMs positionMs: Int, durationMs: Int?) -> CGFloat {
        guard !timedSegments.isEmpty, positionMs >= timedSegments[0].startMs else { return 0 }
        var low = 0, high = timedSegments.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if timedSegments[middle].startMs <= positionMs { low = middle + 1 } else { high = middle - 1 }
        }
        let index = max(0, high)
        let segment = timedSegments[index]
        // A repeated LRC line has several cues; fade at this occurrence's end.
        let nextStart = timedSegments.indices.contains(index + 1) ? timedSegments[index + 1].startMs : nil
        let end = segment.endMs ?? nextStart ?? durationMs
        if let end, positionMs >= end { return 0 }
        let fadeIn = CGFloat(positionMs - segment.startMs) / 100
        let fadeOut = end.map { CGFloat($0 - positionMs) / 180 } ?? 1
        return min(1, max(0, min(fadeIn, fadeOut)))
    }
    func activeState(atMs positionMs: Int) -> LyricActiveState? {
        guard !timedSegments.isEmpty else { return nil }
        if positionMs < timedSegments[0].startMs { return nil }
        var low = 0, high = timedSegments.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if timedSegments[mid].startMs <= positionMs {
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let segment = timedSegments[max(0, high)]
        let progress: CGFloat
        if positionMs <= segment.startMs {
            progress = 0
        } else if let endMs = resolvedEnd(for: segment), endMs > segment.startMs {
            progress = CGFloat(positionMs - segment.startMs) / CGFloat(endMs - segment.startMs)
        } else {
            progress = 0
        }
        let duration = max(1, (resolvedEnd(for: segment) ?? segment.startMs) - segment.startMs)
        let commaPositions = commaPositionsByLine.indices.contains(segment.lineIndex) ? commaPositionsByLine[segment.lineIndex] : []
        return LyricActiveState(lineIndex: segment.lineIndex, progress: LyricPunctuationTiming.progress(commaPositions: commaPositions, progress: progress, durationMs: duration))
    }

    private func resolvedEnd(for segment: TimedLyricSegment) -> Int? {
        if let explicitEnd = segment.endMs, explicitEnd > segment.startMs {
            return explicitEnd
        }
        return segmentEndByLine[segment.lineIndex]
    }
}

private struct ParsedLyricLine {
    let starts: [Int]
    let endMs: Int?
    let text: String
}

private struct TimedLyricSegment {
    var lineIndex: Int
    let startMs: Int
    var endMs: Int?
}

private struct LyricActiveState {
    let lineIndex: Int
    let progress: CGFloat
}

private struct PaletteBucket {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var weight: CGFloat = 0
    var score: CGFloat = 0
}

// MARK: - MedioNowPlayingService with artwork

/// Metadata consumed by the system's Now Playing UI, including Dynamic Island.
/// The system extrapolates elapsed time from the supplied position and rate.
enum NativeNowPlayingMetadata {
    static func makeInfo(item: MediaItem, playback: PlaybackState, queueCount: Int, playbackRate: Double? = nil) -> [String: Any] {
        let duration = playback.durationMs.flatMap { $0 > 0 ? $0 : nil }
        let position = min(max(0, playback.positionMs), duration ?? Int.max)
        let requestedRate = playbackRate ?? (playback.isPlaying ? 1 : 0)
        let rate = requestedRate.isFinite ? max(0, requestedRate) : 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.artist ?? String(localized: "Unknown Artist"),
            MPMediaItemPropertyAlbumTitle: item.album ?? "",
            MPNowPlayingInfoPropertyMediaType: item.isVideo ? MPNowPlayingInfoMediaType.video.rawValue : MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(position) / 1_000
        ]
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = Double(duration) / 1_000 }
        if let genre = item.genre, !genre.isEmpty { info[MPMediaItemPropertyGenre] = genre }
        if queueCount > 0 {
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueCount
            if let index = playback.queueIndex, (0..<queueCount).contains(index) {
                info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
            }
        }
        return info
    }

    static func seekPositionMs(seconds: Double, durationMs: Int?) -> Int? {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) / 1_000 else { return nil }
        let position = Int(seconds * 1_000)
        return min(position, durationMs.flatMap { $0 > 0 ? $0 : nil } ?? Int.max)
    }
}

@MainActor
final class MedioNowPlayingService: NowPlayingService {
    private weak var player: AVPlayer?
    private var rateObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var artworkObservation: AnyCancellable?
    private var animatedArtworkObservations = Set<AnyCancellable>()
    private var cachedAnimatedArtwork: NSObject?
    private var cachedAnimatedArtworkKey: String?
    private var cachedAnimatedArtworkID: String?
    private var animatedArtworkAllowed: Bool?
    private var lastItem: MediaItem?
    private var lastItemID: String? = nil
    private var lastPlayback: PlaybackState = PlaybackState()
    private var lastPlaybackDate = Date()
    private var lastQueueCount = 0
    private var publishedRate: Double?
    private var cachedArtworkItemID: String? = nil
    private var cachedArtwork: MPMediaItemArtwork? = nil
    private var artworkMisses: Set<String> = []
    private var artworkLoadTask: Task<Void, Never>? = nil
    var nativePlaybackRate: Double { currentRate }

    init(player: AVPlayer? = nil) {
        self.player = player
        rateObservation = player?.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshPlaybackRate() }
        }
        statusObservation = player?.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshPlaybackRate() }
        }
        artworkObservation = NotificationCenter.default.publisher(for: .medioVisualMetadataOverridesDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let item = self.lastItem else { return }
                if let changedPath = notification.userInfo?["path"] as? String, changedPath != item.id { return }
                self.refreshArtworkIfNeeded(for: item)
            }
        Publishers.MergeMany(
            NotificationCenter.default.publisher(for: .medioAnimatedArtworkDidChange),
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange),
            NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification),
            NotificationCenter.default.publisher(for: UIAccessibility.reduceMotionStatusDidChangeNotification)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] notification in
            guard let self, let item = self.lastItem else { return }
            let allowed = self.shouldUseAnimatedArtwork
            let assetChanged = notification.name == .medioAnimatedArtworkDidChange
                && ((notification.userInfo?["path"] as? String).map { $0 == item.id } ?? true)
            guard assetChanged || allowed != self.animatedArtworkAllowed || notification.name == UserDefaults.didChangeNotification else { return }
            self.cachedAnimatedArtworkID = nil
            self.publishMetadata(item: item, playback: self.currentPlaybackSnapshot())
        }
        .store(in: &animatedArtworkObservations)
    }

    deinit {
        artworkLoadTask?.cancel()
        rateObservation?.invalidate()
        statusObservation?.invalidate()
    }

    func updateNowPlaying(item: MediaItem?, playback: PlaybackState) {
        updateNowPlaying(item: item, playback: playback, queueCount: lastQueueCount)
    }

    func updateNowPlaying(item: MediaItem?, playback: PlaybackState, queueCount: Int) {
        lastItem = item
        lastItemID = item?.id
        lastPlayback = playback
        lastPlaybackDate = Date()
        lastQueueCount = max(0, queueCount)
        guard let item else {
            artworkLoadTask?.cancel()
            artworkLoadTask = nil
            cachedArtworkItemID = nil
            cachedArtwork = nil
            cachedAnimatedArtwork = nil
            cachedAnimatedArtworkKey = nil
            cachedAnimatedArtworkID = nil
            publishedRate = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        let path = item.id
        if cachedArtworkItemID != path {
            artworkLoadTask?.cancel()
            artworkLoadTask = nil
            cachedArtworkItemID = path
            cachedArtwork = nil
        }

        publishMetadata(item: item, playback: playback)

        guard cachedArtwork == nil,
              artworkLoadTask == nil,
              !artworkMisses.contains(path) else {
            return
        }

        artworkLoadTask = Task { [weak self] in
            let image: UIImage?
            if let customPath = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: path)?.coverArtworkPath,
               let customImage = VisualArtworkOverrideStore.image(at: customPath) {
                image = customImage
            } else {
                image = await ArtworkCache.extractArtwork(for: path)
            }
            guard !Task.isCancelled, let self else { return }
            self.artworkLoadTask = nil
            guard self.lastItemID == path else { return }
            guard let image else {
                self.artworkMisses.insert(path)
                return
            }

            let preparedImage = Self.preparedArtworkImage(from: image)
            guard let cgImage = preparedImage.cgImage,
                  let artwork = Self.makeNowPlayingArtwork(
                    cgImage: cgImage,
                    scale: preparedImage.scale
                  ) else {
                self.artworkMisses.insert(path)
                return
            }
            self.cachedArtworkItemID = path
            self.cachedArtwork = artwork
            guard let item = self.lastItem else { return }
            // Attaching a late cover must not reset the system clock to the old snapshot.
            self.publishMetadata(item: item, playback: self.currentPlaybackSnapshot())
        }
    }

    private var currentRate: Double {
        guard let player else { return lastPlayback.isPlaying ? 1 : 0 }
        return player.timeControlStatus == .playing && player.rate.isFinite ? Double(max(0, player.rate)) : 0
    }

    private func refreshPlaybackRate() {
        guard let lastItem, publishedRate != currentRate else { return }
        publishMetadata(item: lastItem, playback: currentPlaybackSnapshot())
    }

    private func currentPlaybackSnapshot() -> PlaybackState {
        var playback = lastPlayback
        if let time = player?.currentTime().seconds, time.isFinite,
           let position = NativeNowPlayingMetadata.seekPositionMs(seconds: max(0, time), durationMs: playback.durationMs) {
            playback.positionMs = position
        } else if player == nil && playback.isPlaying {
            let elapsedMs = max(0, Date().timeIntervalSince(lastPlaybackDate)) * 1_000
            let position = Double(max(0, playback.positionMs)) + elapsedMs
            let maximum = min(playback.durationMs.flatMap { $0 > 0 ? Double($0) : nil } ?? Double(Int.max).nextDown,
                              Double(Int.max).nextDown)
            playback.positionMs = Int(min(position, maximum))
        }
        return playback
    }

    private func publishMetadata(item: MediaItem, playback: PlaybackState) {
        let rate = currentRate
        var info = NativeNowPlayingMetadata.makeInfo(item: item, playback: playback, queueCount: lastQueueCount, playbackRate: rate)
        if LockScreenArtworkPreferences.isEnabled(), let cachedArtwork { info[MPMediaItemPropertyArtwork] = cachedArtwork }
        updateAnimatedArtwork(for: item)
        if let cachedAnimatedArtwork, let cachedAnimatedArtworkKey { info[cachedAnimatedArtworkKey] = cachedAnimatedArtwork }
        publishedRate = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private var shouldUseAnimatedArtwork: Bool {
        LockScreenArtworkPreferences.isEnabled() && (UserDefaults.standard.object(forKey: "medio.player.animatedArtworkEnabled") as? Bool ?? true)
            && !ProcessInfo.processInfo.isLowPowerModeEnabled && !UIAccessibility.isReduceMotionEnabled
            && !UserDefaults.standard.bool(forKey: "medio.performance.manualSaver") && !MediaBackgroundPolicy.isThermallyRestricted
    }

    private func updateAnimatedArtwork(for item: MediaItem) {
        let allowed = shouldUseAnimatedArtwork
        animatedArtworkAllowed = allowed
        let asset = allowed ? AnimatedArtworkStore.shared.asset(forMediaPath: item.id) : nil
        let identity = asset.map { item.id + ":" + $0.id } ?? "disabled"
        guard identity != cachedAnimatedArtworkID else { return }
        cachedAnimatedArtworkID = identity
        cachedAnimatedArtwork = nil
        cachedAnimatedArtworkKey = nil
        if #available(iOS 26.0, *), allowed,
           let native = AnimatedArtworkStore.shared.nativeArtwork(forMediaPath: item.id) {
            cachedAnimatedArtwork = native.artwork
            cachedAnimatedArtworkKey = native.key
        }
    }

    private static func preparedArtworkImage(from image: UIImage) -> UIImage {
        let maxSide: CGFloat = 1_024
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    nonisolated private static func makeNowPlayingArtwork(
        cgImage: CGImage,
        scale imageScale: CGFloat
    ) -> MPMediaItemArtwork? {
        let scale = max(imageScale, 1)
        let boundsSize = CGSize(
            width: CGFloat(cgImage.width) / scale,
            height: CGFloat(cgImage.height) / scale
        )
        guard boundsSize.width.isFinite,
              boundsSize.height.isFinite,
              boundsSize.width > 0,
              boundsSize.height > 0 else {
            return nil
        }

        // MediaPlayer invokes this handler on its own access queue. Keep it free of
        // UIKit rendering and main-actor state to avoid crossing queue boundaries.
        return MPMediaItemArtwork(boundsSize: boundsSize) { _ in
            UIImage(cgImage: cgImage, scale: scale, orientation: .up)
        }
    }

    func refreshArtworkIfNeeded(for item: MediaItem?) {
        guard let item, item.id == lastItemID else { return }
        let playback = currentPlaybackSnapshot()
        cachedArtworkItemID = nil
        cachedArtwork = nil
        artworkMisses.remove(item.id)
        updateNowPlaying(item: item, playback: playback)
    }
}

@MainActor
final class MedioRemoteCommandsService: RemoteCommandsService {
    private var commandTargets: [(command: MPRemoteCommand, target: Any)] = []
    private var skipObservation: AnyCancellable?

    func connect(playbackService: PlaybackService, playbackStore: PlaybackStore) {
        disconnect()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        commandTargets.append((center.playCommand, center.playCommand.addTarget { _ in
            Task { await playbackService.play() }
            return .success
        }))

        center.stopCommand.isEnabled = true
        commandTargets.append((center.stopCommand, center.stopCommand.addTarget { _ in
            Task {
                await playbackService.pause()
                await playbackService.seek(toMs: 0)
            }
            return .success
        }))

        center.pauseCommand.isEnabled = true
        commandTargets.append((center.pauseCommand, center.pauseCommand.addTarget { _ in
            Task { await playbackService.pause() }
            return .success
        }))

        center.togglePlayPauseCommand.isEnabled = true
        commandTargets.append((center.togglePlayPauseCommand, center.togglePlayPauseCommand.addTarget { _ in
            Task {
                if playbackStore.playback.isPlaying {
                    await playbackService.pause()
                } else {
                    await playbackService.play()
                }
            }
            return .success
        }))

        center.nextTrackCommand.isEnabled = true
        commandTargets.append((center.nextTrackCommand, center.nextTrackCommand.addTarget { _ in
            Task { await playbackService.skipNext() }
            return .success
        }))

        center.previousTrackCommand.isEnabled = true
        commandTargets.append((center.previousTrackCommand, center.previousTrackCommand.addTarget { _ in
            Task { await playbackService.skipPrevious() }
            return .success
        }))

        for (command, forward) in [(center.skipForwardCommand, true), (center.skipBackwardCommand, false)] {
            command.isEnabled = true
            commandTargets.append((command, command.addTarget { _ in
                Task { @MainActor in
                    let current = playbackStore.nowPlaying
                    let movie = current?.isVideo == true && VideoFilePreferences.load(current?.id ?? "").isMovie(durationMs: playbackStore.playback.durationMs)
                    let seconds = UserDefaults.standard.string(forKey: "medio.widget.transport") == "seconds" ? 15 : PlaybackJumpPreferences.seconds(movie: movie, forward: forward)
                    let target = PlaybackJumpPreferences.target(position: Double(playbackStore.playback.positionMs) / 1000, duration: Double(playbackStore.playback.durationMs ?? 0) / 1000, seconds: seconds, forward: forward)
                    guard let position = NativeNowPlayingMetadata.seekPositionMs(seconds: target, durationMs: playbackStore.playback.durationMs) else { return }
                    await playbackService.seek(toMs: position)
                }
                return .success
            }))
        }
        let transport = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .map { _ in UserDefaults.standard.string(forKey: "medio.widget.transport") ?? "tracks" }
            .prepend(UserDefaults.standard.string(forKey: "medio.widget.transport") ?? "tracks")
            .removeDuplicates()
        let availability = Publishers.CombineLatest3(playbackStore.$nowPlaying, playbackStore.clock.$value, playbackStore.$queue)
            .map { NativeRemoteCommandAvailability(item: $0, playback: $1, queueCount: $2.count) }
            .removeDuplicates()
        skipObservation = transport.combineLatest(availability).sink { mode, state in
            let seconds = mode == "seconds"
            center.playCommand.isEnabled = state.hasItem
            center.pauseCommand.isEnabled = state.hasItem
            center.stopCommand.isEnabled = state.hasItem
            center.togglePlayPauseCommand.isEnabled = state.hasItem
            center.changePlaybackPositionCommand.isEnabled = state.canSeek
            center.nextTrackCommand.isEnabled = !seconds && state.canSkipNext
            center.previousTrackCommand.isEnabled = !seconds && state.hasItem
            center.skipForwardCommand.isEnabled = seconds && state.canSeek
            center.skipBackwardCommand.isEnabled = seconds && state.canSeek
            center.skipForwardCommand.preferredIntervals = [15]
            center.skipBackwardCommand.preferredIntervals = [15]
        }
        commandTargets.append((center.changePlaybackPositionCommand, center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent,
                  NativeNowPlayingMetadata.seekPositionMs(seconds: event.positionTime, durationMs: nil) != nil else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in
                guard playbackStore.nowPlaying != nil,
                      let position = NativeNowPlayingMetadata.seekPositionMs(seconds: seconds, durationMs: playbackStore.playback.durationMs) else { return }
                await playbackService.seek(toMs: position)
            }
            return .success
        }))
    }

    func disconnect() {
        for (command, target) in commandTargets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        commandTargets.removeAll()
        skipObservation = nil
    }
}

struct NativeRemoteCommandAvailability: Equatable {
    let hasItem: Bool
    let canSeek: Bool
    let canSkipNext: Bool

    init(item: MediaItem?, playback: PlaybackState, queueCount: Int) {
        hasItem = item != nil
        canSeek = hasItem && (playback.durationMs ?? 0) > 0
        let index = playback.queueIndex ?? 0
        canSkipNext = hasItem && ((queueCount > 0 && index >= 0 && index < queueCount - 1) || playback.repeatMode != .off)
    }
}

@MainActor
final class NowPlayingSyncViewModel: ObservableObject {
    private let playbackStore: PlaybackStore
    private let nowPlayingService: NowPlayingService
    private var cancellables: Set<AnyCancellable> = []
    private var lastPublishedSnapshot: NativeNowPlayingSnapshot?
    private var lastPublishedDate = Date()

    init(playbackStore: PlaybackStore, nowPlayingService: NowPlayingService) {
        self.playbackStore = playbackStore
        self.nowPlayingService = nowPlayingService

        Publishers.CombineLatest3(playbackStore.$nowPlaying, playbackStore.clock.$value, playbackStore.$queue)
            .receive(on: DispatchQueue.main)
            .map { item, playback, queue in
                NativeNowPlayingSnapshot(item: item, playback: playback, queueCount: queue.count)
            }
            .removeDuplicates()
            .sink { [weak self] snapshot in
                self?.publishIfNeeded(snapshot)
            }
            .store(in: &cancellables)
    }

    func syncNow() {
        publishIfNeeded(NativeNowPlayingSnapshot(item: playbackStore.nowPlaying, playback: playbackStore.playback,
                                                queueCount: playbackStore.queue.count), force: true)
    }

    private func publishIfNeeded(_ value: NativeNowPlayingSnapshot, force: Bool = false) {
        var snapshot = value
        if let nativeService = nowPlayingService as? MedioNowPlayingService { snapshot.playbackRate = nativeService.nativePlaybackRate }
        let now = Date()
        guard force || NativeNowPlayingUpdatePolicy.shouldPublish(previous: lastPublishedSnapshot, current: snapshot,
                                                                  elapsed: now.timeIntervalSince(lastPublishedDate)) else { return }
        lastPublishedSnapshot = snapshot
        lastPublishedDate = now
        nowPlayingService.updateNowPlaying(item: snapshot.item, playback: snapshot.playback, queueCount: snapshot.queueCount)
    }
}

struct NativeNowPlayingSnapshot: Equatable {
    let item: MediaItem?
    let playback: PlaybackState
    let queueCount: Int
    var playbackRate: Double

    init(item: MediaItem?, playback: PlaybackState, queueCount: Int, playbackRate: Double? = nil) {
        self.item = item
        self.playback = playback
        self.queueCount = queueCount
        self.playbackRate = playbackRate ?? (playback.isPlaying ? 1 : 0)
    }
}

enum NativeNowPlayingUpdatePolicy {
    static func shouldPublish(previous: NativeNowPlayingSnapshot?, current: NativeNowPlayingSnapshot, elapsed: TimeInterval) -> Bool {
        guard let previous else { return true }
        if previous.item != current.item || previous.queueCount != current.queueCount
            || previous.playback.isPlaying != current.playback.isPlaying
            || previous.playback.durationMs != current.playback.durationMs
            || previous.playback.queueIndex != current.playback.queueIndex
            || previous.playback.repeatMode != current.playback.repeatMode
            || previous.playback.shuffleEnabled != current.playback.shuffleEnabled
            || previous.playbackRate != current.playbackRate { return true }
        guard current.item != nil else { return false }
        if !current.playback.isPlaying { return previous.playback.positionMs != current.playback.positionMs }
        // Seek, track restart, or buffering discontinuity: update immediately. Ordinary
        // playback uses the system clock with only an occasional drift correction.
        let expectedPosition = Double(previous.playback.positionMs) + max(0, elapsed) * 1_000 * previous.playbackRate
        return abs(Double(current.playback.positionMs) - expectedPosition) >= 750 || elapsed >= 30
    }
}

private extension UIColor {
    func adjustedBrightness(_ delta: CGFloat) -> UIColor {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return self
        }
        return UIColor(hue: hue, saturation: saturation, brightness: min(max(brightness + delta, 0), 1), alpha: alpha)
    }
}


/// Holds the visual highlight briefly after commas without changing the lyric timestamps.
enum LyricPunctuationTiming {
    static func progress(text: String, progress: CGFloat, durationMs: Int) -> CGFloat {
        Self.progress(commaPositions: commaPositions(in: text), progress: progress, durationMs: durationMs)
    }

    fileprivate static func commaPositions(in text: String) -> [Double] {
        let characters = Array(text)
        guard !characters.isEmpty else { return [] }
        return characters.indices.compactMap { characters[$0] == "," ? Double($0 + 1) / Double(characters.count) : nil }
    }

    fileprivate static func progress(commaPositions: [Double], progress: CGFloat, durationMs: Int) -> CGFloat {
        let progress = min(max(progress, 0), 1)
        guard !commaPositions.isEmpty, durationMs > 0 else { return progress }
        let pause = min(0.18 / (Double(durationMs) / 1000), 0.25 / Double(commaPositions.count))
        let moving = 1 - pause * Double(commaPositions.count)
        var elapsed = 0.0, previous = 0.0
        let time = Double(progress)
        for position in commaPositions {
            let arrival = elapsed + (position - previous) * moving
            if time < arrival { return CGFloat(previous + (time - elapsed) / moving) }
            if time < arrival + pause { return CGFloat(position) }
            elapsed = arrival + pause; previous = position
        }
        return CGFloat(min(1, previous + (time - elapsed) / moving))
    }
}

/// Static and animated covers obey one system-artwork preference.
enum LockScreenArtworkPreferences {
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "medio.lockScreen.artworkEnabled") as? Bool ?? true
    }
}
