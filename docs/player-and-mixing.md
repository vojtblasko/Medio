# Player controls, lyrics and transitions

Now Playing uses one continuous background. The dismiss grip shares a row with Close and Options. Normal controls use content-sized rows; only an overflowing or customized layout scrolls, and it does not bounce past its edges. Editing still uses the four-column placement grid. Hold the background to enter editing, or use Options → Customize Player. Activation gives haptic feedback when the app’s Haptic Feedback preference is enabled.

In portrait, cover art fills the available player width whether Short Lyrics is visible or hidden. Additional controls scroll below the cover instead of shrinking it. Long-press editing remains available while normal vertical scrolling stays enabled.

Long song titles scroll inside their available space. The label uses Core Animation, moves only when it overflows, and stops when it leaves the window or the scene becomes inactive. Reduce Motion and VoiceOver use a stationary label with the full title available to accessibility.

The playback position slider has a clear thumb while retaining drag and accessibility seeking. Native iOS tab accessories and the regular/compact mini players all show a small playback progress line.

## Lyrics

- **Short Lyrics** is a thin line directly under the artwork. The Lyrics Preview under Cover setting controls this line independently. It shows only the current timed cue, with a light typeface and a fade at its start and resolved end. Instrumental gaps are blank. SRT/TTML end times are respected; ordinary LRC uses the next start time or track duration.
- **Live Lyrics** is a separate 4-column × 2-row control available in Customize Player → Add a Control. It shows the current lyric and the upcoming line, plus loading/missing states. Turning off the thin line does not remove this control.
- Tapping either lyric presentation opens the existing full-screen lyrics page. The smaller Lyrics button also opens that page.

Device and streamed songs share lyric presentation and lookup. For server songs, Medio first checks explicit local lyric associations and matching files in the device’s Lyrics folder, then cached or fetched server lyrics, then saved LRCLIB attachments. A new automatic LRCLIB lookup requires its opt-in setting, which is off by default. Existing local and server lyrics take priority. Server lyrics can include synchronized line timestamps and offsets; those drive Short Lyrics, Live Lyrics and the full-screen page in the same way as local LRC.

Visible server song rows can prepare lyrics before playback. Supported server lyric endpoints are `getLyricsBySongId` and legacy `getLyrics`. The Mac helper resolves sidecars and matching LRC, TXT, SRT or VTT files inside its shared Lyrics folder through those endpoints. General servers must expose their lyric files through their own lyric API. See [external servers](external-servers.md) for priority, cache, network and response-size details.

When background song analysis is enabled, visible streamed songs can also import the server’s scanned genres, BPM, ISRC and other available metadata through `getSong`, followed by the normal authorized metadata lookup. This preserves user edits and does not open streamed URLs as local audio files or label server tags as local signal measurements. Browsing and collection screens prepare only viewed songs through a shared concurrency limit.

## Favorites

Settings → Playback → Now Playing Controls → Favorites Icon offers Like and Heart; Like is the default. Favorite folders and the player follow that choice. Siri’s shortcut metadata requires a compile-time icon and uses the default Like icon.

The favorite control is enabled for streamed music. Stable remote identities and the metadata for liked tracks are saved on the device, so they appear alongside device favorites without copying the server catalog or changing the server’s own starred state.

## Mix editing

Open AutoMix in an album, playlist, artist, folder or the current queue. The screen shows tracks in order, with a transition button between adjacent audio tracks. BPM and key appear only when already available in the track metadata.

Tap a transition for two real audio waveforms and their volume curves. Choose Auto or a blend preset, drag the blend-duration handle, or adjust Blend Duration, Start Before End and Next Song Start precisely with the sliders. Save applies the draft only to that ordered pair in that collection. Auto removes its custom override. A back gesture leaves the draft unapplied.

The preview pauses the main player without replacing its queue, plays the selected transition with two temporary local players, and stops on exit, Save, an inactive scene, resuming the main player or an explicit Stop. The collection play button follows actual playback state and resumes the same mix without resetting its seek position. Waveforms decode only the relevant first/last 90 seconds of the selected pair on a utility task, using a small PCM buffer and 720 peak values per track. Configuration screens do not subscribe to AutoMix’s per-frame progress updates.

During an actual mix, cover art dissolves with opacity and the background palette blends with it. Covers no longer slide or zoom. Existing equal-power, linear and direct-switch audio rules remain available.


## Lyrics motion and controls

Compact lyric previews share the expanded view’s directional spring transition. The preview card shows the lyric text without a “Live Lyrics” heading. Sung text has a clearer highlight over dimmed text, with a narrower progress edge and short cue-entry/exit fades. Reduce Motion and increased contrast retain readable text.

**Settings → Playback & Appearance → Lyrics → Keep Playback Controls in Full-Screen Lyrics** starts off and can also be changed from the lyrics Options menu. The expanded lyric viewport extends behind floating chrome; the visible header has a gradual fade and material blur. Hiding chrome removes the top fade and releases that space to the lyrics. The optional bottom transport is the only reserved lower fade.

The Now Playing progress track accepts taps anywhere as well as drags, including with its thumb hidden. Accessibility adjustments still seek in ten-second steps.


## Direct video playback and subtitle search

VLCKit handles original video containers that native Apple playback cannot open, including remote authenticated streams. Playback controls share the service queue, position, pause and seek state. Inline and full-screen video surfaces select a single drawable. VideoLAN's original iOS framework binaries are pinned by SHA-256 in Vendor/VLCKit/README.md; licenses are included in the app's notices. Native MP4/MOV playback retains Apple's player and Picture in Picture.

With Internet Access enabled, tap **Open SubDL** in Search Subtitles to visit its public website in a temporary browser session. Enter the search and select the download on the website, or use the system-browser link and import a saved subtitle. Web downloads and manual file imports support SRT, VTT, LRC, and bounded ZIP packs. Archive extraction creates only regular caption files in temporary app folders, validates checksums and sizes, and rejects traversal or unsupported compression. Attachment uses the existing track association and direct-video subtitle selection flow.
