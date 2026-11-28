# Media analysis and movie playback

In **Settings → Library → Analyze All Media**, choose **On This Device**, **On the Internet**, or both. The internet choice is disabled while global internet access is off. Analysis processes one file at a time, pages through servers, reuses saved results, and can pause and resume. Local-only analysis does not contact servers. Per-song analysis and radio data use an indexed SQLite store with a bounded memory cache; older preferences migrate when read.

Movie information appears in **About Movie**. Internet matching uses an exact title and release year when available. Wikidata supplies release dates, country, directors, up to six cast members, genres and ratings when present. Missing information stays unknown. Confirmed display-title cleanup preserves original filenames and user edits.

In **Search Subtitles**, choose **Open SubDL** to browse its website. Enter your search and choose a download on SubDL, then select a subtitle file to attach in Medio. SubDL receives the information you enter and your connection information. **Import from Files** attaches a subtitle without opening SubDL. The preferred language under **Settings → Lyrics → Lyrics & Subtitle Language** also helps Medio match local subtitles.

Movie sidecar discovery recognizes release tags, language suffixes such as `.en`/`.eng`, and clean titles such as `Party Monster (2003).en.srt`. The bundled Mac server exposes matched captions and extra audio through authenticated, range-capable endpoints. Other servers need to expose tracks to make this possible. Audio and subtitle choices are available in **About Movie** and in the VLC fullscreen player's separate controls.

Both fullscreen players close with a downward swipe. The VLC player has an always-active video tap target to restore hidden controls, a thumb-free timeline, a speedometer button, and grouped audio/subtitle and PiP/AirPlay controls. Original video files play directly.

## Smaller installations

The **Medio Optimized** Xcode scheme runs the Release configuration. Release builds optimize for size and strip unused code; Debug builds include development overhead and simulator builds contain different codec architectures, so their sizes are not comparable to an iPhone installation.

Subtitle timing reuses the VLC decoder for a bounded audio excerpt. Swift Package Manager downloads the pinned decoder framework directly from VideoLAN. [VLCKit package and license](../Vendor/VLCKit/README.md)
