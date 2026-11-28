import SwiftUI

struct LRCLIBSearchScreen: View {
    let path: String
    let item: FileInfo?
    @EnvironmentObject private var container: AppContainer
    @ObservedObject private var online = OnlineAccessStore.shared
    @State private var query = ""
    @State private var records: [LRCLIBRecord] = []
    @State private var loading = false
    @State private var error: String?
    @State private var selected: LRCLIBRecord?
    @State private var attachedAutomatically = false
    @State private var remoteMetadata: RemoteCatalogItem?
    @State private var retry = UUID()
    @State private var language = CaptionLanguagePreferences.language
    @State private var languageConfirmed = CaptionLanguagePreferences.mode == .automatic
    private var requestKey: String { query + retry.uuidString + String(online.masterEnabled) + language + String(languageConfirmed) }
    private var suggestedMetadata: (title: String, artist: String?) {
        let queued = container.playbackStore.queue.first { $0.id == path }
        return (remoteMetadata?.title ?? item?.displayName ?? queued?.title ?? "", remoteMetadata?.artist ?? item?.author ?? queued?.artist)
    }
    private var suggestedQuery: String {
        [suggestedMetadata.title, suggestedMetadata.artist].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    var body: some View {
        List {
            Section("Lyrics Language") {
                Picker("Language", selection: $language) {
                    ForEach(CaptionLanguagePreferences.languages, id: \.self) { code in
                        Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                    }
                }
                if !languageConfirmed { Button("Search & Attach") { languageConfirmed = true } }
            }
            if attachedAutomatically { Label("Lyrics attached from LRCLIB.", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            if !online.masterEnabled {
                Section {
                    Text("Enable internet access to search LRCLIB.").foregroundStyle(.secondary)
                    Button("Enable Internet Access") { container.settingsStore.appCanConnectToInternet = true }
                        .accessibilityIdentifier("lrclib_enable_internet")
                }
            } else if loading {
                HStack { ProgressView(); Text("Searching LRCLIB…") }.accessibilityIdentifier("lrclib_loading")
            } else if let error {
                Section {
                    Text(error).foregroundStyle(.secondary)
                    Button("Retry") { retry = UUID() }
                }
            } else if records.isEmpty {
                Text(query.isEmpty ? "Search by song title or artist." : "No matching lyrics found on LRCLIB.").foregroundStyle(.secondary)
            }
            ForEach(records) { record in
                Button { selected = record } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(record.trackName ?? String(localized: "Unknown Title")).font(.headline).foregroundStyle(.primary)
                        Text([record.artistName, record.albumName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Label(record.instrumental ? "Instrumental" : (record.synchronized ? "Synchronized Lyrics" : "Plain Lyrics"), systemImage: record.instrumental ? "music.note" : (record.synchronized ? "text.line.first.and.arrowtriangle.forward" : "quote.bubble"))
                            if let duration = record.duration, duration.isFinite, duration >= 0, duration < 86_400 { Text("\(Int(duration) / 60):\(String(format: "%02d", Int(duration) % 60))").monospacedDigit() }
                        }.font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }.accessibilityIdentifier("lrclib_result_\(record.id)")
            }
            Section {
                Text("LRCLIB receives the search text you enter. Existing on-device lyrics and subtitles are kept.").font(.caption).foregroundStyle(.secondary)
            }
        }.compactAwareInsetGroupedListStyle()
        .navigationTitle("Search LRCLIB")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Song Title or Artist")
        .task(id: online.masterEnabled) {
            if query.isEmpty {
                if online.masterEnabled, let remote = RemoteMediaIdentity(path), suggestedMetadata.title.isEmpty {
                    do {
                        let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                        remoteMetadata = try await OpenSubsonicClient.shared.song(connection: connection, id: remote.songID)
                    } catch is CancellationError { return }
                    catch { self.error = error.localizedDescription }
                }
                query = suggestedQuery
            }
        }
        .task(id: requestKey) {
            records = []; error = nil; loading = false
            guard online.masterEnabled, languageConfirmed, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            loading = true
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                let results: [LRCLIBRecord]
                if query == suggestedQuery, !suggestedMetadata.title.isEmpty {
                    results = try await LRCLIBClient.shared.search(title: suggestedMetadata.title, artist: suggestedMetadata.artist)
                } else { results = try await LRCLIBClient.shared.search(query) }
                guard !Task.isCancelled else { return }
                let languageResults = results.filter { CaptionLanguagePreferences.matches(text: $0.text, language: language) }
                let queued = container.playbackStore.queue.first { $0.id == path }
                let duration = remoteMetadata?.duration.map(Double.init) ?? (item?.durationMs ?? queued?.durationMs).map { Double($0) / 1000 }
                if query == suggestedQuery, let artist = suggestedMetadata.artist, let duration,
                   let best = languageResults.filter({ $0.matches(title: suggestedMetadata.title, artist: artist, album: nil, duration: duration) }).sorted(by: { $0.synchronized && !$1.synchronized }).first {
                    // The explicit search already authorizes attachment. Keep the same
                    // local-content protection as the manual and background paths.
                    if try await !container.lrclibAttachments.protection(path) {
                        _ = try await container.lrclibAttachments.attach(best, to: path)
                        container.nowPlayingViewModel.refreshLyrics()
                        attachedAutomatically = true; records = []; loading = false
                        return
                    }
                }
                records = languageResults; loading = false
            } catch is CancellationError {} catch { if !Task.isCancelled { self.error = error.localizedDescription; loading = false } }
        }
        .sheet(item: $selected) { record in
            CompatibleNavigationStack { LRCLIBResultPreview(record: record, path: path) }
        }
    }
}

private struct LRCLIBResultPreview: View {
    let record: LRCLIBRecord
    let path: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var container: AppContainer
    @State private var attaching = false
    @State private var protected = true
    @State private var checking = true
    @State private var error: String?
    @State private var attached = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(record.trackName ?? String(localized: "Unknown Title")).font(.title2.bold())
                if let artist = record.artistName { Text(artist).foregroundStyle(.secondary) }
                Text(record.instrumental ? "Instrumental" : (record.synchronized ? "Synchronized Lyrics" : "Plain Lyrics")).font(.caption).foregroundStyle(.secondary)
                if checking { HStack { ProgressView(); Text("Checking on-device lyrics…") } }
                else if protected { Label("On-device lyrics or subtitles already exist. They have been kept.", systemImage: "checkmark.shield").font(.footnote) }
                if attached { Label("Lyrics attached from LRCLIB.", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("lrclib_attached") }
                if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("lrclib_error") }
                Divider()
                Text(record.text ?? String(localized: "This LRCLIB result has no usable lyrics.")).font(.body).textSelection(.enabled)
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("Lyrics Preview")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    attaching = true; error = nil
                    Task {
                        defer { attaching = false }
                        do {
                            _ = try await container.lrclibAttachments.attach(record, to: path)
                            attached = true
                            container.nowPlayingViewModel.refreshLyrics()
                        } catch { self.error = error.localizedDescription }
                    }
                } label: { if attaching { ProgressView() } else { Text("Attach Lyrics") } }
                    .disabled(checking || protected || attaching || attached || record.instrumental || record.text == nil)
                    .accessibilityIdentifier("lrclib_attach")
            }
        }
        .task {
            do { protected = try await container.lrclibAttachments.protection(path) }
            catch { protected = true; self.error = error.localizedDescription }
            checking = false
        }
    }
}

#if targetEnvironment(simulator)
final class LRCLIBUITestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "lrclib.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let record: [String: Any] = ["id": 991, "trackName": "Fixture Song", "artistName": "Fixture Artist", "albumName": "Fixture Album", "duration": 180, "instrumental": false, "plainLyrics": "A locally authored test line", "syncedLyrics": "[00:00.00]A locally authored test line\n[00:05.00]Another test line"]
        let body: Any = url.path.hasSuffix("search") ? [record] : record
        let data = try! JSONSerialization.data(withJSONObject: body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif

struct AutomaticLyricsPreparationStatus: View {
    @ObservedObject var preparation: AutomaticLyricsPreparation
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if preparation.running {
                HStack { ProgressView(); Text("Preparing lyrics in the background…") }
            }
            Text("Checked \(preparation.checked) songs for lyrics.")
                .accessibilityIdentifier("automatic_lyrics_checked")
            if let error = preparation.lastError {
                Text(error).foregroundStyle(.secondary)
                Button("Retry") { preparation.retry() }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}
