# Native Stem files

Import a `.stem.mp4` through Files, or put it in Medio’s Documents folder. Medio treats a validated audio-only container as music, so it appears in Home, Library, playlists and audio queues without opening the movie player. The compatible `.stem.m4a` filename is also recognized.

Native Instruments’ Stem format contains a stereo master and four isolated stereo parts in one MP4. AAC and ALAC are the supported audio codecs. Names and colors can accompany the parts in a JSON `stem` box under `moov/udta`. See the [official format overview](https://www.stems-music.com/stems-is-for-developers/) and the [technical paper by the Native Instruments format authors](https://www.ismir2015.uma.es/LBD/LBD39.pdf).

## Playback and controls

Playback starts in **Original Mix**, using the first audio track as the mastered stereo version. The four component tracks are muted before the item enters the playback queue. The master and components are mutually exclusive, so the player does not accidentally sum the complete mix with its parts.

Open **Now Playing → Options → Stems**, or **About Song → Stems**, to switch to **Stems** and adjust the four parts. Each has a level slider, Mute and Solo controls, and its file-supplied name and color when available. Editing a part selects Stems mode. **Reset Levels** restores all four levels and clears Mute/Solo; **Original Mix** returns to the mastered track.

All five tracks reference the original file in one AVFoundation composition. They share the same playback clock, seek position and queue item. Changing levels updates the audio mix without rendering copies, replacing the logical queue or restarting the song. These mix settings remain in the running playback service; they are not written into the source file.

The component mix does not apply Native Instruments’ mastering compressor/limiter processing. Original Mix preserves the included mastered version. Components can therefore sound different from the master even with every level at 100%. The format authors explain the mastering stage in their [technical paper](https://www.ismir2015.uma.es/LBD/LBD39.pdf); Medio does not claim to reproduce that DSP chain.

Native files already contain isolated audio. They use these controls directly, without downloading a separation model or running Medio’s two-part vocal separation.

## Server playback

Remote catalog records whose path or suffix identifies a native Stem file carry that hint into the credential-free server/song identity. A server that streams the original five-track AAC/ALAC container can use the same player and controls. Server credentials are still obtained only when building the stream URL.

A server may transcode the file to a single stereo or mono mix. That stream remains playable as an ordinary mix, but it cannot expose the four parts. The Stems panel explains when isolated tracks are unavailable. The client does not reconstruct missing parts or download the whole server library.

## Validation and bounds

- Exactly five audio tracks, no video track, unique track IDs, stereo AAC/ALAC formats and aligned durations are required for native controls.
- The first audio stream is the master. The four following streams map to the four JSON entries in order; generic names and colors are used when a declared native file has no part labels.
- Local inspection seeks over audio payload boxes. It reads at most 1 MiB of box headers and metadata, limits the `stem` JSON to 256 KiB, and stops after 4,096 boxes. Malformed sizes, unsupported metadata versions and invalid part layouts are rejected.
- AVFoundation also checks the actual audio tracks before creating the controlled mix. If a declared Stem source cannot provide a valid native layout, playback uses only its first audio track when that can be opened safely; it never falls back to summing an unknown multitrack file.

The unit fixture is an original six-second file generated from five sine waves, not a commercial recording. Tests cover a real AAC container, part names/colors, music classification, audio queues, malformed layouts, JSON limits, sparse large media payloads, default master-only mixing, component gains and stable playback position. UI coverage imports that fixture into a test-only app session and opens the native controls.
