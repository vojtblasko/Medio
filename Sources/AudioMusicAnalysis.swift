import Foundation
import AVFoundation
import SoundAnalysis

/// Bounded, read-only analysis of a 30-second middle excerpt. No audio leaves the device.
enum AudioMusicAnalysis {
    private static let worker = AnalysisWorker()

    /// Keep expensive classifiers and PCM buffers to one song at a time, even when
    /// a foreground request overlaps library preparation.
    private actor AnalysisWorker {
        func analyze(path: String) throws -> [MusicDetail] {
            try Task.checkCancellation()
            return try AudioMusicAnalysis.analyzeFile(path: path)
        }
    }

    static func fingerprint(_ song: FileInfo) -> String {
        if RemoteMediaIdentity(song.id) != nil {
            return "server-audio-v3:" + [RemoteMediaIdentity(song.id)!.lyricsIdentity, String(song.fileSizeBytes ?? -1), String(song.fileModificationDate?.timeIntervalSince1970 ?? 0)].joined(separator: "\u{1f}")
        }
        return "v1:\(song.fileSizeBytes ?? -1):\(song.fileModificationDate?.timeIntervalSince1970 ?? 0)"
    }
    static func matchesFingerprint(_ saved: String?, _ current: String) -> Bool {
        guard let saved else { return false }
        if saved == current { return true }
        if saved.hasPrefix("server-audio-v2:"), current.hasPrefix("server-audio-v3:") {
            let old = saved.dropFirst("server-audio-v2:".count).components(separatedBy: "\u{1f}")
            let new = current.dropFirst("server-audio-v3:".count).components(separatedBy: "\u{1f}")
            return old.count >= 8 && new.count == 3 && old[6] == new[1] && old[7] == new[2]
        }
        return false
    }
    static func analyze(path: String) async throws -> [MusicDetail] {
        try Task.checkCancellation()
        var temporary: URL?
        let localPath: String
        if let remote = RemoteMediaIdentity(path) {
            if let downloaded = RemoteDownloads.localURL(path) { localPath = downloaded.path }
            else {
                let connection = try await MainActor.run { try ExternalSourceStore.shared.connection(remote.serverID) }
                let url = try await OpenSubsonicClient.shared.analysisAudioFile(connection: connection, songID: remote.songID)
                temporary = url
                localPath = url.path
            }
        } else { localPath = path }
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        try Task.checkCancellation()
        let task = Task.detached(priority: .utility) { try await worker.analyze(path: localPath) }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private static func analyzeFile(path: String) throws -> [MusicDetail] {
        try Task.checkCancellation()
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { throw CategorizationError.invalid("This audio format cannot be analyzed on this device.") }
        let format = file.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw CategorizationError.invalid("This audio format cannot be analyzed on this device.")
        }
        let frameLimit = min(file.length, AVAudioFramePosition(format.sampleRate * 30))
        guard frameLimit > AVAudioFramePosition(format.sampleRate * 3) else {
            throw CategorizationError.invalid("At least three seconds of audio are needed.")
        }
        file.framePosition = max(0, (file.length - frameLimit) / 2)
        let observer = MusicSoundObserver()
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let request = try? SNClassifySoundRequest(classifierIdentifier: .version1)
        var classifying = false
        if let request {
            do { try analyzer.add(request, withObserver: observer); classifying = true }
            catch { classifying = false }
        }
        defer { analyzer.removeAllRequests() }
        let stride = max(1, Int(format.sampleRate / 11025))
        var mono: [Double] = []
        mono.reserveCapacity(Int(frameLimit) / stride)
        var frames: AVAudioFramePosition = 0
        var accumulator = 0.0, accumulated = 0
        while frames < frameLimit {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, frameLimit - frames)))
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            if classifying { analyzer.analyze(buffer, atAudioFramePosition: frames) }
            for index in 0..<Int(buffer.frameLength) {
                var sample = 0.0
                for channel in 0..<Int(format.channelCount) { sample += Double(channels[channel][index]) }
                accumulator += sample / Double(format.channelCount); accumulated += 1
                if accumulated == stride {
                    mono.append(accumulator / Double(stride)); accumulator = 0; accumulated = 0
                }
            }
            frames += AVAudioFramePosition(buffer.frameLength)
        }
        if classifying { analyzer.completeAnalysis() }
        var details = try signalDetails(mono, sampleRate: format.sampleRate / Double(stride))
        if classifying {
            try observer.waitForCompletion()
            details += observer.details()
        }
        return details
    }

    static func signalDetails(_ samples: [Double], sampleRate: Double) throws -> [MusicDetail] {
        try Task.checkCancellation()
        guard samples.count > 2048, sampleRate.isFinite, sampleRate > 0 else { return [] }
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count))
        guard rms > 0.0001 else { return [] } // Silence is not “instrumental” or a musical key.
        let energy = min(100, max(0, (20 * log10(rms) + 60) / 60 * 100))
        var result = [MusicDetail(field: .energy, value: String(format: "%.1f", energy), source: .app,
            note: "RMS loudness proxy from a 30-second excerpt; mastering affects this score. Not a measure of emotion or aggression.")]
        let hop = 256
        var envelope: [Double] = []
        for start in Swift.stride(from: 0, through: samples.count - hop, by: hop) {
            let value = sqrt(samples[start..<start + hop].reduce(0) { $0 + $1 * $1 } / Double(hop))
            envelope.append(value)
        }
        let onset = zip(envelope.dropFirst(), envelope).map { max(0, $0 - $1) }
        let envelopeRate = sampleRate / Double(hop)
        if let tempo = tempo(onsets: onset, rate: envelopeRate) {
            result.append(MusicDetail(field: .bpm, value: String(format: "%.1f", tempo.bpm), source: .app,
                note: "Estimated beat rate (70–180 BPM). Half/double-tempo ambiguity is possible."))
            result.append(MusicDetail(field: .danceability, value: String(format: "%.1f", tempo.strength * 100), source: .app,
                note: "Beat regularity proxy, not a trained danceability rating. Based on a 30-second excerpt."))
        }
        if let key = try musicalKey(samples, sampleRate: sampleRate) {
            result.append(MusicDetail(field: .key, value: key, source: .app,
                note: "Estimated pitch-class profile. Polyphony, tuning and key changes can make this uncertain. Major/minor does not determine mood."))
        }
        return result
    }

    static func tempo(onsets: [Double], rate: Double) -> (bpm: Double, strength: Double)? {
        guard rate.isFinite, rate > 0, Double(onsets.count) > rate * 3 else { return nil }
        var best = (lag: 0, score: 0.0)
        for lag in max(1, Int(rate * 60 / 180))...max(1, Int(rate * 60 / 70)) where lag < onsets.count {
            var dot = 0.0, aa = 0.0, bb = 0.0
            for index in lag..<onsets.count {
                let a = onsets[index], b = onsets[index - lag]
                dot += a * b; aa += a * a; bb += b * b
            }
            let score = dot / max(1e-12, sqrt(aa * bb))
            if score > best.score { best = (lag, score) }
        }
        guard best.lag > 0, best.score >= 0.25 else { return nil }
        return (rate * 60 / Double(best.lag), min(1, best.score))
    }

    private static func musicalKey(_ samples: [Double], sampleRate: Double) throws -> String? {
        let size = 2048
        let window = (0..<size).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(size - 1)) }
        let tones = (48..<84).compactMap { midi -> (pitch: Int, coefficient: Double)? in
            let frequency = 440 * pow(2, Double(midi - 69) / 12)
            guard frequency < sampleRate / 2 else { return nil }
            return (midi % 12, 2 * cos(2 * .pi * frequency / sampleRate))
        }
        var windowed = [Double](repeating: 0, count: size)
        var chroma = [Double](repeating: 0, count: 12)
        for start in Swift.stride(from: 0, through: samples.count - size, by: max(size, Int(sampleRate / 2))) {
            try Task.checkCancellation()
            for index in 0..<size { windowed[index] = samples[start + index] * window[index] }
            for (pitch, coefficient) in tones {
                var previous = 0.0, earlier = 0.0
                for index in 0..<size {
                    let current = windowed[index] + coefficient * previous - earlier
                    earlier = previous; previous = current
                }
                let power = max(0, earlier * earlier + previous * previous - coefficient * earlier * previous)
                chroma[pitch] += sqrt(power)
            }
        }
        let profiles = [
            [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88],
            [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        ]
        let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
        var ranked: [(String, Double)] = []
        for (mode, profile) in profiles.enumerated() {
            for root in 0..<12 {
                let rotated = (0..<12).map { profile[($0 - root + 12) % 12] }
                ranked.append((names[root] + (mode == 0 ? " major" : " minor"), correlation(chroma, rotated)))
            }
        }
        ranked.sort { $0.1 > $1.1 }
        guard ranked[0].1 > 0.55, ranked[0].1 - ranked[1].1 > 0.06 else { return nil }
        return ranked[0].0
    }
    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
        let aa = a.map { $0 - ma }, bb = b.map { $0 - mb }
        return zip(aa, bb).reduce(0) { $0 + $1.0 * $1.1 } / max(1e-12, sqrt(aa.reduce(0) { $0 + $1 * $1 } * bb.reduce(0) { $0 + $1 * $1 }))
    }
}

private final class MusicSoundObserver: NSObject, SNResultsObserving, @unchecked Sendable {
    private let condition = NSCondition()
    private var completed = false
    private var averages: [String: Double] = [:]
    private var count = 0
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        condition.lock(); defer { condition.unlock() }
        count += 1
        for item in result.classifications { averages[item.identifier, default: 0] += item.confidence }
    }
    func request(_ request: SNRequest, didFailWithError error: Error) { finish() }
    func requestDidComplete(_ request: SNRequest) { finish() }
    private func finish() {
        condition.lock(); completed = true; condition.broadcast(); condition.unlock()
    }
    func waitForCompletion() throws {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(15)
        while !completed && Date() < deadline {
            try Task.checkCancellation()
            _ = condition.wait(until: Date().addingTimeInterval(0.1))
        }
    }
    func details() -> [MusicDetail] {
        condition.lock(); defer { condition.unlock() }
        guard count > 0 else { return [] }
        let scores = averages.mapValues { $0 / Double(count) }
        func strongest(_ words: [String]) -> Double {
            scores.filter { key, _ in words.contains { key.contains($0) } }.values.max() ?? 0
        }
        var result: [MusicDetail] = []
        let voice = strongest(["singing", "rapping", "speech", "choir", "vocal"])
        let instrumental = strongest(["instrumental"])
        if max(voice, instrumental) >= 0.45 {
            result.append(MusicDetail(field: .vocals, value: voice >= instrumental ? "Vocals detected" : "Likely instrumental", source: .app,
                note: "On-device sound classifier, excerpt only. Absence of detected vocals is not proof of an instrumental track."))
        }
        let acoustic = strongest(["acoustic_guitar", "piano", "violin", "cello", "flute", "saxophone", "trumpet", "harp"])
        let electronic = strongest(["synthesizer", "electronic_music", "drum_machine"])
        if max(acoustic, electronic) >= 0.35 {
            result.append(MusicDetail(field: .acousticness, value: String(format: "%.1f", 100 * acoustic / max(0.001, acoustic + electronic)), source: .app,
                note: "Low-confidence acoustic/electronic instrument-evidence ratio from Apple's on-device sound classifier; not a calibrated acousticness probability."))
        }
        return result
    }
}
