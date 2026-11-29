import SwiftUI
import Foundation
import UIKit
@preconcurrency import AVKit
@preconcurrency import AVFoundation
import QuartzCore
@preconcurrency import Translation
import CryptoKit
import NaturalLanguage

// MARK: - NowPlayingSeekBar with preview
struct NowPlayingSeekBar: View {
    let progress: CGFloat
    let durationMs: Int?
    let onSeek: (CGFloat) -> Void
    let onDragChanged: ((Bool, Int) -> Void)?

    @State private var isDragging = false
    @State private var dragProgress: CGFloat = 0
    private var displayedProgress: CGFloat { isDragging ? dragProgress : min(max(progress, 0), 1) }
    private var displayedPositionMs: Int { Int(displayedProgress * CGFloat(max(0, durationMs ?? 0))) }

    var body: some View {
        ThumbFreeSeekSlider(value: Binding(get: { Double(displayedProgress) }, set: { value in
            dragProgress = CGFloat(value)
            onDragChanged?(true, Int(value * Double(durationMs ?? 0)))
        }), onEditingChanged: { editing in
            if editing {
                dragProgress = min(max(progress, 0), 1)
                isDragging = true
                onDragChanged?(true, displayedPositionMs)
            } else {
                isDragging = false
                onSeek(dragProgress)
                onDragChanged?(false, Int(dragProgress * CGFloat(durationMs ?? 0)))
            }
        })
        .tint(.white)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .disabled((durationMs ?? 0) <= 0)
        .accessibilityLabel("Playback Position")
        .accessibilityValue(String(localized: "\(Self.timestamp(displayedPositionMs)) of \(Self.timestamp(durationMs ?? 0))"))
        .accessibilityAdjustableAction { direction in
            guard let durationMs, durationMs > 0 else { return }
            let delta: Int
            switch direction {
            case .increment: delta = 10_000
            case .decrement: delta = -10_000
            @unknown default: return
            }
            let target = min(durationMs, max(0, displayedPositionMs + delta))
            onSeek(CGFloat(target) / CGFloat(durationMs))
        }
        .accessibilityIdentifier("now_playing_seek")
    }

    private static func timestamp(_ positionMs: Int) -> String {
        let seconds = max(0, positionMs / 1_000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct ThumbFreeSeekSlider: UIViewRepresentable {
    @Binding var value: Double
    var onEditingChanged: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UISlider {
        let slider = TrackPositionSlider()
        slider.minimumValue = 0; slider.maximumValue = 1
        slider.minimumTrackTintColor = .white; slider.maximumTrackTintColor = .white.withAlphaComponent(0.28)
        let clearThumb = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in }
        slider.setThumbImage(clearThumb, for: .normal)
        slider.setThumbImage(clearThumb, for: .highlighted)
        // UISlider's hidden thumb can finish a track tap without committing a
        // value change. Recognize a tap explicitly; native tracking still owns drags.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.cancelsTouchesInView = false
        slider.addGestureRecognizer(tap)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.began(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.ended(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }
    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.parent = self
        if !slider.isTracking { slider.value = Float(value) }
    }
    @MainActor final class Coordinator: NSObject {
        var parent: ThumbFreeSeekSlider
        init(_ parent: ThumbFreeSeekSlider) { self.parent = parent }
        @objc func tapped(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let slider = recognizer.view as? TrackPositionSlider,
                  slider.isEnabled else { return }
            slider.updatePosition(at: recognizer.location(in: slider))
            parent.onEditingChanged(true)
            parent.value = Double(slider.value)
            parent.onEditingChanged(false)
        }
        @objc func began(_ slider: UISlider) {
            parent.onEditingChanged(true)
            parent.value = Double(slider.value)
        }
        @objc func changed(_ slider: UISlider) {
            // VoiceOver and XCTest can change UISlider without touch-down/up events.
            if !slider.isTracking { parent.onEditingChanged(true) }
            parent.value = Double(slider.value)
            if !slider.isTracking { parent.onEditingChanged(false) }
        }
        @objc func ended(_ slider: UISlider) { parent.value = Double(slider.value); parent.onEditingChanged(false) }
    }
}

/// The visible track is the touch target, including when the thumb is hidden.
private final class TrackPositionSlider: UISlider {
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        updatePosition(at: touch.location(in: self))
        return super.beginTracking(touch, with: event)
    }

    func updatePosition(at point: CGPoint) {
        let track = trackRect(forBounds: bounds)
        let start = thumbRect(forBounds: bounds, trackRect: track, value: minimumValue).midX
        let end = thumbRect(forBounds: bounds, trackRect: track, value: maximumValue).midX
        let progress = min(1, max(0, (point.x - start) / max(1, end - start)))
        value = minimumValue + Float(progress) * (maximumValue - minimumValue)
    }
}

/// Keep an overflowing player scrollable, without stretching its controls past either edge.
private struct PlayerScrollBounceDisabler: UIViewRepresentable {
    func makeUIView(context: Context) -> PlayerScrollConfigurationView {
        let view = PlayerScrollConfigurationView()
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: PlayerScrollConfigurationView, context: Context) {
        view.configureScrollView()
        DispatchQueue.main.async { [weak view] in view?.configureScrollView() }
    }
}

private final class PlayerScrollConfigurationView: UIView {
    override func didMoveToWindow() { super.didMoveToWindow(); configureScrollView() }
    override func didMoveToSuperview() { super.didMoveToSuperview(); configureScrollView() }
    override func layoutSubviews() { super.layoutSubviews(); configureScrollView() }

    func configureScrollView() {
        var ancestor = superview
        while let current = ancestor {
            if let scroll = current as? UIScrollView {
                if scroll.bounces { scroll.bounces = false }
                if scroll.alwaysBounceVertical { scroll.alwaysBounceVertical = false }
                // Reapply when the player returns from lyrics or its host is rebuilt.
                // UIKit handles overflow without a cached SwiftUI content height.
                if !scroll.isScrollEnabled { scroll.isScrollEnabled = true }
                return
            }
            ancestor = current.superview
        }
    }
}

private enum LyricsDisplayMode: Equatable {
    case compact
    case expanded
}

private struct NowPlayingScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct NowPlayingLyricsScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - NowPlayingPanel
struct NowPlayingPanel: View {
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared
    @AppStorage("medio.player.longPressEdit") private var longPressEdit = true
    @AppStorage("medio.player.swipeTracks") private var swipeTracks = true
    @AppStorage("medio.player.showAlbumYear") private var showAlbumYear = false
    @AppStorage("medio.player.lyricsPreviewEnabled") private var lyricsPreviewEnabled = true
    @AppStorage("medio.lyrics.keepPlaybackControls") private var keepLyricsPlaybackControls = false
    @AppStorage(FavoriteSymbolStyle.storageKey) private var favoriteSymbol = FavoriteSymbolStyle.like
    @State private var controlGestureActive = false
    @State private var controlFrames: [String: CGRect] = [:]
    @State private var gestureStartedOnControl: Bool?
    @State private var editingPlayer = false
    @State private var showControlGallery = false
    @State private var showTranslationOptions = false
    @AppStorage("medio.lyrics.translation.mode") private var lyricsTranslationMode = "off"
    @AppStorage("medio.lyrics.translation.language") private var lyricsTranslationLanguage = "en"
    @AppStorage("medio.lyrics.translation.showButton") private var showLyricsTranslationButton = true
    @StateObject private var lyricTranslation = LyricsTranslationState()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.medioUsesCompactRootChrome) private var usesCompactRootChrome
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var container: AppContainer
    @EnvironmentObject private var batterySaver: BatterySaverService
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject var vm: NowPlayingViewModel
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var libraryStore: LibraryStore
    let favoritesRepository: FavoritesRepository
    var startWithLyrics = false
    @State private var didOpenRequestedLyrics = false
    private let artworkCache: ArtworkCache = .shared
    @StateObject private var videoBackdropSampler = VideoFrameBackdropSampler()

    @State private var lyricsAutoScrollEnabled = true
    @State private var isLyricDropTargeted = false
    @State private var pendingMovedLyricURL: URL?
    @State private var pendingLyricTargetSongID: String?
    @State private var showLyricDropChoice = false
    @State private var lyricDropInfoMessage: String?
    @State private var showLyricDropInfo = false
    @State private var seekPreviewMs: Int?
    @State private var scrollOffsetY: CGFloat = 0
    @State private var lyricsScrollOffsetY: CGFloat = 0
    @State private var isLyricsExpanded = false
    @State private var showFullscreenVideo = false
    @State private var showVocalMix = false
    @State private var videoPreferences = VideoFilePreferences()
    @State private var artworkRevision = 0
    @State private var lastArtwork: UIImage?
    @State private var previousArtwork: UIImage?
    @State private var previousArtworkItemID: String?
    @State private var lastArtworkItemID: String?
    @State private var lastArtworkColors: [UIColor] = []
    @State private var previousArtworkColors: [UIColor] = []
    @State private var lyricsChromeVisible = true
    @State private var lyricsChromeTask: Task<Void, Never>?
    @State private var lyricSearch = ""
    @State private var showLyricSearch = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ScaledMetric(relativeTo: .largeTitle) private var activeLyricFontSize: CGFloat = 36
    @ScaledMetric(relativeTo: .title3) private var compactLyricFontSize: CGFloat = 21

    private var progress: CGFloat {
        guard let dur = vm.playback.durationMs, dur > 0 else { return 0 }
        return CGFloat(vm.playback.positionMs) / CGFloat(dur)
    }

    private var elapsedText: String { formattedTime(ms: vm.playback.positionMs) }
    private var remainingText: String {
        guard let duration = vm.playback.durationMs else { return "-0:00" }
        return "-\(formattedTime(ms: max(0, duration - vm.playback.positionMs)))"
    }
    private var totalDurationText: String {
        guard let duration = vm.playback.durationMs else { return "0:00" }
        return formattedTime(ms: duration)
    }
    private var rightTimeText: String {
        settingsStore.nowPlayingShowsTotalDuration ? totalDurationText : remainingText
    }
    private var seekPreviewText: String? {
        guard let seekPreviewMs else { return nil }
        return formattedTime(ms: seekPreviewMs)
    }
    private var isCurrentFavorite: Bool {
        guard let path = vm.item?.id else { return false }
        return libraryStore.isFavorite(path)
    }
    private var videoPlayer: AVPlayer? {
        guard vm.item?.isVideo == true else { return nil }
        return (container.playbackService as? PlaybackVideoProviding)?.videoPlayer
    }

    private var backdropColors: [Color] {
        let videoPalette = videoBackdropSampler.colors.map { Color(uiColor: ArtworkContrast.readable($0, maximumLuminance: backgroundLuminanceLimit)) }
        if vm.item?.isVideo == true, !videoPalette.isEmpty {
            return videoPalette
        }
        return artworkBackdropColors
    }

    private var artworkBackdropColors: [Color] {
        let palette = vm.artworkBackgroundColors.map { Color(uiColor: ArtworkContrast.readable($0, maximumLuminance: backgroundLuminanceLimit)) }
        if palette.isEmpty {
            return colorScheme == .dark
                ? [Color(red: 0.13, green: 0.13, blue: 0.16), Color.black]
                : [Color(red: 0.25, green: 0.21, blue: 0.24), Color.black.opacity(0.96)]
        }
        return palette
    }

    private var backgroundLuminanceLimit: CGFloat { colorContrast == .increased ? 0.05 : 0.10 }

    var body: some View {
        ZStack {
            playerBackground(offset: scrollOffsetY).ignoresSafeArea()

            GeometryReader { proxy in
                let landscape = proxy.size.width > proxy.size.height && proxy.size.width >= 600 && !dynamicTypeSize.isAccessibilitySize
                let topPadding: CGFloat = landscape && !editingPlayer ? 62 : 66
                let bottomPadding: CGFloat = usesCompactRootChrome ? 18 : 24
                let horizontalPadding: CGFloat = usesCompactRootChrome ? 18 : 24
                let canvasWidth = min(560, max(1, proxy.size.width - horizontalPadding * 2))
                let tabletLandscape = landscape && !editingPlayer && UIDevice.current.userInterfaceIdiom == .pad
                ZStack {
                    ScrollView(showsIndicators: false) {
                        GeometryReader { markerProxy in
                            Color.clear.preference(
                                key: NowPlayingScrollOffsetPreferenceKey.self,
                                value: markerProxy.frame(in: .named("now-playing-scroll")).minY
                            )
                        }
                        .frame(height: 0)

                        Group {
                            if landscape && !editingPlayer {
                                Group {
                                    if playerLayout.tiles.contains(where: { $0.control == .artwork }) {
                                        let available = max(1, proxy.size.width - horizontalPadding * 2 - 28)
                                        let lyricHeight: CGFloat = tabletLandscape && lyricsPreviewEnabled ? 40 : 0
                                        let coverWidth = min(tabletLandscape ? 480 : 340,
                                            min(available * (tabletLandscape ? 0.44 : 0.4),
                                                max(160, proxy.size.height - topPadding - bottomPadding - lyricHeight)))
                                        HStack(alignment: .top, spacing: 28) {
                                            VStack(spacing: 8) {
                                                mediaCover.accessibilityIdentifier("now_playing_artwork")
                                                if lyricsPreviewEnabled { shortLyricsPreview.frame(height: 32) }
                                            }.frame(width: coverWidth)
                                            playerCanvas(width: min(560, max(1, available - coverWidth)), excluding: [.artwork, .shortLyrics], artworkHeight: coverWidth)
                                        }
                                    } else {
                                        // Removing Cover Art is a layout choice in every orientation.
                                        // Keep the remaining controls centered without a vacant column.
                                        playerCanvas(width: canvasWidth)
                                    }
                                }
                            } else {
                                VStack(spacing: 18) {
                                    playerCanvas(width: canvasWidth)
                                    if editingPlayer {
                                        Text("Drag controls onto the dots to place them. Drop onto another control to swap.")
                                            .font(.footnote).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center)
                                    }
                                }.frame(width: canvasWidth)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        // A minimum height centers the composition when it fits. Taller
                        // customized layouts retain their natural height and can scroll.
                        .frame(minHeight: tabletLandscape ? max(0, proxy.size.height - topPadding - bottomPadding) : 0,
                               alignment: .center)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.top, topPadding)
                        .padding(.bottom, bottomPadding)
                        .background(PlayerScrollBounceDisabler())
                        .background(Color.clear.contentShape(Rectangle()).onTapGesture { if editingPlayer { finishPlayerEditing() } })
                    }
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("now_playing_scroll")
                    .swipeDownToCloseWindow(isActive: {
                        let topRoute = router.currentSheetRoute ?? router.pushPath.last
                        return (topRoute == nil || topRoute == .nowPlaying || topRoute == .nowPlayingLyrics)
                            && !editingPlayer && !isLyricsExpanded && !showControlGallery && !showTranslationOptions
                            && !showFullscreenVideo && !showVocalMix
                    }, canBegin: { point in
                        ![PlayerControl.seek, .volume, .vocals, .instruments].contains { control in
                            controlFrames[control.rawValue]?.insetBy(dx: -6, dy: -6).contains(point) == true
                        }
                    }, onClose: closeNowPlaying)
                    .modifier(PlayerEditingGesture(editing: $editingPlayer, enabled: longPressEdit))
                    .simultaneousGesture(DragGesture(minimumDistance: 16, coordinateSpace: .named("now-playing-scroll"))
                        .onChanged { value in
                            if gestureStartedOnControl == nil {
                                gestureStartedOnControl = controlFrames.values.contains { $0.insetBy(dx: -6, dy: -6).contains(value.startLocation) }
                            }
                        }
                        .onEnded { value in
                            defer { controlGestureActive = false; gestureStartedOnControl = nil }
                            // A disabled control still owns its touch area. Never interpret its touch as navigation.
                            guard gestureStartedOnControl == false, !controlGestureActive else { return }
                            if swipeTracks, !controlGestureActive, !isLyricsExpanded, !editingPlayer,
                               abs(value.translation.width) > 70, abs(value.translation.width) > abs(value.translation.height) * 1.5 {
                                MedioHaptics.selection()
                                if value.translation.width < 0 { Task { await vm.next() } }
                                else { Task { await vm.prev() } }
                                return
                            }
                        }, including: editingPlayer ? .subviews : .all)
                    .coordinateSpace(name: "now-playing-scroll")
                    .onPreferenceChange(PlayerControlFramesKey.self) { controlFrames = $0 }
                    .onPreferenceChange(NowPlayingScrollOffsetPreferenceKey.self) { offset in
                        scrollOffsetY = offset
                    }

                }
            }
        }
        .background(LyricsTranslationHost(lines: vm.lyricsLines, target: lyricsTranslationLanguage,
                                          enabled: lyricsTranslationMode != "off" && !batterySaver.backgroundActivityRestricted,
                                          state: lyricTranslation))
        .sheet(isPresented: $showTranslationOptions) {
            CompatibleNavigationStack {
                Form {
                    LyricsTranslationSettings()
                    if let error = lyricTranslation.error { Text(error).foregroundStyle(.secondary) }
                }.navigationTitle("Lyrics Translation")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showTranslationOptions = false } } }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RemotePlaybackBanner()
            if editingPlayer {
                HStack(spacing: 24) {
                    Button { showControlGallery = true } label: { Label("Add a Control", systemImage: "plus.circle.fill") }
                        .accessibilityIdentifier("player_add_control")
                    Spacer(minLength: 8)
                    Button("Reset Layout", systemImage: "arrow.counterclockwise") { playerLayout.reset() }
                        .accessibilityIdentifier("player_reset_layout")
                }.font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 24).frame(height: 56).background(.regularMaterial)
            }
        }
        .overlay(alignment: .top) {
            HStack {
                Button(action: closeNowPlaying) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel("Close Now Playing")
                .accessibilityIdentifier("now_playing_close")

                Spacer()

                if UIDevice.current.userInterfaceIdiom == .pad {
                    PlayerWindowButton().foregroundStyle(.white)
                }

                if editingPlayer {
                    Button("Done") { finishPlayerEditing() }.font(.headline).foregroundStyle(.white)
                }
                Menu {
                    Button(editingPlayer ? "Finish Customizing" : (longPressEdit ? "Customize Player" : "Edit"), systemImage: "slider.horizontal.3") { editingPlayer.toggle() }
                    if let item = vm.item {
                        if RemoteMediaIdentity(item.id) != nil {
                            Button("About Song", systemImage: "info.circle") { router.present(.fileAbout(path: item.id)) }
                            Button("Server Settings", systemImage: "gearshape") { router.present(.externalServerSettings) }
                        } else {
                            Button(item.isMoviePresentation ? "About Movie" : item.isVideo ? "About Video" : "About Song", systemImage: "info.circle") { router.present(.fileAbout(path: item.id)) }
                        }
                    }
                    if let item = vm.item, !item.isVideo, container.playbackService is AudioPlaybackService {
                        let nativeStems = StemsFile.isCandidate(URL(fileURLWithPath: item.id)) || RemoteMediaIdentity(item.id)?.isStems == true
                        if nativeStems || RemoteMediaIdentity(item.id) == nil {
                            Button(nativeStems ? "Stems" : "Vocals & Music", systemImage: nativeStems ? "slider.horizontal.3" : "mic.fill") { showVocalMix = true }
                        }
                    }
                    Button("Queue", systemImage: "list.bullet", action: openQueue)
                        .accessibilityIdentifier("now_playing_menu_queue")
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel("Now Playing Options")
                .accessibilityIdentifier("now_playing_options")
            }
            .overlay {
                Capsule().fill(.white.opacity(0.55)).frame(width: 36, height: 5)
                    .frame(width: 60, height: 44).contentShape(Rectangle())
                    .gesture(DragGesture().onEnded { value in if value.translation.height > 50 { closeNowPlaying() } })
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("now_playing_dismiss_handle")
                    .accessibilityLabel("Swipe down to close Now Playing")
                    .accessibilityAction { closeNowPlaying() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .sheet(isPresented: $showControlGallery) { PlayerControlGallery(layout: playerLayout) }
        .sheet(isPresented: $showVocalMix) {
            if let item = vm.item, !item.isVideo, let player = container.playbackService as? AudioPlaybackService {
                VocalMixPanel(path: item.id, title: item.title, player: player)
            } else {
                CompatibleNavigationStack {
                    Text("Vocal and background music controls are available for audio songs played on this device.").padding()
                        .navigationTitle("Vocals & Music")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showVocalMix = false } } }
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isLyricDropTargeted) { providers in
            for provider in providers {
                provider.loadFileRepresentation(forTypeIdentifier: "public.file-url") { url, error in
                    guard let url = url, error == nil else { return }
                    Task { await handleDroppedLyricFile(url) }
                }
            }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MedioVideoPreferencesDidChange"))) { notification in
            if notification.userInfo?["path"] as? String == vm.item?.id { videoPreferences = VideoFilePreferences.load(vm.item?.id ?? "") }
        }
        .task(id: vm.item?.id) {
            videoPreferences = VideoFilePreferences.load(vm.item?.id ?? "")
            if let item = vm.item, item.isVideo {
                let duration = try? await AVURLAsset(url: URL(fileURLWithPath: item.id)).load(.duration)
                if VideoFilePreferences.load(item.id).isMovie(durationMs: duration.flatMap { $0.seconds.isFinite ? Int($0.seconds * 1000) : nil }) { showFullscreenVideo = true }
            }
        }
        .fullScreenCover(isPresented: $showFullscreenVideo) {
            if let service = container.playbackService as? AudioPlaybackService, service.directVideo.identity == vm.item?.id {
                DirectMovieScreen(playback: service.directVideo, service: service)
            } else if let player = videoPlayer {
                NativeMovieScreen(player: player, path: vm.item?.id ?? "")
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("")
        .navigationBarBackButtonHidden(true)
        .compatibleHiddenDarkNavigationChrome()
        .fullScreenCover(isPresented: $isLyricsExpanded) {
            expandedLyricsPage
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.7), value: videoBackdropSampler.paletteVersion)
        .confirmationDialog("Lyrics Dropped", isPresented: $showLyricDropChoice, presenting: pendingMovedLyricURL) { _ in
            Button("Leave in Lyrics Folder") { pendingMovedLyricURL = nil; pendingLyricTargetSongID = nil }
            Button("Assign to Current Song") { Task { await assignPendingLyricToCurrentSong() } }
            Button("Cancel", role: .cancel) { pendingMovedLyricURL = nil; pendingLyricTargetSongID = nil }
        } message: { _ in Text("The lyric file was moved to the Lyrics folder. Choose whether to attach it to the currently playing song.") }
        .alert("Lyrics", isPresented: $showLyricDropInfo) {
            Button("OK", role: .cancel) { }
        } message: { Text(lyricDropInfoMessage ?? "") }
        .onAppear {
            rememberCurrentArtwork()
            openRequestedLyricsIfReady()
            updateVideoBackdropSampler()
        }
        .onDisappear {
            videoBackdropSampler.stop()
        }
        .onChange(of: vm.item?.id) { _ in
            previousArtwork = lastArtwork
            previousArtworkItemID = lastArtworkItemID
            previousArtworkColors = lastArtworkColors
            rememberCurrentArtwork()
            showFullscreenVideo = false
            lyricsAutoScrollEnabled = true
            lyricsScrollOffsetY = 0
            updateVideoBackdropSampler()
        }
        .onChange(of: vm.artwork) { _ in rememberCurrentArtwork() }
        .onChange(of: vm.artworkBackgroundColors) { _ in
            if !vm.artworkBackgroundColors.isEmpty { lastArtworkColors = vm.artworkBackgroundColors }
        }
        .onChange(of: vm.playback.isPlaying) { _ in
            updateVideoBackdropSampler()
        }
        .onChange(of: batterySaver.effectiveSaver) { _ in
            updateVideoBackdropSampler()
        }
        .onChange(of: batterySaver.backgroundActivityRestricted) { _ in
            updateVideoBackdropSampler()
        }
        .onChange(of: scenePhase) { _ in
            updateVideoBackdropSampler()
        }
        .onChange(of: settingsStore.nowPlayingBackgroundMode) { _ in
            updateVideoBackdropSampler()
        }
        .onChange(of: reduceMotion) { _ in
            updateVideoBackdropSampler()
        }
        .onChange(of: vm.lyricsLines.isEmpty) { isEmpty in
            if isEmpty { lyricsAutoScrollEnabled = true }
            else { openRequestedLyricsIfReady() }
        }
    }

    private func openRequestedLyricsIfReady() {
        guard startWithLyrics, !didOpenRequestedLyrics, !vm.lyricsLines.isEmpty else { return }
        didOpenRequestedLyrics = true
        isLyricsExpanded = true
    }

    private func closeNowPlaying() {
        router.dismissNowPlaying()
    }

    private func openQueue() {
        if router.sheet != nil {
            router.present(.queue)
        } else {
            router.push(.queue)
        }
    }

    private func updateVideoBackdropSampler() {
        videoBackdropSampler.configure(
            player: videoPlayer,
            itemID: vm.item?.id,
            isVideo: vm.item?.isVideo == true,
            isEnabled: vm.playback.isPlaying && scenePhase == .active && !reduceMotion
                && settingsStore.nowPlayingBackgroundMode == .liquid
                && !batterySaver.effectiveSaver && !batterySaver.backgroundActivityRestricted
        )
    }

    private func finishPlayerEditing() { playerLayout.finishEditing(); editingPlayer = false }

    private func rememberCurrentArtwork() {
        guard let artwork = vm.artwork else { return }
        lastArtwork = artwork; lastArtworkItemID = vm.item?.id
        if !vm.artworkBackgroundColors.isEmpty { lastArtworkColors = vm.artworkBackgroundColors }
    }

    private var titleControlHeight: CGFloat {
        let title = UIFont.preferredFont(forTextStyle: .title3).lineHeight
        let detail = UIFont.preferredFont(forTextStyle: .subheadline).lineHeight
        return max(88, max(28, title) + max(44, detail) + 22)
    }
    private var lyricsControlHeight: CGFloat {
        let caption = UIFont.preferredFont(forTextStyle: .caption1).lineHeight
        let line = UIFont.preferredFont(forTextStyle: .title3).lineHeight
        let translation = lyricsTranslationMode == "under" ? UIFont.preferredFont(forTextStyle: .subheadline).lineHeight * 2 + 6 : 0
        return max(112, caption * 2 + line * 2 + 24 + translation)
    }

    private func openArtist(_ name: String) async {
        if let item = vm.item, let remote = RemoteMediaIdentity(item.id),
           !ExternalSourceStore.shared.libraryServers.contains(where: { $0.id == remote.serverID }) {
            router.push(.externalArtist(serverID: remote.serverID, artistID: "", title: name))
        } else { router.push(.artist(name: name)) }
    }

    private func playerCanvas(width: CGFloat, excluding: Set<PlayerControl> = [], artworkHeight: CGFloat? = nil) -> some View {
        ModularPlayerCanvas(layout: playerLayout, editing: editingPlayer, width: width,
                            lyricsPreviewEnabled: lyricsPreviewEnabled, excludedControls: excluding,
                            artworkHeight: artworkHeight,
                            titleHeight: titleControlHeight, lyricsHeight: lyricsControlHeight,
                            finishEditing: finishPlayerEditing) { tile in
            playerControl(tile.control, vertical: !dynamicTypeSize.isAccessibilitySize && tile.width == 1 && tile.height == 2)
                .allowsHitTesting(!editingPlayer)
        }
    }

    @ViewBuilder
    private func playerControl(_ control: PlayerControl, vertical: Bool = false) -> some View {
        switch control {
        case .artwork: mediaCover.accessibilityIdentifier("now_playing_artwork")
        case .title:
            VStack(alignment: .leading, spacing: 6) {
                if dynamicTypeSize >= .xxxLarge {
                    Text(vm.item?.title ?? String(localized: "Not Playing")).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                } else {
                    MarqueeSongTitle(text: vm.item?.title ?? String(localized: "Not Playing"))
                        .frame(height: max(28, UIFont.preferredFont(forTextStyle: .title3).lineHeight))
                }
                if let item = vm.item {
                    let artist = item.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let showDetails = showAlbumYear && !item.isVideo
                    NowPlayingMetadata(
                        artistNames: artist.isEmpty ? [] : displayArtistNames(for: artist),
                        album: showDetails ? item.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : "",
                        year: showDetails ? item.year?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : ""
                    ) { name in
                        Task { await openArtist(name) }
                    }
                }
            }.foregroundStyle(.white)
                .padding(.vertical, 8).padding(.leading, editingPlayer ? 30 : 8).padding(.trailing, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("now_playing_title")
        case .seek:
            VStack(spacing: 0) {
                NowPlayingSeekBar(progress: progress, durationMs: vm.playback.durationMs, onSeek: { value in
                    MedioHaptics.selection()
                    if let duration = vm.playback.durationMs { Task { await vm.seek(toMs: Int(value * CGFloat(duration))) } }
                }, onDragChanged: { dragging, value in
                    controlGestureActive = dragging
                    seekPreviewMs = dragging ? value : nil
                })
                HStack {
                    Text(seekPreviewText ?? elapsedText)
                        .accessibilityIdentifier("now_playing_elapsed")
                    Spacer()
                    Button(rightTimeText, action: toggleRightTimeDisplay).buttonStyle(.plain)
                }.font(.caption).foregroundStyle(.white.opacity(colorContrast == .increased ? 1 : 0.85)).padding(.trailing, editingPlayer ? 24 : 0)
            }.padding(.horizontal, 8)
        case .lyricsPreview:
            liveLyricsPreview
        case .shortLyrics:
            shortLyricsPreview
        case .volume:
            PlayerOutputVolumeControl(vertical: vertical)
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in controlGestureActive = true }.onEnded { _ in controlGestureActive = false })
                .accessibilityLabel("Volume")
        case .vocals, .instruments:
            PlayerStemSlider(vocals: control == .vocals, vertical: vertical, path: vm.item?.isVideo == false && vm.item.flatMap({ RemoteMediaIdentity($0.id) }) == nil ? vm.item?.id : nil,
                             player: container.playbackService as? AudioPlaybackService,
                             prepare: { showVocalMix = true }, interactionBegan: { controlGestureActive = true })
                .disabled(vm.item.flatMap { RemoteMediaIdentity($0.id) } != nil)
        default:
            Button { performPlayerControl(control) } label: {
                HStack(spacing: 12) {
                    Image(systemName: playerControlSymbol(control))
                        .font(.system(size: control == .playPause ? 36 : 25, weight: .semibold))
                        .overlay(alignment: .bottomTrailing) {
                            if [.shuffle, .repeatMode].contains(control), playerControlActive(control) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .symbolRenderingMode(.palette).foregroundStyle(.black, .white)
                                    .offset(x: 9, y: 7)
                            }
                        }
                    if dynamicTypeSize.isAccessibilitySize { Text(playerControlLabel(control)).font(.headline) }
                }
                .foregroundStyle(playerControlActive(control) ? Color.yellow : .white)
                .frame(maxWidth: .infinity, maxHeight: .infinity).frame(minHeight: 44)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .disabled(control == .lyrics && vm.lyricsLines.isEmpty)
                .disabled(vm.item == nil)
                .accessibilityLabel(playerControlLabel(control))
                .accessibilityValue(playerControlValue(control))
                .accessibilityAddTraits(playerControlActive(control) ? .isSelected : [])
                .accessibilityIdentifier(control == .repeatMode ? "now_playing_repeat" : "now_playing_" + control.rawValue)
        }
    }
    private var shortLyricsPreview: some View {
        Button { expandLyricsFromPreview() } label: {
            ZStack {
                if vm.lyricsLoading {
                    Text(usesSubtitles ? "Loading Subtitles…" : "Loading Lyrics…").foregroundStyle(.white.opacity(0.7))
                } else if let index = vm.activeLyricLineIndex, vm.lyricsLines.indices.contains(index), parsePauseMs(vm.lyricsLines[index]) == nil {
                    Text(displayedLyric(index)).foregroundStyle(.white)
                        .opacity(Double(vm.lyricVisibilityForLine(index)))
                        .blur(radius: (1 - vm.lyricVisibilityForLine(index)) * 1.5)
                        .id(index).transition(lyricSlideTransition)
                        .animation(reduceMotion ? nil : .linear(duration: 0.1), value: vm.lyricVisibilityForLine(index))
                } else if vm.lyricsLines.isEmpty {
                    Text(usesSubtitles ? "No Subtitles Available" : "No Lyrics Available").foregroundStyle(.white.opacity(0.65))
                } else {
                    Text(" ").accessibilityHidden(true)
                }
            }.font(.body.weight(.light)).lineLimit(1)
                .animation(lyricSlideAnimation, value: vm.activeLyricLineIndex)
                .clipped()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(.horizontal, 8).contentShape(Rectangle())
                .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).disabled(vm.lyricsLines.isEmpty)
            .accessibilityLabel(usesSubtitles ? "Subtitles" : "Short Lyrics")
            .accessibilityValue(shortLyricAccessibilityValue)
            .accessibilityHint(usesSubtitles ? "Open subtitles" : "Open full lyrics")
            .accessibilityIdentifier("now_playing_shortLyrics")
    }

    private var shortLyricAccessibilityValue: String {
        guard let index = vm.activeLyricLineIndex, vm.lyricsLines.indices.contains(index),
              parsePauseMs(vm.lyricsLines[index]) == nil, vm.lyricVisibilityForLine(index) > 0 else { return "" }
        return displayedLyric(index)
    }

    private var lyricSlideAnimation: Animation? {
        reduceMotion ? nil : .interactiveSpring(response: 0.85, dampingFraction: 0.86, blendDuration: 0.12)
    }

    private var lyricSlideTransition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                              removal: .move(edge: .top).combined(with: .opacity))
    }

    private var liveLyricsPreview: some View {
        Button { expandLyricsFromPreview() } label: {
            ZStack(alignment: .leading) {
                if vm.lyricsLoading {
                    HStack { ProgressView().tint(.white); Text(usesSubtitles ? "Loading subtitles for this movie." : "Looking for lyrics for this song.") }
                        .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                } else if vm.lyricsLines.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(usesSubtitles ? "No Subtitles Available" : "No Lyrics Available").font(.headline).foregroundStyle(.white)
                        Text(vm.lyricsLookupError ?? (usesSubtitles ? String(localized: "Add subtitles in movie details.") : String(localized: "Add a lyric file in song details.")))
                            .font(.caption).foregroundStyle(.white.opacity(0.85))
                    }
                } else {
                    let index = min(max(0, vm.activeLyricLineIndex ?? 0), vm.lyricsLines.count - 1)
                    VStack(alignment: .leading, spacing: 8) {
                        if parsePauseMs(vm.lyricsLines[index]) != nil {
                            Label("Instrumental", systemImage: "music.note").font(.title3.bold()).foregroundStyle(.white)
                        } else {
                            let visibility = vm.timestampForLyricLine(index) == nil ? 1 : vm.lyricVisibilityForLine(index)
                            WrappingProgressiveLyricLine(line: displayedLyric(index), progress: vm.lyricProgressForLine(index),
                                fontSize: compactLyricFontSize, isActiveLine: vm.activeLyricLineIndex == index,
                                inactiveOpacity: vm.timestampForLyricLine(index) == nil ? 0.9 : 0.46, blurRadius: (1 - visibility) * 1.5, scale: 1,
                                animationKey: true, usesTimedSpacing: vm.lyricLineHasExplicitEnd(index),
                                visibility: visibility, maximumLines: dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        }
                        if lyricsTranslationMode == "under", let translated = lyricTranslation.lines[index] {
                            Text(translated).font(.subheadline).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
                        }
                        if let next = vm.lyricsLines.indices.first(where: { $0 > index && parsePauseMs(vm.lyricsLines[$0]) == nil }) {
                            Text(displayedLyric(next)).font(.caption).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                        }
                        if vm.timestampForLyricLine(index) == nil {
                            Text("Lyrics aren’t time-synced").font(.caption).foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .id(index)
                    .transition(lyricSlideTransition)
                }
            }
            .animation(lyricSlideAnimation, value: vm.activeLyricLineIndex)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .clipped()
            .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 18))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.12), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(vm.lyricsLines.isEmpty)
        .accessibilityHint(vm.lyricsLines.isEmpty ? "" : (usesSubtitles ? String(localized: "Open subtitles") : String(localized: "Open full lyrics")))
        .accessibilityIdentifier("now_playing_lyricsPreview")
    }

    private var usesSubtitles: Bool { vm.item?.isMoviePresentation == true }

    private func playerControlLabel(_ control: PlayerControl) -> String {
        switch control {
        case .playPause: String(localized: vm.playback.isPlaying ? "Pause" : "Play")
        case .lyrics: usesSubtitles ? String(localized: "Subtitles") : String(localized: "Lyrics")
        case .favorite: isCurrentFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")
        default: String(localized: String.LocalizationValue(control.name))
        }
    }
    private func playerControlValue(_ control: PlayerControl) -> String {
        switch control {
        case .shuffle: vm.playback.shuffleEnabled ? String(localized: "On") : String(localized: "Off")
        case .repeatMode:
            switch vm.playback.repeatMode {
            case .off: String(localized: "Off")
            case .all: String(localized: "Repeat All")
            case .one: String(localized: "Repeat One")
            }
        default: ""
        }
    }
    private func playerControlActive(_ control: PlayerControl) -> Bool {
        switch control {
        case .favorite: isCurrentFavorite
        case .shuffle: vm.playback.shuffleEnabled
        case .repeatMode: vm.playback.repeatMode != .off
        default: false
        }
    }
    private func playerControlSymbol(_ control: PlayerControl) -> String {
        switch control {
        case .playPause: vm.playback.isPlaying ? "pause.fill" : "play.fill"
        case .favorite: favoriteSymbol.symbol(selected: isCurrentFavorite)
        case .repeatMode: vm.playback.repeatMode == .one ? "repeat.1" : "repeat"
        case .skipBackward: "gobackward.\(PlaybackJumpPreferences.seconds(movie: false, forward: false))"
        case .skipForward: "goforward.\(PlaybackJumpPreferences.seconds(movie: false, forward: true))"
        default: control.symbol
        }
    }
    private func performPlayerControl(_ control: PlayerControl) {
        MedioHaptics.impact()
        switch control {
        case .playPause: Task { await vm.playPause() }
        case .previous: Task { await vm.prev() }
        case .next: Task { await vm.next() }
        case .repeatMode: Task { await vm.toggleRepeat() }
        case .shuffle: Task { await vm.toggleShuffle() }
        case .favorite: Task { await toggleCurrentFavorite() }
        case .queue: openQueue()
        case .lyrics, .lyricsPreview, .shortLyrics: expandLyricsFromPreview()
        case .skipBackward, .skipForward:
            let forward = control == .skipForward
            let seconds = PlaybackJumpPreferences.seconds(movie: false, forward: forward)
            let position = min(vm.playback.durationMs ?? Int.max, max(0, vm.playback.positionMs + seconds * 1000 * (forward ? 1 : -1)))
            Task { await vm.seek(toMs: position) }
        default: break
        }
    }

    @ViewBuilder
    private var mediaCover: some View {
        Group {
            if vm.item?.isVideo == true {
                ZStack {
                    Color.black
                    if let service = container.playbackService as? AudioPlaybackService, service.directVideo.identity == vm.item?.id {
                        DirectVideoSurface(playback: service.directVideo)
                    } else if let player = videoPlayer {
                        NativeVideoPlayer(player: player, path: vm.item?.id ?? "", showsControls: false, movie: videoPreferences.isMovie(durationMs: vm.playback.durationMs))
                    } else {
                        Image(systemName: "play.rectangle")
                            .font(.system(size: 54, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .onTapGesture(count: 2) {
                    if videoPlayer != nil {
                        showFullscreenVideo = true
                    }
                }
                .accessibilityLabel("Fullscreen Video")
                .accessibilityAddTraits(.isButton)
            } else {
                AutoMixArtworkBlend(currentImage: vm.artwork ?? vm.item.flatMap { artworkCache.image(for: $0.id) },
                                    previousImage: previousArtwork, currentItemID: vm.item?.id,
                                    previousItemID: previousArtworkItemID,
                                    savesPower: batterySaver.effectiveSaver)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.24), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 22, x: 0, y: 16)
        .frame(maxWidth: .infinity, alignment: .center)
        .onReceive(NotificationCenter.default.publisher(for: .medioArtworkCacheDidChange)) { notification in
            guard notification.userInfo?["path"] as? String == vm.item?.id else { return }
            artworkRevision &+= 1
        }
    }

    private var compactLyricsWindowHeight: CGFloat {
        max(230, compactLyricFontSize * 10.6)
    }

    private var lyricsPreviewWindow: some View {
        lyricsScroller(mode: .compact)
            .frame(height: compactLyricsWindowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08), .init(color: .black, location: 0.9), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.22), lineWidth: 1))
            .accessibilityLabel("Lyrics Preview")
    }

    private func playerBackground(offset: CGFloat) -> some View {
        ZStack {
            basePlayerBackground(offset: offset)
            if settingsStore.nowPlayingBackgroundMode != .custom {
                AutoMixPaletteBlend(previousColors: previousArtworkColors.map {
                    Color(uiColor: ArtworkContrast.readable($0, maximumLuminance: backgroundLuminanceLimit))
                }, previousItemID: previousArtworkItemID, currentItemID: vm.item?.id,
                   solidColorIndex: settingsStore.nowPlayingBackgroundMode == .albumThemed ? settingsStore.nowPlayingAlbumColorIndex : nil,
                   savesPower: batterySaver.effectiveSaver)
            }
        }
    }

    @ViewBuilder
    private func basePlayerBackground(offset: CGFloat) -> some View {
        switch settingsStore.nowPlayingBackgroundMode {
        case .dynamic:
            LinearGradient(colors: artworkBackdropColors + [.black], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .liquid:
            LiquidArtworkBackdrop(spectrum: container.playbackStore.spectrum, colors: backdropColors, isPlaying: vm.playback.isPlaying,
                path: vm.item?.id)
        case .albumThemed:
            artworkBackdropColors[min(max(0, settingsStore.nowPlayingAlbumColorIndex), artworkBackdropColors.count - 1)]
        case .custom:
            Color(uiColor: ArtworkContrast.readable(UIColor(hexRGBA: settingsStore.nowPlayingCustomBackgroundColor.rgba),
                                                   maximumLuminance: backgroundLuminanceLimit))
        }
    }

    private var expandedLyricsPage: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height && geometry.size.width >= 600
            ZStack {
                playerBackground(offset: lyricsScrollOffsetY).ignoresSafeArea()
                HStack(spacing: landscape ? 24 : 0) {
                    if landscape && !dynamicTypeSize.isAccessibilitySize {
                        VStack(spacing: 16) {
                            mediaCover.frame(maxHeight: min(180, geometry.size.height * 0.45))
                            playerControl(.title)
                        }
                        .frame(width: min(260, geometry.size.width * 0.28))
                        .padding(.leading, 24)
                    }
                    Group {
                        if vm.lyricsLines.isEmpty {
                            VStack(spacing: 16) {
                                if vm.lyricsLoading { ProgressView().tint(.white); Text(usesSubtitles ? "Loading Subtitles…" : "Loading Lyrics…") }
                                else { Image(systemName: "quote.bubble").font(.largeTitle); Text(usesSubtitles ? "No Subtitles Available" : "No Lyrics Available").font(.headline) }
                            }
                            .foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            lyricsScroller(mode: .expanded)
                                .mask(LyricsViewportMask(topFade: 0,
                                                         bottomFade: keepLyricsPlaybackControls ? geometry.safeAreaInsets.bottom + 72 : 0))
                                .ignoresSafeArea(.container, edges: .vertical)
                                .accessibilityIdentifier("lyrics_scroll_viewport")
                        }
                    }
                    .frame(maxWidth: 1000)
                    .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier(landscape ? "lyrics_landscape_layout" : "lyrics_portrait_layout")
            }
            .overlay(alignment: .top) {
                if lyricsChromeVisible {
                    expandedLyricsToolbar
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                if keepLyricsPlaybackControls { expandedLyricsTransport }
            }
            .statusBarHidden(!lyricsChromeVisible)

        }
        .preferredColorScheme(.dark)
        .onAppear { revealLyricsChrome() }
        .onDisappear { lyricsChromeTask?.cancel(); lyricsAutoScrollEnabled = true }
    }

    private var expandedLyricsTransport: some View {
        HStack(spacing: 28) {
            Button { Task { await vm.prev() }; revealLyricsChrome() } label: { Image(systemName: "backward.end.fill") }
                .accessibilityLabel("Previous Song")
            Button { Task { await vm.playPause() }; revealLyricsChrome() } label: { Image(systemName: vm.playback.isPlaying ? "pause.fill" : "play.fill").font(.title2) }
                .accessibilityLabel(vm.playback.isPlaying ? "Pause" : "Play")
                .accessibilityIdentifier("lyrics_play_pause")
            Button { Task { await vm.next() }; revealLyricsChrome() } label: { Image(systemName: "forward.end.fill") }
                .accessibilityLabel("Next Song")
        }
        .buttonStyle(LyricsTransportButtonStyle()).foregroundStyle(.white).padding(.vertical, 4)
        .frame(maxWidth: .infinity).background(.ultraThinMaterial)
    }

    private var expandedLyricsToolbar: some View {
                HStack(spacing: 12) {
                    ToolbarGlassButton(systemImage: "chevron.down", accessibilityLabel: (usesSubtitles ? String(localized: "Close Subtitles") : String(localized: "Close Lyrics"))) {
                        isLyricsExpanded = false
                    }
                    .frame(width: 44, height: 44)
                    .liquidGlassCard(cornerRadius: 22)
                    .accessibilityIdentifier("lyrics_close")
                    if showLyricSearch {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            LyricsSearchTextField(text: $lyricSearch, subtitles: usesSubtitles)
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { showLyricSearch = false }
                                lyricSearch = ""; revealLyricsChrome()
                            } label: { Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44).contentShape(Rectangle()) }
                            .accessibilityLabel("Close Search")
                        }
                        .padding(.horizontal, 14).frame(height: 44)
                        .liquidGlassCard(cornerRadius: 22)
                        .transition(reduceMotion ? .identity : .move(edge: .trailing).combined(with: .opacity))
                    } else {
                        Spacer()
                        Text(usesSubtitles ? "Subtitles" : "Lyrics").font(.headline)
                        Spacer()
                        if showLyricsTranslationButton {
                            Button {
                                showTranslationOptions = true; revealLyricsChrome()
                            } label: {
                                Label("Translate", systemImage: "translate")
                                    .font(.subheadline.weight(.semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 12).frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .liquidGlassCard(cornerRadius: 22)
                            .accessibilityIdentifier("lyrics_translate")
                        }
                        if lyricTranslation.working { ProgressView().tint(.white) }
                        ToolbarGlassButton(systemImage: "magnifyingglass", accessibilityLabel: String(localized: "Search Lyrics")) {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { showLyricSearch = true }
                            revealLyricsChrome()
                        }
                        .frame(width: 44, height: 44)
                        .liquidGlassCard(cornerRadius: 22)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .foregroundStyle(.white)
                .transition(reduceMotion ? .identity : .opacity)
    }

    private func revealLyricsChrome() {
        lyricsChromeTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { lyricsChromeVisible = true }
        guard !voiceOverEnabled else { return }
        lyricsChromeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, !showLyricSearch else { return }
            lyricsAutoScrollEnabled = true
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { lyricsChromeVisible = false }
        }
    }

    private func lyricsScroller(mode: LyricsDisplayMode) -> some View {
        let coordinateSpaceName = mode == .expanded ? "expanded-lyrics-scroll" : "compact-lyrics-scroll"
        return GeometryReader { geometry in
            ScrollViewReader { lyricsProxy in
                ScrollView(showsIndicators: mode == .expanded) {
                    if mode == .expanded {
                        GeometryReader { markerProxy in
                            Color.clear.preference(
                                key: NowPlayingLyricsScrollOffsetPreferenceKey.self,
                                value: markerProxy.frame(in: .named(coordinateSpaceName)).minY
                            )
                        }
                        .frame(height: 0)
                        .id("lyrics-start")
                    }

                    LazyVStack(alignment: .leading, spacing: mode == .compact ? 5 : 10) {
                        lyricRows(lyricsProxy: lyricsProxy, mode: mode)
                    }
                    .padding(.horizontal, mode == .compact ? 14 : 0)
                    .padding(.top, mode == .compact ? 16 : max(92, geometry.size.height * 0.35))
                    .padding(.bottom, mode == .compact ? 16 : geometry.size.height * 0.65)
                }
                .coordinateSpace(name: coordinateSpaceName)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { _ in
                            if mode == .compact {
                                expandLyricsFromPreview()
                            } else {
                                lyricsAutoScrollEnabled = false
                                revealLyricsChrome()
                            }
                        }
                )
                .onChange(of: lyricsAutoScrollEnabled) { enabled in
                    if enabled { centerActiveLyric(in: lyricsProxy, animated: true) }
                }
                .onChange(of: lyricSearch) { query in
                    guard mode == .expanded, !query.isEmpty,
                          let index = vm.lyricsLines.firstIndex(where: { $0.localizedStandardContains(query) }) else { return }
                    lyricsAutoScrollEnabled = false
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) { lyricsProxy.scrollTo(index, anchor: .center) }
                }
                .onAppear {
                    if vm.activeLyricLineIndex != nil { centerActiveLyric(in: lyricsProxy, animated: false) }
                    else if mode == .expanded { lyricsProxy.scrollTo("lyrics-start", anchor: .top) }
                }
                .onChange(of: vm.activeLyricLineIndex) { _ in centerActiveLyric(in: lyricsProxy, animated: true) }
                .onChange(of: vm.lyricsLines) { _ in
                    if mode == .expanded { lyricsProxy.scrollTo("lyrics-start", anchor: .top) }
                    else { centerActiveLyric(in: lyricsProxy, animated: false) }
                }
                .onPreferenceChange(NowPlayingLyricsScrollOffsetPreferenceKey.self) { offset in
                    if mode == .expanded {
                        lyricsScrollOffsetY = offset
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func lyricRows(lyricsProxy: ScrollViewProxy, mode: LyricsDisplayMode) -> some View {
        ForEach(Array(vm.lyricsLines.enumerated()), id: \.offset) { index, line in
            let isActiveLine = vm.activeLyricLineIndex == index
            let hasTimestamp = vm.timestampForLyricLine(index) != nil
            let hasExplicitEnd = vm.lyricLineHasExplicitEnd(index)
            let lineProgress = isActiveLine ? vm.lyricProgressForLine(index) : 0

            Group {
            if let gapMs = parsePauseMs(line) {
                let noteCount = pauseNoteCount(for: gapMs)
                SmoothTimedPauseNotes(
                    symbols: (0..<noteCount).map { pauseNoteSymbol(lineIndex: index, noteIndex: $0) },
                    progress: isActiveLine ? lineProgress : 0,
                    fontSize: mode == .compact ? 19 : 24
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, mode == .compact ? 12 : 22)
                .padding(.vertical, mode == .compact ? 8 : 12)
                .id(index)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                lyricLineView(
                    line: displayedLyric(index),
                    isActiveLine: isActiveLine,
                    hasExplicitEnd: hasExplicitEnd,
                    hasTimestamp: hasTimestamp,
                    lineProgress: lineProgress,
                    mode: mode
                )
                if lyricsTranslationMode == "under", let translated = lyricTranslation.lines[index] {
                    Text(translated).font(mode == .compact ? .subheadline : .title3)
                        .foregroundStyle(.white.opacity(colorContrast == .increased ? 1 : 0.85))
                }
                }
                .padding(.horizontal, mode == .compact ? 12 : 22)
                .padding(.vertical, lyricRowVerticalPadding(isActiveLine: isActiveLine, hasExplicitEnd: hasExplicitEnd, mode: mode))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .id(index)
                .animation(reduceMotion ? nil : .interactiveSpring(response: 0.56, dampingFraction: 0.86, blendDuration: 0.08), value: isActiveLine)
                .accessibilityIdentifier("lyrics_line_\(index)")
                .onTapGesture {
                    if mode == .compact { expandLyricsFromPreview(); return }
                    if isActiveLine {
                        if !lyricsChromeVisible { revealLyricsChrome(); return }
                        lyricsChromeTask?.cancel()
                        showLyricSearch = false
                        lyricsAutoScrollEnabled = true
                        withAnimation(reduceMotion ? nil : .default) { lyricsChromeVisible = voiceOverEnabled }
                        centerActiveLyric(in: lyricsProxy, animated: true)
                        return
                    }
                    revealLyricsChrome()
                    if hasTimestamp, let timestamp = vm.timestampForLyricLine(index) {
                        Task { await vm.seek(toMs: timestamp) }
                        lyricsAutoScrollEnabled = true
                    }
                }
            }
            }
        }
    }

    private func displayedLyric(_ index: Int) -> String {
        if lyricsTranslationMode == "only" {
            if let translated = lyricTranslation.lines[index] { return translated }
            return lyricTranslation.error == nil ? String(localized: "Translating Lyrics…") : String(localized: "Translation Unavailable")
        }
        return vm.lyricsLines[index]
    }

    private func lyricRowVerticalPadding(isActiveLine: Bool, hasExplicitEnd: Bool, mode: LyricsDisplayMode) -> CGFloat {
        mode == .compact ? 10 : 16
    }

    @ViewBuilder
    private func lyricLineView(line: String, isActiveLine: Bool, hasExplicitEnd: Bool, hasTimestamp: Bool, lineProgress: CGFloat, mode: LyricsDisplayMode) -> some View {
        let fontSize = mode == .compact ? compactLyricFontSize : activeLyricFontSize
        WrappingProgressiveLyricLine(
            line: line,
            progress: isActiveLine ? lineProgress : 0,
            fontSize: fontSize,
            isActiveLine: isActiveLine,
            inactiveOpacity: colorContrast == .increased ? 1 : (hasTimestamp ? (isActiveLine ? 0.46 : 0.42) : 0.9),
            blurRadius: !hasTimestamp || reduceMotion || colorContrast == .increased ? 0 : (isActiveLine ? (1 - vm.lyricVisibilityForLine(vm.activeLyricLineIndex ?? 0)) * 1.5 : 1.2),
            scale: isActiveLine ? 1 : (mode == .compact ? 0.98 : 0.95),
            animationKey: isActiveLine,
            usesTimedSpacing: hasExplicitEnd,
            visibility: isActiveLine ? vm.lyricVisibilityForLine(vm.activeLyricLineIndex ?? 0) : 0
        )
    }

    private func expandLyricsFromPreview() {
        guard !isLyricsExpanded, !vm.lyricsLines.isEmpty else { return }
        lyricsAutoScrollEnabled = true
        withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.48, dampingFraction: 0.9, blendDuration: 0.08)) {
            isLyricsExpanded = true
        }
    }

    private func formattedTime(ms: Int) -> String {
        let totalSeconds = max(0, ms / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes):\(seconds < 10 ? "0\(seconds)" : "\(seconds)")"
    }

    private func displayArtistNames(for artist: String) -> [String] {
        let splitNames = BuildLibraryIndexUseCase.splitArtistNames(artist)
        guard splitNames.count > 1 else { return splitNames.isEmpty ? [artist] : splitNames }
        if libraryStore.artists.contains(where: { $0.name.caseInsensitiveCompare(artist) == .orderedSame }) {
            return [artist]
        }
        return splitNames
    }

    private func centerActiveLyric(in proxy: ScrollViewProxy, animated: Bool) {
        guard lyricsAutoScrollEnabled, let activeIndex = vm.activeLyricLineIndex else { return }
        if animated && !reduceMotion {
            withAnimation(lyricSlideAnimation) {
                proxy.scrollTo(activeIndex, anchor: .center)
            }
        } else {
            proxy.scrollTo(activeIndex, anchor: .center)
        }
    }

    private func toggleCurrentFavorite() async {
        guard let item = vm.item else { return }
        let path = item.id
        if RemoteMediaIdentity(path) != nil, !isCurrentFavorite { RemoteFavoriteStore.shared.remember(item) }
        await libraryStore.toggleFavorite(path, favoritesRepository: favoritesRepository)
        if RemoteMediaIdentity(path) != nil, !libraryStore.isFavorite(path) { RemoteFavoriteStore.shared.remove(path) }
    }

    private func toggleRightTimeDisplay() {
        settingsStore.nowPlayingShowsTotalDuration.toggle()
    }

    private func handleDroppedLyricFile(_ sourceURL: URL) async {
        let ext = sourceURL.pathExtension.lowercased()
        let supported = ["lrc", "srt", "ttml", "ttlm", "txt", "xml"]
        guard supported.contains(ext) else { return }
        do {
            let movedURL = try await moveLyricsFileToManagedFolder(from: sourceURL)
            await MainActor.run {
                pendingMovedLyricURL = movedURL
                pendingLyricTargetSongID = vm.item?.id
                if pendingLyricTargetSongID != nil {
                    showLyricDropChoice = true
                } else {
                    pendingMovedLyricURL = nil
                    pendingLyricTargetSongID = nil
                }
            }
        } catch {
            await MainActor.run {
                lyricDropInfoMessage = String(localized: "Failed to move lyrics: \(error.localizedDescription)")
                showLyricDropInfo = true
                pendingMovedLyricURL = nil
                pendingLyricTargetSongID = nil
            }
        }
    }

    private func assignPendingLyricToCurrentSong() async {
        guard let movedURL = pendingMovedLyricURL, let targetSongID = pendingLyricTargetSongID else {
            await MainActor.run { pendingMovedLyricURL = nil; pendingLyricTargetSongID = nil }
            return
        }
        let existing = container.lyricsFileAssociationRepository.getAssociatedLyricsFile(forMediaPath: targetSongID)
        guard existing == nil else {
            await MainActor.run {
                lyricDropInfoMessage = String(localized: "Files support only one lyric file. Your file was moved to Documents/Medio/Lyrics.")
                showLyricDropInfo = true
                pendingMovedLyricURL = nil
                pendingLyricTargetSongID = nil
            }
            return
        }
        do {
            try await container.lyricsFileAssociationRepository.setAssociatedLyricsFile(movedURL.path, forMediaPath: targetSongID)
            await MainActor.run {
                vm.refreshLyrics()
                pendingMovedLyricURL = nil
                pendingLyricTargetSongID = nil
            }
        } catch {
            await MainActor.run {
                lyricDropInfoMessage = String(localized: "Failed to assign lyrics: \(error.localizedDescription)")
                showLyricDropInfo = true
                pendingMovedLyricURL = nil
                pendingLyricTargetSongID = nil
            }
        }
    }
}

/// Owns native focus inside the full-screen presentation instead of its presenting view.
/// Only these two small views observe fade progress; the modular player and lyric rows
/// are not rebuilt on each AutoMix animation frame. Artwork is reused from the player cache.
private struct AutoMixArtworkBlend: View {
    let currentImage: UIImage?
    let previousImage: UIImage?
    let currentItemID: String?
    let previousItemID: String?
    let savesPower: Bool
    @ObservedObject private var autoMix = AutoMixController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var blendProgress: Double? {
        guard let transition = autoMix.transition, transition.style != .cut,
              transition.toItem.id == currentItemID, transition.fromItem.id == previousItemID,
              previousImage != nil else { return nil }
        return min(1, max(0, transition.progress))
    }

    private var artworkAspectRatio: CGFloat {
        guard let image = currentImage ?? previousImage, image.size.width > 0, image.size.height > 0 else { return 1 }
        return image.size.width / image.size.height
    }

    var body: some View {
        GeometryReader { geometry in
            let progress = blendProgress ?? 1
            ZStack {
                if let previousImage, blendProgress != nil {
                    MediaCoverArtwork(image: previousImage).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(1)
                }
                Group {
                    if let currentImage { MediaCoverArtwork(image: currentImage) }
                    else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18).fill(.white.opacity(0.14))
                            Image(systemName: "music.note").font(.system(size: 54, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(progress)
            }
            .animation(reduceMotion || savesPower ? nil : .linear(duration: 0.08), value: progress)
        }
        .aspectRatio(artworkAspectRatio, contentMode: .fit)
        .accessibilityLabel("Cover Art")
    }
}

private struct AutoMixPaletteBlend: View {
    let previousColors: [Color]
    let previousItemID: String?
    let currentItemID: String?
    let solidColorIndex: Int?
    let savesPower: Bool
    @ObservedObject private var autoMix = AutoMixController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let transition = autoMix.transition, transition.style != .cut,
           transition.fromItem.id == previousItemID, transition.toItem.id == currentItemID,
           !previousColors.isEmpty {
            let progress = min(1, max(0, transition.progress))
            Group {
                if let solidColorIndex { previousColors[min(max(0, solidColorIndex), previousColors.count - 1)] }
                else { LinearGradient(colors: previousColors + [.black], startPoint: .topLeading, endPoint: .bottomTrailing) }
            }
            .opacity(1 - progress)
            .animation(reduceMotion || savesPower ? nil : .linear(duration: 0.08), value: progress)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct LyricsViewportMask: View {
    let topFade: CGFloat
    let bottomFade: CGFloat
    var body: some View {
        GeometryReader { geometry in
            let height = max(1, geometry.size.height)
            let top = min(0.4, max(0, topFade / height))
            let bottom = max(top, 1 - min(0.4, max(0, bottomFade / height)))
            LinearGradient(stops: [
                .init(color: topFade > 0 ? .clear : .black, location: 0),
                .init(color: .black, location: top),
                .init(color: .black, location: bottom),
                .init(color: bottomFade > 0 ? .clear : .black, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
    }
}

private struct LyricsTransportButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(width: 52, height: 44)
            .contentShape(Rectangle()).opacity(configuration.isPressed ? 0.6 : 1)
    }
}

private struct LyricsSearchTextField: UIViewRepresentable {
    @Binding var text: String
    var subtitles = false
    final class Field: UITextField {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.becomeFirstResponder()
            }
        }
    }
    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: LyricsSearchTextField
        init(_ parent: LyricsSearchTextField) { self.parent = parent }
        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder(); return true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.placeholder = subtitles ? String(localized: "Search Subtitles") : String(localized: "Search Lyrics")
        field.accessibilityIdentifier = "Search Lyrics"
        field.textColor = .label
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
    }
}

private struct WrappingProgressiveLyricLine: View {
    let line: String
    let progress: CGFloat
    let fontSize: CGFloat
    let isActiveLine: Bool
    let inactiveOpacity: Double
    let blurRadius: CGFloat
    let scale: CGFloat
    let animationKey: Bool
    let usesTimedSpacing: Bool
    var visibility: CGFloat = 1
    var maximumLines: Int? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast

    private var clampedProgress: CGFloat {
        min(max(progress, 0), 1)
    }

    private var estimatedLineHeight: CGFloat {
        fontSize * (usesTimedSpacing ? 1.18 : 1.16) + 2
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            lyricText(opacity: colorContrast == .increased ? 1 : inactiveOpacity)
            if isActiveLine {
                lyricText(opacity: 1)
                    .mask {
                        MultilineLyricProgressMask(progress: clampedProgress, estimatedLineHeight: estimatedLineHeight)
                    }
                    .opacity(Double(visibility))
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .linear(duration: 0.1), value: clampedProgress)
        .blur(radius: blurRadius)
        .scaleEffect(reduceMotion ? 1 : scale, anchor: .leading)
        .animation(reduceMotion ? nil : .interactiveSpring(response: 0.56, dampingFraction: 0.86, blendDuration: 0.08), value: animationKey)
    }

    private func lyricText(opacity: Double) -> some View {
        Text(line)
            .font(.system(size: fontSize, weight: .heavy))
            .foregroundStyle(.white.opacity(opacity))
            .lineSpacing(2)
            .lineLimit(maximumLines)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SmoothTimedPauseNotes: View {
    let symbols: [String]
    let progress: CGFloat
    var fontSize: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast

    private var clampedProgress: CGFloat {
        min(max(progress, 0), 1)
    }

    var body: some View {
        noteStack(opacity: colorContrast == .increased ? 1 : 0.85)
            .overlay {
                noteStack(opacity: 1)
                    .mask {
                        SmoothLyricProgressMask(progress: clampedProgress)
                    }
            }
            .animation(reduceMotion ? nil : .interactiveSpring(response: 0.42, dampingFraction: 0.9, blendDuration: 0.08), value: clampedProgress)
    }

    private func noteStack(opacity: Double) -> some View {
        HStack(spacing: 5) {
            ForEach(Array(symbols.enumerated()), id: \.offset) { _, symbol in
                Image(systemName: symbol)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundStyle(.white.opacity(opacity))
            }
        }
    }
}

private struct SmoothLyricProgressMask: View {
    let progress: CGFloat

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width)
            let clamped = min(max(progress, 0), 1)
            let fadeWidth = min(24, max(8, width * 0.06))
            let progressWidth = width * clamped
            let solidWidth = min(max(progressWidth - fadeWidth * 0.45, 0), width)
            let remainingWidth = max(width - solidWidth, 0)
            let actualFadeWidth = min(fadeWidth, remainingWidth)

            if clamped <= 0.001 {
                Color.clear
            } else if clamped >= 0.999 {
                Color.white
            } else {
                HStack(spacing: 0) {
                    Color.white
                        .frame(width: solidWidth)
                    LinearGradient(
                        colors: [.white, .white.opacity(0)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: actualFadeWidth)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

private struct MultilineLyricProgressMask: View {
    let progress: CGFloat
    let estimatedLineHeight: CGFloat

    private var clampedProgress: CGFloat {
        min(max(progress, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let lineHeight = max(1, estimatedLineHeight)
            let rowCount = max(1, Int(ceil(max(geo.size.height, lineHeight) / lineHeight)))
            let progressedRows = clampedProgress * CGFloat(rowCount)
            let fullRows = min(rowCount, Int(floor(progressedRows)))
            let activeRowProgress = min(max(progressedRows - CGFloat(fullRows), 0), 1)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<rowCount, id: \.self) { row in
                    rowMask(row: row, fullRows: fullRows, activeRowProgress: activeRowProgress, width: geo.size.width)
                        .frame(height: rowHeight(row: row, totalHeight: geo.size.height, lineHeight: lineHeight))
                }
            }
        }
    }

    @ViewBuilder
    private func rowMask(row: Int, fullRows: Int, activeRowProgress: CGFloat, width: CGFloat) -> some View {
        if row < fullRows {
            Color.white
        } else if row == fullRows, activeRowProgress > 0 {
            SmoothLyricProgressMask(progress: activeRowProgress)
        } else {
            Color.clear
        }
    }

    private func rowHeight(row: Int, totalHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        let consumed = CGFloat(row) * lineHeight
        return min(lineHeight, max(0, totalHeight - consumed))
    }
}

private final class PlayerLayerHostingView: UIView {
    override static var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }
}

private struct InlineVideoPlayer: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerHostingView {
        let view = PlayerLayerHostingView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostingView, context: Context) {
        uiView.playerLayer.player = player
        uiView.playerLayer.videoGravity = .resizeAspect
        uiView.backgroundColor = .black
    }
}

@MainActor
private final class VideoFrameBackdropSampler: ObservableObject {
    @Published private(set) var colors: [UIColor] = []
    @Published private(set) var paletteVersion = 0

    private weak var player: AVPlayer?
    private weak var observedItem: AVPlayerItem?
    private var itemID: String?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var samplingTask: Task<Void, Never>?
    private var lastSignature: VideoFrameColorSignature?
    private var paletteItemID: String?

    func configure(player: AVPlayer?, itemID: String?, isVideo: Bool, isEnabled: Bool) {
        guard isEnabled, isVideo, let player, let itemID else {
            stop(clearColors: !isVideo || itemID != paletteItemID)
            return
        }

        if let currentPlayer = self.player,
           currentPlayer === player,
           self.itemID == itemID,
           samplingTask != nil {
            return
        }

        stop(clearColors: false)
        self.player = player
        self.itemID = itemID
        if paletteItemID != itemID { colors = []; paletteVersion += 1 }
        paletteItemID = itemID
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    self.sampleCurrentFrame()
                } else {
                    return
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    func stop() {
        stop(clearColors: true)
    }

    deinit {
        samplingTask?.cancel()
    }

    private func stop(clearColors: Bool) {
        samplingTask?.cancel()
        samplingTask = nil
        detachVideoOutput()
        player = nil
        itemID = nil
        lastSignature = nil
        if clearColors { paletteItemID = nil }
        if clearColors, !colors.isEmpty {
            colors = []
            paletteVersion += 1
        }
    }

    private func sampleCurrentFrame() {
        guard let player else {
            stop()
            return
        }
        guard let currentItem = player.currentItem else {
            detachVideoOutput()
            return
        }

        if observedItem !== currentItem {
            attachVideoOutput(to: currentItem)
        }

        guard let videoOutput else { return }
        let hostTime = CACurrentMediaTime()
        let outputTime = videoOutput.itemTime(forHostTime: hostTime)
        let sampleTime = outputTime.isNumeric ? outputTime : player.currentTime()
        guard sampleTime.isNumeric,
              videoOutput.hasNewPixelBuffer(forItemTime: sampleTime),
              let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: sampleTime, itemTimeForDisplay: nil),
              let palette = Self.palette(from: pixelBuffer) else {
            return
        }

        apply(palette)
    }

    private func attachVideoOutput(to item: AVPlayerItem) {
        detachVideoOutput()
        let attributes: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
        item.add(output)
        output.requestNotificationOfMediaDataChange(withAdvanceInterval: 0.1)
        observedItem = item
        videoOutput = output
        lastSignature = nil
    }

    private func detachVideoOutput() {
        if let videoOutput, let observedItem {
            observedItem.remove(videoOutput)
        }
        videoOutput = nil
        observedItem = nil
    }

    private func apply(_ palette: VideoFramePalette) {
        if let lastSignature,
           palette.signature.distance(to: lastSignature) < 0.18 {
            return
        }
        lastSignature = palette.signature
        colors = palette.colors
        paletteVersion += 1
    }

    private static func palette(from pixelBuffer: CVPixelBuffer) -> VideoFramePalette? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }

        let sampleColumns = min(width, 18)
        let sampleRows = min(height, 18)
        var buckets: [Int: VideoPaletteBucket] = [:]

        for row in 0..<sampleRows {
            let y = min(height - 1, Int((CGFloat(row) + 0.5) * CGFloat(height) / CGFloat(sampleRows)))
            let rowPointer = baseAddress
                .advanced(by: y * bytesPerRow)
                .assumingMemoryBound(to: UInt8.self)

            for column in 0..<sampleColumns {
                let x = min(width - 1, Int((CGFloat(column) + 0.5) * CGFloat(width) / CGFloat(sampleColumns)))
                let offset = x * 4
                let blue = CGFloat(rowPointer[offset]) / 255.0
                let green = CGFloat(rowPointer[offset + 1]) / 255.0
                let red = CGFloat(rowPointer[offset + 2]) / 255.0
                let alpha = CGFloat(rowPointer[offset + 3]) / 255.0
                guard alpha > 0.2 else { continue }

                let maxComponent = max(red, green, blue)
                let minComponent = min(red, green, blue)
                let brightness = maxComponent
                let saturation = maxComponent == 0 ? 0 : (maxComponent - minComponent) / maxComponent
                let bucketRed = min(7, max(0, Int((red * 7).rounded())))
                let bucketGreen = min(7, max(0, Int((green * 7).rounded())))
                let bucketBlue = min(7, max(0, Int((blue * 7).rounded())))
                let key = (bucketRed << 8) | (bucketGreen << 4) | bucketBlue
                var bucket = buckets[key] ?? VideoPaletteBucket()
                let weight = 0.3 + saturation + (1 - abs(brightness - 0.52))
                bucket.red += red * weight
                bucket.green += green * weight
                bucket.blue += blue * weight
                bucket.weight += weight
                bucket.score += weight * (0.55 + saturation)
                buckets[key] = bucket
            }
        }

        guard let bestBucket = buckets.values.max(by: { $0.score < $1.score }),
              bestBucket.weight > 0 else {
            return nil
        }

        let red = bestBucket.red / bestBucket.weight
        let green = bestBucket.green / bestBucket.weight
        let blue = bestBucket.blue / bestBucket.weight
        return VideoFramePalette(
            colors: backdropColors(red: red, green: green, blue: blue),
            signature: VideoFrameColorSignature(red: red, green: green, blue: blue)
        )
    }

    private static func backdropColors(red: CGFloat, green: CGFloat, blue: CGFloat) -> [UIColor] {
        let dominant = UIColor(red: red, green: green, blue: blue, alpha: 1)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 1
        guard dominant.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return [
                UIColor(red: red, green: green, blue: blue, alpha: 1),
                UIColor(red: red * 0.72, green: green * 0.72, blue: blue * 0.72, alpha: 1),
                UIColor(red: red * 0.48, green: green * 0.48, blue: blue * 0.48, alpha: 1)
            ]
        }

        let backdropSaturation = saturation < 0.08 ? saturation : max(saturation, 0.22)
        let backdropBrightness = min(max(brightness, 0.16), 0.72)
        let base = UIColor(hue: hue, saturation: backdropSaturation, brightness: backdropBrightness, alpha: 1)
        return [
            adjustedColor(base, brightnessDelta: 0.08),
            adjustedColor(base, brightnessDelta: -0.18),
            adjustedColor(base, brightnessDelta: -0.42)
        ]
    }

    private static func adjustedColor(_ color: UIColor, brightnessDelta: CGFloat) -> UIColor {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return color
        }
        return UIColor(
            hue: hue,
            saturation: saturation,
            brightness: min(max(brightness + brightnessDelta, 0), 1),
            alpha: alpha
        )
    }
}

private struct VideoFramePalette {
    let colors: [UIColor]
    let signature: VideoFrameColorSignature
}

private struct VideoFrameColorSignature {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    func distance(to other: VideoFrameColorSignature) -> CGFloat {
        let redDelta = red - other.red
        let greenDelta = green - other.green
        let blueDelta = blue - other.blue
        return sqrt(redDelta * redDelta + greenDelta * greenDelta + blueDelta * blueDelta)
    }
}

private struct VideoPaletteBucket {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var weight: CGFloat = 0
    var score: CGFloat = 0
}

private struct NowPlayingMetadata: View {
    let artistNames: [String]
    let album: String
    let year: String
    let onSelect: (String) -> Void
    @Environment(\.colorSchemeContrast) private var colorContrast

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ForEach(artistNames.indices, id: \.self) { index in
                let name = artistNames[index]
                if index > 0 { separator(", ") }
                Button { onSelect(name) } label: {
                    Text(name).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityIdentifier("now_playing_artist_" + name)
            }
            if !album.isEmpty {
                if !artistNames.isEmpty { separator(" · ") }
                Text(album).accessibilityIdentifier("now_playing_album")
            }
            if !year.isEmpty {
                if !artistNames.isEmpty || !album.isEmpty { separator(" · ") }
                Text(year).fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(.subheadline)
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .foregroundStyle(.white.opacity(colorContrast == .increased ? 1 : 0.85))
        .frame(minHeight: 44, alignment: .leading)
    }

    private func separator(_ value: String) -> some View {
        Text(value).fixedSize().accessibilityHidden(true)
    }
}

private struct NowPlayingBackdrop: View {
    let colors: [Color]
    var scrollOffset: CGFloat = 0
    private var first: Color { colors.first ?? Color(red: 0.18, green: 0.18, blue: 0.22) }
    private var second: Color { colors.dropFirst().first ?? Color.black }
    private var third: Color { colors.dropFirst(2).first ?? second }

    private var scrollDistance: CGFloat {
        min(max(-scrollOffset, 0), 1_000)
    }

    private var pullDistance: CGFloat {
        min(max(scrollOffset, 0), 220)
    }

    private var scrollProgress: CGFloat {
        min(scrollDistance / 360, 1)
    }

    private var pullProgress: CGFloat {
        min(pullDistance / 180, 1)
    }

    private var backgroundGradient: LinearGradient {
        let progress: CGFloat = scrollProgress
        let pull: CGFloat = pullProgress
        let start = UnitPoint(x: 0.02 + progress * 0.34 - pull * 0.08, y: 0)
        let end = UnitPoint(x: 1 - progress * 0.2 + pull * 0.05, y: 1 - progress * 0.28)
        return LinearGradient(
            colors: [first, second, Color.black.opacity(0.95)],
            startPoint: start,
            endPoint: end
        )
    }

    private var colorWashGradient: some View {
        let progress: CGFloat = scrollProgress
        let pull: CGFloat = pullProgress
        let start = UnitPoint(x: 0.1 + progress * 0.48, y: -0.08 + pull * 0.08)
        let end = UnitPoint(x: 0.94 - progress * 0.28, y: 1.04)
        let opacity: Double = 0.34 + Double(progress) * 0.26
        let offset: CGFloat = -scrollDistance * 0.18 + pullDistance * 0.08
        let scale: CGFloat = 1 + progress * 0.08 + pull * 0.04
        return LinearGradient(
            colors: [third.opacity(0.58), first.opacity(0.18), Color.clear],
            startPoint: start,
            endPoint: end
        )
        .opacity(opacity)
        .offset(y: offset)
        .scaleEffect(scale)
    }

    private var radialHighlight: some View {
        let progress: CGFloat = scrollProgress
        let pull: CGFloat = pullProgress
        let opacity: Double = 0.48 + Double(progress) * 0.18
        let center = UnitPoint(x: 0.88 - progress * 0.32 + pull * 0.08, y: 0.08 + progress * 0.44)
        let radius: CGFloat = 460 + progress * 140
        return RadialGradient(
            colors: [third.opacity(opacity), Color.clear],
            center: center,
            startRadius: 24,
            endRadius: radius
        )
        .offset(x: -scrollDistance * 0.05, y: scrollOffset * 0.22)
    }

    private var shadowGradient: LinearGradient {
        let progress: Double = Double(scrollProgress)
        let topOpacity: Double = 0.08 + progress * 0.12
        let bottomOpacity: Double = 0.5 + progress * 0.08
        return LinearGradient(
            colors: [Color.black.opacity(topOpacity), Color.black.opacity(bottomOpacity)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        let hue: Double = Double((scrollDistance - pullDistance) * 0.012)
        let saturation: Double = 1 + Double(scrollProgress) * 0.16
        return ZStack {
            backgroundGradient
            colorWashGradient
            radialHighlight
            shadowGradient
        }
        .hueRotation(.degrees(hue))
        .saturation(saturation)
    }
}

private struct NowPlayingSecondaryControlButton: View {
    let systemName: String
    var size: CGFloat = 20
    var frameSize: CGFloat = 36
    var isActive: Bool = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(isActive ? .pink : Color.white.opacity(0.9))
                .frame(width: frameSize, height: frameSize)
        }
        .buttonStyle(.borderless)
        .controlSize(.large)
    }
}

// Helper function used in NowPlayingPanel
private func moveLyricsFileToManagedFolder(from sourceURL: URL) async throws -> URL {
    let ext = sourceURL.pathExtension.lowercased()
    let supported = ["lrc", "srt", "ttml", "ttlm", "txt", "xml"]
    guard supported.contains(ext) else {
        throw NSError(domain: "LyricsImport", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "Unsupported lyrics format")])
    }
    let fileManager = FileManager.default
    let lyricsDir = try LyricsManagedStorage.ensureLyricsDirectoryExists(fileManager: fileManager)
    let destName = sourceURL.lastPathComponent.isEmpty ? "lyrics.\(ext)" : sourceURL.lastPathComponent
    let destURL = lyricsDir.appendingPathComponent(destName)
    let accessed = sourceURL.startAccessingSecurityScopedResource()
    defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
    try await AppFileMutationCoordinator.shared.copyReplacingItem(at: sourceURL, to: destURL)
    return destURL
}

private func parsePauseMs(_ line: String) -> Int? {
    let prefix = "⟪pause:"
    let suffix = "⟫"
    guard line.hasPrefix(prefix) && line.hasSuffix(suffix) else { return nil }
    let inner = line.dropFirst(prefix.count).dropLast(suffix.count)
    return Int(inner)
}

private func pauseNoteCount(for gapMs: Int) -> Int {
    min(6, max(4, 4 + max(0, gapMs - 12_000) / 8_000))
}

private func pauseNoteSymbol(lineIndex: Int, noteIndex: Int) -> String {
    let seed = (lineIndex + 1) * 1_103_515_245 + (noteIndex + 7) * 12_345
    return seed.isMultiple(of: 2) ? "music.note" : "music.quarternote.3"
}

/// Limit relative luminance to preserve at least 7:1 contrast with white controls.
enum ArtworkContrast {
    static func readable(_ color: UIColor, maximumLuminance: CGFloat = 0.10) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return .black }
        func linear(_ x: CGFloat) -> CGFloat { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        func luminance(_ scale: CGFloat) -> CGFloat { 0.2126 * linear(r * scale) + 0.7152 * linear(g * scale) + 0.0722 * linear(b * scale) }
        var low: CGFloat = 0, high: CGFloat = 1
        let limit = min(0.10, max(0, maximumLuminance))
        if luminance(1) > limit {
            for _ in 0..<16 {
                let middle = (low + high) / 2
                if luminance(middle) > limit { high = middle } else { low = middle }
            }
        } else { low = 1 }
        return UIColor(red: r * low, green: g * low, blue: b * low, alpha: 1)
    }
}

private struct LiquidArtworkBackdrop: View {
    @ObservedObject var spectrum: PlaybackSpectrum
    let colors: [Color]
    let isPlaying: Bool
    let path: String?
    @State private var profile = MusicCategorization()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var batterySaver: BatterySaverService
    @State private var phaseAnchor = Date()
    @State private var accumulatedPhase = 0.0
    private var bpm: Double { min(240, max(40, Double(profile.effective(.bpm)?.value ?? "") ?? 90)) }
    private var energy: Double { min(1, max(0, (Double(profile.effective(.energy)?.value ?? "") ?? 40) / 100)) }
    var body: some View {
        Group {
            if isPlaying && !reduceMotion && scenePhase == .active && !batterySaver.backgroundActivityRestricted {
                TimelineView(.periodic(from: .distantPast, by: 1.0 / 20)) { timeline in field(at: timeline.date) }
            } else { field(at: phaseAnchor) }
        }
        .onChange(of: isPlaying) { playing in
            let now = Date()
            if !playing { accumulatedPhase += max(0, now.timeIntervalSince(phaseAnchor)) * bpm / 60 }
            phaseAnchor = now
        }
        .task(id: path) { loadProfile() }
        .onReceive(MusicCategorizationStore.shared.$revision) { _ in loadProfile() }
    }
    private func field(at date: Date) -> some View {
            let phase = reduceMotion ? 0 : accumulatedPhase + (isPlaying ? max(0, date.timeIntervalSince(phaseAnchor)) * bpm / 60 : 0)
            return Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(colors.first ?? .black))
                // Broad feathered color fields avoid per-frame state changes and large blur surfaces.
                for index in 0..<8 {
                    let angle = phase * (0.65 + energy * 0.5) + Double(index) * 2.4
                    let point = CGPoint(x: size.width * (0.5 + 0.55 * sin(angle * 0.63)),
                                        y: size.height * (0.5 + 0.5 * cos(angle * 0.47 + Double(index))))
                    let color = colors.isEmpty ? Color.black : colors[index % colors.count]
                    let beat = 0.5 + 0.5 * sin(phase * 2 * .pi)
                    let level = spectrum.levels.isEmpty ? 0.15 : spectrum.levels[index % spectrum.levels.count]
                    let radius = max(size.width, size.height) * (0.35 + 0.12 * sin(angle * 0.7) + 0.04 * beat + min(0.08, max(0, level) * 0.08))
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
                        Gradient(stops: [.init(color: color.opacity(0.8 + 0.15 * energy), location: 0), .init(color: color.opacity(0.5), location: 0.45), .init(color: color.opacity(0), location: 1)]),
                        center: point, startRadius: 0, endRadius: radius))
                }
            }
    }
    private func loadProfile() {
        profile = path.flatMap { try? MusicCategorizationStore.shared.load($0) } ?? MusicCategorization()
    }
}


@MainActor final class LyricsTranslationState: ObservableObject {
    @Published var lines: [Int: String] = [:]
    @Published var working = false
    @Published var error: String?
    var key = ""
    static func translatableLines(_ lines: [String]) -> [(index: Int, text: String)] {
        lines.enumerated().filter { !$0.element.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && parsePauseMs($0.element) == nil }
            .map { (index: $0.offset, text: $0.element) }
    }
    static func passthrough(lines: [String], target: String) -> [Int: String]? {
        guard #available(iOS 16, *) else { return nil }
        let source = translatableLines(lines)
        guard let language = NLLanguageRecognizer.dominantLanguage(for: source.map(\.text).joined(separator: " ")),
              Locale.Language(identifier: language.rawValue).languageCode == Locale.Language(identifier: target).languageCode else { return nil }
        return Dictionary(uniqueKeysWithValues: source.map { ($0.index, $0.text) })
    }
    static func cacheKey(lines: [String], target: String) -> String {
        SHA256.hash(data: Data((target + "\n" + lines.joined(separator: "\n")).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func load(key: String) -> Bool {
        self.key = key; lines = [:]; error = nil; working = false
        if let url = Self.cacheURL(key), let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([Int: String].self, from: data) { lines = saved; return true }
        return false
    }
    func save() {
        guard let url = Self.cacheURL(key), let data = try? JSONEncoder().encode(lines) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
    private static func cacheURL(_ key: String) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Medio/LyricsTranslations", isDirectory: true).appendingPathComponent(key + ".json")
    }
}

struct LyricsTranslationSettings: View {
    @AppStorage("medio.lyrics.translation.mode") private var mode = "off"
    @AppStorage("medio.lyrics.translation.language") private var target = "en"
    @AppStorage("medio.lyrics.translation.showButton") private var showButton = true
    @State private var languages: [String] = ["en"]
    var body: some View {
        Group {
            Toggle("Show Translate Button", isOn: $showButton)
                .accessibilityIdentifier("settings_lyrics_translate_button")
            if #available(iOS 18, *) {
                Picker("Display", selection: $mode) {
                    Text("Original Lyrics").tag("off")
                    Text("Translation Under Original").tag("under")
                    Text("Translated Lyrics Only").tag("only")
                }.accessibilityIdentifier("lyrics_translation_mode")
                Picker("Translate To", selection: $target) {
                    ForEach(languages, id: \.self) { code in Text(Locale.current.localizedString(forIdentifier: code) ?? code).tag(code) }
                }.disabled(mode == "off")
                    .task {
                        let supported = await Task.detached(priority: .utility) {
                            await LanguageAvailability().supportedLanguages.map { $0.minimalIdentifier }
                        }.value
                        languages = supported.sorted {
                            (Locale.current.localizedString(forIdentifier: $0) ?? $0).localizedStandardCompare(Locale.current.localizedString(forIdentifier: $1) ?? $1) == .orderedAscending
                        }
                        if !languages.contains(target), let first = languages.first { target = languages.contains("en") ? "en" : first }
                    }
            } else { Text("Lyrics translation requires iOS 18 or newer.") }
        }
    }
}

private struct LyricsTranslationHost: View {
    let lines: [String]
    let target: String
    let enabled: Bool
    @ObservedObject var state: LyricsTranslationState
    var body: some View {
        if #available(iOS 18, *) { NativeLyricsTranslation(lines: lines, target: target, enabled: enabled, state: state) }
    }
}

@available(iOS 18, *)
private struct NativeLyricsTranslation: View {
    let lines: [String]
    let target: String
    let enabled: Bool
    @ObservedObject var state: LyricsTranslationState
    @State private var configuration: TranslationSession.Configuration?
    private var key: String { LyricsTranslationState.cacheKey(lines: lines, target: target) }
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .task(id: key + String(enabled)) {
                if state.key != key { _ = state.load(key: key) }
                guard enabled, !lines.isEmpty, state.lines.isEmpty else { configuration = nil; state.working = false; return }
                // Translating a language to itself is unsupported by Apple's framework.
                // Keep the existing text instead of presenting an avoidable error or download.
                if let original = LyricsTranslationState.passthrough(lines: lines, target: target) {
                    state.lines = original
                    state.save(); configuration = nil; state.working = false; return
                }
                state.working = true; state.error = nil
                if var current = configuration, current.target?.minimalIdentifier == target {
                    current.invalidate(); configuration = current
                } else { configuration = .init(target: Locale.Language(identifier: target)) }
            }
            .translationTask(configuration) { session in
                let requestedKey = key
                // Apple's request value type lacks Sendable in this SDK. This immutable batch
                // has no other owner and is used only by this one translation call.
                nonisolated(unsafe) let requests = LyricsTranslationState.translatableLines(lines)
                    .map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.index)) }
                do {
                    let responses = try await session.translations(from: requests)
                    guard enabled, !Task.isCancelled, state.key == requestedKey else { return }
                    state.lines = Dictionary(responses.compactMap { response in
                        response.clientIdentifier.flatMap(Int.init).map { ($0, response.targetText) }
                    }, uniquingKeysWith: { _, new in new })
                    state.save(); state.working = false
                } catch {
                    guard !Task.isCancelled, state.key == requestedKey else { return }
                    state.error = error.localizedDescription; state.working = false
                }
            }
    }
}
