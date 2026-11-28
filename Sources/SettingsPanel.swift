import SwiftUI
import Foundation
import UIKit
import Intents
import UniformTypeIdentifiers

struct DiagnosticEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let date: Date
    let message: String

    init(date: Date = Date(), message: String) {
        self.id = UUID()
        self.date = date
        self.message = message
    }
}

@MainActor
final class DiagnosticsCenter: ObservableObject {
    static let shared = DiagnosticsCenter()

    private enum Key {
        static let storageEnabled = "medio.diagnostics.storage.enabled"
        static let internetEnabled = "medio.diagnostics.internet.enabled"
        static let interactionEnabled = "medio.diagnostics.interaction.enabled"
        static let internetEntries = "medio.diagnostics.internet.entries"
        static let interactionEntries = "medio.diagnostics.interaction.entries"
        static let storageReport = "medio.diagnostics.storage.report"
        static let performanceEntries = "medio.diagnostics.performance.entries"
        static let sanitizedReports = "medio.diagnostics.sanitizedReports"
    }

    @Published var storageEnabled = false {
        didSet { defaults.set(storageEnabled, forKey: Key.storageEnabled) }
    }
    @Published var internetEnabled = false {
        didSet { defaults.set(internetEnabled, forKey: Key.internetEnabled) }
    }
    @Published var interactionEnabled = false {
        didSet { defaults.set(interactionEnabled, forKey: Key.interactionEnabled) }
    }
    @Published private(set) var internetEntries: [DiagnosticEntry] = []
    @Published private(set) var interactionEntries: [DiagnosticEntry] = []
    @Published private(set) var storageReport = ""
    @Published var performanceEnabled = false {
        didSet { defaults.set(performanceEnabled, forKey: "medio.diagnostics.performance.enabled") }
    }
    @Published private(set) var performanceEntries: [DiagnosticEntry] = []

    func recordPerformance(_ operation: String, elapsed: TimeInterval) {
        guard performanceEnabled else { return }
        append(DiagnosticEntry(message: String(format: "%@: %.2f s\n%@", operation, elapsed, performanceSnapshot)),
               to: &performanceEntries, key: Key.performanceEntries)
    }
    var performanceSnapshot: String {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        return String(format: "Peak resident memory: %.1f MB\nProcess CPU time: %.2f s\nThermal state: %d\nLow power: %@\nAnalysis jobs: %d\n%@", Double(usage.ru_maxrss) / 1_048_576, cpu, ProcessInfo.processInfo.thermalState.rawValue, ProcessInfo.processInfo.isLowPowerModeEnabled.description, MusicAnalysisCoordinator.shared.pendingJobCount, ArtworkCache.shared.performanceSummary)
    }
    func clearPerformance() {
        performanceEntries = []
        defaults.removeObject(forKey: Key.performanceEntries)
    }

    var allEnabled: Bool {
        storageEnabled && internetEnabled && interactionEnabled && performanceEnabled
    }

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let maximumEntryCount = 300

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if !defaults.bool(forKey: Key.sanitizedReports) {
            for key in [Key.internetEntries, Key.interactionEntries, Key.storageReport, Key.performanceEntries] {
                defaults.removeObject(forKey: key)
            }
            defaults.set(true, forKey: Key.sanitizedReports)
        }
        storageEnabled = defaults.bool(forKey: Key.storageEnabled)
        internetEnabled = defaults.bool(forKey: Key.internetEnabled)
        interactionEnabled = defaults.bool(forKey: Key.interactionEnabled)
        internetEntries = Self.decodeEntries(defaults.data(forKey: Key.internetEntries), decoder: decoder)
        interactionEntries = Self.decodeEntries(defaults.data(forKey: Key.interactionEntries), decoder: decoder)
        storageReport = defaults.string(forKey: Key.storageReport) ?? ""
        performanceEnabled = defaults.bool(forKey: "medio.diagnostics.performance.enabled")
        performanceEntries = Self.decodeEntries(defaults.data(forKey: Key.performanceEntries), decoder: decoder)
    }

    func setAllEnabled(_ enabled: Bool) {
        storageEnabled = enabled
        internetEnabled = enabled
        interactionEnabled = enabled
        performanceEnabled = enabled
    }

    func replaceStorageReport(_ report: String) {
        guard storageEnabled else { return }
        storageReport = report
        defaults.set(report, forKey: Key.storageReport)
    }

    func clearStorageReport() {
        storageReport = ""
        defaults.removeObject(forKey: Key.storageReport)
    }

    func clearInternetEntries() {
        internetEntries = []
        defaults.removeObject(forKey: Key.internetEntries)
    }

    func clearInteractionEntries() {
        interactionEntries = []
        defaults.removeObject(forKey: Key.interactionEntries)
    }

    func appendInternet(_ message: String) {
        guard internetEnabled else { return }
        append(DiagnosticEntry(message: message), to: &internetEntries, key: Key.internetEntries)
    }

    func appendInteraction(_ message: String) {
        guard interactionEnabled else { return }
        append(DiagnosticEntry(message: message), to: &interactionEntries, key: Key.interactionEntries)
    }

    nonisolated static func recordInternet(_ message: String) {
        guard UserDefaults.standard.bool(forKey: Key.internetEnabled) else { return }
        Task { @MainActor in shared.appendInternet(message) }
    }

    nonisolated static func recordInteraction(_ message: String) {
        guard UserDefaults.standard.bool(forKey: Key.interactionEnabled) else { return }
        Task { @MainActor in shared.appendInteraction(message) }
    }

    private func append(_ entry: DiagnosticEntry, to entries: inout [DiagnosticEntry], key: String) {
        entries.append(entry)
        if entries.count > maximumEntryCount {
            entries.removeFirst(entries.count - maximumEntryCount)
        }
        defaults.set(try? encoder.encode(entries), forKey: key)
    }

    private static func decodeEntries(_ data: Data?, decoder: JSONDecoder) -> [DiagnosticEntry] {
        guard let data else { return [] }
        return (try? decoder.decode([DiagnosticEntry].self, from: data)) ?? []
    }
}

// MARK: - Settings
struct SettingsPanel: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var container: AppContainer
    @ObservedObject private var settingsStore: SettingsStore
    @ObservedObject private var onlineAccess = OnlineAccessStore.shared

    init(vm: SettingsViewModel, container: AppContainer, category: SettingsCategory? = nil) {
        self.category = category
        self.vm = vm
        self.container = container
        self.settingsStore = container.settingsStore
    }
    @EnvironmentObject var batterySaver: BatterySaverService
    @EnvironmentObject private var router: AppRouter

    @AppStorage("medio.player.longPressEdit") private var longPressEdit = true
    @AppStorage("medio.player.swipeTracks") private var swipeTracks = true
    @AppStorage("medio.player.showAlbumYear") private var playerAlbumYear = false
    @AppStorage("medio.miniPlayer.showAlbumYear") private var miniAlbumYear = false
    @AppStorage("medio.lockScreen.artworkEnabled") private var lockScreenArtwork = true
    @AppStorage("medio.widget.transport") private var widgetTransport = "tracks"
    @AppStorage("medio.haptics.enabled") private var hapticsEnabled = true
    @AppStorage("medio.performance.idleStems") private var idleStems = true
    @AppStorage("medio.miniPlayer.collapse") private var collapseMiniPlayer = true
    @AppStorage("medio.appearance") private var appearance = "system"
    @AppStorage(FavoriteSymbolStyle.storageKey) private var favoriteSymbol = FavoriteSymbolStyle.like
    @State private var reloadStatus = ""
    @State private var reloading = false
    @State private var showCacheAlert = false
    @State private var isExportingMedioReCapped = false
    @State private var recapImageURL: URL?
    @State private var showingRecap = false
    @State private var medioReCappedExportStatus = ""
    @State private var showMedioReCappedAlert = false
    @State private var persistenceErrorMessage = ""
    @State private var showPersistenceError = false
    @State private var showMedioReCappedDisableWarning = false
    @State private var cacheUsageText = String(localized: "Calculating...")
    @State private var showInternetDisableWarning = false
    @State private var internetDisableArtistImageCount = 0
    @State private var isMakingLivied = false
    @State private var liviedStatus = ""
    @State private var showLiviedAlert = false
    @State private var settingsSearch = ""
    var category: SettingsCategory? = nil
    private let priorityFolderOptions = [0, 2, 4, 6, 8, 10]

    var body: some View {
        Group {
            List {
                if category == nil {
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 16)], alignment: .leading, spacing: 16) {
                            ForEach(SettingsCategory.allCases.filter { settingsSearch.isEmpty || $0.matches(settingsSearch) }) { destination in
                                Button { router.present(.settingsCategory(destination)) } label: {
                                    VStack(alignment: .leading, spacing: 14) {
                                        Image(systemName: destination.icon)
                                            .font(.system(size: 22, weight: .medium))
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 46, height: 46)
                                            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                                        Text(destination.title).font(.headline).foregroundStyle(.primary)
                                        Text(destination.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
                                    .padding(20)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
                                }
                                .buttonStyle(.plain).hoverEffect(.highlight)
                                .accessibilityIdentifier("settings_category_\(destination.rawValue)")
                            }
                        }
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    } else {
                    ForEach(SettingsCategory.allCases.filter { settingsSearch.isEmpty || $0.matches(settingsSearch) }) { destination in
                        Button {
                            router.present(.settingsCategory(destination))
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(destination.title)
                                    Text(destination.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: destination.icon) }
                        }
                        .accessibilityIdentifier("settings_category_\(destination.rawValue)")
                    }
                    }
                    if !settingsSearch.isEmpty && !SettingsCategory.allCases.contains(where: { $0.matches(settingsSearch) }) {
                        Text("No matching settings").foregroundStyle(.secondary)
                    }
                }
                if category == .siri {
                    Section("Siri & Shortcuts") {
                        #if MEDIO_SIRIKIT
                        Button("Enable Siri for Medio") {
                            INPreferences.requestSiriAuthorization { _ in }
                        }
                        Button("Open Siri App Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }

                        Text("Use Medio actions in Shortcuts or ask Siri with ‘in Medio’. Music searches use your imported files and saved lyrics.")
                        #else
                        Text("Use the Medio actions in Shortcuts for voice control in this build.")
                        #endif
                        Text("Play music • Pause • Stop • Next • Previous • Seek • Shuffle • Repeat")
                        Text("Ask what’s playing, favorite the current song, or copy it to a library folder.")
                        Text("Search for a title, artist, album, folder, genre, decade, or a line of saved lyrics. Unavailable music must be imported first.")
                    }
                }
                if category == .general {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }.pickerStyle(.segmented)
                    .accessibilityIdentifier("settings_appearance")
                }
                Section("Language") {
                    Button("App Language") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    Text("Uses your device language by default. English, Czech, German, French, French (Canada), Bulgarian, and Slovak are available in iOS app settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                }

                if category == .playback {
                Section("Now Playing Controls") {
                    Picker("Favorites Icon", selection: $favoriteSymbol) {
                        ForEach(FavoriteSymbolStyle.allCases) { style in
                            Label(style.title, systemImage: style.symbol()).tag(style)
                        }
                    }.accessibilityValue(favoriteSymbol.title).accessibilityIdentifier("settings_favorites_icon")
                    Toggle("Long Press Background to Edit", isOn: $longPressEdit)
                    Toggle("Swipe to Change Songs", isOn: $swipeTracks)
                    Toggle("Show Album & Release Year in Now Playing", isOn: $playerAlbumYear)
                    Text("Use the three dots menu to customize the player at any time.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Mini Player") {
                    Toggle("Show Album & Release Year in Mini Player", isOn: $miniAlbumYear)
                    Toggle("Collapse Mini Player into Tab Bar", isOn: $collapseMiniPlayer)
                    Text("Turn off to keep the mini player and page buttons visible together.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Song Transitions") {
                    Button {
                        router.present(.autoMix(collectionID: "global", title: String(localized: "AutoMix"), paths: []))
                    } label: {
                        Label("AutoMix & Transitions", systemImage: "waveform.path")
                    }.accessibilityIdentifier("settings_automix")
                    Text("Enable AutoMix in a playlist, album, artist or folder. Set the blend, switch point and incoming song position, then customize individual transitions.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                AnimatedArtworkSettings()
                Section("Vocals & Music") {
                    Label("On-device separation", systemImage: "mic.fill")
                    Text("Open Now Playing, tap the three dots, then choose Vocals & Music. Prepare a song to adjust its vocal and background music levels independently.").font(.footnote).foregroundStyle(.secondary)
                    Text(VocalMixSupport.requirement).font(.footnote).foregroundStyle(.secondary)
                }
                MoviePlaybackSettings()
                Section("Lock Screen & Control Center") {
                    Toggle("Lock Screen Artwork", isOn: $lockScreenArtwork)
                        .accessibilityIdentifier("settings_lock_screen_artwork")
                    Text("iOS controls artwork expansion and the blended background. Turning this off also hides artwork in Control Center.").font(.caption).foregroundStyle(.secondary)
                }
                Section("System Playback Controls") {
                    Picker("Skip Buttons", selection: $widgetTransport) {
                        Text("Previous / Next Song").tag("tracks")
                        Text("Back / Forward 15 Seconds").tag("seconds")
                    }.accessibilityIdentifier("settings_widget_transport")
                }

                Section("Playback") {
                    Toggle("Haptic Feedback", isOn: $hapticsEnabled)
                    Toggle("Battery Saver Mode (Mimic)", isOn: $batterySaver.manualSaverEnabled)
                        .onChange(of: batterySaver.manualSaverEnabled) { _ in
                            batterySaver.updateEffectiveMode()
                        }
                    if batterySaver.isLowPowerModeActive {
                        Text("System Low Power Mode is ON")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                }

                if category == .lyrics {
                    PlaybackLyricsSettings()
                    CaptionLanguageSettings()
                    Section("Lyrics Translation") { LyricsTranslationSettings() }
                }
                if category == .performance {
                Section("Performance") {
                    Toggle("Low Power Mode: Media Only", isOn: $batterySaver.disableBackgroundInLowPower)
                    Text("When Low Power Mode is on, stop automatic analysis, audio preparation, translation and sharing. Media playback remains available.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Prepare Vocals & Music While Idle", isOn: $idleStems)
                    Text("Prepares audio while Medio is idle. Adding a vocal or music control starts the one-time model download if needed. Prepares the current song first, then upcoming queue songs, even during playback. Ordinary taps do not interrupt processing. Stops for Low Power Mode or overheating; completed processing chunks are kept.").font(.caption).foregroundStyle(.secondary)
                }
                }

                if category == .playback {
                Section("Now Playing Background") {
                    Picker("Background", selection: $settingsStore.nowPlayingBackgroundMode) {
                        Text("Artwork Colors").tag(NowPlayingBackgroundMode.dynamic)
                        Text("Liquid Artwork").tag(NowPlayingBackgroundMode.liquid)
                        Text("Album Color").tag(NowPlayingBackgroundMode.albumThemed)
                        Text("Solid Color").tag(NowPlayingBackgroundMode.custom)
                    }
                    if settingsStore.nowPlayingBackgroundMode == .custom {
                        ColorPicker("Solid Color", selection: Binding(
                            get: { Color(uiColor: UIColor(hexRGBA: settingsStore.nowPlayingCustomBackgroundColor.rgba)) },
                            set: { settingsStore.nowPlayingCustomBackgroundColor = ColorToken(rgba: UIColor($0).rgbaToken) }
                        ), supportsOpacity: false)
                    }
                }
                PlaybackIndicatorSettingsSection()
                }

                if category == .sharing {
                AudioSharingSettingsSection(sharing: container.audioSharing)
                }

                if category == .privacy {
                Section {
                    NavigationLink("Privacy Policy") {
                        ScrollView {
                            let policy = Bundle.main.url(forResource: "PRIVACY", withExtension: "txt")
                                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                            Text(policy ?? String(localized: "The privacy policy could not be loaded."))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(24)
                        }
                        .navigationTitle("Privacy Policy")
                    }
                }
                Section("Online Access") {
                    Toggle("App Can Connect to the Internet", isOn: internetAccessBinding)
                        .accessibilityIdentifier("settings_internet_access")
                    Text("Online features may send media search terms and connection information to the services listed in the privacy policy.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Automatically Attach Lyrics from LRCLIB (won’t override on-device lyrics or subtitles)", isOn: $onlineAccess.automaticLyricsEnabled)
                        .disabled(!onlineAccess.masterEnabled)
                        .accessibilityIdentifier("settings_automatic_lrclib")
                    Text("Automatically checks device and server songs in small batches. Existing lyrics are kept. New work pauses in the background and resumes when you return.")
                        .font(.caption).foregroundStyle(.secondary)
                    if onlineAccess.automaticLyricsEnabled { AutomaticLyricsPreparationStatus(preparation: container.automaticLyrics) }

                    Toggle("Music Categories: ISRC, Genres & Tags", isOn: $onlineAccess.categoriesEnabled)
                        .accessibilityIdentifier("settings_online_categories")
                        .disabled(!onlineAccess.masterEnabled || !onlineAccess.backgroundAnalysisEnabled)
                    Toggle("Collect Album Information Online", isOn: $onlineAccess.albumInformationEnabled)
                        .accessibilityIdentifier("settings_online_albums")
                        .disabled(!onlineAccess.masterEnabled)
                    Text("Looks up release track counts, composers, writers and performers on MusicBrainz when you open About Album. Off by default.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Artist Information & Images", isOn: $onlineAccess.artistImagesEnabled)
                        .accessibilityIdentifier("settings_online_artists")
                        .disabled(!onlineAccess.masterEnabled)
                    Text("Artist information and images use MusicBrainz and Wikimedia. Category lookup requires background song analysis to be enabled.")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Internet Usage") {
                        ForEach(OnlineFeature.allCases) { feature in
                            HStack { Text(feature.title); Spacer(); Text(ByteCountFormatter.string(fromByteCount: onlineAccess.transferredBytes[feature.rawValue, default: 0], countStyle: .file)).foregroundStyle(.secondary) }
                        }
                    }
                    Text("Usage since \(onlineAccess.trackingSince.formatted(date: .abbreviated, time: .omitted)). Includes sent and received HTTP data; excludes cached responses and connection overhead.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(String(localized: "These internet functions fetch artist pictures and recording ISRCs, genres and tags. Local audio sharing has its own settings page and usage counter. GitHub reports open in your browser, whose usage is not counted here."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Reset Internet Usage") { onlineAccess.resetUsage() }
                }

                }

                if category == .library {
                MediaAnalysisSettings(container: container)
                Section("Library") {
                    Toggle("Background Song Analysis", isOn: $onlineAccess.backgroundAnalysisEnabled)
                        .accessibilityIdentifier("settings_background_analysis")
                    Text("Builds categories on this device for radio and adaptive playlists while Medio is open. Turning this off also turns off and blocks internet category lookup. Saved details are kept.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show Unknown Artists", isOn: $vm.showUnknownArtists)
                        .accessibilityIdentifier("settings_show_unknown_artists")
                    Toggle("Show Unknown Albums", isOn: $vm.showUnknownAlbums)
                        .accessibilityIdentifier("settings_show_unknown_albums")
                    Text("Hides or shows the generic Unknown Artist and Unknown Album buckets in Library and Search.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                }

                if category == .home {
                Section("Home") {
                    Picker("Priority Folders", selection: $vm.priorityFoldersCount) {
                        ForEach(priorityFolderOptions, id: \.self) { count in
                            Text("\(count)").tag(count)
                        }
                    }

                    Toggle("Use Favorites as Priority 1", isOn: $settingsStore.favoritesPriorityFolderEnabled)
                        .accessibilityIdentifier("settings_priority_favorites")
                    Text("When pinned as Priority 1, Favorites appears there instead of in the folder list. Unpinning it returns Favorites to the folder list.")
                        .font(.caption).foregroundStyle(.secondary)
                    if vm.priorityFoldersCount == 0 {
                        Text("Favorites appears with normal folders after you favorite a song.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        if container.settingsStore.favoritesPriorityFolderEnabled {
                            Menu {
                                Button("About Favorites", systemImage: "info.circle") {
                                    router.present(.favoritesAbout)
                                }
                            } label: {
                                priorityFolderLabel(
                                    title: String(localized: "Favorites"),
                                    systemImage: FavoriteSymbolStyle.current.symbol(selected: true),
                                    priorityNumber: 1
                                )
                            }
                            .contextMenu {
                                Button("About Favorites", systemImage: "info.circle") {
                                    router.present(.favoritesAbout)
                                }
                            }
                        } else {
                            priorityFolderMenu(slot: -1, priorityNumber: 1)
                        }
                        ForEach(0..<max(0, vm.priorityFoldersCount - 1), id: \.self) { slot in
                            priorityFolderMenu(slot: slot, priorityNumber: slot + 2)
                        }
                    }
                }
                }

                if category == .recapped {
                Section("Medio ReCapped") {
                    Toggle("Record Listening History for Medio ReCapped", isOn: medioReCappedBinding)
                        .accessibilityIdentifier("settings_medio_recapped")

                    Text("Medio ReCapped is your music listening history. It saves song names and file paths, artist, album, genre, release year, start and end times, time listened, song duration, and whether a play completed. Reports summarize your listening. Everything stays on this device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button(action: exportMedioReCappedReports) {
                        HStack {
                            Label("Generate Medio ReCapped Now", systemImage: "doc.plaintext")
                            Spacer()
                            if isExportingMedioReCapped {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isExportingMedioReCapped)
                    if !medioReCappedExportStatus.isEmpty {
                        Text(medioReCappedExportStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                }

                if category == .storage {
                Section("Library Sources") {
                    Button("Device Library & External Servers", systemImage: "externaldrive") { router.present(.externalServerSettings) }
                        .accessibilityIdentifier("settings_external_servers")
                }
                VideoCacheSettings()
                Section("Library Snapshot") {
                    LibrarySnapshotStatusRow(libraryStore: container.libraryStore)

                    Button(action: makeMeLiviedIt) {
                        HStack {
                            Label("Update Library", systemImage: "arrow.clockwise")
                            Spacer()
                            if isMakingLivied {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isMakingLivied)

                    Text("Refreshes the saved library snapshot, clears stale cover-art misses, retries embedded artwork for every song, and organizes loose SRT/LRC/TXT lyrics so reopened sessions do not get stuck on unassigned files.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if !liviedStatus.isEmpty {
                        Text(liviedStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                }

                if category == .storage {
                Section("Cache") {
                    Button("Clear All Caches") {
                        do {
                            try clearAllCaches()
                            Task { await refreshCacheUsage() }
                            showCacheAlert = true
                        } catch {
                            AppLog.persistence.error("Caches could not be cleared: \(error.localizedDescription, privacy: .private)")
                            persistenceErrorMessage = String(localized: "Some cache files could not be cleared. Try again.")
                            showPersistenceError = true
                        }
                    }
                    .foregroundStyle(.red)
                    Text("Cache is using \(cacheUsageText) on disk.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                }

                if category == .lyrics {
                Section {
                    Button {
                        router.present(.lyricsSettings)
                    } label: {
                        HStack {
                            Label("Lyrics", systemImage: "quote.bubble")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .accessibilityIdentifier("settings_lyrics")
                }
                }

                if category == .support {
                    Section {
                        NavigationLink("Open Source Licenses") {
                            ScrollView {
                                Text((Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? "")
                                    .font(.footnote).textSelection(.enabled).padding(24)
                            }.navigationTitle("Open Source Licenses")
                        }
                    }

                Section {
                    Button {
                        reloading = true
                        Task { @MainActor in
                            defer { reloading = false }
                            do { reloadStatus = try await container.reloadAllData { reloadStatus = $0 } }
                            catch { reloadStatus = error.localizedDescription }
                        }
                    } label: {
                        HStack { Label("Reload Data", systemImage: "arrow.triangle.2.circlepath"); Spacer(); if reloading { ProgressView() } }
                    }.disabled(reloading)
                    Text("Refreshes the library, assigns available lyrics, retries missing artwork, and processes pending music and online details once. Your internet and analysis settings still apply.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !reloadStatus.isEmpty { Text(reloadStatus).font(.caption).foregroundStyle(.secondary) }
                }
                Section {
                    Button {
                        router.present(.crashReportManager)
                    } label: {
                        Label("Crash Report & Bugs Manager", systemImage: "ladybug")
                    }
                    .accessibilityIdentifier("settings_crash_report_manager")
                }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(category?.title ?? String(localized: "Settings"))
            .modifier(SettingsSearchModifier(text: $settingsSearch, enabled: category == nil))
            .alert("Caches Cleared", isPresented: $showCacheAlert) {
                Button("OK") { }
            } message: {
                Text("Artwork cache and library cache have been cleared.")
            }
            .fullScreenCover(isPresented: $showingRecap) {
                if let recapImageURL { MedioRecapPreview(imageURL: recapImageURL) }
            }
            .alert("Medio ReCapped Export", isPresented: $showMedioReCappedAlert) {
                Button("OK") { }
            } message: {
                Text(medioReCappedExportStatus)
            }
            .alert("Operation Failed", isPresented: $showPersistenceError) {
                Button("OK") { }
            } message: {
                Text(persistenceErrorMessage)
            }
            .alert("Turn Off Medio ReCapped?", isPresented: $showMedioReCappedDisableWarning) {
                Button("Keep Data", role: .cancel) {
                    vm.medioReCappedEnabled = false
                }
                Button("Delete Data and Turn Off", role: .destructive) {
                    disableMedioReCapped(deleteCollectedData: true)
                }
            } message: {
                Text("Turning this off stops new listening history from being recorded. If you delete the collected data, the saved listening history and generated ReCapped files will be removed from this device.")
            }
            .alert("Update Library", isPresented: $showLiviedAlert) {
                Button("OK") { }
            } message: {
                Text(liviedStatus)
            }
            .alert("Turn Off Internet Access?", isPresented: $showInternetDisableWarning) {
                Button("Keep Internet On", role: .cancel) {
                    vm.appCanConnectToInternet = true
                }
                Button("Disable and Delete", role: .destructive) {
                    disableInternetAccess(deleteDownloadedArtistImages: true)
                }
            } message: {
                Text(internetDisableWarningMessage)
            }
            .task {
                await refreshCacheUsage()
            }
        }
    }

    private var internetAccessBinding: Binding<Bool> {
        Binding(
            get: { vm.appCanConnectToInternet },
            set: { newValue in
                if newValue {
                    vm.appCanConnectToInternet = true
                } else {
                    requestDisableInternetAccess()
                }
            }
        )
    }

    private var medioReCappedBinding: Binding<Bool> {
        Binding(
            get: { vm.medioReCappedEnabled },
            set: { newValue in
                if newValue {
                    vm.medioReCappedEnabled = true
                } else {
                    requestDisableMedioReCapped()
                }
            }
        )
    }

    private var internetDisableWarningMessage: String {
        return String(localized: "Medio will stop MusicBrainz and Wikimedia artist-picture lookups. Downloaded artist pictures to delete: \(internetDisableArtistImageCount). Artist pages will use the default person icon until you enable internet access again.")
    }

    private func requestDisableInternetAccess() {
        let cachedCount = UserDefaultsArtistProfileRepository.shared.cachedImageCount()
        guard cachedCount > 0 else {
            disableInternetAccess(deleteDownloadedArtistImages: false)
            return
        }
        internetDisableArtistImageCount = cachedCount
        vm.appCanConnectToInternet = true
        showInternetDisableWarning = true
    }

    private func disableInternetAccess(deleteDownloadedArtistImages: Bool) {
        if deleteDownloadedArtistImages {
            UserDefaultsArtistProfileRepository.shared.clearAllImages()
        }
        vm.appCanConnectToInternet = false
    }

    private func requestDisableMedioReCapped() {
        vm.medioReCappedEnabled = true
        showMedioReCappedDisableWarning = true
    }

    private func disableMedioReCapped(deleteCollectedData: Bool) {
        vm.medioReCappedEnabled = false
        guard deleteCollectedData else { return }
        Task {
            do {
                if let repository = container.listeningHistoryRepository as? SQLiteListeningHistoryRepository {
                    try await repository.deleteStoredData()
                } else {
                    try await container.listeningHistoryRepository.clearSessions()
                }
                try deleteMedioReCappedReports()
            } catch {
                AppLog.persistence.error("ReCapped data could not be deleted: \(error.localizedDescription, privacy: .private)")
                persistenceErrorMessage = String(localized: "Some ReCapped data could not be deleted. Try again.")
                showPersistenceError = true
            }
        }
    }

    private func deleteMedioReCappedReports() throws {
        let fileManager = FileManager.default
        let roots = [
            "Medio ReCapped",
            ["Medio", "Wrap" + "ped"].joined(separator: " ")
        ]
        guard let documentsURL = AppFileRoot.documentsURL else { return }
        for root in roots {
            let url = documentsURL.appendingPathComponent(root, isDirectory: true)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }
    }

    private func priorityFolderName(at slot: Int) -> String {
        guard let path = container.settingsStore.priorityFolderPath(at: slot) else {
            return String(localized: "Choose Folder")
        }
        if let folder = container.libraryStore.allItems.first(where: { $0.id == path }) {
            return folder.displayName
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func priorityFolderMenu(slot: Int, priorityNumber: Int) -> some View {
        Menu {
            priorityFolderActions(slot: slot)
        } label: {
            priorityFolderLabel(
                title: priorityFolderName(at: slot),
                systemImage: container.settingsStore.isPrioritySlotImageOnly(slot) ? "photo.fill" : "folder",
                priorityNumber: priorityNumber
            )
        }
        .contextMenu {
            priorityFolderActions(slot: slot)
        }
    }

    private func priorityFolderLabel(title: String, systemImage: String, priorityNumber: Int) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.primary)
            Spacer()
            Text("Priority \(priorityNumber)")
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func priorityFolderActions(slot: Int) -> some View {
        if let path = container.settingsStore.priorityFolderPath(at: slot) {
            Button("About", systemImage: "info.circle") {
                router.present(.fileAbout(path: path))
            }
        }
        Button("Change Folder", systemImage: "folder") {
            router.present(.priorityFolderPicker(slot: slot))
        }
        Button("Make Image", systemImage: "photo") {
            router.present(.prioritySlotAbout(slot: slot))
        }
        if container.settingsStore.isPrioritySlotImageOnly(slot) {
            Button("Show Folder Card", systemImage: "folder") {
                container.settingsStore.setPrioritySlotImageOnly(false, at: slot)
            }
        }
        if container.settingsStore.priorityFolderPath(at: slot) != nil
            || container.settingsStore.prioritySlotArtworkPath(at: slot) != nil {
            Button("Remove", systemImage: "pin.slash", role: .destructive) {
                container.settingsStore.resetPrioritySlot(at: slot)
            }
        }
    }

    private func clearAllCaches() throws {
        ArtworkCache.shared.clear()
        if let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let cacheFiles = try FileManager.default.contentsOfDirectory(at: cachesURL, includingPropertiesForKeys: nil)
            for cacheFile in cacheFiles where cacheFile.lastPathComponent.hasPrefix("medio-library-cache") {
                try FileManager.default.removeItem(at: cacheFile)
            }
        }
    }

    private func makeMeLiviedIt() {
        guard !isMakingLivied else { return }
        isMakingLivied = true
        liviedStatus = String(localized: "Refreshing library snapshot...")

        Task {
            do {
                let result = try await container.refreshLivedInLibrary { liviedStatus = $0 }
                await refreshCacheUsage()

                isMakingLivied = false
                liviedStatus = String(localized: "Snapshot refreshed: \(lastSnapshotText). Lyrics files organized: \(result.organizedLyrics). Songs queued for cover art retry: \(result.retriedArtwork).")
                showLiviedAlert = true
            } catch {
                isMakingLivied = false
                liviedStatus = String(localized: "Couldn’t Update Library") + ": " + error.localizedDescription
                showLiviedAlert = true
            }
        }
    }

    @MainActor
    private func refreshCacheUsage() async {
        let bytes = await Self.cacheUsageBytes()
        cacheUsageText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func cacheUsageBytes() async -> Int64 {
        await Task.detached(priority: .utility) {
            guard let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                  let cacheFiles = try? FileManager.default.contentsOfDirectory(
                    at: cachesURL,
                    includingPropertiesForKeys: [.fileSizeKey, .totalFileAllocatedSizeKey]
                  ) else {
                return 0
            }
            return cacheFiles
                .filter { $0.lastPathComponent.hasPrefix("medio-library-cache") }
                .reduce(Int64(0)) { total, url in
                    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
                    let allocatedSize = values?.totalFileAllocatedSize ?? values?.fileSize ?? 0
                    return total + Int64(allocatedSize)
                }
        }.value
    }

    private func exportMedioReCappedReports() {
        isExportingMedioReCapped = true
        medioReCappedExportStatus = String(localized: "Creating your Medio ReCapped poster...")
        Task {
            do {
                let exporter = MedioReCappedReportExporter(historyRepository: container.listeningHistoryRepository)
                let directory = try await exporter.export(libraryStore: container.libraryStore)
                await MainActor.run {
                    isExportingMedioReCapped = false
                    medioReCappedExportStatus = String(localized: "Saved to \(directory.path.appRelativeDisplayPath)")
                    recapImageURL = directory.appendingPathComponent("Medio ReCapped.png")
                    showingRecap = true
                }
            } catch {
                await MainActor.run {
                    isExportingMedioReCapped = false
                    medioReCappedExportStatus = String(localized: "Export failed: \(error.localizedDescription)")
                    showMedioReCappedAlert = true
                }
            }
        }
    }

    private var lastSnapshotText: String {
        guard let date = container.libraryStore.lastStorageScanSummary?.refreshedAt else {
            return String(localized: "No snapshot yet")
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct LyricsSettingsPanel: View {
    @ObservedObject var container: AppContainer
    @EnvironmentObject private var router: AppRouter

    @State private var speechlessMusicPolicy: SpeechlessMusicPolicy = .include
    @State private var missingLyricsReport: MissingLyricsScanReport?
    @State private var missingLyricsProgress: MissingLyricsScanProgress?
    @State private var isScanningMissingLyrics = false
    @State private var missingLyricsStatus = ""
    @State private var searchText = ""
    @State private var isOrganizingLyrics = false
    @State private var organizingStatus = ""
    @State private var organizingProgress = 0
    @State private var organizingTotal = 0
    @State private var showOrganizingAlert = false

    var body: some View {
        List {
            Section("Maintenance") {
                Button(action: organizeLyrics) {
                    HStack {
                        Label("Organize Lyrics", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if isOrganizingLyrics {
                            if organizingTotal > 0 {
                                ProgressView(value: Double(organizingProgress), total: Double(organizingTotal))
                                    .frame(width: 80)
                            } else {
                                ProgressView()
                            }
                        }
                    }
                }
                .disabled(isOrganizingLyrics || isScanningMissingLyrics)

                if !organizingStatus.isEmpty {
                    Text(organizingStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Music Without Speech")
                        .font(.subheadline.weight(.semibold))
                    Picker("Music Without Speech", selection: $speechlessMusicPolicy) {
                        ForEach(SpeechlessMusicPolicy.allCases) { policy in
                            Text(policy.title).tag(policy)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isScanningMissingLyrics)
                    .accessibilityIdentifier("lyrics_speechless_music_policy")
                }
                .padding(.vertical, 2)

                Text(speechlessMusicPolicy == .include
                    ? "Lists every playable file without lyrics. Audio is not analyzed."
                    : "Analyzes music on this device for speech and vocals, then excludes files where neither is detected. Videos and files that cannot be analyzed remain in the list.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button(action: scanForMissingLyrics) {
                    HStack {
                        Label(
                            missingLyricsReport == nil ? "List Files Without Lyrics" : "Refresh Missing Lyrics List",
                            systemImage: "text.badge.xmark"
                        )
                        Spacer()
                        if isScanningMissingLyrics {
                            ProgressView()
                        }
                    }
                }
                .disabled(isScanningMissingLyrics || isOrganizingLyrics)
                .accessibilityIdentifier("lyrics_list_missing")

                if let progress = missingLyricsProgress, isScanningMissingLyrics {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1)))
                        Text(progress.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if !missingLyricsStatus.isEmpty {
                    Text(missingLyricsStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Files Without Lyrics")
            } footer: {
                Text("Speech detection uses Apple’s on-device sound classifier. No audio leaves this device.")
            }

            if missingLyricsReport != nil {
                Section("Results (\(filteredMissingLyricsFiles.count))") {
                    if filteredMissingLyricsFiles.isEmpty {
                        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("No matching files without lyrics were found.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("No results match your search.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(filteredMissingLyricsFiles) { file in
                            Button {
                                router.present(.fileAbout(path: file.song.id))
                            } label: {
                                missingLyricsRow(file)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Lyrics")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search files without lyrics")
        .onChange(of: speechlessMusicPolicy) { _ in
            missingLyricsReport = nil
            missingLyricsProgress = nil
            missingLyricsStatus = String(localized: "Choose List Files Without Lyrics to apply this option.")
        }
        .alert("Lyrics Organization Complete", isPresented: $showOrganizingAlert) {
            Button("OK") { }
        } message: {
            Text(organizingStatus)
        }
    }

    private var filteredMissingLyricsFiles: [MissingLyricsFile] {
        guard let files = missingLyricsReport?.files else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return files }
        return files.filter { file in
            [file.song.displayName, file.song.author, file.song.album, file.song.id.appRelativeDisplayPath]
                .compactMap { $0 }
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    @ViewBuilder
    private func missingLyricsRow(_ file: MissingLyricsFile) -> some View {
        HStack(spacing: 12) {
            SongArtworkView(
                path: file.song.id,
                size: 44,
                cornerRadius: 7,
                fallbackSystemImage: file.song.fileType == .video ? "film" : "music.note"
            )
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.song.displayName)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(file.song.author ?? file.song.id.appRelativeDisplayPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if file.speechAnalysis == .analysisUnavailable {
                    Text("Speech check unavailable — included")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func scanForMissingLyrics() {
        guard !isScanningMissingLyrics else { return }
        let songs = container.libraryStore.librarySongs
        let selectedPolicy = speechlessMusicPolicy
        isScanningMissingLyrics = true
        missingLyricsReport = nil
        missingLyricsStatus = songs.isEmpty ? String(localized: "The library has no playable files.") : String(localized: "Preparing scan…")
        missingLyricsProgress = nil

        Task {
            do {
                let scanner = MissingLyricsScanner(lyricsRepository: container.lyricsRepository)
                let report = try await scanner.scan(
                    songs: songs,
                    speechlessMusicPolicy: selectedPolicy
                ) { progress in
                    missingLyricsProgress = progress
                }
                missingLyricsReport = report
                missingLyricsStatus = missingLyricsSummary(report)
            } catch is CancellationError {
                missingLyricsStatus = String(localized: "Scan cancelled.")
            } catch {
                missingLyricsStatus = String(localized: "Scan failed: \(error.localizedDescription)")
            }
            isScanningMissingLyrics = false
            missingLyricsProgress = nil
        }
    }

    private func missingLyricsSummary(_ report: MissingLyricsScanReport) -> String {
        var parts = ["Found \(report.files.count) file\(report.files.count == 1 ? "" : "s") without lyrics."]
        if report.speechlessMusicExcludedCount > 0 {
            parts.append("Excluded \(report.speechlessMusicExcludedCount) without detected speech or vocals.")
        }
        if report.lyricsReadFailureCount > 0 {
            parts.append("Could not read lyrics for \(report.lyricsReadFailureCount) file\(report.lyricsReadFailureCount == 1 ? "" : "s").")
        }
        if report.speechAnalysisFailureCount > 0 {
            parts.append("Included \(report.speechAnalysisFailureCount) file\(report.speechAnalysisFailureCount == 1 ? "" : "s") whose audio could not be analyzed.")
        }
        return parts.joined(separator: " ")
    }

    private func organizeLyrics() {
        guard !isOrganizingLyrics else { return }
        isOrganizingLyrics = true
        organizingStatus = String(localized: "Scanning for lyrics files…")
        organizingProgress = 0
        organizingTotal = 0

        Task {
            do {
                let service = LyricsOrganizationService(
                    associationRepository: container.lyricsFileAssociationRepository
                )
                let result = try await service.organize { processed, total in
                    organizingProgress = processed
                    organizingTotal = total
                }
                organizingStatus = String(localized: "Successfully organized \(result) lyrics files.")
            } catch {
                organizingStatus = String(localized: "Error: \(error.localizedDescription)")
            }
            isOrganizingLyrics = false
            showOrganizingAlert = true
        }
    }
}

struct CrashReportManagerPanel: View {
    @ObservedObject var container: AppContainer
    @StateObject private var diagnostics = DiagnosticsCenter.shared
    @State private var searchText = ""
    @State private var storageExpanded = false
    @State private var internetExpanded = false
    @State private var interactionExpanded = false
    @State private var isRefreshingStorage = false
    @State private var copiedMessage = ""
    @State private var showCopiedAlert = false

    var body: some View {
        List {
            Section {
                Text("Everything Medio collects for debugging is listed here and visible when you open each category. Nothing is shared automatically. You choose which categories to include when reporting a bug.")
                Text("Review the data before sharing it. For the best chance of fixing an issue, sharing all relevant categories is recommended.")
                    .foregroundStyle(.secondary)
            }

            if matchesCategory("all diagnostics collectors privacy collection") {
                Section {
                    Toggle("Turn On All Diagnostics Collectors", isOn: allCollectorsBinding)
                        .font(.body.weight(.semibold))
                        .accessibilityIdentifier("diagnostics_enable_all")
                    Text("All collectors are off by default. Turning them off stops new collection but keeps existing entries visible until you clear them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if matchesCategory("performance memory cpu lag freeze analysis") {
                Section("Performance Diagnostics") {
                    Toggle("Collect Performance Diagnostics", isOn: $diagnostics.performanceEnabled)
                    Text("Records operation durations, peak memory, CPU time, thermal state, and pending artwork and analysis jobs. Stored only on this device until you copy and share it.").font(.caption).foregroundStyle(.secondary)
                    Button("Capture Performance Snapshot") { diagnostics.recordPerformance("Manual snapshot", elapsed: 0) }
                        .disabled(!diagnostics.performanceEnabled)
                    diagnosticEntries(diagnostics.performanceEntries, emptyMessage: String(localized: "No performance samples collected."))
                    if !diagnostics.performanceEntries.isEmpty {
                        Button("Copy Performance Diagnostics", systemImage: "doc.on.doc") { copy(formatted(diagnostics.performanceEntries), category: String(localized: "Performance Diagnostics")) }
                        Button("Clear Performance Diagnostics", role: .destructive) { diagnostics.clearPerformance() }
                    }
                }
            }
            if showsStorageSection {
                Section {
                    DisclosureGroup(isExpanded: $storageExpanded) {
                        Toggle("Collect Storage Diagnostics", isOn: $diagnostics.storageEnabled)
                            .accessibilityIdentifier("diagnostics_storage_enabled")

                        Text("Records aggregate library counts and whether the latest scan succeeded.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Button {
                            refreshStorageDiagnostics()
                        } label: {
                            HStack {
                                Label("Refresh Storage Diagnostics", systemImage: "arrow.clockwise")
                                Spacer()
                                if isRefreshingStorage { ProgressView() }
                            }
                        }
                        .disabled(isRefreshingStorage)

                        diagnosticText(diagnostics.storageReport, emptyMessage: storageEmptyMessage)

                        if !diagnostics.storageReport.isEmpty {
                            Button("Copy Storage Diagnostics", systemImage: "doc.on.doc") {
                                copy(diagnostics.storageReport, category: String(localized: "Storage diagnostics"))
                            }
                            Button("Clear Storage Diagnostics", systemImage: "trash", role: .destructive) {
                                diagnostics.clearStorageReport()
                            }
                        }
                    } label: {
                        diagnosticLabel(
                            title: String(localized: "Storage Diagnostics"),
                            icon: "externaldrive.badge.questionmark",
                            isEnabled: diagnostics.storageEnabled,
                            count: diagnostics.storageReport.isEmpty ? 0 : diagnostics.storageReport.components(separatedBy: "\n").count
                        )
                    }
                }
            }

            if showsInternetSection {
                Section {
                    DisclosureGroup(isExpanded: $internetExpanded) {
                        Toggle("Collect Internet Diagnostics", isOn: $diagnostics.internetEnabled)
                            .accessibilityIdentifier("diagnostics_internet_enabled")

                        Text("Records artist-image lookup steps, service names, response codes, byte counts, and error codes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        diagnosticEntries(filteredInternetEntries, emptyMessage: internetEmptyMessage)

                        if !diagnostics.internetEntries.isEmpty {
                            Button("Copy Internet Diagnostics", systemImage: "doc.on.doc") {
                                copy(formatted(diagnostics.internetEntries), category: String(localized: "Internet diagnostics"))
                            }
                            Button("Clear Internet Diagnostics", systemImage: "trash", role: .destructive) {
                                diagnostics.clearInternetEntries()
                            }
                        }
                    } label: {
                        diagnosticLabel(
                            title: String(localized: "Internet Diagnostics"),
                            icon: "network",
                            isEnabled: diagnostics.internetEnabled,
                            count: diagnostics.internetEntries.count
                        )
                    }
                }
            }

            if showsInteractionSection {
                Section {
                    DisclosureGroup(isExpanded: $interactionExpanded) {
                        Toggle("Collect Click-Through Diagnostics", isOn: $diagnostics.interactionEnabled)
                            .accessibilityIdentifier("diagnostics_interaction_enabled")

                        Text("Share this after a crash, freeze, wrong screen, or navigation problem. It records dated app navigation and interaction steps so the sequence leading to the issue can be reproduced. It does not record taps outside Medio, keystrokes, or screen contents.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        diagnosticEntries(filteredInteractionEntries, emptyMessage: interactionEmptyMessage)

                        if !diagnostics.interactionEntries.isEmpty {
                            Button("Copy Click-Through Diagnostics", systemImage: "doc.on.doc") {
                                copy(formatted(diagnostics.interactionEntries), category: String(localized: "Click-through diagnostics"))
                            }
                            Button("Clear Click-Through Diagnostics", systemImage: "trash", role: .destructive) {
                                diagnostics.clearInteractionEntries()
                            }
                        }
                    } label: {
                        diagnosticLabel(
                            title: String(localized: "Click-Through Diagnostics"),
                            icon: "hand.tap",
                            isEnabled: diagnostics.interactionEnabled,
                            count: diagnostics.interactionEntries.count
                        )
                    }
                }
            }

        }
        .listStyle(.insetGrouped)
        .navigationTitle("Crash Report & Bugs Manager")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search diagnostics")
        .onChange(of: diagnostics.storageEnabled) { enabled in
            if enabled && diagnostics.storageReport.isEmpty {
                refreshStorageDiagnostics()
            }
        }
        .alert("Copied", isPresented: $showCopiedAlert) {
            Button("OK") { }
        } message: {
            Text(copiedMessage)
        }
    }

    private var allCollectorsBinding: Binding<Bool> {
        Binding(
            get: { diagnostics.allEnabled },
            set: { enabled in
                diagnostics.setAllEnabled(enabled)
                if enabled && diagnostics.storageReport.isEmpty {
                    refreshStorageDiagnostics()
                }
            }
        )
    }

    private var showsStorageSection: Bool {
        matchesCategory("storage files folders library artwork lyrics scan \(diagnostics.storageReport)")
    }

    private var showsInternetSection: Bool {
        matchesCategory("internet online network search sites visited downloads musicbrainz wikimedia \(diagnostics.internetEntries.map(\.message).joined(separator: " "))")
    }

    private var showsInteractionSection: Bool {
        matchesCategory("click through interaction buttons navigation crash debug log \(diagnostics.interactionEntries.map(\.message).joined(separator: " "))")
    }

    private var filteredInternetEntries: [DiagnosticEntry] {
        filtered(diagnostics.internetEntries)
    }

    private var filteredInteractionEntries: [DiagnosticEntry] {
        filtered(diagnostics.interactionEntries)
    }

    private var storageEmptyMessage: String {
        diagnostics.storageEnabled
            ? String(localized: "No storage snapshot has been collected yet.")
            : String(localized: "Storage collection is off. Turn it on to create a visible snapshot.")
    }

    private var internetEmptyMessage: String {
        diagnostics.internetEnabled
            ? String(localized: "No internet activity has been collected yet.")
            : String(localized: "Internet collection is off. Turn it on before reproducing the issue.")
    }

    private var interactionEmptyMessage: String {
        diagnostics.interactionEnabled
            ? String(localized: "No click-through activity has been collected yet.")
            : String(localized: "Click-through collection is off. Turn it on before reproducing the issue.")
    }

    private func matchesCategory(_ text: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || text.localizedCaseInsensitiveContains(query)
    }

    private func filtered(_ entries: [DiagnosticEntry]) -> [DiagnosticEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }

    @ViewBuilder
    private func diagnosticLabel(title: String, icon: String, isEnabled: Bool, count: Int) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text(isEnabled ? String(localized: "On") : String(localized: "Off"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(isEnabled ? .green : .secondary)
            Text("\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func diagnosticEntries(_ entries: [DiagnosticEntry], emptyMessage: String) -> some View {
        if entries.isEmpty {
            Text(emptyMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(entries.reversed()) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.date.formatted(date: .abbreviated, time: .standard))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(entry.message)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private func diagnosticText(_ report: String, emptyMessage: String) -> some View {
        if report.isEmpty {
            Text(emptyMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Text(report)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
    }

    private func refreshStorageDiagnostics() {
        guard diagnostics.storageEnabled, !isRefreshingStorage else { return }
        isRefreshingStorage = true
        Task {
            await container.libraryStore.refresh(
                scanUseCase: ScanLibraryUseCase(dataSource: container.mediaLibraryRepository)
            )
            diagnostics.replaceStorageReport(makeStorageDiagnosticsReport())
            isRefreshingStorage = false
        }
    }

    private func makeStorageDiagnosticsReport() -> String {
        let library = container.libraryStore
        var lines = [
            "Medio Storage Diagnostics",
            "Library item count: \(library.allItems.count)",
            "Home item count: \(library.homeItems.count)",
            "Song count: \(library.librarySongs.count)"
        ]
        if let summary = library.lastStorageScanSummary {
            lines.append("Last scan item count: \(summary.scannedItemCount)")
            lines.append("Last scan visible home count: \(summary.visibleHomeItemCount)")
            lines.append("Last scan media count: \(summary.mediaItemCount)")
        }
        if library.lastStorageScanError != nil {
            lines.append("Last scan: failed")
        } else {
            lines.append(library.lastStorageScanSummary == nil ? "Last scan: none" : "Last scan: succeeded")
        }
        return lines.joined(separator: "\n")
    }

    private func formatted(_ entries: [DiagnosticEntry]) -> String {
        entries.map {
            "\(ISO8601DateFormatter().string(from: $0.date)) | \($0.message)"
        }.joined(separator: "\n")
    }

    private func copy(_ text: String, category: String) {
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]
        )
        copiedMessage = "\(category) copied to the clipboard. No other category was included."
        showCopiedAlert = true
    }
}

private struct LibrarySnapshotStatusRow: View {
    @ObservedObject var libraryStore: LibraryStore

    var body: some View {
        CompatibleLabeledContent(String(localized: "Last Snapshot"), value: lastSnapshotText)
    }

    private var lastSnapshotText: String {
        guard let date = libraryStore.lastStorageScanSummary?.refreshedAt else {
            return String(localized: "No snapshot yet")
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}


enum SettingsCategory: String, CaseIterable, Identifiable {
    case general, playback, lyrics, performance, library, home, sharing, privacy, recapped, storage, siri, support
    var id: String { rawValue }
    var title: String { switch self {
    case .general: String(localized: "General")
    case .playback: String(localized: "Playback & Appearance")
    case .performance: String(localized: "Performance")
    case .library: String(localized: "Library")
    case .lyrics: String(localized: "Lyrics")
    case .home: String(localized: "Home & Folders")
    case .sharing: String(localized: "Local Audio Sharing")
    case .privacy: String(localized: "Privacy & Internet")
    case .recapped: String(localized: "Medio ReCapped")
    case .storage: String(localized: "Storage & Maintenance")
    case .siri: String(localized: "Siri & Shortcuts")
    case .support: String(localized: "Help & Diagnostics")
    } }
    var subtitle: String { switch self {
    case .general: String(localized: "Appearance and app language")
    case .playback: "Player controls, gestures and appearance"
    case .performance: "Idle vocal and music preparation"
    case .library: String(localized: "Music organization and song analysis")
    case .lyrics: String(localized: "Lyrics display, matching and translation")
    case .home: "Priority folders and favorites"
    case .sharing: "Wi-Fi sharing, connections and usage"
    case .privacy: "Local data and network access"
    case .recapped: "Listening history and export"
    case .storage: String(localized: "Device library, servers, downloads and cache")
    case .siri: "Voice controls and music search"
    case .support: "Crash reports, bugs and diagnostics"
    } }
    var searchText: String { title + " " + subtitle + " " + keywords }
    func matches(_ query: String) -> Bool {
        query.split(whereSeparator: { $0.isWhitespace }).allSatisfy { searchText.localizedStandardContains(String($0)) }
    }
    private var keywords: String { switch self {
    case .general: "English Czech German French Bulgarian Slovak language appearance system light dark white black"
    case .playback: "battery low power mimic indicator songs albums artists colors animations animated artwork now playing background solid artwork liquid contrast tempo automix mix transitions crossfade lock screen artwork landscape modular controls edit long press swipe album release year"
    case .performance: "performance idle vocals instruments background music separation preparation cpu battery"
    case .library: "show unknown artists albums background analysis radio adaptive categories"
    case .lyrics: "lyrics LRC SRT subtitles translation preview full screen controls matching"
    case .home: "priority folders favorites pinned slots artwork"
    case .sharing: "Wi-Fi local network TLS encryption certificate password port audio sharing"
    case .privacy: "internet online MusicBrainz Wikimedia artist pictures images downloads ISRC genres tags categorization transferred bytes usage reset"
    case .recapped: "listening history statistics export generate now text files delete data"
    case .storage: "external servers sources device library remote Navidrome OpenSubsonic nickname login streaming downloads clear all caches disk snapshot refresh make it lived in artwork lyrics organize"
    case .siri: "voice shortcuts play pause stop next previous shuffle repeat lyrics song album genre decade folder favorites"
    case .support: "crash report bugs diagnostics logs storage internet clicks GitHub reload data performance memory cpu lag"
    } }
    var icon: String { switch self {
    case .general: "gearshape"
    case .playback: "play.circle"
    case .performance: "cpu"
    case .library: "music.note.list"
    case .lyrics: "quote.bubble"
    case .home: "folder"
    case .sharing: "antenna.radiowaves.left.and.right"
    case .privacy: "lock.shield"
    case .recapped: "chart.bar"
    case .storage: "internaldrive"
    case .siri: "waveform"
    case .support: "questionmark.circle"
    } }
}


private struct SettingsSearchModifier: ViewModifier {
    @Binding var text: String
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings") }
        else { content }
    }
}
