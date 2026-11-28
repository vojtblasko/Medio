import SwiftUI
import Combine
@preconcurrency import AVFoundation

/// Configuration screens do not subscribe to the 10 Hz transition-progress publisher.
@MainActor private final class MixSettingsObserver: ObservableObject {
    let controller = AutoMixController.shared
    private var subscription: AnyCancellable?
    init() {
        subscription = Publishers.CombineLatest3(controller.$configuration, controller.$session, controller.$overrides)
            .dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

struct AutoMixPanel: View {
    let collectionID: String
    let title: String
    let items: [FileInfo]
    @EnvironmentObject private var container: AppContainer
    @StateObject private var settings = MixSettingsObserver()
    @State private var starting = false
    @State private var showDefaults = false
    private var autoMix: AutoMixController { settings.controller }
    private var isGlobal: Bool { collectionID == "global" }
    private var tracks: [MediaItem] {
        if isGlobal { return container.playbackStore.queue }
        return items.filter { !$0.isDirectory && $0.fileType == .music }.map {
            MediaItem(id: $0.id, title: $0.displayName, artist: $0.author, album: $0.album,
                      genre: $0.genre, year: $0.year, isVideo: false, durationMs: $0.durationMs)
        }
    }
    private var editingCollectionID: String { isGlobal ? autoMix.session?.collectionID ?? "queue" : collectionID }
    private var enabled: Binding<Bool> {
        Binding(get: {
            isGlobal ? autoMix.configuration.enabled : autoMix.isEnabled(collectionID: collectionID)
        }, set: { enabled in
            MedioHaptics.selection()
            if isGlobal {
                if enabled, autoMix.session == nil, tracks.filter({ !$0.isVideo }).count > 1 {
                    autoMix.activate(collectionID: "queue", title: String(localized: "Queue"), items: tracks)
                    autoMix.selectCollectionForNextQueue("queue"); autoMix.prepare(queue: tracks)
                } else { autoMix.configuration.enabled = enabled }
            } else if enabled { autoMix.activate(collectionID: collectionID, title: title, items: tracks) }
            else { autoMix.deactivate(collectionID: collectionID) }
        })
    }
    var body: some View {
        let songs = tracks
        let metadata = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack {
                    Toggle("AutoMix", isOn: enabled).font(.headline)
                        .tint(.green)
                        .disabled(!isGlobal && songs.count < 2 && !enabled.wrappedValue)
                        .accessibilityIdentifier("automix_enabled")
                    if !isGlobal {
                        MixPlaybackButton(store: container.playbackStore, tracks: songs,
                            sessionMatches: autoMix.session?.collectionID == collectionID,
                            enabled: enabled.wrappedValue, pending: starting) { playMix(songs) }
                    }
                }.padding(.bottom, 26)
                if songs.count > 1 {
                    ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                        MixTrackRow(item: song, metadata: metadata[song.id])
                        if index + 1 < songs.count, !song.isVideo, !songs[index + 1].isVideo {
                            let next = songs[index + 1]
                            let rule = autoMix.overrideRule(collectionID: editingCollectionID, fromID: song.id, toID: next.id)
                            HStack(spacing: 0) {
                                Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 2).padding(.leading, 29)
                                NavigationLink {
                                    AutoMixPairEditor(collectionID: editingCollectionID, from: song, to: next,
                                                      fromMetadata: metadata[song.id], toMetadata: metadata[next.id])
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: rule == nil ? "sparkles" : "slider.horizontal.3").foregroundStyle(rule == nil ? Color.green : Color.primary)
                                        Text(rule?.style.title ?? String(localized: "Auto")).font(.subheadline.weight(.semibold))
                                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    }.padding(.horizontal, 16).frame(minHeight: 44)
                                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                                }.buttonStyle(.plain).padding(.leading, -10)
                                    .accessibilityLabel(String(localized: "Transition") + ": " + song.title + " → " + next.title)
                                    .accessibilityIdentifier("automix_transition_\(index)")
                                Spacer(minLength: 0)
                            }.frame(height: 70)
                        } else if index + 1 < songs.count { Color.clear.frame(height: 20) }
                    }
                } else {
                    Text("Enable AutoMix in a playlist, album, artist or folder. Set the blend, switch point and incoming song position, then customize individual transitions.")
                        .foregroundStyle(.secondary).padding(.vertical, 16)
                }
                Button("Default Transition", systemImage: "slider.horizontal.3") { showDefaults = true }
                    .buttonStyle(.bordered).padding(.top, 26).accessibilityIdentifier("automix_defaults")
                Text("Custom transitions are saved for this collection. Shuffle uses a custom transition only when the same two songs play together.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 14)
                Text("Blend local audio automatically. Choose when the next song begins and adjust each transition. Videos, vocal mixes and Repeat One play without mixing.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
            }.padding(20).frame(maxWidth: 760).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemBackground))
        .navigationTitle(isGlobal ? String(localized: "AutoMix") : title).navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Default Transition", systemImage: "slider.horizontal.3") { showDefaults = true } } }
        .sheet(isPresented: $showDefaults) {
            CompatibleNavigationStack {
                Form { AutoMixRuleFields(rule: Binding(get: { autoMix.configuration.rule }, set: { autoMix.configuration.rule = $0.normalized })) }
                    .navigationTitle("Default Transition")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showDefaults = false } } }
            }
        }
    }
    private func playMix(_ songs: [MediaItem]) {
        let sameMix = autoMix.session?.collectionID == collectionID && container.playbackStore.queue.map(\.id) == songs.map(\.id)
        if sameMix && container.playbackStore.isPlaying { Task { await container.playbackService.pause() }; return }
        starting = true
        Task {
            if !sameMix || !autoMix.isEnabled(collectionID: collectionID) {
                autoMix.activate(collectionID: collectionID, title: title, items: songs)
            }
            if sameMix {
                // Resume the selected mix without replacing its queue or seek position.
            } else if let service = container.playbackService as? AudioPlaybackService {
                await service.setQueue(songs, startAt: 0, autoMixCollectionID: collectionID)
            } else { await container.playbackService.setQueue(songs, startAt: 0) }
            await container.playbackService.play(); starting = false
        }
    }
}

private struct MixPlaybackButton: View {
    @ObservedObject var store: PlaybackStore
    let tracks: [MediaItem]
    let sessionMatches: Bool
    let enabled: Bool
    let pending: Bool
    let action: () -> Void
    private var playing: Bool { sessionMatches && store.queue.map(\.id) == tracks.map(\.id) && store.isPlaying }
    var body: some View {
        Button(action: action) {
            Group { if pending { ProgressView() } else { Image(systemName: playing ? "pause.fill" : "play.fill") } }
                .font(.title2).frame(width: 52, height: 52)
                .background(Color.primary.opacity(0.12), in: Circle())
                .overlay(Circle().stroke(enabled ? Color.green : .clear, lineWidth: 2))
        }.buttonStyle(.plain).disabled(tracks.count < 2 || pending)
            .accessibilityLabel(playing ? "Pause" : "Play Mix").accessibilityIdentifier("automix_play")
    }
}

private struct MixTrackRow: View {
    let item: MediaItem
    var metadata: FileInfo?
    var body: some View {
        HStack(spacing: 14) {
            SongArtworkView(path: item.id, size: 60, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                if let artist = item.artist { Text(artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 6) {
                if let bpm = metadata?.musicDetails?[MusicDetailField.bpm.rawValue], !bpm.isEmpty {
                    Text(bpm + " bpm").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    if let key = metadata?.musicDetails?[MusicDetailField.key.rawValue], !key.isEmpty {
                        Text(key).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                    }
                    if let ms = item.durationMs ?? metadata?.durationMs, ms > 0 {
                        Text(String(format: "%d:%02d", ms / 60_000, ms / 1000 % 60)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }.frame(minHeight: 64).accessibilityElement(children: .combine)
    }
}

private struct AutoMixPairEditor: View {
    let collectionID: String
    let from: MediaItem
    let to: MediaItem
    var fromMetadata: FileInfo?
    var toMetadata: FileInfo?
    @StateObject private var settings = MixSettingsObserver()
    @StateObject private var preview = MixTransitionPreview()
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = AutoMixRule()
    @State private var customized = false
    @State private var initialized = false
    @State private var outgoing: MixWaveformData?
    @State private var incoming: MixWaveformData?
    @State private var waveformError: String?
    private var autoMix: AutoMixController { settings.controller }
    private var editableRule: Binding<AutoMixRule> {
        Binding(get: { customized ? draft : autoMix.configuration.rule }, set: { value in
            var next = value.normalized
            if next.style != .cut, next.duration > draft.duration { next.switchBeforeEnd = max(next.switchBeforeEnd, next.duration) }
            customized = true; draft = next; preview.stop()
        })
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                MixTrackRow(item: from, metadata: fromMetadata)
                ZStack {
                    if let outgoing, let incoming {
                        MixWaveformEditor(outgoing: outgoing, incoming: incoming, rule: editableRule)
                            .accessibilityIdentifier("automix_waveforms")
                        Button {
                            if preview.playing { preview.stop() }
                            else {
                                Task { await container.playbackService.pause(); await preview.play(from: from, to: to, rule: editableRule.wrappedValue, outgoingDuration: outgoing.duration) }
                            }
                        } label: {
                            Image(systemName: preview.playing ? "stop.fill" : "play.fill").font(.title2)
                                .frame(width: 52, height: 44).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        }.buttonStyle(.plain).accessibilityLabel(preview.playing ? "Stop Preview" : "Preview Transition")
                            .accessibilityIdentifier("automix_preview")
                    } else if let waveformError {
                        Label(waveformError, systemImage: "waveform").font(.footnote).foregroundStyle(.secondary).padding(20)
                    } else { ProgressView("Loading Waveforms…") }
                }.frame(height: 300)
                MixTrackRow(item: to, metadata: toMetadata)
                if let error = preview.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                Text("Presets").font(.subheadline).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        preset("Auto", style: nil)
                        preset("Smooth Blend", style: .equalPower)
                        preset("Gentle Fade", style: .linear)
                        preset("Direct Switch", style: .cut)
                    }
                }
                Toggle("Custom Transition", isOn: $customized).tint(.green).accessibilityIdentifier("automix_custom_transition")
                AutoMixRuleFields(rule: editableRule)
                Text("Start before end controls when the next song takes over. Next song start skips that amount of its introduction. Short songs use a shorter transition.")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding(20).frame(maxWidth: 760).frame(maxWidth: .infinity)
        }.background(Color(uiColor: .systemBackground))
            .navigationTitle("Transition").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        preview.stop()
                        autoMix.setOverride(customized ? draft : nil, collectionID: collectionID, fromID: from.id, toID: to.id)
                        MedioHaptics.selection(); dismiss()
                    }.font(.headline).accessibilityIdentifier("automix_save_transition")
                }
            }
            .onAppear {
                guard !initialized else { return }; initialized = true
                let saved = autoMix.overrideRule(collectionID: collectionID, fromID: from.id, toID: to.id)
                draft = saved ?? autoMix.configuration.rule; customized = saved != nil
            }
            .task(id: from.id + to.id) {
                do {
                    outgoing = try await MixWaveformReader.read(path: from.id, tail: true)
                    incoming = try await MixWaveformReader.read(path: to.id, tail: false)
                } catch is CancellationError {} catch { waveformError = String(localized: "Waveform unavailable. You can still edit the transition below.") }
            }
            .onDisappear { preview.stop() }
            .onReceive(container.playbackStore.$isPlaying) { if $0 { preview.stop() } }
            .onChange(of: scenePhase) { if $0 != .active { preview.stop() } }
    }
    private func preset(_ title: LocalizedStringKey, style: AutoMixBlendStyle?) -> some View {
        let selected = style.map { customized && draft.style == $0 } ?? !customized
        return Button {
            preview.stop(); MedioHaptics.selection()
            if let style { draft.style = style; customized = true } else { customized = false; draft = autoMix.configuration.rule }
        } label: {
            Text(title).font(.subheadline.weight(.semibold)).padding(.horizontal, 18).frame(minHeight: 48)
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .primary)
                .background(selected ? Color.primary : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct MixWaveformData: Sendable {
    var peaks: [Float]
    var start: Double
    var duration: Double
    var sampledDuration: Double
    func amplitude(at seconds: Double) -> CGFloat {
        guard seconds >= start, seconds < start + sampledDuration, sampledDuration > 0, !peaks.isEmpty else { return 0 }
        let index = min(peaks.count - 1, Int((seconds - start) / sampledDuration * Double(peaks.count)))
        return CGFloat(peaks[index])
    }
}

enum MixWaveformReader {
    static func read(path: String, tail: Bool) async throws -> MixWaveformData {
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard RemoteMediaIdentity(path) == nil else { throw CocoaError(.fileReadUnsupportedScheme) }
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = file.processingFormat
            guard format.sampleRate > 0, format.channelCount > 0, file.length > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { throw CocoaError(.fileReadCorruptFile) }
            let duration = Double(file.length) / format.sampleRate
            let count = min(file.length, AVAudioFramePosition(format.sampleRate * 90))
            let startFrame = tail ? file.length - count : 0
            file.framePosition = startFrame
            var peaks = Array(repeating: Float(0), count: 720)
            var read: AVAudioFramePosition = 0
            while read < count {
                try Task.checkCancellation()
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, count - read)))
                guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { break }
                for sample in stride(from: 0, to: Int(buffer.frameLength), by: 8) {
                    let bin = min(peaks.count - 1, Int((read + AVAudioFramePosition(sample)) * AVAudioFramePosition(peaks.count) / count))
                    var peak: Float = 0
                    for channel in 0..<min(2, Int(format.channelCount)) { peak = max(peak, abs(samples[channel][sample])) }
                    if peak.isFinite { peaks[bin] = max(peaks[bin], min(1, peak)) }
                }
                read += AVAudioFramePosition(buffer.frameLength)
            }
            let maximum = max(0.001, peaks.max() ?? 1)
            return MixWaveformData(peaks: peaks.map { sqrt($0 / maximum) }, start: Double(startFrame) / format.sampleRate,
                                   duration: duration, sampledDuration: Double(count) / format.sampleRate)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}

private struct MixWaveformEditor: View {
    let outgoing: MixWaveformData
    let incoming: MixWaveformData
    @Binding var rule: AutoMixRule
    @State private var originalDuration: Double?
    @State private var dragSpan: Double = 12
    private var renderedRule: AutoMixRule { AutoMixRules.effectiveRule(rule, outgoingDuration: outgoing.duration) ?? rule }
    private var blendDuration: Double { renderedRule.style == .cut ? 0 : renderedRule.duration }
    private var span: Double { max(12, blendDuration * 1.5 + 4) }
    private var lead: Double { span * 0.15 }
    var body: some View {
        GeometryReader { geometry in
            let startX = CGFloat(lead / span) * geometry.size.width
            let endX = CGFloat((lead + blendDuration) / span) * geometry.size.width
            Canvas { context, size in
                let region = CGRect(x: startX, y: 8, width: max(1, endX - startX), height: size.height - 34)
                context.fill(Path(roundedRect: region, cornerRadius: 14), with: .color(.primary.opacity(0.045)))
                for lane in 0..<2 {
                    let middle = size.height * (lane == 0 ? 0.27 : 0.72)
                    let waveform = lane == 0 ? outgoing : incoming
                    let absoluteStart = lane == 0 ? outgoing.duration - renderedRule.switchBeforeEnd - lead : renderedRule.nextStart - lead
                    var envelope = Path()
                    for x in stride(from: 0.0, through: Double(size.width), by: 2) {
                        let amplitude = waveform.amplitude(at: absoluteStart + x / Double(size.width) * span)
                        let height = amplitude * size.height * 0.17
                        envelope.move(to: CGPoint(x: x, y: middle - height))
                        envelope.addLine(to: CGPoint(x: x, y: middle + height))
                    }
                    context.stroke(envelope, with: .color(lane == 0 ? .orange.opacity(0.85) : .blue.opacity(0.85)), lineWidth: 2)
                    var curve = Path()
                    for step in 0...100 {
                        let progress = Double(step) / 100
                        let volumes = AutoMixRules.volumes(progress: progress, style: renderedRule.style)
                        let volume = CGFloat(lane == 0 ? volumes.outgoing : volumes.incoming)
                        let point = CGPoint(x: startX + (endX - startX) * progress, y: middle + size.height * 0.16 - volume * size.height * 0.32)
                        if step == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
                    }
                    context.stroke(curve, with: .color(.primary.opacity(0.8)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
            }
            Rectangle().fill(Color.accentColor).frame(width: 2).padding(.bottom, 25).offset(x: startX)
            Capsule().fill(Color.primary.opacity(0.5)).frame(width: 6, height: 46)
                .frame(width: 44, height: 100).contentShape(Rectangle())
                .position(x: min(geometry.size.width - 10, endX), y: geometry.size.height / 2)
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if originalDuration == nil { originalDuration = rule.duration; dragSpan = span; MedioHaptics.selection() }
                    rule.duration = min(30, max(0.5, (originalDuration ?? rule.duration) + Double(value.translation.width / geometry.size.width) * dragSpan))
                }.onEnded { _ in originalDuration = nil })
                .accessibilityLabel("Blend Duration").accessibilityAdjustableAction { direction in
                    rule.duration = min(30, max(0.5, rule.duration + (direction == .increment ? 0.5 : -0.5)))
                }
                .opacity(rule.style == .cut ? 0 : 1).allowsHitTesting(rule.style != .cut).accessibilityHidden(rule.style == .cut)
            Text(rule.style == .cut ? String(localized: "Direct Switch") : String(format: String(localized: "%.1f s"), blendDuration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }
}

@MainActor private final class MixTransitionPreview: ObservableObject {
    @Published private(set) var playing = false
    @Published private(set) var error: String?
    private var outgoing: AVPlayer?
    private var incoming: AVPlayer?
    private var task: Task<Void, Never>?
    func stop() { task?.cancel(); task = nil; outgoing?.pause(); incoming?.pause(); outgoing = nil; incoming = nil; playing = false }
    func play(from: MediaItem, to: MediaItem, rule: AutoMixRule, outgoingDuration: Double) async {
        stop(); error = nil
        guard RemoteMediaIdentity(from.id) == nil, RemoteMediaIdentity(to.id) == nil,
              let effective = AutoMixRules.effectiveRule(rule, outgoingDuration: outgoingDuration) else { return }
        let first = AVPlayer(url: URL(fileURLWithPath: from.id)), second = AVPlayer(url: URL(fileURLWithPath: to.id))
        outgoing = first; incoming = second; playing = true
        first.volume = 1; second.volume = 0
        let directSwitch = effective.style == .cut
        await first.seek(to: CMTime(seconds: max(0, outgoingDuration - effective.switchBeforeEnd - (directSwitch ? 1 : 0)), preferredTimescale: 600))
        await second.seek(to: CMTime(seconds: effective.nextStart, preferredTimescale: 600))
        guard playing, outgoing === first, incoming === second else { return }
        first.play()
        if directSwitch {
            task = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, self?.playing == true else { return }
                    first.pause(); second.volume = 1; second.play()
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled else { return }
                    self?.stop()
                } catch {}
            }
            return
        }
        second.play()
        task = Task { [weak self] in
            let began = Date()
            while !Task.isCancelled, let self, self.playing {
                if first.status == .failed || second.status == .failed {
                    self.error = String(localized: "Preview unavailable."); self.stop(); return
                }
                let position = CMTimeGetSeconds(second.currentTime())
                let progress = AutoMixRules.progress(incomingPosition: position, start: effective.nextStart, duration: effective.style == .cut ? 0.25 : effective.duration)
                let volumes = AutoMixRules.volumes(progress: progress, style: effective.style)
                first.volume = volumes.outgoing; second.volume = volumes.incoming
                if progress >= 1 || Date().timeIntervalSince(began) > effective.duration + 10 { self.stop(); return }
                do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
            }
        }
    }
}

private struct AutoMixRuleFields: View {
    @Binding var rule: AutoMixRule
    var body: some View {
        Picker("Blend Style", selection: $rule.style) {
            ForEach(AutoMixBlendStyle.allCases) { style in Text(style.title).tag(style) }
        }.accessibilityIdentifier("automix_style")
        if rule.style != .cut { secondsSlider("Blend Duration", value: $rule.duration, range: 0.5...30, identifier: "automix_duration") }
        secondsSlider("Start Before End", value: $rule.switchBeforeEnd, range: 0...60, identifier: "automix_switch")
        secondsSlider("Next Song Start", value: $rule.nextStart, range: 0...60, identifier: "automix_next_start")
    }
    private func secondsSlider(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text(title); Spacer(); Text(String(format: String(localized: "%.1f s"), value.wrappedValue)).foregroundStyle(.secondary).monospacedDigit() }
            Slider(value: value, in: range, step: 0.5).accessibilityLabel(Text(title))
                .accessibilityValue(Text(String(format: String(localized: "%.1f seconds"), value.wrappedValue))).accessibilityIdentifier(identifier)
        }.padding(.vertical, 4)
    }
}
