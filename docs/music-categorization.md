# Music categorization and similar radio

Open **About Music → Categories & Tags**. Added data lives in Medio's app storage, keyed by a sandbox-relative file identity. Audio files are only read. The profile follows copies and moves made through the app's file service.

## Provenance

Every field retains independent **From File**, **You**, **Medio Estimate**, and **Online · MusicBrainz** values. The effective value prefers user input, then embedded metadata, then MusicBrainz, then estimates. Saved Details shows the retained values together as wrapping, source-colored groups: globe for online values, person for user values, document for embedded data and CPU for analysis. Removing a user override reveals the underlying value.

The metadata reader recognizes ISRC, BPM, key, genre, tags, mood and available numeric features. Existing library caches refresh to the new metadata version. File modifications invalidate saved online and analysis results; user values remain intact.

## Online lookup

With Internet Access, Background Song Analysis and Music Categories enabled, **Find ISRC, Genres & Tags Online** searches MusicBrainz by ISRC or by title and artist. Candidates are ranked by title, artist, duration, album and year. A unique high-confidence match is applied automatically; ambiguous versions still show a choice. Lookup follows recording, release, album-group and composition tags. Artist-style fallback is explicitly attributed when those sources lack genres. Album browsing is capped at 300 releases, with up to three matching release editions and two compositions inspected. Partial failures are reported and do not erase previously saved fields. Results go directly into Saved Details; there is no separate Latest Results section. Missing fields stay unknown. Requests use the existing permission gate, usage counter and shared rate limiter. The new recording category is shown separately in Privacy & Internet. MusicBrainz and Wikimedia artist artwork remain available.

Only the ISRC or title and artist are sent. Audio is not uploaded. This feature enriches metadata; it does not download music.

## On-device analysis

**Analyze Audio on This Device** reads at most a 30-second middle excerpt. It runs off the main thread and supports cancellation. Server IDs are resolved through the authenticated streaming API into a temporary local audio file, rather than opened as filesystem paths. The transfer is limited to 64 MiB; MP3 at 128 kbps is requested where supported. A saved offline download is reused when available, and temporary audio is removed afterward. Manual analysis, automatic server preparation, and the Categories panel share the same fingerprint so reopening the panel preserves completed estimates.

- Tempo: autocorrelation of the positive RMS onset envelope, restricted to 70–180 BPM. Half/double-tempo ambiguity is possible.
- Key: pitch-class profiles from windowed Goertzel energies, compared with major/minor templates. Low-confidence or ambiguous results remain unknown. Key does not reliably determine emotional mood.
- Energy: RMS loudness mapped to 0–100. This is a loudness proxy affected by mastering, not a measure of aggression.
- Danceability: rhythmic regularity proxy from the tempo analysis, not a trained danceability rating.
- Vocals: positive vocal/instrumental evidence from Apple's on-device Sound Analysis classifier. A lack of vocal detection is not treated as proof of instrumental music.
- Acousticness: low-confidence acoustic/electronic instrument-evidence ratio, emitted only when there is sufficient classifier evidence. It is not a calibrated probability of acoustic instrumentation.

These are explicitly marked estimates with method notes. They are not equivalent to a streaming platform's audio-feature models, and are not validated against a representative music benchmark. Unsupported formats, short excerpts, silence and ambiguous signals can leave fields unknown. Users can enter or correct every field.

## Radio

Create Similar Radio previews device and server tracks and explains the matching fields. Choose the features to use, save a named station recipe and play up to 50 tracks, beginning with the seed. Reopening Similar Radio on that song restores the recipe and recomputes its mix. Missing features never count as zero; no evidence produces no recommendation. This is a finite mix of your tracks, not an external radio broadcast or an endless recommendation service.

## Siri routing

Medio now registers `INPlayMediaIntent` and `INMediaCategoryMusic` and provides a UIApplicationDelegate media handler, in addition to App Shortcuts and the iOS 27 audio schemas. Generic music and explicit artist requests share the app's player. The default build uses empty entitlements so it can be signed by a Personal Team. App Intents and Shortcuts remain included. Standard SiriKit music routing requires a paid team and the optional configuration described in [Siri and iOS 27](siri-and-ios27.md).

References: [MusicBrainz API](https://musicbrainz.org/doc/MusicBrainz_API), [Apple Sound Analysis](https://developer.apple.com/documentation/soundanalysis/classifying-sounds-in-an-audio-file), [Siri media app selection](https://developer.apple.com/documentation/sirikit/improving-siri-media-interactions-and-app-selection).


## Automatic preparation and controls

Long-press a music file and choose **Create Radio Station**. Medio reads the selected file, saves embedded details and local measurements, automatically applies a clear MusicBrainz match when allowed, and saves a radio recipe. Ambiguous or unsupported measurements remain unknown. Radio compares all saved genre/tag sources together so personal additions do not hide online genres.

**Settings → Library → Background Song Analysis** processes the library serially while the app is active. The work uses a utility task and bounded excerpts, pauses when the app becomes inactive, and resumes using saved file fingerprints. It does not request indefinite execution while iOS suspends the app. Visible server tracks use the same preparation pipeline when internet access and background analysis are enabled. Radio also prepares up to 50 candidate recordings serially while its panel is open, prioritizing the seed’s server when applicable; results refresh as estimates arrive. Closing the panel cancels that pass. Radio results refresh as each profile is saved. Disabling analysis cancels the background pass and disables category lookup; existing details and explicit local analysis remain available.

**Settings → Privacy & Internet** has independent controls for Music Categories and combined Artist Information & Images. Both also require the master internet permission. Category permission additionally requires Background Song Analysis. Completed automatic online lookups are cached by file fingerprint; manual lookup remains available to refresh or resolve a recording.

## Playback presentation

Artwork views invalidate their visible image when a song changes. Artwork-derived backgrounds limit relative luminance for white text. Liquid Artwork moves cover-colored gradients according to saved tempo and energy estimates; it respects pause, Reduce Motion and Low Power Mode. No audio is uploaded for this effect. Lyrics hide past rows during automatic scrolling and reveal them during manual browsing. Commas insert a short visual highlight hold within the existing line timing; this is an approximation, not word-level alignment from audio.


## Artist countries and album information

Country is saved per normalized artist identity, inherited by that artist's songs, and available in local search and Siri music queries (for example, “play music from Czechia”). Search playback uses the result set. Online country values come from matched MusicBrainz artists; release distribution countries are shown separately in About Album. Personal country overrides take precedence in search while the original remains visible with a lock. The requested Palestine display/search alias covers `IL`/Israel and `PS`; raw provider country identifiers are preserved in storage.

Individual pencils open a one-field editor. Highlighted values retain their source symbol; read-only values include a lock and remain visible when a brighter personal override is present. Genre edits from About Music and Categories use the same saved user value.

**Collect Album Information Online** is off by default and also requires the master internet permission. Opening About Album can search MusicBrainz when enabled. Multiple matching editions require selection; the selected release is cached. Track totals use that release's media counts, separately from the number of local songs in this album. Composer/writer/vocal credits come from release, recording and linked-work relationships. Missing credits are left absent. The title uses About Album, About Single or About EP according to the matched release group. No audio is uploaded.

## Reload, drafts, and performance

- Help & Diagnostics → Reload Data runs one coalesced pass: refresh the library,
  organize and associate local lyrics, retry missing embedded covers, complete song
  analysis, and retry allowed MusicBrainz/Wikimedia work. It preserves feature gates
  and saved choices. Ambiguous album releases still need a choice in About Album.
  Album information lookup requests metadata and credits, never replacement covers.
- Categories & Tags and online album assignments are drafts until their parent panel
  closes. Delete Just-Assigned Data restores the prior online assignment. Category
  commits merge changed fields so concurrent background measurements survive.
- Identical library scans do not restart the analysis queue. Unchanged values do not
  publish storage revisions. Failed network requests are retried by Reload Data;
  incomplete lookups retain their pending state. Missing embedded artwork is retried
  after file invalidation or Reload Data, not on every cell appearance.
- Visible library artwork remains available in low-power mode. User-picked artwork is
  decoded when its override changes, not during every view update.
- Performance diagnostics are opt-in, retained locally in a bounded 300-entry log,
  and manually copied into a report. Samples include operation duration, peak resident
  memory, cumulative process CPU time, thermal state and pending work. They are not
  continuous frame-rate measurements or automatic crash uploads.
- Liquid backgrounds sample up to six distinct colors from the artwork and blend eight
  moving feathered regions. Tempo and energy affect motion; reduced motion and low-power
  settings pause animation. Palette colors retain the existing text-contrast limit.
