import SwiftUI
import Combine
import CoreML
import CryptoKit
import Accelerate
import Darwin
@preconcurrency import AVFoundation

/// Hardware eligibility is separate from model availability and OS requirements.
enum VocalMixSupport {
    static func supports(machine: String) -> Bool {
        if ["arm64", "x86_64"].contains(machine) { return true }
        let family = machine.prefix { !$0.isNumber }
        let generation = Int(machine.dropFirst(family.count).prefix { $0.isNumber }) ?? 0
        return (family == "iPhone" && generation >= 11) || (family == "iPad" && generation >= 8)
    }
    static let available: Bool = {
        guard #available(iOS 17, *) else { return false }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return supports(machine: String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }()
    static let requirement = "Requires Apple A12 Bionic (iPhone XS) or newer and iOS 17 or later. On older devices, the processing wait would be too long."
}

extension Notification.Name { static let medioVocalStemsReady = Notification.Name("MedioVocalStemsReady") }

struct VocalStems: Sendable {
    let directory: URL
    var vocals: URL { directory.appendingPathComponent("vocals.caf") }
    var music: URL { directory.appendingPathComponent("music.caf") }
}

enum VocalMixError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}

/// Atomic model-window checkpoints survive cancellation, including their overlap samples.
enum VocalChunkCheckpoint {
    static func load(from url: URL, sampleCount: Int) -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count == sampleCount * MemoryLayout<Float>.stride else { return nil }
        var samples = [Float](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples.allSatisfy(\.isFinite) ? samples : nil
    }
    static func save(_ samples: [Float], to url: URL) throws {
        guard samples.allSatisfy(\.isFinite) else { throw VocalMixError.invalid("The model produced invalid audio. Try restarting preparation.") }
        try samples.withUnsafeBytes { try Data($0).write(to: url, options: .atomic) }
    }
}

/// One separation at a time. PCM and overlap state are bounded to a single model window.
actor VocalSeparator {
    static let shared = VocalSeparator()
    static let revision = "8b4d48132d579d5aa53fb0569de605c64318a2af"
    private var running = false
    private var loadedModel: MLModel?
    private let directory: URL?
    init(directory: URL? = nil) { self.directory = directory }
    private var root: URL {
        directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VocalMix", isDirectory: true)
    }
    func prepare(source: URL, progress: @Sendable @escaping (String, Double?) -> Void) async throws -> VocalStems {
        guard !StemsFile.isCandidate(source) else { throw VocalMixError.invalid("This song already contains isolated stems.") }
        guard !running else { throw VocalMixError.invalid("Another song is being prepared. Wait for it to finish or cancel it first.") }
        running = true
        defer { running = false; if Task.isCancelled { loadedModel = nil } }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root; var values = URLResourceValues(); values.isExcludedFromBackup = true; try excluded.setResourceValues(values)
        let cache = try cacheDirectory(source: source)
        let result = VocalStems(directory: cache)
        try Task.checkCancellation()
        if [cache.appendingPathComponent("complete"), result.vocals, result.music].allSatisfy({ fm.fileExists(atPath: $0.path) }) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: cache.path)
            return result
        }
        let modelURL = try await installModel(progress: progress)
        try Task.checkCancellation()
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        var succeeded = false
        defer { if !succeeded && !Task.isCancelled { try? fm.removeItem(at: cache) } }
        let decoded = cache.appendingPathComponent("input.caf")
        progress("Reading audio…", nil)
        let decodedMarker = cache.appendingPathComponent("decoded")
        if !fm.fileExists(atPath: decodedMarker.path) || !fm.fileExists(atPath: decoded.path) {
            try await decode(source: source, destination: decoded)
            try Data().write(to: decodedMarker, options: .atomic)
        }
        let configuration = MLModelConfiguration()
        // This conversion is validated for CPU/GPU; its attention graph is not ANE-safe.
        configuration.computeUnits = .cpuAndGPU
        let model: MLModel
        if let loadedModel { model = loadedModel }
        else { model = try MLModel(contentsOf: modelURL, configuration: configuration); loadedModel = model }
        try await separate(decoded: decoded, result: result, model: model, progress: progress)
        try Task.checkCancellation()
        try Data().write(to: cache.appendingPathComponent("complete"), options: .atomic)
        try? fm.removeItem(at: decoded)
        try? fm.removeItem(at: decodedMarker)
        for chunk in (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [] where chunk.lastPathComponent.hasPrefix("chunk-") { try? fm.removeItem(at: chunk) }
        succeeded = true
        NotificationCenter.default.post(name: .medioVocalStemsReady, object: nil, userInfo: ["path": source.path])
        return result
    }
    private func cacheDirectory(source: URL) throws -> URL {
        var source = source
        source.removeAllCachedResourceValues()
        let attributes = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let identity = "\(source.path)|\(attributes.fileSize ?? 0)|\(attributes.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(Self.revision)"
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key, isDirectory: true)
    }
    func cachedStems(source: URL) -> VocalStems? {
        guard let cache = try? cacheDirectory(source: source) else { return nil }
        let stems = VocalStems(directory: cache)
        guard [cache.appendingPathComponent("complete"), stems.vocals, stems.music].allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cache.path)
        return stems
    }
    func releaseModel() { if !running { loadedModel = nil } }
    func trimCache(keeping current: URL, protected: [URL] = []) {
        guard !running else { return }
        let fm = FileManager.default
        let candidates = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.count == 64 }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        var bytes: Int64 = 0
        let currentPath = current.standardizedFileURL.path
        let protectedFolders = Dictionary(protected.filter { $0.standardizedFileURL.path != currentPath }.map { ($0.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
        let protectedPaths = Set(protectedFolders.keys)
        for folder in [current] + Array(protectedFolders.values) + candidates.filter({ $0.standardizedFileURL.path != currentPath && !protectedPaths.contains($0.standardizedFileURL.path) }) {
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            let size = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            if folder.standardizedFileURL.path != currentPath && !protectedPaths.contains(folder.standardizedFileURL.path) && bytes + size > 512 * 1_048_576 { try? fm.removeItem(at: folder) }
            else { bytes += size }
        }
    }
    private func installModel(progress: @Sendable (String, Double?) -> Void) async throws -> URL {
        let fm = FileManager.default
        let compiled = root.appendingPathComponent("\(Self.revision).mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: compiled.path) { return compiled }
        guard await OnlineAccessStore.shared.masterEnabled else {
            throw VocalMixError.invalid(String(localized: "Enable Internet Access to download the separation model."))
        }
        let package = root.appendingPathComponent("HTDemucs_CoreML_FP16.mlpackage", isDirectory: true)
        defer { try? fm.removeItem(at: package) }
        for (index, path) in ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"].enumerated() {
            try Task.checkCancellation()
            guard await OnlineAccessStore.shared.masterEnabled else { throw CancellationError() }
            progress("Downloading separation model (one time)…", Double(index) / 3)
            let url = URL(string: "https://huggingface.co/dexxdean/htdemucs-coreml/resolve/\(Self.revision)/HTDemucs_CoreML_FP16.mlpackage/\(path)")!
            let (temporary, response) = try await PrivateOnlineSession.shared.download(from: url)
            defer { try? fm.removeItem(at: temporary) }
            guard await OnlineAccessStore.shared.masterEnabled else { throw CancellationError() }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw VocalMixError.invalid("The model download failed. Check your connection and try again.") }
            let hashes = ["14606502456a841e914dd1231cefd357eaf4cf3e2e7323c939543ab49f661b4c", "307ddf24af60111ba821d4ad6bf2d1d987d6531ca2f487b6a95ec16a16a9c644", "efab790ad07d93faeb5a19b6e1eedad8c37ad351563a891a153fce307811c099"]
            let handle = try FileHandle(forReadingFrom: temporary)
            defer { try? handle.close() }
            var digest = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation(); digest.update(data: data)
            }
            guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == hashes[index] else {
                throw VocalMixError.invalid("The model download is incomplete or damaged. Please try again.")
            }
            let destination = package.appendingPathComponent(path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: temporary, to: destination)
        }
        progress("Preparing the model for this device…", nil)
        let temporary = try MLModel.compileModel(at: package)
        defer { try? fm.removeItem(at: temporary) }
        try Task.checkCancellation()
        try fm.moveItem(at: temporary, to: compiled)
        return compiled
    }
    private func decode(source: URL, destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard try await !asset.load(.hasProtectedContent), let track = try await asset.loadTracks(withMediaType: .audio).first else { throw VocalMixError.invalid("This file has no readable audio.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        guard reader.canAdd(output) else { throw VocalMixError.invalid("This audio format cannot be prepared.") }
        reader.add(output)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: true)!
        let file = try AVAudioFile(forWriting: destination, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: true)
        guard reader.startReading() else { throw reader.error ?? VocalMixError.invalid("Unable to read audio.") }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try autoreleasepool {
                let count = CMSampleBufferGetNumSamples(sample)
                guard count > 0, let block = CMSampleBufferGetDataBuffer(sample), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { throw VocalMixError.invalid("Invalid decoded audio.") }
                buffer.frameLength = AVAudioFrameCount(count)
                guard let data = buffer.mutableAudioBufferList.pointee.mBuffers.mData,
                      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 8, destination: data) == kCMBlockBufferNoErr else { throw VocalMixError.invalid("Unable to decode audio samples.") }
                try file.write(from: buffer)
            }
        }
        guard reader.status == .completed else { throw reader.error ?? VocalMixError.invalid("Audio reading did not complete.") }
    }
    private func separate(decoded: URL, result: VocalStems, model: MLModel, progress: @Sendable (String, Double?) -> Void) async throws {
        guard let shape = model.modelDescription.inputDescriptionsByName["audio"]?.multiArrayConstraint?.shape,
              shape.count == 3, shape[1].intValue == 2 else { throw VocalMixError.invalid("Unexpected separation model format.") }
        let window = shape[2].intValue, overlap = 44_100
        guard window > overlap else { throw VocalMixError.invalid("Invalid model window.") }
        let hop = window - overlap
        let input = try AVAudioFile(forReading: decoded)
        let total = Int(input.length)
        guard total > 0 else { throw VocalMixError.invalid("This audio file is empty.") }
        let format = input.processingFormat
        let vocals = try AVAudioFile(forWriting: result.vocals, settings: format.settings)
        let music = try AVAudioFile(forWriting: result.music, settings: format.settings)
        var pending = [[Float]](repeating: [Float](repeating: 0, count: overlap), count: 2)
        for start in stride(from: 0, to: total, by: hop) {
            try Task.checkCancellation()
            try autoreleasepool {
                input.framePosition = AVAudioFramePosition(start)
                let frames = min(window, total - start), written = min(hop, total - start)
                let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(window))!
                try input.read(into: pcm, frameCount: AVAudioFrameCount(frames))
                let checkpoint = result.directory.appendingPathComponent("chunk-\(start).pcm")
                var output = [Float](repeating: 0, count: window * 2)
                let saved = VocalChunkCheckpoint.load(from: checkpoint, sampleCount: output.count)
                if let saved {
                    output = saved
                } else {
                    let tensor = try MLMultiArray(shape: shape, dataType: .float32)
                    let pointer = tensor.dataPointer.assumingMemoryBound(to: Float.self)
                    pointer.initialize(repeating: 0, count: tensor.count)
                    for channel in 0..<2 {
                        pointer.advanced(by: channel * window).update(from: pcm.floatChannelData![channel], count: frames)
                    }
                    let prediction = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": tensor]))
                    try Task.checkCancellation()
                    guard let stems = prediction.featureValue(for: "sources")?.multiArrayValue,
                          stems.shape.map(\.intValue) == [1, 4, 2, window] else { throw VocalMixError.invalid("Unexpected model output.") }
                    let channelStride = stems.strides[2].intValue, sampleStride = stems.strides[3].intValue
                    if stems.dataType == .float32 {
                        let values = stems.dataPointer.assumingMemoryBound(to: Float.self)
                        if sampleStride == 1 {
                            output.withUnsafeMutableBufferPointer { destination in
                                for c in 0..<2 { destination.baseAddress!.advanced(by: c * window).update(from: values.advanced(by: c * channelStride), count: window) }
                            }
                        } else {
                            for c in 0..<2 { for f in 0..<window { output[c * window + f] = values[c * channelStride + f * sampleStride] } }
                        }
                    } else if #available(iOS 16, *), stems.dataType == .float16 {
                        let values = stems.dataPointer.assumingMemoryBound(to: Float16.self)
                        for c in 0..<2 { for f in 0..<window { output[c * window + f] = Float(values[c * channelStride + f * sampleStride]) } }
                    } else { throw VocalMixError.invalid("Unsupported model audio precision.") }
                    try VocalChunkCheckpoint.save(output, to: checkpoint)
                }
                let voice = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(written))!
                let backing = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(written))!
                voice.frameLength = AVAudioFrameCount(written); backing.frameLength = AVAudioFrameCount(written)
                output.withUnsafeBufferPointer { samples in
                    for channel in 0..<2 {
                        let estimate = samples.baseAddress!.advanced(by: channel * window)
                        let voiceSamples = voice.floatChannelData![channel]
                        voiceSamples.update(from: estimate, count: written)
                        if start > 0 {
                            for frame in 0..<min(overlap, written) {
                                let weight = Float(frame + 1) / Float(overlap + 1)
                                voiceSamples[frame] = pending[channel][frame] * (1 - weight) + estimate[frame] * weight
                            }
                        }
                        // Accelerate computes the residual in one vector operation.
                        vDSP_vsub(voiceSamples, 1, pcm.floatChannelData![channel], 1, backing.floatChannelData![channel], 1, vDSP_Length(written))
                        pending[channel].withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: estimate.advanced(by: hop), count: overlap) }
                    }
                }
                try vocals.write(from: voice); try music.write(from: backing)
                progress(saved == nil ? "Separating vocals and background music…" : "Resuming prepared audio…", Double(start + written) / Double(total))
            }
            // Let cached-song lookups and player handoffs run between inference windows.
            await Task.yield()
        }
    }
}

@MainActor
final class VocalMixController: ObservableObject {
    static let shared = VocalMixController()
    @Published private(set) var preparing = false
    @Published private(set) var preparingPath: String?
    @Published private(set) var status = ""
    @Published private(set) var progress: Double?
    private(set) var preparedDirectory: URL?
    @Published private(set) var preparedPath: String?
    @Published private(set) var error: String?
    @Published var vocalLevel = 1.0
    @Published var musicLevel = 1.0
    private var job: Task<Void, Never>?
    private var preparationID: UUID?
    func prepare(path: String, player: AudioPlaybackService) {
        guard !preparing, VocalMixSupport.available, !StemsFile.isCandidate(URL(fileURLWithPath: path)), RemoteMediaIdentity(path)?.isStems != true else { return }
        let id = UUID()
        preparationID = id
        preparing = true; preparingPath = path; error = nil; progress = nil; status = "Preparing…"
        job = Task {
            do {
                await IdleVocalPreparation.shared.yieldToForeground()
                try Task.checkCancellation()
                let stems = try await VocalSeparator.shared.prepare(source: URL(fileURLWithPath: path)) { text, fraction in
                    Task { @MainActor in
                        guard self.preparationID == id, self.preparing, self.job?.isCancelled != true else { return }
                        self.status = text; self.progress = fraction
                    }
                }
                try Task.checkCancellation()
                try await player.installVocalMix(path: path, stems: stems)
                preparedDirectory = stems.directory
                preparedPath = path; vocalLevel = 1; musicLevel = 1
                status = "Ready"
                await VocalSeparator.shared.trimCache(keeping: stems.directory)
                await VocalSeparator.shared.releaseModel()
            } catch is CancellationError { status = "Preparation cancelled" }
            catch {
                if Task.isCancelled { status = "Preparation cancelled" }
                else { self.error = error.localizedDescription; status = "Couldn’t prepare this song" }
            }
            preparing = false; preparingPath = nil; job = nil; preparationID = nil
        }
    }
    private var restoringPath: String?
    func restoreCached(path: String, player: AudioPlaybackService, separator: VocalSeparator = .shared) {
        guard !preparing, !player.hasVocalMix(path: path), restoringPath != path,
              !StemsFile.isCandidate(URL(fileURLWithPath: path)), RemoteMediaIdentity(path)?.isStems != true else { return }
        restoringPath = path
        Task {
            defer { if restoringPath == path { restoringPath = nil } }
            guard let stems = await separator.cachedStems(source: URL(fileURLWithPath: path)), !preparing else { return }
            do {
                try await player.installVocalMix(path: path, stems: stems)
                guard player.hasVocalMix(path: path) else { return }
                preparedDirectory = stems.directory; preparedPath = path
                update(player: player, path: path)
            } catch { /* A queue change leaves the cached stems available for the next visit. */ }
        }
    }
    func cancel() { job?.cancel(); if preparing { status = "Cancelling after the current processing step…" } }
    func update(player: AudioPlaybackService, path: String) {
        player.setVocalMix(path: path, vocals: Float(vocalLevel), music: Float(musicLevel))
    }
}

struct VocalMixPanel: View {
    let path: String
    let title: String
    let player: AudioPlaybackService
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var mix = VocalMixController.shared
    @ObservedObject private var background = VocalPreparationStatus.shared
    @ObservedObject private var playback = AppContainer.shared.playbackStore
    private var ready: Bool { player.hasVocalMix(path: path) }
    @ViewBuilder var body: some View {
        if StemsFile.isCandidate(URL(fileURLWithPath: path)) || RemoteMediaIdentity(path)?.isStems == true {
            StemsMixPanel(path: path, title: title, player: player)
        } else { separatedMix }
    }
    private var separatedMix: some View {
        CompatibleNavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    SongArtworkView(path: path, size: 160, cornerRadius: 18)
                        .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
                    VStack(spacing: 6) {
                        Text(title).font(.title2.bold()).multilineTextAlignment(.center)
                        Text("Vocals & Music").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if VocalMixSupport.available {
                        if ready {
                            VStack(spacing: 30) {
                                level("Vocals", icon: "mic.fill", value: $mix.vocalLevel)
                                level("Background Music", icon: "music.note", value: $mix.musicLevel)
                            }.padding(22).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
                            HStack {
                                Button("Vocals Only") { mix.vocalLevel = 1; mix.musicLevel = 0 }
                                Spacer()
                                Button("Instrumental") { mix.vocalLevel = 0; mix.musicLevel = 1 }
                            }.font(.subheadline.weight(.semibold))
                            Button {
                                Task { if playback.playback.isPlaying { await player.pause() } else { await player.play() } }
                            } label: { Image(systemName: playback.playback.isPlaying ? "pause.fill" : "play.fill").font(.largeTitle).frame(width: 64, height: 64) }
                                .accessibilityLabel(playback.playback.isPlaying ? "Pause" : "Play")
                            Button("Reset Levels") { mix.vocalLevel = 1; mix.musicLevel = 1 }
                            Text("Changes apply immediately to this song. Separation may leave traces of vocals or instruments.").font(.footnote).foregroundStyle(.secondary)
                        } else if mix.preparing || background.path == path {
                            VStack(spacing: 16) {
                                if let progress = mix.preparing ? mix.progress : background.progress { ProgressView(value: progress) } else { ProgressView() }
                                Text(mix.preparing ? mix.status : background.status).font(.subheadline)
                                Text("Keep Medio open while preparing. Longer songs and older supported devices take more time.").font(.footnote).foregroundStyle(.secondary)
                                Button("Cancel Preparation", role: .cancel) { if mix.preparing { mix.cancel() } else { IdleVocalPreparation.shared.cancel() } }
                            }
                        } else {
                            VStack(spacing: 16) {
                                Text("Turn the vocals down to sing along, or quiet the music to hear the voice.").font(.body)
                                Button { mix.prepare(path: path, player: player) } label: {
                                    Label("Prepare This Song", systemImage: "waveform").font(.headline).frame(maxWidth: .infinity).padding(10)
                                }.buttonStyle(.borderedProminent).tint(.pink)
                                Text("First use downloads the separation model (about 245 MB). After that, processing works offline on this device. Your audio is never uploaded; the original file stays unchanged.").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let error = background.errors[path] { Text(error).foregroundStyle(.red).font(.footnote) }
                    if let error = mix.error { Text(error).foregroundStyle(.red).font(.footnote).accessibilityIdentifier("vocal_mix_error") }
                    Text(VocalMixSupport.requirement).font(.footnote).foregroundStyle(.secondary)
                }.padding(24)
            }.background(Color(.systemGroupedBackground)).tint(.pink).navigationTitle("Vocals & Music").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: mix.vocalLevel) { _ in mix.update(player: player, path: path) }
            .onChange(of: mix.musicLevel) { _ in mix.update(player: player, path: path) }
            .onChange(of: playback.nowPlaying?.id) { value in if value != path { mix.cancel(); dismiss() } }
        }
    }
    private func level(_ label: String, icon: String, value: Binding<Double>) -> some View {
        VStack(spacing: 12) {
            HStack { Label(label, systemImage: icon).font(.headline); Spacer(); Text(value.wrappedValue == 0 ? "Muted" : "\(Int((value.wrappedValue * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary) }
            Slider(value: value, in: 0...1).tint(.pink).accessibilityLabel(label).accessibilityValue("\(Int((value.wrappedValue * 100).rounded())) percent")
            HStack { Text("Silent"); Spacer(); Text("Full") }.font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension VocalSeparator {
    /// Idle work never starts a model download or changes the active player's audio mix.
    func hasInstalledModel() -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("\(Self.revision).mlmodelc").path)
    }
}

enum VocalPreparationPlan {
    static func prioritizedPaths(current: String?, queued: [String]) -> [String] {
        var seen = Set<String>()
        let priority = (current.map { [$0] } ?? []) + queued
        return priority.filter { seen.insert($0).inserted }
    }
}

@MainActor
final class VocalPreparationStatus: ObservableObject {
    static let shared = VocalPreparationStatus()
    @Published var path: String?
    @Published var progress: Double?
    @Published var status = ""
    @Published var errors: [String: String] = [:]
    func clear(path: String) { if self.path == path { self.path = nil; progress = nil; status = "" } }
}

@MainActor
final class IdleVocalPreparation {
    static let shared = IdleVocalPreparation()
    private var work: Task<Void, Never>?
    private var workID: UUID?
    private var currentPreparation: Task<VocalStems, Error>?
    private var preparationID: UUID?
    private var songs: [FileInfo] = []
    private weak var playback: PlaybackStore?
    private var allowed = false
    func configure(songs: [FileInfo], playback: PlaybackStore, allowed: Bool) {
        let changed = self.allowed != allowed || self.songs != songs || self.playback !== playback
        self.songs = songs; self.playback = playback; self.allowed = allowed
        if changed {
            cancel()
            activity()
        }
    }
    func cancel() { currentPreparation?.cancel(); work?.cancel() }
    func yieldToForeground() async {
        let pending = work
        let preparation = currentPreparation
        cancel()
        _ = await preparation?.result
        await pending?.value
    }
    func activity() {
        if !allowed || MediaBackgroundPolicy.isRestricted || ProcessInfo.processInfo.isLowPowerModeEnabled {
            cancel()
            Task { await VocalSeparator.shared.releaseModel() }
            return
        }
        // Ordinary taps must not starve the active song's preparation.
        if let currentPreparation, !currentPreparation.isCancelled { return }
        let previous = work
        previous?.cancel()
        let id = UUID()
        workID = id
        work = Task(priority: .utility) { [weak self] in
            defer {
                if self?.workID == id { self?.work = nil; self?.workID = nil }
                Task { await VocalSeparator.shared.releaseModel() }
            }
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                // A cancelled session can still be finishing an inference window.
                // Wait for its cleanup before starting another separation.
                await previous?.value
                try Task.checkCancellation()
                guard let self, self.allowed, !MediaBackgroundPolicy.isRestricted,
                      !ProcessInfo.processInfo.isLowPowerModeEnabled,
                      VocalMixSupport.available,
                      !VocalMixController.shared.preparing else { return }
                let installed = await VocalSeparator.shared.hasInstalledModel()
                let requested = PlayerLayoutStore.shared.tiles.contains { $0.control == .vocals || $0.control == .instruments }
                guard installed || requested else { return }
                let current = self.playback?.nowPlaying?.id
                let queued = (self.playback?.queue ?? []).dropFirst(max(0, self.playback?.currentIndex ?? 0)).prefix(3).map(\.id)
                // Keep idle work close to playback instead of walking and statting
                // every cached song in a large queue after ordinary interactions.
                let priority = Array(VocalPreparationPlan.prioritizedPaths(current: current, queued: queued).prefix(3))
                guard !priority.isEmpty else { return }
                let songs = self.songs
                let candidateTask = Task.detached(priority: .utility) {
                    let wanted = Set(priority)
                    var lookup: [String: FileInfo] = [:]
                    for song in songs {
                        try Task.checkCancellation()
                        if !song.isDirectory, song.fileType == .music, !StemsFile.isCandidate(URL(fileURLWithPath: song.id)),
                           RemoteMediaIdentity(song.id) == nil, wanted.contains(song.id), lookup[song.id] == nil {
                            lookup[song.id] = song
                            if lookup.count == wanted.count { break }
                        }
                    }
                    return priority.compactMap { lookup[$0] }
                }
                let candidates = try await withTaskCancellationHandler {
                    try await candidateTask.value
                } onCancel: { candidateTask.cancel() }
                var preparedCount = 0
                for song in candidates {
                    try Task.checkCancellation()
                    guard self.allowed, !MediaBackgroundPolicy.isRestricted,
                          !ProcessInfo.processInfo.isLowPowerModeEnabled,
                          !VocalMixController.shared.preparing else { return }
                    if await VocalSeparator.shared.cachedStems(source: URL(fileURLWithPath: song.id)) != nil { continue }
                    do {
                        let id = UUID()
                        VocalPreparationStatus.shared.errors[song.id] = nil
                        VocalPreparationStatus.shared.path = song.id
                        VocalPreparationStatus.shared.progress = nil
                        VocalPreparationStatus.shared.status = "Preparing…"
                        let preparation = Task.detached(priority: .utility) {
                            try await VocalSeparator.shared.prepare(source: URL(fileURLWithPath: song.id)) { text, fraction in
                                Task { @MainActor in
                                    guard self.preparationID == id, self.currentPreparation?.isCancelled == false,
                                          VocalPreparationStatus.shared.path == song.id else { return }
                                    VocalPreparationStatus.shared.status = text; VocalPreparationStatus.shared.progress = fraction
                                }
                            }
                        }
                        self.currentPreparation = preparation; self.preparationID = id
                        defer { if self.preparationID == id { self.currentPreparation = nil; self.preparationID = nil }; VocalPreparationStatus.shared.clear(path: song.id) }
                        let stems = try await withTaskCancellationHandler {
                            try await preparation.value
                        } onCancel: { preparation.cancel() }
                        try Task.checkCancellation()
                        let protected = VocalMixController.shared.preparedDirectory.map { [$0] } ?? []
                        await VocalSeparator.shared.trimCache(keeping: stems.directory, protected: protected)
                    } catch is CancellationError { throw CancellationError() }
                    catch { if Task.isCancelled { throw CancellationError() }; VocalPreparationStatus.shared.errors[song.id] = error.localizedDescription }
                    // Bound each idle session; the next interaction can schedule another batch.
                    preparedCount += 1
                    if preparedCount >= 2 { return }
                }
            } catch { /* Cancellation is expected as soon as the user interacts. */ }
        }
    }
}

/// A passive recognizer observes touches and immediately fails, leaving UIKit's gestures untouched.
private final class IdleActivityRecognizer: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        IdleVocalPreparation.shared.activity()
        state = .failed
    }
}
private final class IdleActivityView: UIView {
    private weak var monitoredWindow: UIWindow?
    private var observer: IdleActivityRecognizer?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window !== monitoredWindow else { return }
        if let observer { monitoredWindow?.removeGestureRecognizer(observer) }
        monitoredWindow = window
        guard let window else { observer = nil; return }
        let recognizer = IdleActivityRecognizer()
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        observer = recognizer
        window.addGestureRecognizer(recognizer)
    }
}
struct IdleVocalPreparationHost: UIViewRepresentable {
    let songs: [FileInfo]
    let playback: PlaybackStore
    let allowed: Bool
    func makeUIView(context: Context) -> UIView { let view = IdleActivityView(); view.isUserInteractionEnabled = false; return view }
    func updateUIView(_ view: UIView, context: Context) { IdleVocalPreparation.shared.configure(songs: songs, playback: playback, allowed: allowed) }
    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        uiView.removeFromSuperview()
        IdleVocalPreparation.shared.activity()
    }
}

/// Native Stems uses five aligned tracks in one asset, including a complete master.
/// The master and component tracks are mutually exclusive at every setting.
enum NativeStemMode: String, CaseIterable, Hashable { case master, stems }
struct NativeStemSettings: Equatable {
    var mode = NativeStemMode.master
    var levels: [Float] = [1, 1, 1, 1]
    var muted = Set<Int>()
    var solo = Set<Int>()
    mutating func normalize() {
        levels = (0..<4).map { index in
            let value = levels.indices.contains(index) ? levels[index] : 1
            return value.isFinite ? min(1, max(0, value)) : 1
        }
        muted = muted.filter { (0..<4).contains($0) }
        solo = solo.filter { (0..<4).contains($0) }
    }
    func volume(part index: Int) -> Float {
        guard mode == .stems, levels.indices.contains(index), !muted.contains(index),
              solo.isEmpty || solo.contains(index) else { return 0 }
        return levels[index].isFinite ? min(1, max(0, levels[index])) : 0
    }
    var masterVolume: Float { mode == .master ? 1 : 0 }
}
struct NativeStemPlayback {
    let path: String
    let container: StemsContainer
    let settings: NativeStemSettings
}
enum NativeStemAudioMix {
    static func make(container: StemsContainer, settings: NativeStemSettings) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        let levels = [(container.masterTrackID, settings.masterVolume)] + container.parts.enumerated().map { ($0.element.trackID, settings.volume(part: $0.offset)) }
        mix.inputParameters = levels.map { trackID, volume in
            let parameter = AVMutableAudioMixInputParameters()
            parameter.trackID = trackID
            parameter.setVolume(volume, at: .zero)
            return parameter
        }
        return mix
    }
}

struct StemsMixPanel: View {
    let path: String
    let title: String
    @ObservedObject var player: AudioPlaybackService
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var playback = AppContainer.shared.playbackStore
    private var state: NativeStemPlayback? { player.nativeStemPlayback?.path == path ? player.nativeStemPlayback : nil }
    var body: some View {
        CompatibleNavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        SongArtworkView(path: path, size: 72, cornerRadius: 12)
                        Text(title).font(.headline)
                    }
                }
                if let state {
                    Section {
                        Picker("Playback", selection: Binding(get: { state.settings.mode }, set: { value in player.updateNativeStems(path: path) { $0.mode = value } })) {
                            Text("Original Mix").tag(NativeStemMode.master)
                            Text("Stems").tag(NativeStemMode.stems)
                        }.pickerStyle(.segmented).accessibilityIdentifier("native_stems_mode")
                    } footer: {
                        Text("Original Mix plays the mastered stereo track. Stems plays the four isolated parts together on the same timeline.")
                        if state.container.hasMasteringDSP {
                            Text("The component mix does not apply the original mastering processing.")
                        }
                    }
                    ForEach(Array(state.container.parts.enumerated()), id: \.element.id) { index, part in
                        Section {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text(part.name).font(.headline)
                                    Spacer()
                                    Text("\(Int((state.settings.levels[index] * 100).rounded()))%")
                                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Slider(value: Binding(get: { Double(state.settings.levels[index]) }, set: { value in
                                    player.updateNativeStems(path: path) { $0.mode = .stems; $0.levels[index] = Float(value) }
                                }), in: 0...1)
                                    .tint(Color(uiColor: UIColor(hexRGBA: ((UInt32(part.colorHex.dropFirst(), radix: 16) ?? 0x9972CF) << 8) | 0xff)))
                                    .accessibilityLabel(part.name)
                                    .accessibilityIdentifier("native_stem_level_\(index)")
                                HStack(spacing: 16) {
                                    Toggle("Mute", isOn: toggle(index: index, solo: false, selected: state.settings.muted.contains(index)))
                                    Toggle("Solo", isOn: toggle(index: index, solo: true, selected: state.settings.solo.contains(index)))
                                }.toggleStyle(.button)
                            }.padding(.vertical, 6)
                        }
                    }
                    Section {
                        Button("Reset Levels") { player.updateNativeStems(path: path) { settings in
                            settings.levels = [1, 1, 1, 1]; settings.muted = []; settings.solo = []
                        } }
                        Button(playback.playback.isPlaying ? "Pause" : "Play", systemImage: playback.playback.isPlaying ? "pause.fill" : "play.fill") {
                            Task { if playback.playback.isPlaying { await player.pause() } else { await player.play() } }
                        }
                    }
                } else if player.nativeStemLoading.contains(path) {
                    ProgressView("Loading Stems…")
                } else if playback.nowPlaying?.id != path {
                    Section {
                        Button("Play This Song", systemImage: "play.fill") {
                            Task {
                                await player.setQueue([MediaItem(id: path, title: title, artist: nil, album: nil, isVideo: false)], startAt: 0)
                                await player.play()
                            }
                        }
                    }
                } else {
                    Text("This file or server stream does not expose four isolated stem tracks. The original mix remains available.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Stems").navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("native_stems_panel")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
    private func toggle(index: Int, solo: Bool, selected: Bool) -> Binding<Bool> {
        Binding(get: { selected }, set: { value in
            player.updateNativeStems(path: path) { settings in
                settings.mode = .stems
                if solo { if value { settings.solo.insert(index) } else { settings.solo.remove(index) } }
                else { if value { settings.muted.insert(index) } else { settings.muted.remove(index) } }
            }
        })
    }
}
