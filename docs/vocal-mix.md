# Vocals & Music

Now Playing → … → Vocals & Music → Prepare This Song. Independent 0–100% vocal and background-music sliders operate on two synchronized AVPlayer composition tracks. Presets offer vocals only and instrumental; Reset restores both to 100%. Settings → Playback & Appearance explains availability.

Medio's minimum is A12 Bionic (iPhone XS) or newer, including A12X/A12Z and later iPads, running iOS 17+. Older devices show an explanation that the processing wait would be too long. This is a product eligibility boundary, not an A12 performance benchmark; hardware testing is still needed for runtime and peak memory.

## Processing

A first-use download retrieves the FP16 HTDemucs Core ML conversion (approximately 245 MB) from https://huggingface.co/dexxdean/htdemucs-coreml at immutable revision `8b4d48132d579d5aa53fb0569de605c64318a2af`. All three package files are SHA-256 verified before compilation. CPU/GPU inference follows the conversion author's guidance; this graph is not ANE-safe. Source audio never leaves the device. Network access is needed only to install the model; cached models and prepared songs work offline.

AVAssetReader decodes/resamples to 44.1 kHz stereo on disk, then bounded ten-second windows are inferred with one-second overlap crossfades. The background stem is the original decoded mix minus the vocal estimate, so full levels reconstruct the original decoded mix. No source file is edited. Inference is serialized off the main actor, yielding between windows so cached-song handoffs do not wait behind a whole song. Accelerate vector operations assemble the residual backing track. Cancellation is checked between decode buffers and inference windows; a running Core ML prediction must finish before cancellation completes. Keep the app foregrounded during preparation.

Outputs are stored in Application Support/VocalMix, excluded from backup, keyed by source path/size/modification date and model revision. Cancellation preserves decoded audio and atomic model-window checkpoints, including overlap samples. A retry reconstructs the output from saved windows and infers only the remaining windows. Errors discard damaged work. After successful playback handoff, old stem caches are pruned to a 512 MiB budget, always retaining the current song even if it alone exceeds that budget. The installed model is retained. A changed playing item prevents stale preparation from replacing the queue. Completed cached stems reconnect automatically when the song becomes the current player item; vocal and music levels remain selected.

Settings → Performance → Prepare Vocals & Music While Idle is enabled by default. After 5 seconds without interaction, preparation prioritizes the currently playing song, then upcoming queue songs, even during playback. Adding a vocal/music control opts into the one-time model download if the model is missing; otherwise idle preparation only uses an installed model. It requires foreground activity, normal/fair thermal conditions, and Low Power Mode off. Ordinary taps leave active preparation running; foreground preparation, disabling the setting, Low Power Mode, or overheating cancel speculative work without losing completed chunks. The loaded model is reused across the bounded two-song batch and released afterwards. Current-song progress appears directly in the vocal/music controls. Uncached separation still requires the full song before handoff; chunk checkpoints reduce repeated work but do not provide a real-time streaming guarantee.

## Validation

- Hardware-boundary tests and real AVPlayer composition tests cover seek position, queue identity, per-track gain and stale-song protection.
- Playback rendering regressions verify clock/spectrum updates do not redraw the library.
- A local macOS smoke run used the actual pinned Core ML model on 21 seconds of 48 kHz mono audio, spanning three inference windows; checked resampled stereo output lengths and finite reconstruction. This validates the model path but is not a listening-quality or A12-device performance measurement.
- A cancellation/resume smoke check with the pinned model retained the first completed window, resumed the remaining two windows, and verified 21 seconds of stereo reconstruction against decoded input (maximum sample error below 0.000001). This was a macOS correctness check, not an iPhone 13 speed benchmark.
- Model and conversion licenses are included in ThirdPartyNotices.txt and the app's existing notices screen.
