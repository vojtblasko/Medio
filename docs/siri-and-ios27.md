# Siri and iOS 27

Medio exposes local music through App Intents. iOS 27 uses Apple's audio schemas and MediaIntents queries; iOS 16 and later also have App Shortcuts. Existing remote playback controls remain available on iOS 15.5.

## Available actions

- Play imported songs, artists, albums, folders, favorites, genres, or decades.
- Search saved lyrics (including LRC/SRT text); music or lyrics absent from the library cannot be retrieved from a streaming catalog.
- Resume, pause, stop (pause and rewind), next, previous, seek, shuffle on/off, and repeat off/song/all.
- Identify the current title, artist, and album.
- Add the current song to favorites.
- Copy the current song into an existing library folder. Use its relative path when folder names repeat; the original file stays in place.
- iOS 27 audio intents also support inserting music next or at the end of the queue.

Try “Play music in Medio,” “Stop music in Medio,” “Who sings this song in Medio,” or “Add this song to my favorites in Medio.” Configure parameters in Shortcuts for explicit searches, lyrics-only searches, seek positions, and other playback actions. iOS 27's audio search interface accepts music requests such as an artist and album or “90s alternative.” Siri's interpretation and available languages depend on system settings; spoken requests still need a physical-device acceptance check.

## Data access

Siri actions use the same in-process player and local repositories as the app. They do not call Spotify, Apple Music, or AI services and do not fetch URLs supplied in a voice request. Artist pictures continue to use MusicBrainz and Wikimedia behind the existing internet setting. Siri itself follows the user's Apple/Siri privacy settings.

## Settings

Settings opens a category index with search. Search covers setting labels and relevant keywords, including MusicBrainz, Wikimedia, certificate, cache, favorites, and lyrics. Category pages use the app's existing navigation stack.

## Validation

Build with Xcode 27, keeping the iOS 15.5 deployment target. CI uses the `xcode-27` runner and one build-for-testing, then reuses its products for unit and UI tests. No GitHub run is needed for local verification.

Apple references: [audio search](https://developer.apple.com/documentation/mediaintents/responding-to-audio-search-and-playback-requests), [audio schemas](https://developer.apple.com/documentation/appintents/app-schema-domain-audio). Runner reference: [GitHub runner images](https://github.com/actions/runner-images).


## Personal Team signing

The default Debug and Release builds use `Resources/Medio.entitlements`, which contains no restricted capabilities. Personal Teams cannot provision Apple's Siri capability. App Intents, App Shortcuts and iOS 27 audio schemas remain compiled into the app, but the legacy SiriKit authorization button is hidden in this build. Use the Medio actions in Shortcuts; this does not promise that every standard Siri music phrase will route on a Personal Team installation.

For a paid Apple Developer Program team that supports Siri, opt in with:

```sh
xcodebuild -project Medio.xcodeproj -scheme Medio -xcconfig Configurations/SiriKit.xcconfig DEVELOPMENT_TEAM=YOUR_PAID_TEAM_ID -destination 'generic/platform=iOS' -allowProvisioningUpdates build
```

The optional configuration selects `Resources/Medio-Siri.entitlements` and enables the `MEDIO_SIRIKIT` compilation condition. It restores the Siri authorization controls and requires a provisioning profile containing `com.apple.developer.siri`. Do not select it with a Personal Team.

Apple references: [Siri capability configuration](https://developer.apple.com/documentation/xcode/configuring-siri-support), [supported iOS capabilities](https://developer.apple.com/help/account/reference/supported-capabilities-ios).
