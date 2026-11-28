# AutoMix, live lyrics and artwork

AutoMix is off until enabled. Open a playlist, album, artist or folder and tap **AutoMix**, or use the queue’s AutoMix button. **Play Mix** starts that collection. The same options are available under **Settings → Playback & Appearance → AutoMix & Transitions**.

Choose **Smooth Blend** for equal-power overlap, **Gentle Fade** for a linear fade, or **Direct Switch** for a cut. **Blend Duration** controls overlap, **Start Before End** chooses when the next song begins, and **Next Song Start** skips part of its introduction. Open a pair under **Edit Transitions** to save a custom rule for those two songs. Shuffle uses that rule when the same ordered pair occurs. The overlap is limited by the time remaining after the switch point; short tracks can also shorten it. Turning AutoMix off preserves saved rules.

These are local audio crossfades and editable switch points; they do not time-stretch, match beats or analyze musical keys. Videos, prepared vocal mixes and Repeat One use ordinary playback. Pause freezes both players and the fade; seeking, skipping, queue edits, route changes and interruptions clear the outgoing tail. Only the transition runs a fade task, and it uses the media clock rather than wall time.

Cover artwork and the artwork-colored background blend together during AutoMix. Reduce Motion and saver mode avoid cover movement. A custom solid background remains the chosen color.

## Lyrics

Synchronized LRC/SRT lyrics drive the optional card under the cover, the **Medio Lyrics** widget and the lyrics Live Activity. Plain text lyrics remain readable without claiming synchronization. Tap a lyric card or widget to open full-screen lyrics. Landscape places the cover beside the lyrics and keeps playback controls available.

**Settings → Playback & Appearance → Lyrics** has separate switches for the under-cover preview and system Home/Lock Screen lyrics. Hiding the preview preserves the saved player layout. In **Customize Player**, the curved lower-right handles open the size menu for resizable controls.

The labeled **Translate** button opens lyric translation options. **Lyrics Translation → Show Translate Button** shows or hides it and remembers your choice. The **Display** picker separately chooses original lyrics, translation under the original, or translated lyrics only.

Lyrics widgets and lyrics Live Activities have been removed. Lyrics remain available below the cover, in full-screen lyrics, and in landscape playback. Display and translation preferences now have a dedicated Lyrics category in Settings.

Settings → Playback & Appearance → Lock Screen & Control Center controls system artwork. iOS owns cover expansion and the background blend. Disabling artwork also removes the Control Center thumbnail; imported animated artwork follows the same preference.

Lyrics stay on the device and in the app’s shared App Group container. No server or push service is required. The system presentation can vary by device, iOS version and refresh budget.

## Animated artwork

Open **About Song → Animated Artwork → Add Artwork Video** and choose a local movie from Files. Supported cover videos last 1–30 seconds, are square (1:1) or portrait (3:4), and are no larger than 100 MB. Medio copies the video into managed storage and extracts its first frame as a preview. Replacing or removing an association updates Now Playing; a still cover remains available.

**Use Animated Artwork** in Playback & Appearance controls `MPMediaItemAnimatedArtwork` delivery on supported iOS versions. Low Power Mode, Medio’s saver mode, Reduce Motion and thermal restrictions use still artwork. The system chooses where animated artwork is displayed. Physical iPhone checks are needed to assess its final system presentation.

The app and widget targets use the same App Group and development team. Device builds require matching App Group provisioning for both targets.

## Reference behavior

The transition controls take inspiration from [Apple Music’s song transitions](https://support.apple.com/guide/iphone/transition-songs-iphadf2fe1f4/ios) and [Spotify’s mixed playlists](https://support.spotify.com/article/mixed-playlists/). System integration follows Apple’s [animated artwork guidance](https://developer.apple.com/documentation/mediaplayer/providing-animated-artwork-for-media-items) and [WidgetKit update model](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date).


## Liquid motion and server movies (2026-11-01)

Liquid artwork uses the saved BPM for its pulse, saved energy for movement, and the live spectrum for changes in the color fields. It stops for pause, Reduce Motion, inactive scenes and power restrictions. A rendered iPhone Simulator test compares exposed background pixels two seconds apart and verifies movement.

Full-screen lyrics no longer place a material/shadow behind the top controls or fade the top of the lyrics.

The sharing helper scans video containers including MKV, marks actual video streams separately from embedded cover art, and keeps Stem MP4 classified as audio. Server directory browsing preserves video metadata into the playback queue. Movies stay out of music albums and radio pools. This exposes original video files; it does not transcode unsupported video codecs. Restart an existing helper process to rebuild its catalog.

CarPlay setup and its Apple signing requirement are documented in carplay.md.
