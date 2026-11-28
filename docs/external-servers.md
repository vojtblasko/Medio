# Device library and external music servers

Open **Settings → Library & Lyrics → Device Library & External Servers**. Add each server yourself with an address and optional nickname. Medio includes no preset servers or server directory. This implementation supports **OpenSubsonic-compatible music servers**, including Navidrome; arbitrary websites, Jellyfin, SMB and WebDAV addresses do not implement this API.

Save as many server profiles as you need. Each has its own **Enable Server** and **Display in Library Tab** switches. Server content is excluded from the Library tab by default, so a large household catalog does not take over your personal library. Enabled servers remain available in Home and Search. Swipe a profile to delete it or tap it to edit its address, nickname, authentication and visibility. Removing a profile removes its saved login, not any files on the server.

**Use Device Library** controls whether device content appears in Home, Library and Search. It does not delete files. Enabled servers appear beside device files in Home; disabling device content hides those files and priority folders. Library merges device artists, albums and songs with the servers whose Display in Library Tab switch is enabled. It always uses the normal Library screen, with its existing list and gallery choices. If no sources qualify, it explains which settings to change.

## Connections

Enter the server's base URL, including any reverse-proxy prefix; a trailing `/rest` is also accepted. Choose username/password, an OpenSubsonic API key, or no login for a server that explicitly permits anonymous access. **Test Connection** tests the draft without saving it. Saving a profile does not require the server to be online.

Logins are stored in device-only Keychain items; profile JSON and queued song identities contain no authentication secrets. Password authentication uses the protocol's salted token mechanism. HTTPS is the default. HTTP requires explicitly enabling **Allow Unencrypted HTTP** for that profile; TLS certificate verification is not bypassed. The app's ATS setting permits user-configured HTTP servers, while Medio's URL builder rejects HTTP unless the profile allows it. Metadata requests do not forward authentication through cross-origin redirects, use persistent cookies or store authenticated responses in a URL cache.

The existing **Privacy & Internet** master switch applies to server requests too. The editor offers an explicit **Enable Internet Access** action when it is off. Turning access off stops active remote playback; local playback is unaffected. A disabled/removed profile cannot start a new stream.

## Music browsing

Home and server folders use one shared `FileDirectoryBrowser` implementation. Opening a server shows the directories and songs it supplies. When it has one music root, Medio opens that root’s contents directly; multiple music roots remain separate folders. The **List**, **Icons** and **Desktop Style** choices and icon-size setting apply to both device and server browsing. There is no separate Albums/Artists/Songs picker inside a server. Server folders are read-only; device file operations do not apply to them. Play and Shuffle queue the songs currently loaded in that folder.

Directory browsing uses original song `path` values when the server supplies them. Medio reads paged metadata to reconstruct the folder tree, preserving siblings such as `Music/` and `Spotdl/` and nesting each song under its actual parent. This also works with servers such as Navidrome whose directory endpoints simulate artist/album folders. Audio files remain on the server. Navidrome must expose real paths: enable **Report Real Path** for the Medio player in Navidrome’s Players settings (or the server’s `Subsonic.DefaultReportRealPath` default for new players), then refresh. When Navidrome hides real paths, Medio shows this requirement instead of pretending its generated artist/album paths are physical directories. Common absolute host-path prefixes are hidden from the browsing root. A sole configured music root opens in place. When paths are unavailable, genuine `getIndexes`/`getMusicDirectory` results remain available; an unsupported directory API falls back to playable song rows rather than inventing one-song album folders. The search field filters the current directory’s immediate entries. Use the Search tab for songs across the full catalog.

Library uses the same `LibraryScreen` for device-only, server-only and combined collections. One **Albums / Artists / Songs** selector works in both list and grid views. Device entries and loaded server entries appear together, alphabetically interleaved, in one continuous scrolling collection. Opening a remote album or artist uses the actual shared `AlbumPanel` or `ArtistPanel`, with the same headers and song rows as device collections. Remote identities retain their server ID so duplicate titles do not collide.

Light and dark appearances follow the app setting. Loading, empty folders and connection failures have explicit states. Scrolling near the loaded results requests the next batch automatically. Existing rows remain visible while more rows load; there are no manual page or page-jump controls.

## Large catalogs

- Library catalog requests and full-server song search use batches of 100. Lazy rows and grids append each batch as it comes into view. Loaded rows remain available while browsing, so memory grows with the browsed portion rather than allocating the whole catalog at launch. Remote records are never inserted into the full local filesystem `LibraryStore` or local search index.
- The original-path mirror requests up to 500 metadata records at a time, handles lower server page caps, stops on empty/repeated pages, and never downloads audio. The metadata tree is built off the UI actor and cached for five minutes, with at most three cached library scopes; pull-to-refresh invalidates it. Rendering still uses lazy display batches of 100. The initial mirror must read the catalog’s paths to discover every folder, so its metadata memory and initial loading time grow with the collection. Servers without paths retain size-bounded native directory requests.
- Folder filtering and catalog search have a short debounce. Replaced requests are canceled, and generation checks discard stale responses.
- Library fetches only the selected category, with independent batch cursors for each server. Each fetch requests up to 100 entries from each participating server; device results keep their existing continuous local collection. Up to three catalog requests run concurrently. Search or source changes reset cursors and cancel or discard replaced results; a failing server leaves device and other server results accessible. Duplicate IDs are not appended twice, and a server that repeats a batch cannot cause an endless append loop.
- Requests have timeouts, a 4 MiB metadata response ceiling, a 1 MiB lyrics response ceiling and a 2 MiB artwork ceiling, checked while receiving data. Oversized directory documents or catalogs that ignore pagination produce an error instead of an unbounded allocation.
- Cover artwork is requested only for visible/recent items and downsampled off the main thread into a 72-entry, 24 MiB memory cache. Grid covers request 640-pixel images and Now Playing requests 1024-pixel artwork rather than reusing a row thumbnail; requests are capped at 1536 pixels. Repeated requests for the same image share their work; there are at most three concurrent fetches, or one while saver/background policy applies. Disappearing cells cancel unneeded requests, and changing a server clears old work. Authenticated image responses are not persisted.
- Selecting a song in a server folder queues its currently loaded songs in server order. Playback uses authenticated HTTPS/HTTP AVPlayer assets, while persistent song IDs contain only the server and song identity. AVQueuePlayer prepares at most three items ahead. Buffering and stream failures are shown explicitly, and Play rebuilds a failed item for retry.

OpenSubsonic does not return a uniform exact total for catalog listing endpoints. The app does not invent a total. Catalog requests ask for one extra record to determine whether another batch is available, including when the final batch contains exactly 100 items. Directory batches use the bounded directory document instead. Catalog ordering and the cost of large offsets also depend on the server database and its indexes.

The protocol’s individual album/artist detail endpoints also return a whole detail document. The same response ceiling applies, and Medio appends rows from it as needed. Artist song batches use album song counts to skip unrelated albums and fetch the intersecting album documents. Missing counts or filtered searches may require earlier album documents; an individual batch stops at 128 album requests. Extremely large individual albums or artist discographies can hit these limits; full-server song search remains the paged alternative.

This version does not mirror the catalog for offline use or merge all remote artists into the local index. Local file editing and vocal preparation apply to device files. Streamed tracks can be favorited: their stable identity and display metadata are saved on the device without mirroring the server catalog or changing the server’s own starred state. Favorites use a Like icon by default, with Heart available in Playback settings. Server tracks have a separate information screen so they are not passed into filesystem editing operations.

## Song metadata and lyrics

Remote song preparation uses `getSong` to enrich the server’s scanned metadata, including available genres, BPM, ISRC, mood, track/disc numbers and duration. The normal authorized MusicBrainz lookup can supplement those tags. User overrides remain authoritative, and saved fields retain their source. Categories and artist associations use the server/song identity, so changing a cover does not lose user edits; older cover-dependent keys can migrate on lookup. Preparation also analyzes server audio on this device: it requests an authenticated MP3 stream at up to 128 kbps when the server supports transcoding, writes at most 64 MiB to a temporary file, and analyzes a maximum 30-second middle excerpt. The temporary file is removed after success, failure or cancellation. Servers that ignore transcoding can return their original format within that same transfer limit. Saved fingerprints avoid fetching unchanged songs again. No audio is uploaded. Spectrum decoding remains a device-file feature.

Visible server songs can prepare lyrics before playback. When background song analysis is enabled, those rows can also prepare metadata. Home, Library and shared album/artist rows use one visible-song pipeline with at most two preparations active at a time. Preparation is canceled when its view disappears, and recent attempts are throttled rather than repeated on every redraw. This work applies to the viewed portion of the catalog.

For a streamed song, lyric resolution checks explicit on-device associations and managed Lyrics-folder matches first. It then uses cached or fetched server lyrics through `getLyricsBySongId`, with legacy `getLyrics` as a fallback. Structured server timing and millisecond offsets become synchronized LRC text. Server lyric results are cached separately on the device. Saved LRCLIB attachments follow server lyrics; a new automatic LRCLIB request runs only when its setting is enabled. Automatic LRCLIB remains off by default, and existing local or server lyrics take priority. Server requests obey the internet switch and foreground/background restrictions.

On a general OpenSubsonic server, a remote Lyrics directory is available to Medio only through the server’s lyric API; the app does not crawl arbitrary server text files. The included Mac helper supplies those endpoints from matching sidecars or files inside the shared folder’s Lyrics directory. It supports LRC, TXT, SRT and VTT, matches song metadata or exact filenames, rejects ambiguous matches, and caps each file at 512 KiB. Hidden entries, symlinks and files outside the share are excluded. These server files remain unchanged.

## Verification and limits

Unit and UI fixtures generate only the requested rows from a simulated two-million-song catalog. They check continuous append, duplicate suppression, cancellation on search changes, single-root collapse, directory fallbacks, metadata preparation, lyric priority, source visibility and credential handling. Python integration tests exercise real helper directory and lyric endpoints. These verify client behavior and response bounds, not the performance of an unspecified two-million-song production server. A real configured server is still needed to verify its authentication, codec/streaming support, reverse-proxy setup, artwork and large-offset response times.

Protocol references: [authentication and errors](https://opensubsonic.netlify.app/docs/api-reference/), [music folders](https://opensubsonic.netlify.app/docs/endpoints/getmusicfolders/), [directory indexes](https://opensubsonic.netlify.app/docs/endpoints/getindexes/), [music directories](https://opensubsonic.netlify.app/docs/endpoints/getmusicdirectory/), [song metadata](https://opensubsonic.netlify.app/docs/endpoints/getsong/), [song lyrics](https://opensubsonic.netlify.app/docs/endpoints/getlyricsbysongid/), [legacy lyrics](https://opensubsonic.netlify.app/docs/endpoints/getlyrics/), [paged search](https://opensubsonic.netlify.app/docs/endpoints/search3/), [album lists](https://opensubsonic.netlify.app/docs/endpoints/getalbumlist2/), [streaming](https://opensubsonic.netlify.app/docs/endpoints/stream/).

## Temporary sharing from a Mac

For a small local test library, run this from the repository:

```sh
python3 Scripts/serve_music.py "$HOME/Documents/Music"
```

The helper requires Python 3.9 or later and `ffmpeg`/`ffprobe` on PATH. It prints the Mac's Wi-Fi URL, normally `http://<wifi-ip>:4533`, and a fresh key for the local session. In Medio, add the URL, choose **API Key**, enter the key, enable **Allow Unencrypted HTTP**, and use **Test Connection**. Use this mode on trusted Wi-Fi because HTTP leaves the key and media unencrypted. Enable Medio's Privacy & Internet master switch and grant local-network access if prompted.

Run `./Scripts/Share\ Music.command` from the checkout to start a foreground local server. Control-C or closing Terminal stops sharing.

This read-only test helper supplies `getMusicFolders`, `getIndexes` and `getMusicDirectory` using the shared folder's real directory hierarchy, plus `getSong`, `getLyricsBySongId`, `getLyrics`, album/artist listings, paged search, artwork and original-audio streaming. Streamed songs keep the same IDs when reached through directories or catalog search. It scans tags and lyric identities once on startup, reads matching lyric text on demand, and extracts cover art into a temporary directory removed on a normal stop. Restart it after changing music or lyrics. The server shares catalog metadata and media from the selected folder. Use `--allow-anonymous` only if anyone on the reachable network may access the selected library. The app plays original audio codecs supported by the device.

Use `--port 4534` if the default port is occupied, or `--bind <local-ip>` to select a different network interface. The URL can change when the Mac changes Wi-Fi networks. Integration checks: `python3 -m unittest discover -s Scripts/tests -v`.


## Host the Music folder over the internet with Cloudflare

Run this from the checkout to explicitly start a public tunnel:

```sh
python3 Scripts/serve_music.py "$HOME/Documents/Music" --cloudflared
```

The helper starts the origin on `127.0.0.1` and connects `cloudflared` to that exact HTTP address and port. Cloudflare handles requests to the public address. Only share files you have permission to distribute. The helper uses HTTP/2 by default and requires `cloudflared` (`brew install cloudflared`).

Wait for **PASTE INTO MEDIO** and use the public `https://…trycloudflare.com` address. Select **API Key** authentication and paste the separate **API KEY** printed in that Terminal. Leave **Allow Unencrypted HTTP** off. The key is required for metadata, lyrics, artwork and streaming. The helper keeps the tunnel key in `~/.local/share/medio-local-server/api-key`, readable only by your Mac user. `MEDIO_SERVER_API_KEY` overrides the key for the current invocation. `MEDIO_SERVER_STATE_DIR` selects a different state directory.

Keep that Terminal and the Mac running. Control-C, closing the hosting Terminal or a tunnel startup failure stops both processes. A quick tunnel gets a new public URL on restart; update the Medio profile accordingly. The helper is still read-only, streams original audio with byte-range seeking, and marks private media responses as non-cacheable.

For an existing named tunnel, start the origin with `--bind 127.0.0.1`, set `MEDIO_SERVER_API_KEY`, and point its service URL to `http://127.0.0.1:4533` (or the chosen port). The service URL is HTTP on loopback even though the public address is HTTPS. A browser-only Cloudflare Access sign-in or browser challenge cannot authenticate a native OpenSubsonic player; the API route must be reachable by the player and this helper’s API key.

A public **502** with `dial tcp 127.0.0.1:4533: connect: connection refused` means the tunnel cannot reach the origin. The old launcher bound Python only to the Wi-Fi IP while forwarding to localhost; `--cloudflared` removes that mismatch and waits until scanning has completed before launching the tunnel. See [Cloudflare’s origin troubleshooting](https://developers.cloudflare.com/tunnel/troubleshooting/) and [HTTP/HTTPS service URLs](https://developers.cloudflare.com/tunnel/troubleshooting/https-origins/).

## Device playback when a server disconnects

Library prefers device rows for duplicate recordings regardless of source arrival order. Playback also resolves a server-selected song to a readable matching device file before contacting the server. Matching uses normalized title/artist, compatible album and known duration (within two seconds); missing duration is not treated as zero. Different known album versions or substantially different durations do not silently substitute for one another. If no matching readable device file exists, ordinary server playback and its connection checks still apply.

Library does not place server-disconnection error banners above your device music. Library loading and refresh share one presentation across Home, Library and server browsers. Devices with less than 6 GB of RAM use an opaque full-screen loading view; more capable devices retain browsing with a compact progress notice. Pagination uses the same device-sensitive presentation. Other server-specific pages retain their connection diagnostics.


### Server diagnostics and media playback

About Server shows the configured host, port, connection/authentication method, library visibility, first and most recent successful connection from this device, and the software/API versions and folder names the server reports. Passwords, API keys and signed stream URLs are never displayed. Connection history starts when this version first observes a successful request; it does not invent earlier dates.

Video classification also uses MIME type and file extension when a server omits `isVideo`. Apple-compatible videos use native playback; other containers stream directly through the bundled VLCKit decoder, with native failure fallback. No full download, remux or transcode is required before playback. Manual offline downloads are separate, explicit user actions. Normal network buffering remains. Settings can remove old compatibility caches left by previous versions. The local sharing helper indexes MPEG, transport-stream, Windows Media, Flash, Ogg-video and 3GP extensions as well as MKV/MP4/MOV/WebM/AVI.

Device locations use `root/` for Documents. Server-reported file paths are displayed verbatim rather than passed to the device sandbox formatter. Radio measurements persist under stable audio identities: changes to a cover hint or editable descriptive tags do not invalidate audio analysis, completed candidates are skipped, and compatible older saved fingerprints are migrated without another decode.


### Download and scan progress

Explicit downloads stream to disk with a background fill behind the file, a received percentage, and measured transfer speed at the right. Progress updates are limited to four per second. When a response has no length and server metadata supplies no size, the UI shows received bytes instead of inventing a percentage. Completed files offer Remove Download, including while the server is offline; removal affects only the device copy. The manifest persists completed downloads, duplicate active requests are ignored, and late progress callbacks cannot restore a completed transfer.

Full-screen device-library scans receive live progress updates from LibraryStore and show percentage, file counts and the current phase. Preparing/indexing/finishing phases have their own descriptions. The compact notice on more capable devices omits percentage and scan details.
