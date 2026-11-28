---
type: feature
status: active
tags:
  - medio
  - feature
  - search
aliases:
  - Search Experience
  - Library Search
---

# Search

The Search tab covers songs, albums, artists, metadata, and saved lyric text for one selected device/server source. Home and folder browsers provide contextual file/folder search. The library text index supports metadata matching, while the lyrics repository supplies saved lyric content.

## Search Inputs

- `LibrarySearchTextIndex` from [[Library Indexing]].
- Song, album, artist, and file metadata from [[Metadata and Artwork]].
- Batch lyric text from [[Lyrics System]].
- Current library state from [[State Stores]].

## Search Results

Search can surface:

- songs
- albums
- artists
- lyric matches

Global device search offers All, Songs, Albums, Artists, and Lyrics. Albums offer Songs/Lyrics; artists offer All/Songs/Albums/Lyrics. Server catalog search offers its supported Songs/Albums/Artists categories. Contextual collection searches remain within the current collection and its loaded songs.

Typed words remain literal, including titles such as “Slow.” Metadata filters are explicit choices in the visible filter menu and Search Options; active choices appear as removable bubbles. Direct names rank before indirect matches, with visible metadata captions or lyric excerpts explaining the result. Songs excludes lyric-only matches. Play Results uses only the visible songs in the active scope and ordering.

## Performance Notes

The lyrics repository exposes a batch search capability so the app does not do expensive per-song lyrics association work while filtering thousands of tracks.

## Source

- `Sources/ViewModels.swift`
- `Sources/AppScreens.swift`
- `Sources/AppInfrastructure.swift`
- `Sources/FileLyricsRepository.swift`

