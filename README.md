# Medio

**Your files. A proper listening experience.**

Medio is a local-first audio and video player for iPhone, built with SwiftUI and AVFoundation. Browse your own folders, discover albums and artists from file metadata, and listen with lyrics, favorites, and a persistent listening history.

## What you can do

- **Browse your way.** Home starts in list view and remembers your chosen list, icon, or desktop-style view. Icon tiles fill the available width with equally sized folder, lyric, audio, and video artwork; the size slider adjusts the grid. Home offers sorting, adjustable icon sizes, and up to ten priority slots. Each priority slot has independent Background (off initially) and Folder (on initially) switches. The background editor offers Photos/Files, an optional 65% dim layer, and a movable crop with excluded areas still visible. Folder previews show up to three album covers ranked by listening time, including nested folders. Pull down on Home to run **Make It Lived In**: refresh the library snapshot, organize loose lyrics, and retry artwork. The same action is available in Settings. Native sort menus show the selected direction; choose the same sort again to reverse it.
- **Organize your files.** Import through the system Files picker, create folders, select and move items, and drag files between folders. Medio exposes its Documents folder in Files.
- **Explore your library.** Browse songs, albums, and artists derived from local metadata. Cached indexing speeds up startup and avoids rebuilding the entire library for every view.
- **Control playback.** Play audio and video, seek, manage the queue, shuffle, repeat a track or queue, and use favorites. Earlier entries are dimmed only inside the queue; repeat indicators show whether the current song or the whole queue loops. Unpinning Favorites returns it to Home’s normal folder list after a song is liked, including for older installations with Favorites previously hidden. Removing or moving another queue entry keeps the current song and playback position. Audio supports background playback, Lock Screen and Dynamic Island controls on compatible iPhones, and system remote commands; video can open fullscreen.
- **Read and manage lyrics.** Display local and server lyrics, associate lyric files with tracks, organize managed lyrics, and find songs missing lyrics. Streamed songs can match files in the device’s Lyrics folder or load lyrics supplied by their server. Search LRCLIB from a song’s details, preview a result, and attach it for offline reading. **Settings → Privacy & Internet** offers automatic LRCLIB attachment, off by default, while preserving existing local and server lyrics. Automatic preparation checks device and server songs in small batches without requiring playback; visible server rows can also prepare server lyrics before listening. See [LRCLIB attachments](docs/lrclib.md). Optional on-device speech detection helps distinguish instrumental tracks during device scanning.
- **Mix your collections.** Open **AutoMix** in a playlist, album, artist, folder, Favorites or the queue. Enable automatic local crossfades, choose a smooth blend, gentle fade or direct switch, and edit the overlap, switch point and next song’s starting position for individual transitions. Cover art and artwork colors follow the blend. AutoMix starts off and does not run tempo or beat-matching analysis.
- **Play native Stem files.** Import `.stem.mp4` as music. Playback defaults to its original stereo master; **Now Playing → Options → Stems** exposes the four included parts with levels, Mute and Solo on the same playback timeline. Original server streams can use the same controls; a single-track transcode keeps ordinary playback. See [native Stems](docs/native-stems.md) for codec validation and component-mix limits.
- **Keep lyrics in view.** The optional line below Now Playing’s cover follows synchronized lyrics from local files, your server or saved attachments. Cover art keeps its full available portrait width whether that line is shown or hidden. Turn your phone sideways for landscape playback and full-screen lyrics. Lyrics widgets and lyrics Live Activities are no longer included.
- **Use animated covers.** Add a short square or portrait cover video in **About Song → Animated Artwork**. On compatible iOS versions, Medio supplies real animated artwork to Apple’s Now Playing presentation. **Settings → Playback & Appearance** controls animated artwork and each lyrics surface; saver mode and Reduce Motion retain still artwork.
- **Customize presentation.** Edit display metadata, artwork, and colors, and choose images from Photos or Files. Small browsing thumbnails fill their square frames, while the larger Now Playing cover keeps its original proportions. Choose which songs, albums, and artists show the audio spectrum under **Settings → Playback Indicators**. Visual overrides are stored by Medio separately from embedded media tags.
- **Search across your collection.** Find songs, albums, artists, metadata, and saved lyric text from the Search tab. Visible bubbles narrow results to the relevant content type, with Songs/Lyrics inside an album and All/Songs/Albums/Lyrics for an artist. Direct names rank first; metadata captions and lyric excerpts explain indirect matches. Select additional metadata filters beside Sort and remove them from their bubbles; typed titles such as “Slow” stay literal.
- **Connect your own music servers.** Add named OpenSubsonic-compatible servers under **Settings → Library & Lyrics → Device Library & External Servers**. Home uses the same List, Icons and Desktop Style views and icon size for device files and server folders; a single server music root opens directly. Library uses one Albums/Artists/Songs selector and continuous list or grid for every source, and shares album and artist pages with device music. Remote results load as you scroll. Server preparation imports scanned tags and automatically analyzes bounded temporary audio on the device; cached estimates support radio creation. Device copies are preferred for playback when the same recording is available locally. See [external servers](docs/external-servers.md) for setup, lyrics support and response-size limits.
- **Keep a listening history.** Local SQLite storage records playback activity for listening statistics and Medio ReCapped.

English, Czech, German, French, Canadian French (Québec), Bulgarian, and Slovak are included. Medio follows the device’s preferred supported language, with English as the fallback. **Settings → Language → App Language** opens iOS app settings for a per-app language choice. File names, music metadata, and lyrics retain their original language.

The interface uses native Liquid Glass on iOS 26, with compatible styling on earlier supported versions. Settings, Queue, Now Playing, and editing/detail tools open full screen above the four main tabs. Browsing folders, Favorites, albums, and artists stays within the selected tab, keeping all four page buttons available. Album headers load the original embedded artwork independently of the smaller thumbnail cache.

## Get started

1. Build and launch Medio using the instructions below.
2. Tap **Import Files** on an empty Home screen, open **Home → … → Import Files**, or add media to Medio's folder in the Files app. If part of an import fails, Medio lists the affected filenames and errors while keeping the successfully imported files.
3. Browse folders in Home, or use Library to browse the indexed songs, albums, and artists.
4. Tap a track to start playback and open Now Playing for playback controls and lyrics.
5. Configure priority folders, the Favorites priority switch, online access, and other preferences in **Home → … → Settings**. Tap an empty priority slot to configure it; long-press a populated card to edit its folder or background.

Medio recognizes common audio extensions such as MP3, M4A, AAC, WAV, AIFF, FLAC, and ALAC, as well as video extensions including MP4, M4V, and MOV. Recognition in the browser does not guarantee decoding: playback depends on AVFoundation support for the file's actual codec and container, and protected files may not play.

## Local storage and optional internet access

Your media, managed lyrics, settings, favorites, artwork overrides, and listening history live in the app's local storage. Medio does not require a streaming account to browse or play local media.

The **App Can Connect to the Internet** setting controls optional network features. Artist-picture lookup has its own switch and uses MusicBrainz and Wikimedia. New automatic image downloads require a public-domain or CC0 designation. Each process has a resettable HTTP byte counter. Files providers may handle their own downloads when you import a file. [Wikimedia Commons licensing](https://commons.wikimedia.org/wiki/Commons:Licensing)

For future app-owned network features, add an `OnlineFeature` case and route requests through `OnlineAccessStore.data(for:feature:using:)`. Settings automatically lists registered processes and counters under the same master switch. External Safari pages and system Files providers are outside this gate.

Storage, interaction, and internet diagnostics can be enabled separately in Settings for troubleshooting. Use this repository's **Issues** tab to report a bug. Review any diagnostics you copy before adding them to your report.

The privacy policy is also available in **Settings → Privacy & Internet → Privacy Policy**. [Medio Privacy Policy](PRIVACY.txt)

## Share audio through Safari

1. Connect the host iPhone and listening devices to the same trusted Wi-Fi network.
2. In **Settings → Local Audio Sharing**, enable **Share with Other Headphones or Speakers**.
3. Leave **Encrypt Connection (HTTPS)** off for HTTP with no certificate setup. Audio and the access code are unencrypted in this mode. For HTTPS, enable the switch and on each new listening device follow **Set Up Encryption**. Download the host's public certificate using its setup QR code, verify its SHA-256 fingerprint against the host, install the profile, and explicitly enable certificate trust in iOS Settings. [Apple explains manual certificate trust](https://support.apple.com/102390). Keep Medio open on the host while setting up the other device. Open the certificate URL in Safari itself, rather than a camera preview browser. If Safari reports a non-private connection on the join link, finish certificate setup and verify the fingerprint before retrying. Trust only a host you control; a root certificate grants trust to certificates that host signs. Remove the profile when no longer needed.
4. Scan the **join QR code** to open the selected HTTP or HTTPS player and fill in the session code, then tap **Listen**. Alternatively, enter the full displayed address (including its scheme and port) and code manually. Pair each receiving device with its own headphones or speaker.
5. Play local media in Medio. The live panel follows track changes, host seeking, and play/pause. It has no song scrubber or full-file player. If Safari suspends audio, tap **Listen** again.
6. Turn sharing off to end the session. Leaving Medio also ends it. Keep the host app open; automatic locking is disabled only while sharing is active.

With encryption enabled, audio, access codes, and playback state travel over TLS-protected HTTPS. A per-install certificate authority is stored in this device's Keychain; each session gets a short-lived certificate for its Wi-Fi address, a fresh access code, and an access token. In encrypted mode, the only plaintext HTTP endpoint serves the **public certificate**; it cannot serve audio, join requests, or playback metadata. The join code is in the QR link's fragment, which is removed after the page reads it. It is never sent in the initial page request. Keep the QR and join link private.

Sharing is local and independent of the internet switch. Its session counter includes application-level traffic for the player and certificate download, excluding TLS/network overhead. There is no cloud relay, third-party script, or analytics. Only the current eligible file is served; clients cannot browse the library or filesystem. Authorized listeners receive playable audio, so HTTPS does not prevent them from retaining a copy.

The receiver uses half-second PCM audio chunks, scheduled against the host timeline with network transit and browser output-latency estimates. The server allows a five-second recovery history and a small scheduling lookahead, not arbitrary access to the song. There is no full-file or byte-range endpoint. Host pause, seek, track changes and session shutdown invalidate the playback epoch. Pending state requests deliver updates immediately; a 650 ms stale-state watchdog clears scheduled audio if the host becomes unreachable. The browser retains only short scheduled buffers, never a complete downloadable song.

**Reduce Audio Bandwidth** switches the live stream to mono audio at up to 16 kHz, trading fidelity for lower bandwidth. Normal mode uses up to stereo 48 kHz PCM. Video files still require temporary extraction of their audio track; originals remain unchanged.

This aims for near-live synchronization, but exact acoustic timing is not guaranteed: network asymmetry, browser scheduling, host output and Bluetooth delays vary. Receiving devices must keep the page active. Guest networks may block peer connections. Local unprotected files must be readable by AVFoundation. The server does not remove DRM or capture other apps. Live-only delivery is not DRM and cannot stop an authorized listener from recording the sound. It does not determine copyright permission.

For the Czech/EU copyright assessment and the limits of personal copying, see [Audio sharing and copyright](docs/audio-sharing-copyright.md). Share only material for which you have the required rights; local Wi-Fi, encryption, and compression do not provide permission.

Medio requests local-network permission for this feature, following [Apple’s local-network privacy guidance](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy). The receiving browser requires a user tap to begin audible playback, as described in [Apple’s HTML audio guide](https://developer.apple.com/library/archive/documentation/AudioVideo/Conceptual/Using_HTML5_Audio_Video/AudioandVideoTagBasics/AudioandVideoTagBasics.html).

## Build and run

- **Deployment target:** iOS 15.5 or later.
- **Development tools:** Xcode with an iOS 26 or newer SDK, and Swift 6.
- **Project:** `Medio.xcodeproj`; scheme: `Medio`.

Open the project in Xcode, select the Medio scheme and a simulator, then run. For a physical device, set `DEVELOPMENT_TEAM` and `MEDIO_BUNDLE_ID` in `Configurations/Local.xcconfig`, which Git ignores. Set `MEDIO_APP_GROUP_ID` if your registered App Group differs from `group.<bundle-id>`. To update an existing installation and retain its local library, use the same signing team, bundle ID, and App Group as that installation.

For a distributed build using MusicBrainz or Wikimedia, set `MEDIO_SUPPORT_HOST_AND_PATH` to a public project contact page, such as `example.org/medio/support`. Medio adds the HTTPS scheme and includes the URL in the API user agent. [MusicBrainz rate limiting](https://musicbrainz.org/doc/MusicBrainz_API/Rate_Limiting) and [Wikimedia user-agent policy](https://foundation.wikimedia.org/wiki/Policy:Wikimedia_Foundation_User-Agent_Policy).

The first dependency resolution downloads the pinned VLCKit framework from VideoLAN. [VLCKit package and license](Vendor/VLCKit/README.md)

The app no longer embeds the lyrics widget extension. The legacy target and shared payload remain in the repository for compatibility tests.

```sh
xcodebuild build \
  -project Medio.xcodeproj \
  -scheme Medio \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO
```

For distribution through TestFlight or the App Store, review the privacy, rights, and signing steps for the build you plan to distribute. [Distribution checklist](docs/app-store-release.md)

## Tests

`Medio.xctestplan` includes unit and UI tests. Choose an installed simulator in Xcode, or replace the simulator name below with one from `xcrun simctl list devices available`:

```sh
xcodebuild test \
  -project Medio.xcodeproj \
  -scheme Medio \
  -testPlan Medio \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS="$PWD/Tests/Simulator.entitlements"
```

Simulator tests use local ad-hoc signing with test-only entitlements so Keychain and HTTPS tests run without an Apple signing certificate. Never apply `Tests/Simulator.entitlements` to device distribution builds.

`python3 Scripts/validate_localizations.py` checks completeness and formatting arguments in every translated locale; CI runs it before building. UI localization tests verify both the tab labels and the navigation titles.

Unit tests cover encrypted connections, certificate trust, QR joining, audio-only conversion, playback and queues, library indexing and filtering, persistence, file operations, lyrics, artwork, and system-picker coordination. UI tests exercise browsing, folder workflows, menus, playback screens, and priority-card behavior. The UI suite uses fixture media and resets its app data, so run it on a dedicated simulator.

GitHub Actions builds the app and runs both test targets using the [iOS CI workflow](.github/workflows/ci.yml).

## iPad workspace

The iPad visual layout uses artwork grids in Home and Library, separate Albums/Artists/Songs views, rounded sidebar selection, category cards in Settings, a centered glass mini-player, and a balanced standalone player with artwork-derived colors. Wider mini-players expose previous/next, shuffle, repeat, lyrics and queue; narrower windows retain secondary actions in More. Landscape playback scales and centers artwork with its controls, while respecting saved layouts that remove artwork. The sidebar and workspace layouts are iPad-specific. Shared album and artist pages use artwork headers, and iPhone uses the native collapsing tab-bar player on iOS 26 and later.

Medio is a universal iPhone/iPad app, with all four iPad orientations and resizable scene support. Layout follows the current window width, including when a window moves to an external display:

- At 700 points and wider, the iPad sidebar keeps Home, Library, Playground, Search, Favorites, Settings, and Player Window accessible. Narrow windows return to tab navigation and preserve each tab's navigation path.
- At 1050 points and wider, the queue button opens an editable queue beside the browser. In smaller windows it opens a separate panel.
- At 850 points and wider, Now Playing puts artwork and controls beside synchronized lyrics, or the queue when lyrics are unavailable. Each pane can scroll; smaller windows use the vertical layout.
- Settings and file details use iPad sheets. Native video playback retains its PiP controls and per-media automatic PiP preferences.
- Player Window opens an independent resizable scene on iPadOS 17 and later. It controls the same player as the library, including video, artwork, seeking, and transport. Closing a window does not stop audio. The system controls window placement; this is not an always-on-top overlay.
- Keyboard shortcuts: Command-1/2/3 for Home/Library/Playground, Command-F for Search, Command-comma for Settings, Command-Shift-Q for the queue, Command-Shift-P for Player Window, Command-Option-P for play/pause, and Command-left/right for previous/next. The player window also supports Space for play/pause. Navigation shortcuts are available in the sidebar layout.

Playback history and system Now Playing observers are shared across library windows to prevent duplicate listening records. Existing Files import/export, drag interactions, native context menus, and video PiP remain available. External-display placement, hardware keyboard behavior, and PiP transitions should also be checked on physical iPad hardware; simulator coverage alone does not verify every OS integration.

## Movie playback

Videos of 50 minutes or longer default to movie mode. About Movie/Song → Playback & Tracks → Is Movie can override that classification for any video or audio file, including clips under 20 minutes. Movies open the native Apple fullscreen player; shorter music videos retain their Now Playing layout.

- Use the Apple player’s track controls for embedded audio and captions, and its speed menu on iOS 16 and later.
- Import multiple audio tracks and SRT, VTT, or LRC caption files from About File. About File selects imported tracks or restores embedded tracks. Imports are copied into app storage; the original media file is never rewritten. External audio starts at video time zero and stops when that audio ends.
- Selected imported captions are composited into playback frames so the same captions can accompany PiP. About File also shows the assigned lyrics filename for audio files.
- Settings → Playback provides independent movie/audio forward and backward intervals (5, 10, 15, 30, or 60 seconds), plus separate automatic PiP switches for movies and music videos. Intervals affect Medio’s additional jump buttons and remote commands; Apple’s built-in player buttons retain their standard intervals.

Apple-compatible videos play from the original in the native player. MKV, AVI, FLV, WMV, MPEG and other containers use the bundled VideoLAN VLCKit decoder directly from the original local file or authenticated server stream. No conversion or full-file preparation step runs before playback. Native playback failures also fall back to direct decoding. Normal network buffering still applies. Settings → Storage → Video Playback Cache can remove copies left by older versions.

Movie details offer **Search Subtitles**. With Internet Access enabled, choose **Open SubDL**, enter a search on the website, and select a downloaded subtitle to attach. The embedded browser uses a temporary session. SubDL receives the information you enter and your connection information. Use **Import from Files** to attach a local subtitle. Medio accepts SRT, VTT, LRC, and ZIP files containing subtitles.

Auto-Synchronize Subtitles extracts a 55-second dialogue sample near the first subtitle and uses Apple on-device speech recognition in the selected spoken language. At least three distinct phrases must agree before applying a constant offset; confidence failures preserve timing. This does not repair drift or different cuts, and translated subtitles cannot reliably match speech. Manual Subtitle Delay remains available. Audio stays on-device; availability depends on installed speech support and permission.

Focused tests cover movie classification, independent skip intervals, timed caption parsing, actual rendered caption pixels, imported audio composition, unchanged source files, and preserved playback position/pause state. Compatibility fixtures decode actual frames from MKV, AVI, FLV, WMV and MPEG. Provider fixtures verify language grouping, authentication, internet gating and credential isolation on downloads; dialogue fixtures check conservative alignment. Simulator UI coverage checks the short-video override, subtitle search navigation and persistence after relaunch. Speech recognition quality, codec performance on full-length movies and automatic PiP transitions still need verification on a physical device.

## Project map

| Location | Purpose |
| --- | --- |
| `Sources/MedioApp.swift`, `RootView.swift`, `AppRouter.swift` | App entry, navigation, and presentation |
| `Sources/AppScreens.swift`, `AppPanels.swift`, `NowPlayingPanel.swift` | Browsing and playback screens |
| `Sources/DesignSystem.swift` | Shared artwork, controls, visualizers, and styling |
| `Sources/AppContainer.swift`, `Stores.swift`, `ViewModels.swift` | Dependencies and observable application state |
| `Sources/AudioPlaybackService.swift`, `NowPlaying.swift` | AVFoundation playback and system integration |
| `Sources/LocalAudioSharing.swift`, `SharingReceiverPage.swift`, `SharingSecurity.swift`, `SharingAudioPreparation.swift` | HTTPS sharing, QR joining, certificate identities, and audio-only conversion |
| `Resources/Localizable.xcstrings`, `InfoPlist.xcstrings` | Seven interface languages and localized network permission text |
| `Sources/MediaLibraryRepository.swift`, `BuildLibraryIndexUseCase.swift` | File scanning, caching, and library indexing |
| `Sources/FileLyricsRepository.swift`, `MissingLyricsService.swift` | Local lyrics and missing-lyrics detection |
| `Sources/SQLiteListeningHistoryRepository.swift` | Persistent listening history |
| `Tests/MedioTests`, `Tests/MedioUITests` | Unit and UI tests |
| `Resources` | App assets and configuration |

For a fuller product and architecture overview, start with the [Medio Atlas](Medio%20Notes/00%20Atlas/Medio%20Atlas.md).

## Repository workflow

`main` is the integration branch. Make each change on a short-lived feature or fix branch, open a pull request, and merge after review and passing CI. GitHub deletes merged branches automatically. A permanent `dev` branch is unnecessary unless the project later needs a separate release staging process.

Keep source, assets, shared Xcode configuration, the package lockfile, tests, and documentation in Git. Build output, signing credentials, Xcode user settings, and personal Obsidian settings stay local and are ignored. The `Medio Notes` Markdown files remain shared project documentation.

## Artwork pages and modern navigation

- On iPhone with iOS 26 or later, scrolling collapses the native tab bar and Now Playing accessory into one row. Older systems retain the existing mini-player.
- Albums use an edge-to-edge artwork header with Play, Shuffle, and Search. Artists use a bottom-aligned portrait, a color fade, a name/play row, and Top Songs. Saved artist portraits remain available with networking off.
- Missing artwork uses a compact header; missing credits are omitted. Movies explicitly tagged as movies omit artist subtitles. Radio follows Move in file menus.
- Settings → General → Appearance offers System, Light, and Dark. Settings → Playback → Skip Intervals includes Show Skip Buttons, off by default, for Medio’s backward/forward time-jump controls.
