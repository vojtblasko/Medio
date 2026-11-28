import SwiftUI

struct MusicSourceBadge: View {
    let source: MusicDetailSource
    var label: String? = nil
    var body: some View {
        Label(label ?? source.label, systemImage: source.icon)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(source.color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(source.color.opacity(0.12), in: Capsule())
            .accessibilityLabel("Source: \(label ?? source.label)")
    }
}

/// Embedded directly in About File. Values retain provenance even after a user override.
struct MusicClassificationSection: View {
    let path: String
    @ObservedObject var container: AppContainer
    @ObservedObject private var store = MusicCategorizationStore.shared
    @ObservedObject private var online = OnlineAccessStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var profile = MusicCategorization()
    @State private var draftBaseline = MusicCategorization()
    @State private var onlineBeforeAssignment: MusicCategorization?
    @State private var loadedDraft = false
    @State private var original: FileInfo?
    @State private var lookupSong: FileInfo?
    @State private var editing = false
    @State private var editingField: MusicDetailField?
    @State private var candidates: [MusicBrainzRecording] = []
    @State private var showingCandidates = false
    @State private var showingRadio = false
    @State private var busy = false
    @State private var status: String?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        CompatibleNavigationStack {
        List {
        Section {
            if let original {
                VStack(alignment: .leading, spacing: 4) {
                    Text(original.displayName).font(.headline)
                    Text([original.author, original.album, original.year].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Added details stay in Medio. The audio file is unchanged.")
            Text("Changes are saved when you close this panel.")
        }
        Section("Saved Details") {
            if profile.details.isEmpty { Text("No categories yet").foregroundStyle(.secondary) }
            ForEach(MusicDetailField.allCases.filter { profile.effective($0) != nil }) { field in
                VStack(alignment: .leading, spacing: 8) {
                    if field == .genre || field == .tags || field == .mood {
                        HStack {
                            Text(LocalizedStringKey(field.title)).font(.subheadline.weight(.semibold))
                            Spacer()
                            editButton(field)
                        }
                        CategoryValueFlow {
                            ForEach(profile.details.filter { $0.field == field }) { sourceValue($0) }
                        }
                    } else {
                        HStack(alignment: .top, spacing: 12) {
                            Text(LocalizedStringKey(field.title)).font(.subheadline.weight(.semibold))
                                .padding(.vertical, 5)
                            Spacer(minLength: 0)
                            VStack(alignment: .trailing, spacing: 6) {
                                ForEach(profile.details.filter { $0.field == field }) { sourceValue($0) }
                            }
                            editButton(field).padding(.vertical, 5)
                        }
                    }
                }.accessibilityIdentifier("classification_\(field.rawValue)")
            }
        }
        Section("Actions") {
            if let previous = onlineBeforeAssignment {
                Button("Delete Just-Assigned Data", role: .destructive) {
                    profile.replace(.online, with: previous.details.filter { $0.source == .online })
                    profile.recordingID = previous.recordingID
                    onlineBeforeAssignment = nil
                }
            }
            Button("Edit Categories & Tags", systemImage: "tag") { editingField = nil; editing = true }
                .accessibilityIdentifier("classification_edit")
                .disabled(original == nil || busy)
            Button("Analyze Audio on This Device", systemImage: "cpu") {
                run {
                    let values = try await AudioMusicAnalysis.analyze(path: path)
                    var latest = profile
                    latest.replace(.app, with: values)
                    if let original { latest.analysisFingerprint = AudioMusicAnalysis.fingerprint(original) }
                    profile = latest
                    status = values.isEmpty ? "No reliable measurements found. You can add categories yourself." : String(localized: "Analysis ready. Changes are saved when you close this panel.")
                }
            }.disabled(busy || original == nil).accessibilityIdentifier("classification_analyze")
            Button("Find ISRC, Genres & Tags Online", systemImage: "network") { searchOnline() }
                .disabled(busy || !online.allows(.recordingCategories) || original == nil)
                .accessibilityIdentifier("classification_online")
            if !online.allows(.recordingCategories) {
                Text("Enable internet access, background song analysis, and music category lookup in Settings to search MusicBrainz.").font(.caption).foregroundStyle(.secondary)
            }
            Text("Online lookup sends the ISRC or song title and artist to MusicBrainz. Audio analysis stays on this device. Key is not a reliable mood label.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Create Radio Station", systemImage: "dot.radiowaves.left.and.right") {
                run {
                    commitDraft()
                    showingRadio = true
                }
            }
                .disabled(busy || original == nil).accessibilityIdentifier("classification_radio")
            if busy {
                HStack { ProgressView(); Text("Working…"); Spacer(); Button("Cancel") { operation?.cancel() } }
            }
            if let status { Text(status).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("classification_status") }
        }
        }
        .navigationTitle("Categories & Tags")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { commitDraft(); dismiss() } } }
        .task(id: path) {
            guard !loadedDraft else { return }
            do {
                profile = try store.load(path)
                draftBaseline = profile
                let song: FileInfo
                if let remote = RemoteMediaIdentity(path) {
                    let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                    song = try await OpenSubsonicClient.shared.song(connection: connection, id: remote.songID).collectionFileInfo(serverID: remote.serverID)
                } else {
                    song = await FileMetadataReader.fileInfo(for: URL(fileURLWithPath: path))
                }
                try Task.checkCancellation()
                original = song
                store.registerArtist(song.author, path: path)
                profile.details.removeAll { $0.field == .country }
                profile.details += ArtistCountryStore.shared.details(for: song.author ?? "")
                let fingerprint = AudioMusicAnalysis.fingerprint(song)
                if let old = profile.fileFingerprint, old != fingerprint {
                    profile.replace(.app, with: []); profile.replace(.online, with: [])
                    profile.recordingID = nil; profile.analysisFingerprint = nil
                }
                profile.fileFingerprint = fingerprint
                profile.replace(.embedded, with: MusicCategorization.embedded(song))
                if let fingerprint = profile.analysisFingerprint, fingerprint != AudioMusicAnalysis.fingerprint(song) {
                    profile.replace(.app, with: []); profile.analysisFingerprint = nil
                }
                // Existing visual genre edits were user-authored; don't call them embedded metadata.
                if let genre = container.visualMetadataOverridesRepository.loadOverride(forMediaPath: path)?.genre,
                   !profile.details.contains(where: { $0.field == .genre && $0.source == .user }) {
                    profile.details.append(MusicDetail(field: .genre, value: genre, source: .user))
                }
                loadedDraft = true
            } catch is CancellationError { }
            catch { status = error.localizedDescription }
        }
        .onDisappear {
            if !editing && !showingCandidates && !showingRadio { operation?.cancel(); commitDraft() }
        }
        .fullScreenCover(isPresented: $editing) {
            MusicCategoryEditor(path: path, profile: profile, field: editingField, onSaveDraft: { profile = $0 })
        }
        .fullScreenCover(isPresented: $showingCandidates) {
            RecordingChoices(candidates: candidates) { recording in
                showingCandidates = false
                run { try await applyRecording(recording) }
            }
        }
        .fullScreenCover(isPresented: $showingRadio) {
            if let original { SimilarRadioView(seed: original, profile: profile, container: container) }
        }
    }
    }
    private func sourceValue(_ value: MusicDetail) -> some View {
        SourceValueHighlight(value: value.field == .country ? CountryNaming.display(value.value) : value.value, source: value.source, locked: value.source != .user,
            subdued: value.source != .user && profile.details.contains { $0.field == value.field && $0.source == .user })
            .help(value.note ?? value.source.label)
    }
    private func editButton(_ field: MusicDetailField) -> some View {
        Button { editingField = field; editing = true } label: { Image(systemName: "pencil") }
            .accessibilityLabel("Edit \(field.title)")
    }
    private func commitDraft() {
        guard loadedDraft else { return }
        do {
            try store.commitDraft(profile, original: draftBaseline, path: path)
            let genre = profile.details.first { $0.field == .genre && $0.source == .user }?.value
            if genre != draftBaseline.details.first(where: { $0.field == .genre && $0.source == .user })?.value {
                let repository = container.visualMetadataOverridesRepository
                var override = repository.loadOverride(forMediaPath: path) ?? VisualMetadataOverride()
                override.genre = genre
                repository.saveOverride(override, forMediaPath: path)
            }
            draftBaseline = profile
        } catch { status = error.localizedDescription }
    }
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; status = nil
        operation = Task { @MainActor in
            defer { busy = false; operation = nil }
            do { try await action() }
            catch is CancellationError { status = "Canceled." }
            catch { status = error.localizedDescription }
        }
    }
    private func applyRecording(_ candidate: MusicBrainzRecording) async throws {
        let recording = try await RecordingCategoryLookup().details(id: candidate.id, song: lookupSong ?? original, saveCountries: false)
        try Task.checkCancellation()
        if onlineBeforeAssignment == nil { onlineBeforeAssignment = profile }
        var latest = profile
        let values = recording.details
        // A partial network failure must not erase previously obtained fields.
        let fields = Set(values.map(\.field))
        let retained = latest.details.filter { $0.source == .online && !fields.contains($0.field) }
        latest.replace(.online, with: values + retained); latest.recordingID = recording.id
        profile = latest
        status = recording.lookupWarnings.isEmpty
            ? (values.isEmpty ? "No categories found on the checked recording, album or composition." : nil)
            : Array(Set(recording.lookupWarnings)).sorted().joined(separator: " ")
    }
    private func searchOnline() {
        guard var original else { return }
        let overrides = container.visualMetadataOverridesRepository.loadOverride(forMediaPath: path)
        original.displayName = overrides?.title ?? original.displayName
        original.author = overrides?.artist ?? original.author
        original.album = overrides?.album ?? original.album
        original.year = overrides?.year ?? original.year
        lookupSong = original
        let searchSong = original
        run {
            candidates = try await RecordingCategoryLookup().search(song: searchSong, isrc: profile.effective(.isrc)?.value.components(separatedBy: ",").first)
            if candidates.isEmpty { status = "No matching recordings. Try adding an ISRC or correcting the title and artist." }
            else if let match = RecordingMatch.automatic(candidates, song: searchSong, isrc: profile.effective(.isrc)?.value.components(separatedBy: ",").first) {
                try await applyRecording(match)
            } else { showingCandidates = true }

        }
    }
}

struct MusicCategoryEditor: View {
    let path: String
    let profile: MusicCategorization
    var field: MusicDetailField? = nil
    var onSaveDraft: ((MusicCategorization) -> Void)? = nil
    private var fields: [MusicDetailField] { field.map { [$0] } ?? MusicDetailField.allCases }
    @Environment(\.dismiss) private var dismiss
    @State private var values: [MusicDetailField: String] = [:]
    @State private var error: String?
    var body: some View {
        CompatibleNavigationStack {
            Form {
                Section {
                    Text("Your values take priority. Leave a field empty to use its file, online, or estimated value. Original data is retained.")
                    ForEach(fields) { field in
                        VStack(alignment: .leading) {
                            Text(field.title).font(.headline)
                            TextField(field.hint, text: Binding(get: { values[field, default: ""] }, set: { values[field] = $0 }))
                                .accessibilityIdentifier("classification_edit_\(field.rawValue)")
                            CategoryValueFlow {
                                ForEach(profile.details.filter { $0.field == field && $0.source != .user }) { value in
                                    SourceValueHighlight(value: value.value, source: value.source, locked: true, subdued: true)
                                }
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(field?.title ?? String(localized: "Categories & Tags"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            let edits = try fields.compactMap { field -> MusicDetail? in
                                guard let value = try field.validated(values[field, default: ""]) else { return nil }
                                return MusicDetail(field: field, value: value, source: .user)
                            }
                            if let onSaveDraft {
                                var draft = profile
                                let retained = draft.details.filter { $0.source == .user && !fields.contains($0.field) }
                                draft.replace(.user, with: retained + edits)
                                onSaveDraft(draft)
                                dismiss()
                                return
                            }
                            var latest = try MusicCategorizationStore.shared.load(path)
                            let retained = latest.details.filter { $0.source == .user && !fields.contains($0.field) }
                            if fields.contains(.country), let artist = MusicCategorizationStore.shared.artist(for: path) {
                                ArtistCountryStore.shared.set(values[.country, default: ""], artist: artist, source: .user)
                            }
                            latest.replace(.user, with: retained + edits.filter { $0.field != .country })
                            if fields.contains(.genre) {
                                let repository = UserDefaultsVisualMetadataOverridesRepository.shared
                                var override = repository.loadOverride(forMediaPath: path) ?? VisualMetadataOverride()
                                override.genre = edits.first { $0.field == .genre }?.value
                                repository.saveOverride(override, forMediaPath: path)
                            }
                            try MusicCategorizationStore.shared.save(latest, path: path)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
            .onAppear {
                for field in fields { values[field] = profile.effective(field)?.value ?? "" }
            }
        }
    }
}

private struct RecordingChoices: View {
    let candidates: [MusicBrainzRecording]
    let choose: (MusicBrainzRecording) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        CompatibleNavigationStack {
            List {
                Section {
                    Text("Choose the correct recording. Live versions, remixes and re-recordings may have different ISRCs.").font(.callout)
                    ForEach(candidates) { recording in
                        Button {
                            choose(recording)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                SourceValueHighlight(value: recording.title, source: .online, locked: true)
                                Text(recording.artist)
                                if let date = recording.firstReleaseDate { Text(date).font(.caption).foregroundStyle(.secondary) }
                                if let album = recording.releases?.first?.title { Text(album).font(.caption).foregroundStyle(.secondary) }
                                if let detail = recording.disambiguation, !detail.isEmpty { Text(detail).font(.caption) }
                                if let length = recording.length { Text("\(length / 60_000):\(String(format: "%02d", length / 1000 % 60))").font(.caption) }
                            }
                        }
                    }
                }
            }.navigationTitle("MusicBrainz Recordings")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct SimilarRadioView: View {
    let seed: FileInfo
    let profile: MusicCategorization
    @ObservedObject var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var categoryStore = MusicCategorizationStore.shared
    @ObservedObject private var analyzer = MusicAnalysisCoordinator.shared
    @State private var matches: [SimilarMusicMatch] = []
    @State private var candidates: [FileInfo] = []
    @State private var serverRecommendations = Set<String>()
    @State private var preparingCandidates = false
    @State private var name = ""
    @State private var selected = Set(MusicDetailField.allCases.filter { $0 != .isrc })
    @State private var profiles: [String: MusicCategorization] = [:]
    @State private var createdPlaylistID: String?
    @State private var status: String?
    var body: some View {
        CompatibleNavigationStack {
            if let createdPlaylistID {
                PlaylistPanel(library: container.libraryStore, id: createdPlaylistID).environmentObject(container)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            } else {
            List {
                Section("Station") {
                    TextField("Station name", text: $name)
                    Text("A mix from your music library, starting with \(seed.displayName). Unknown features are ignored.").font(.caption)
                    DisclosureGroup("Match These Features") {
                        ForEach(MusicDetailField.allCases.filter { $0 != .isrc }) { field in
                            Toggle(field.title, isOn: Binding(get: { selected.contains(field) }, set: {
                                if $0 { selected.insert(field) } else { selected.remove(field) }
                                updateMatches()
                            }))
                        }
                    }
                    Button("Keep Radio Playlist", systemImage: "bookmark") { createRadio(temporary: false) }.disabled(matches.isEmpty || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Play Radio", systemImage: "play.fill") {
                        Task {
                            await PlayMediaUseCase().execute(selected: seed, context: .explicit(files: [seed] + matches.prefix(49).map(\.song)), libraryStore: container.libraryStore, playbackService: container.playbackService)
                            dismiss()
                        }
                    }.disabled(matches.isEmpty).accessibilityIdentifier("radio_play")
                }
                if let status { Text(status).font(.caption) }
                if preparingCandidates {
                    HStack { ProgressView(); Text("Preparing Your Radio").font(.caption) }
                }
                if let title = analyzer.activeSongTitle {
                    HStack { ProgressView(); Text("Analyzing: \(title)").font(.caption) }
                }
                Section("Similar Songs · \(matches.count)") {
                    if matches.isEmpty { Text("No similar songs with known features. Categorize more tracks or change the selected features.") }
                    ForEach(matches.prefix(49)) { match in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(match.song.displayName)
                            Text([match.song.author, match.song.album].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                            CategoryValueFlow {
                                ForEach(match.reasons, id: \.self) { reason in
                                    SourceValueHighlight(value: reason, source: .app, locked: true)
                                }
                            }
                        }
                    }
                }
            }.navigationTitle("Similar Radio")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
                .onReceive(categoryStore.$revision) { _ in
                    guard !preparingCandidates else { return }
                    for song in candidates {
                        if let stored = try? categoryStore.load(song.id), !stored.details.isEmpty { profiles[song.id] = stored }
                    }
                    updateMatches()
                }
                .task {
                    do {
                        candidates = container.libraryStore.librarySongs
                        if let remote = RemoteMediaIdentity(seed.id) {
                            let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                            let discovery = try await OpenSubsonicClient.shared.radioCandidates(connection: connection, songID: remote.songID)
                            serverRecommendations = Set(discovery.recommended.map { RemoteMediaIdentity(serverID: remote.serverID, songID: $0).value })
                            candidates += discovery.songs.map { $0.collectionFileInfo(serverID: remote.serverID) }
                            var seen = Set(candidates.map(\.id))
                            // Bound station preparation; never retain a whole server catalog.
                            for pageNumber in 0..<(discovery.songs.isEmpty ? 5 : 1) {
                                try Task.checkCancellation()
                                let page = try await OpenSubsonicClient.shared.page(connection: connection, kind: .songs, query: "", page: pageNumber)
                                let additions = page.items.map { $0.collectionFileInfo(serverID: remote.serverID) }.filter { seen.insert($0.id).inserted }
                                candidates.append(contentsOf: additions)
                                for song in additions {
                                    try Task.checkCancellation()
                                    profiles[song.id] = { var profile = MusicCategorization(); profile.replace(.embedded, with: MusicCategorization.embedded(song)); return profile }()
                                }
                                if !page.hasNext || additions.isEmpty { break }
                            }
                        }
                        let saved = try MusicCategorizationStore.shared.station(for: seed.id)
                        name = saved?.name ?? "\(seed.displayName) Radio"
                        if let saved { selected = Set(saved.fields) }
                        for song in candidates { let stored = try MusicCategorizationStore.shared.load(song.id)
                            if !stored.details.isEmpty { profiles[song.id] = stored } }
                        updateMatches()
                        preparingCandidates = true
                        defer { preparingCandidates = false }
                        // A finite, serial pass prepares useful measurements without
                        // mirroring a large server library. Saved fingerprints resume it.
                        for song in SimilarMusicRadio.preparationCandidates(seed: seed, songs: candidates) {
                            try Task.checkCancellation()
                            if MusicAnalysisCoordinator.shared.hasSavedAnalysis(song) { continue }
                            do { profiles[song.id] = try await MusicAnalysisCoordinator.shared.prepare(song) }
                            catch is CancellationError { throw CancellationError() }
                            catch { /* Existing tags and other candidates remain usable. */ }
                            updateMatches()
                        }
                    } catch is CancellationError { }
                    catch { status = error.localizedDescription }
                }
            }
        }
    }
    private func createRadio(temporary: Bool) {
        guard !matches.isEmpty else { return }
        let current = (try? categoryStore.load(seed.id)) ?? profile
        let tags = selected.sorted { $0.rawValue < $1.rawValue }.compactMap { field -> String? in
            guard let detail = current.effective(field) else { return nil }
            switch field {
            case .bpm:
                if let bpm = Double(detail.value) { return bpm < 90 ? "Slow" : bpm > 125 ? "Fast" : "Mid-tempo" }
            case .danceability:
                if let value = Double(detail.value) { return value >= 60 ? "Danceable" : "Low danceability" }
            case .energy:
                if let value = Double(detail.value) { return value >= 60 ? "High energy" : "Low energy" }
            case .acousticness:
                if let value = Double(detail.value) { return value >= 60 ? "Acoustic" : "Low acousticness" }
            default: break
            }
            return "\(field.title): \(detail.value)"
        }
        createdPlaylistID = CollectionStore.shared.create(name: name.isEmpty ? "\(seed.displayName) Radio" : name, songs: [seed] + matches.prefix(49).map(\.song), tags: tags, radio: true, temporary: temporary)
    }
    private func updateMatches() {
        var seedProfile = (try? categoryStore.load(seed.id)) ?? profile
        seedProfile.details.removeAll { !selected.contains($0.field) }
        let recordings = SimilarMusicRadio.preparationCandidates(seed: seed, songs: candidates, limit: Int.max)
        matches = SimilarMusicRadio.rank(seed: seed, seedProfile: seedProfile, songs: recordings, profiles: profiles, recommended: serverRecommendations)
    }
    private func saveStation() {
        do {
            try MusicCategorizationStore.shared.saveStation(MusicRadioStation(name: name, seed: PersistedMediaPath.encode(seed.id), fields: selected.sorted { $0.rawValue < $1.rawValue }))
            status = "Station saved. Open Similar Radio on this song to play a fresh mix."
        } catch { status = error.localizedDescription }
    }
}

struct MusicRadioStation: Codable {
    let name: String
    let seed: String
    let fields: [MusicDetailField]
}

extension MusicCategorizationStore {
    func station(for path: String) throws -> MusicRadioStation? {
        guard let data = try storedData(prefix: "medio.radio.v1.", path: path) else { return nil }
        return try JSONDecoder().decode(MusicRadioStation.self, from: data)
    }
    func saveStation(_ station: MusicRadioStation) throws {
        let identity = RemoteMediaIdentity(station.seed)?.lyricsIdentity ?? station.seed
        try saveStoredData(JSONEncoder().encode(station), forKey: "medio.radio.v1." + identity)
    }
}

/// Source groups wrap as units; long values wrap within their highlighted group.
struct CategoryValueFlow<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(iOS 16.0, *) { CategoryFlowLayout { content } }
        else { VStack(alignment: .leading, spacing: 6) { content } }
    }
}

@available(iOS 16.0, *)
private struct CategoryFlowLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? 320).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(subviews, width: bounds.width)
        for (index, point) in result.points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        var points: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + 6; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + 6; rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: width, height: y + rowHeight), points)
    }
}

struct RadioPreparationView: View {
    let path: String
    @ObservedObject var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @State private var song: FileInfo?
    @State private var profile: MusicCategorization?
    @State private var error: String?
    var body: some View {
        Group {
            if let song, let profile {
                SimilarRadioView(seed: song, profile: profile, container: container)
            } else {
                CompatibleNavigationStack {
                    VStack(spacing: 16) {
                        if let error { Text(error) }
                        else {
                            ProgressView()
                            Text("Preparing Your Radio")
                            Text("Analyzing this song and saving its categories. Online details follow your internet settings.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding()
                    .navigationTitle("Create Radio Station")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                }
            }
        }
        .task(id: path) {
            do {
                let song: FileInfo
                if let remote = RemoteMediaIdentity(path) {
                    let connection = try ExternalSourceStore.shared.connection(remote.serverID)
                    song = try await OpenSubsonicClient.shared.song(connection: connection, id: remote.songID).collectionFileInfo(serverID: remote.serverID)
                } else {
                    song = await FileMetadataReader.fileInfo(for: URL(fileURLWithPath: path))
                }
                let profile = try await MusicAnalysisCoordinator.shared.prepare(song)
                try Task.checkCancellation()
                try MusicCategorizationStore.shared.saveStation(MusicRadioStation(name: "\(song.displayName) Radio", seed: PersistedMediaPath.encode(path), fields: MusicDetailField.allCases.filter { $0 != .isrc }))
                self.song = song; self.profile = profile
                MusicAnalysisCoordinator.shared.schedule(container.libraryStore.librarySongs)
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct SourceValueHighlight: View {
    let value: String
    let source: MusicDetailSource
    var locked = false
    var subdued = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: source.icon)
            Text(value).fixedSize(horizontal: false, vertical: true)
            if locked && source == .embedded { Image(systemName: "lock.fill").font(.caption2) }
        }
        .font(.subheadline)
        .foregroundStyle(source.color.opacity(subdued ? 0.65 : 1))
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(source.color.opacity(subdued ? 0.06 : 0.13), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(source.label): \(value)")
        .accessibilityHint(locked && source == .embedded ? String(localized: "Original embedded value") : String(localized: "Editable value"))
    }
}

enum MetadataDisplayValue {
    static func meaningful(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !["", "na", "n/a", "unknown", "unknown artist", "unknown writer", "unknown album"].contains(value.lowercased()) else { return nil }
        return value
    }
}

struct SourcedInfoRow: View {
    let title: String
    var original: String?
    var userValue: String? = nil
    var source: MusicDetailSource = .embedded
    var edit: (() -> Void)? = nil
    var body: some View {
        if MetadataDisplayValue.meaningful(original) != nil || MetadataDisplayValue.meaningful(userValue) != nil {
        HStack(alignment: .top, spacing: 10) {
            Text(title).font(.subheadline.weight(.semibold)).padding(.vertical, 5)
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 5) {
                if let original = MetadataDisplayValue.meaningful(original) {
                    SourceValueHighlight(value: original, source: source, locked: true, subdued: userValue != nil)
                }
                if let userValue = MetadataDisplayValue.meaningful(userValue) { SourceValueHighlight(value: userValue, source: .user) }
            }
            if let edit {
                Button(action: edit) { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Edit \(title)")
                    .padding(.vertical, 5)
            }
        }
        }
    }
}

struct LockedInfoRow: View {
    let title: String
    let value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View { SourcedInfoRow(title: title, original: value) }
}

struct CountryEditor: View {
    let artist: String
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    var body: some View {
        CompatibleNavigationStack {
            Form {
                TextField("Country", text: $value).accessibilityIdentifier("artist_country_field")
                Text("Applies to every song by this artist. Original source data stays unchanged.").font(.caption).foregroundStyle(.secondary)
            }
            .navigationTitle("Country")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { ArtistCountryStore.shared.set(value, artist: artist, source: .user); dismiss() } }
            }
            .onAppear { value = ArtistCountryStore.shared.details(for: artist).first { $0.source == .user }?.value ?? "" }
        }
    }
}

struct SongCategoryInfoRow: View {
    let path: String
    let field: MusicDetailField
    var fallback: String? = nil
    @ObservedObject private var store = MusicCategorizationStore.shared
    @ObservedObject private var countries = ArtistCountryStore.shared
    @State private var editing = false
    private var profile: MusicCategorization {
        var result = (try? store.load(path)) ?? MusicCategorization()
        if field == .country, let artist = store.artist(for: path) {
            result.details.removeAll { $0.field == .country }
            result.details += countries.details(for: artist)
        }
        if field == .genre, let user = UserDefaultsVisualMetadataOverridesRepository.shared.loadOverride(forMediaPath: path)?.genre,
           !result.details.contains(where: { $0.field == field && $0.source == .user }) {
            result.details.append(MusicDetail(field: field, value: user, source: .user))
        }
        if let fallback, !result.details.contains(where: { $0.field == field && $0.source == .embedded }) {
            result.details.append(MusicDetail(field: field, value: fallback, source: .embedded))
        }
        return result
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(LocalizedStringKey(field.title)).font(.subheadline.weight(.semibold))
            Spacer(minLength: 8)
            CategoryValueFlow {
                ForEach(profile.details.filter { $0.field == field }) { detail in
                    SourceValueHighlight(value: detail.value, source: detail.source, locked: detail.source != .user,
                        subdued: detail.source != .user && profile.details.contains { $0.field == field && $0.source == .user })
                }
            }
            Button { editing = true } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless).accessibilityLabel("Edit \(field.title)")
        }
        .fullScreenCover(isPresented: $editing) { MusicCategoryEditor(path: path, profile: profile, field: field) }
    }
}

struct AlbumOnlineSection: View {
    let album: String
    let artist: String
    let localCount: Int
    @Binding var info: AlbumOnlineInfo?
    @ObservedObject private var access = OnlineAccessStore.shared
    @State private var originalInfo: AlbumOnlineInfo?
    @State private var hasAssignment = false
    @State private var initialized = false
    @State private var choices: [AlbumOnlineInfo] = []
    @Binding var showingChoices: Bool
    @State private var busy = false
    @State private var status: String?
    @State private var operation: Task<Void, Never>?
    var body: some View {
        Section("Properties") {
            SourcedInfoRow(title: String(localized: "Tracks on This Device"), original: String(localCount))
            if let info {
                if let count = info.trackCount { SourcedInfoRow(title: String(localized: "Tracks in This Release"), original: String(count), source: .online) }
                if let country = info.country { SourcedInfoRow(title: String(localized: "Release Country"), original: CountryNaming.display(country), source: .online) }
                if let date = info.date { SourcedInfoRow(title: String(localized: "Release Date"), original: date, source: .online) }
                if let type = info.releaseType { SourcedInfoRow(title: String(localized: "Release Type"), original: type, source: .online) }
                ForEach(info.credits, id: \.role) { credit in
                    SourcedInfoRow(title: String(localized: String.LocalizationValue(credit.role)), original: credit.names.joined(separator: ", "), source: .online)
                }
                Link("MusicBrainz Release", destination: URL(string: "https://musicbrainz.org/release/\(info.id)")!)
            } else {
                Text("Release totals and credits appear after a MusicBrainz release is matched.").font(.caption).foregroundStyle(.secondary)
            }
            if hasAssignment {
                Button("Delete Just-Assigned Data", role: .destructive) { info = originalInfo; hasAssignment = false }
            }
            if access.allows(.albumInformation) {
                Button(info == nil ? "Find Album Information" : "Change Release", systemImage: "globe") { search() }.disabled(busy)
            } else {
                Text("Enable Collect Album Information Online in Privacy & Internet to look up this release.").font(.caption).foregroundStyle(.secondary)
            }
            if busy { ProgressView("Looking Up Album") }
            if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: album + "|" + artist + "|" + String(access.allows(.albumInformation))) {
            guard !initialized else { return }
            initialized = true
            info = AlbumInformationStore.shared.load(album: album, artist: artist)
            originalInfo = info
            if info == nil && access.allows(.albumInformation) { search() }
            if !access.allows(.albumInformation) { operation?.cancel() }
        }
        .onDisappear {
            guard !showingChoices else { return }
            operation?.cancel()
        }
        .fullScreenCover(isPresented: $showingChoices) {
            CompatibleNavigationStack {
                List(choices) { release in
                    Button {
                        showingChoices = false
                        load(release.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(release.title).font(.headline)
                            Text([release.date, release.country.map(CountryNaming.display), release.trackCount.map { "\($0) tracks" }].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("Choose Release")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showingChoices = false } } }
            }
        }
    }
    private func search() {
        guard !busy else { return }
        busy = true; status = nil
        operation = Task { @MainActor in
            defer { busy = false }
            do {
                choices = try await AlbumInformationLookup().search(album: album, artist: artist)
                try Task.checkCancellation()
                if choices.count == 1 { try await apply(choices[0].id) }
                else if choices.isEmpty { status = String(localized: "No matching album release found.") }
                else { showingChoices = true }
            } catch is CancellationError { }
            catch { status = error.localizedDescription }
        }
    }
    private func load(_ id: String) {
        busy = true; status = nil
        operation = Task { @MainActor in
            defer { busy = false }
            do { try await apply(id) }
            catch is CancellationError { }
            catch { status = error.localizedDescription }
        }
    }
    private func apply(_ id: String) async throws {
        let result = try await AlbumInformationLookup().details(id: id)
        try Task.checkCancellation()
        guard access.allows(.albumInformation) else { return }
        info = result
        hasAssignment = true
    }
}
