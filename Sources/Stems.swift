@preconcurrency import AVFoundation
import Foundation

struct StemPart: Codable, Hashable, Identifiable, Sendable {
    var trackID: CMPersistentTrackID
    var name: String
    var colorHex: String
    var id: CMPersistentTrackID { trackID }
}

/// The first stereo stream is the mastered mix; the remaining four are parts.
/// IDs are the original MP4 track IDs, not array indexes or rendered copies.
struct StemsContainer: Codable, Hashable, Sendable {
    var masterTrackID: CMPersistentTrackID
    var parts: [StemPart]
    var hasMasteringDSP = false
    var allTrackIDs: [CMPersistentTrackID] { [masterTrackID] + parts.map(\.trackID) }
}

enum StemsFile {
    static let maximumJSONBytes = 262_144
    static func isCandidate(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".stem.mp4") || name.hasSuffix(".stem.m4a")
    }

    static func inspect(url: URL, declaredStems: Bool = false) async throws -> StemsContainer? {
        try Task.checkCancellation()
        let parsed: StemsContainer?
        if url.isFileURL {
            let read = Task.detached(priority: .utility) { try readContainer(url: url, declaredStems: declaredStems) }
            parsed = try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
            guard parsed != nil else { return nil }
        } else {
            guard declaredStems || isCandidate(url) else { return nil }
            parsed = nil
        }
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        guard audio.count == 5, video.isEmpty else { return nil }
        var durations: [Double] = []
        for track in audio {
            try Task.checkCancellation()
            let formats = try await track.load(.formatDescriptions)
            guard let format = formats.first,
                  [kAudioFormatMPEG4AAC, kAudioFormatAppleLossless].contains(CMFormatDescriptionGetMediaSubType(format)),
                  let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format), stream.pointee.mChannelsPerFrame == 2 else { return nil }
            let range = try await track.load(.timeRange)
            guard range.duration.seconds.isFinite, range.duration.seconds > 0 else { return nil }
            durations.append(range.duration.seconds)
        }
        guard aligned(durations), Set(audio.map(\.trackID)).count == 5 else { return nil }
        if let parsed {
            guard parsed.allTrackIDs == audio.map(\.trackID) else { return nil }
            return parsed
        }
        return container(trackIDs: audio.map(\.trackID), metadata: nil)
    }

    /// Reads box headers and small metadata only, seeking over mdat. Even a
    /// multi-gigabyte track never becomes a Data allocation in this parser.
    static func readContainer(url: URL, declaredStems: Bool = false) throws -> StemsContainer? {
        guard url.isFileURL else { return nil }
        let reader = try StemMP4Reader(url: url)
        let top = try reader.boxes(start: 0, end: reader.size)
        guard let movie = top.first(where: { $0.type == "moov" }) else { return nil }
        let movieBoxes = try reader.children(movie)
        var tracks: [StemMP4Reader.Track] = []
        for box in movieBoxes where box.type == "trak" {
            if let track = try reader.track(box) {
                if track.handler == "vide" { return nil }
                if track.handler == "soun" { tracks.append(track) }
            }
        }
        guard tracks.count == 5, Set(tracks.map(\.id)).count == 5,
              tracks.allSatisfy({ $0.channels == 2 && ["mp4a", "alac"].contains($0.codec) }),
              aligned(tracks.map(\.duration)) else { return nil }
        var metadata: Metadata?
        if let userData = movieBoxes.first(where: { $0.type == "udta" }),
           let stem = try reader.children(userData).first(where: { $0.type == "stem" }) {
            let raw = try reader.data(offset: stem.payload, count: stem.end - stem.payload, maximum: maximumJSONBytes)
            metadata = try decodeMetadata(raw)
            guard metadata != nil else { return nil }
        }
        guard metadata != nil || declaredStems || isCandidate(url) else { return nil }
        return container(trackIDs: tracks.map(\.id), metadata: metadata)
    }

    struct Metadata: Decodable {
        struct Part: Decodable { var name: String?; var color: String? }
        var version: Int?
        var stems: [Part]
        var mastering_dsp: [String: JSONValue]?
    }
    // Mastering DSP data is retained only as a presence flag. The component mix
    // does not claim to reproduce Native Instruments' proprietary DSP chain.
    enum JSONValue: Decodable {
        case ignored
        init(from decoder: Decoder) throws { self = .ignored }
    }
    static func decodeMetadata(_ data: Data) throws -> Metadata? {
        guard data.count <= maximumJSONBytes else { throw StemMP4Error.tooLarge }
        var bytes = data
        // SDK-created stem boxes contain JSON directly. Accept a zeroed FullBox
        // prefix as well, used by some compatible exporters.
        if bytes.count >= 4 && bytes.prefix(4).allSatisfy({ $0 == 0 }) { bytes = Data(bytes.dropFirst(4)) }
        while bytes.last == 0 { bytes.removeLast() }
        guard let metadata = try? JSONDecoder().decode(Metadata.self, from: bytes),
              metadata.version == nil || metadata.version == 1, metadata.stems.count == 4 else { return nil }
        return metadata
    }
    private static func container(trackIDs: [CMPersistentTrackID], metadata: Metadata?) -> StemsContainer {
        let colors = ["#E06060", "#D5AC41", "#4AA7A7", "#9972CF"]
        let parts = trackIDs.dropFirst().enumerated().map { index, id in
            let supplied = metadata?.stems[index]
            let name = supplied?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let color = supplied?.color?.uppercased()
            return StemPart(trackID: id, name: name?.isEmpty == false ? String(name!.prefix(80)) : String(localized: "Stem") + " \(index + 1)",
                colorHex: color?.range(of: #"^#[0-9A-F]{6}$"#, options: .regularExpression) != nil ? color! : colors[index])
        }
        return StemsContainer(masterTrackID: trackIDs[0], parts: parts, hasMasteringDSP: metadata?.mastering_dsp != nil)
    }
    private static func aligned(_ durations: [Double]) -> Bool {
        guard let first = durations.first, first.isFinite, first > 0 else { return false }
        return durations.allSatisfy { $0.isFinite && $0 > 0 && abs($0 - first) <= max(0.1, first * 0.001) }
    }
}

enum StemMP4Error: Error { case invalidBox, tooLarge }

private final class StemMP4Reader {
    struct Box { var type: String; var payload: UInt64; var end: UInt64 }
    struct Track { var id: CMPersistentTrackID; var handler: String; var codec: String; var channels: Int; var duration: Double }
    let size: UInt64
    private let handle: FileHandle
    private var boxCount = 0
    private var readCount: UInt64 = 0
    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = try handle.seekToEnd()
    }
    deinit { try? handle.close() }
    func data(offset: UInt64, count: UInt64, maximum: Int = 4096) throws -> Data {
        try Task.checkCancellation()
        guard count <= UInt64(maximum), offset <= size, count <= size - offset,
              readCount + count <= 1_048_576 else { throw StemMP4Error.tooLarge }
        readCount += count
        try handle.seek(toOffset: offset)
        guard let result = try handle.read(upToCount: Int(count)), result.count == Int(count) else { throw StemMP4Error.invalidBox }
        return result
    }
    func children(_ box: Box) throws -> [Box] { try boxes(start: box.payload, end: box.end) }
    func boxes(start: UInt64, end: UInt64) throws -> [Box] {
        var result: [Box] = [], cursor = start
        while cursor < end {
            boxCount += 1
            guard boxCount <= 4096, end - cursor >= 8 else { throw StemMP4Error.invalidBox }
            let header = try data(offset: cursor, count: 8)
            let short = UInt64(header.u32(0))
            let length: UInt64, headerLength: UInt64
            if short == 1 {
                guard end - cursor >= 16 else { throw StemMP4Error.invalidBox }
                length = try data(offset: cursor + 8, count: 8).u64(0); headerLength = 16
            } else { length = short == 0 ? end - cursor : short; headerLength = 8 }
            guard length >= headerLength, length <= end - cursor else { throw StemMP4Error.invalidBox }
            result.append(Box(type: String(decoding: header[4..<8], as: UTF8.self), payload: cursor + headerLength, end: cursor + length))
            cursor += length
        }
        return result
    }
    func track(_ box: Box) throws -> Track? {
        let children = try self.children(box)
        guard let header = children.first(where: { $0.type == "tkhd" }), let media = children.first(where: { $0.type == "mdia" }) else { return nil }
        let trackHeader = try data(offset: header.payload, count: min(32, header.end - header.payload))
        guard trackHeader.count >= 20 else { throw StemMP4Error.invalidBox }
        let idOffset = trackHeader[0] == 1 ? 20 : 12
        guard trackHeader.count >= idOffset + 4, trackHeader.u32(idOffset) > 0, trackHeader.u32(idOffset) <= UInt32(Int32.max) else { throw StemMP4Error.invalidBox }
        let mediaBoxes = try self.children(media)
        guard let handlerBox = mediaBoxes.first(where: { $0.type == "hdlr" }) else { return nil }
        let handler = try data(offset: handlerBox.payload, count: min(12, handlerBox.end - handlerBox.payload))
        guard handler.count >= 12 else { throw StemMP4Error.invalidBox }
        let type = String(decoding: handler[8..<12], as: UTF8.self)
        if type != "soun" { return Track(id: Int32(trackHeader.u32(idOffset)), handler: type, codec: "", channels: 0, duration: 0) }
        guard let durationBox = mediaBoxes.first(where: { $0.type == "mdhd" }),
              let info = mediaBoxes.first(where: { $0.type == "minf" }),
              let table = try self.children(info).first(where: { $0.type == "stbl" }),
              let description = try self.children(table).first(where: { $0.type == "stsd" }) else { return nil }
        let timing = try data(offset: durationBox.payload, count: min(32, durationBox.end - durationBox.payload))
        guard timing.count >= 20 else { throw StemMP4Error.invalidBox }
        let timeOffset = timing[0] == 1 ? 20 : 12
        guard timing.count >= timeOffset + (timing[0] == 1 ? 12 : 8), timing.u32(timeOffset) > 0 else { throw StemMP4Error.invalidBox }
        let duration = timing[0] == 1 ? Double(timing.u64(timeOffset + 4)) : Double(timing.u32(timeOffset + 4))
        let sampleHeader = try data(offset: description.payload, count: 8)
        guard sampleHeader.u32(4) == 1 else { return nil }
        guard let sample = try boxes(start: description.payload + 8, end: description.end).first else { return nil }
        let audio = try data(offset: sample.payload, count: min(28, sample.end - sample.payload))
        guard audio.count >= 20 else { throw StemMP4Error.invalidBox }
        return Track(id: Int32(trackHeader.u32(idOffset)), handler: type, codec: sample.type, channels: Int(audio.u16(16)),
                     duration: duration / Double(timing.u32(timeOffset)))
    }
}

private extension Data {
    func u16(_ index: Int) -> UInt16 { UInt16(self[index]) << 8 | UInt16(self[index + 1]) }
    func u32(_ index: Int) -> UInt32 { (0..<4).reduce(0) { ($0 << 8) | UInt32(self[index + $1]) } }
    func u64(_ index: Int) -> UInt64 { (0..<8).reduce(0) { ($0 << 8) | UInt64(self[index + $1]) } }
}
