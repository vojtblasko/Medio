# Visual language and interaction audit

Date: **2026-10-27**. Scope: Home, Library, device/server search, album and artist pages, Settings, context menus and playback entry points. The app was navigated through its actual simulator UI using XCUITest, with screenshots inspected alongside source and behavior tests. Coverage includes an iPhone 18 Pro and iPad Pro 13-inch (M5), iOS 27, light/dark appearances and maximum accessibility text. Deterministic device and server catalogs cover direct title matches, inherited metadata, lyric-only matches and missing results.

## Second-pass review

The app has a coherent foundation: native search and navigation, restrained glass controls, artwork-led collections, and consistent system typography. The remaining problems were primarily mismatches between the interface’s promise and the behavior behind it. A polished screenshot alone concealed these issues:

| Trigger | Problem | Change |
| --- | --- | --- |
| Search for a title such as “Slow” or “Instrumental” | Ordinary words silently became metadata filters and could hide the named song. | Typed words stay literal across search and collection browsers. Search Options explicitly selects metadata filters; removable bubbles show the active choices without replacing the query. Opposite filters replace each other. |
| Change from All/Lyrics to Songs | Global Songs could include lyric-only matches although album Songs did not; an excerpt from the last query could remain visible. | Songs uses song metadata. All and Lyrics can search saved lyric content; stale excerpts clear when the query, scope or filters change. |
| Combine a collection-name search with a metadata filter | Albums/artists with incomplete embedded song tags could disappear even though their name matched and they contained an eligible song. | Direct collection names remain eligible when a contained song passes the filter. Indirect song matches must satisfy the text and filter on the same song. |
| Search genre/year/credits inside an album or artist | Sighted users saw apparently unrelated song names; the match reason was available only through accessibility. | The same metadata explanation now appears beneath the row. |
| Search lyrics and find nothing | “No Lyrics Available” wrongly suggested the collection had no lyrics. | A nonempty unmatched query says “No Results”; the availability message remains for an empty Lyrics scope. |
| Artist → Albums → unmatched query | The result area could be blank; remote pagination could vanish with the last matching album. | Explicit empty/loading state, with remote loading able to continue through unmatched pages. |
| Open Home’s About Favorites menu | Its icon represented liking, while other About actions used information. | About Favorites consistently uses `info.circle`; Favorites content retains the configured favorite symbol. |
| Open lyric settings, a lyric-file detail, or an instrumental LRCLIB record | Related icons drifted, and instrumental preview text incorrectly said Plain Lyrics. | Lyric content uses `quote.bubble`; lyric files use orange `doc.text.fill`; instrumental records use `music.note` and the Instrumental label. |
| Increase text size in collection headers | One fixed horizontal action row could squeeze or crop labels. | Collection playback and artist actions stack at accessibility text sizes, with growing Play buttons. |
| Narrow the iPad workspace | Secondary player actions disappeared completely. | More retains hidden transport, shuffle/repeat, lyrics and queue actions as needed; visible controls still depend on the measured bar width. |
| Swipe the mini-player at a queue boundary with repeat enabled | Swipes could reject an operation accepted by the playback service. | Next respects repeat-one/repeat-all; Previous can restart the first song or wrap according to the service. |
| Open the player in iPad landscape | A small composition hugged the toolbar and left most of the lower screen empty. | Artwork grows within the available width/height; fitting content centers vertically and longer custom layouts scroll. |
| Remove Cover Art, then rotate | Landscape reintroduced artwork removed from the saved layout. | Both orientations honor the layout and center the remaining controls without a vacant artwork column. |
| Refine a query while the native search field is active | The system hides toolbar options, leaving metadata filters unreachable while typing. | A persistent filter control beside Sort opens the same filter choices without dismissing search. |
| Open the iPad player in the light appearance | Player Window inherited dark text while neighboring controls were white over the artwork background. | The action uses the same white foreground as the rest of the player toolbar. |

This follows Apple’s guidance to show search scope, keep result groups understandable, preserve functionality as windows resize, and adapt horizontal controls for larger text. It is an engineering/design assessment, not Apple approval. [Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields), [Layout](https://developer.apple.com/design/human-interface-guidelines/layout), [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars).

## Concrete problems addressed

| Finding | Resulting behavior | Main source |
| --- | --- | --- |
| Connecting a Library server forced every loaded result back to title-ascending order, despite checked sort choices. | Combined collections honor Name, Kind, Date Modified, Release Date, Size and direction using available fields. Unsupported all-missing choices are disabled. Unknown values remain after known values in either direction, in their existing order. | `Sources/AppScreens.swift` — `LibraryScreen`; `Sources/ExternalSourceViews.swift` — `LibraryDisplayOrdering` |
| A sort preference publishes before its stored property finishes changing. Reading the property directly could rebuild remote-only results with the previous choice. | The Library rebuild receives the published sort/direction tuple directly. | `LibraryScreen.rebuildRows` |
| Server Desktop Style exposed only Open, while List and Icons also exposed About Song. | Desktop now retains About Song, including access to metadata, lyrics and native Stem tools. | `ExternalServerBrowser.desktopContent` |
| The same settings/source actions used different symbols in different menus. | Manage Library Sources uses `externaldrive`; Server Settings uses `gearshape`; About actions use `info.circle`. | Browser, collection and player menus |
| Lyric files changed from a music-list symbol in List to a document symbol in Icons. | Both file presentations use an orange `doc.text.fill`. Showing lyrics remains a separate speech-bubble action. | `MediaItemRow`, `FileBrowserIconTile` |
| Compact legacy toolbar controls used a 36-point frame as their hit region. | The compact visual remains inside a 44-point hit region. Native browser menus already used 44-point controls. | `ToolbarGlassMenu`, `ToolbarGlassButton` |
| Icon-mode file labels used a fixed 15-point font. | They use semantic `.subheadline` sizing. The existing switch to List at accessibility text sizes remains in place. | `FileBrowserIconTile`, `FileDirectoryBrowser` |

Server metadata now preserves reported size, modification time, catalog creation time, extension, content type and song count. Catalog creation time is kept separate from modification time. Missing fields are not fabricated as zero-sized files or treated as an alphabetical implementation of another sort.

Search now ranks direct titles/names before indirect matches, shows matched metadata values or lyric excerpts, and labels collections that include matching songs. Play Results follows the visible song scope. Lyric caches invalidate after attachments arrive; cached server and LRCLIB text participates in batch search without an internet request. Native search suggestions previously covered results and intercepted filter taps; metadata filters now live in Search Options and are activated only by explicit selection. Selected filters appear as removable bubbles; Lyrics scope temporarily ignores them and searches literal lyric text. Artist Top Songs appears only when listening history supports it, removing an arbitrary first-five recommendation.

On iPad, the measured player width controls the action set: previous/play/next/queue at 600 points and shuffle/repeat/lyrics at 720 points. The 600-point threshold includes space for the More control. Narrower bars retain a readable song summary and a More menu for secondary controls; accessibility text uses two rows with additional actions in a menu.

## Flows and scope

- **Home:** device and server folders use the same browser and shared List/Icons/Desktop Style preferences. A single server music root opens directly. Real folders and catalog fallback folders preserve their navigation identity; local move/import operations remain specific to writable device content.
- **Library:** one category selector and list/grid implementation serves device-only, server-only and combined sources. Albums and artists open the shared collection panels. Sorting affects the currently loaded remote results; it is not a claim that every unseen server record has already been sorted locally.
- **Search:** the source selector identifies On This Device or a named server. It falls back to an available source if the selected source is disabled or removed. Device search exposes All, Songs, Albums, Artists and Lyrics, with Relevance/Title ordering. Server search offers only Songs, Albums and Artists supported by its catalog API; it does not advertise a server-wide lyric-content search.
- **Collection search:** album scope is Songs/Lyrics; artist scope is All/Songs/Albums/Lyrics. These searches stay within the current collection. Matching lyric text appears as a snippet. Result selection and Play Results use the visible song set, so playback respects the active scope.
- **Settings:** category navigation remains inside the presented Settings navigation stack. The root uses Close, nested pages use navigation Back, and forms use their existing Save/Cancel actions. These are different navigation roles, rather than symbols that need to be made identical.

Search scope is visible next to its results rather than hidden only in Options. This follows Apple’s guidance to identify what a search covers and to provide relevant scopes and understandable result groups. [Searching](https://developer.apple.com/design/human-interface-guidelines/searching), [Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields).

## Semantic icon matrix

| Meaning | Symbol | Usage rule |
| --- | --- | --- |
| Search | `magnifyingglass` | Find content or open a search; scoped content can add a text label. |
| Lyric file | `doc.text.fill`, orange | A file in the browser. It does not represent playback or a collection. |
| Show/search lyric content | `quote.bubble` | Lyrics page, lyric search scope or matching-line context. |
| About Song / Album / Artist | `info.circle` | Information about the selected item, with the item type in the label. |
| Manage Library Sources | `externaldrive` | The device/server source-management destination. |
| Server Settings | `gearshape` | Configuration action. The server itself can still use `server.rack` as a content/source identity. |
| Queue | `list.bullet` | Playback queue. Its Queue label distinguishes it from a browser’s List layout choice. |
| More options | `ellipsis` | A menu of actions; it is not an unlabeled substitute for a specific primary command. |

Consistency means keeping each action’s meaning stable, not giving every related feature the same pictogram. A lyric file and the action that displays lyrics are intentionally different. Standard symbols, matching text/icon weight and clear text labels support familiarity. [Icons](https://developer.apple.com/design/human-interface-guidelines/icons), [SF Symbols](https://developer.apple.com/design/human-interface-guidelines/sf-symbols), [Menus](https://developer.apple.com/design/human-interface-guidelines/menus).

## Accessibility and controls

Apple recommends a general 44 × 44-point button hit region. Its Accessibility table distinguishes the iOS/iPadOS **44-point default** from a **28-point minimum**; 44 points must not be described as a universal hard minimum. The toolbar changes follow the more comfortable default while preserving compact visuals. [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons), [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility).

Search chips expose text, selected traits and accessible identifiers; sort controls expose the selected value. At accessibility text sizes a labeled scope picker replaces the horizontally clipped chip strip; sort icons keep a comfortable fixed glyph within a 44-point target. Collection headers retain separate accessible child actions. Browser accessibility-size fallback uses a scalable list instead of forcing desktop positioning or a dense icon grid. Action labels remain necessary even where an icon looks familiar. Final VoiceOver, Full Keyboard Access and physical-device touch behavior still require hands-on checks; source inspection alone cannot certify them.

## Loading, cancellation and caches

Library and server search request small remote batches and append them as scrolling reaches the loaded content. Stable source/item IDs suppress duplicates. Search/source changes invalidate old generations, so an older response cannot replace newer scoped results. Lazy rows/grids avoid creating the entire remote catalog at launch; loaded rows can still accumulate during a long browsing session.

Directory documents have response-size limits because the protocol does not provide uniform filesystem paging. The path-derived compatibility index has a small timed cache and shares in-flight work; refresh invalidates it. This is distinct from downloading or mirroring all audio. Local lyric line indexes run reading/matching work away from the UI actor and reuse previously indexed text, with generation checks and lyric-change invalidation.

Visible server songs share two preparation slots. Waiting work remains cancellation-aware; once a lyric attachment starts, it can finish its save after the row disappears, using only the limited background execution time iOS grants. This does not schedule unrestricted background catalog crawling. Artwork decoding and memory caching remain separate from lyric persistence and metadata preparation.

## Remaining visual findings

- **Priority-card secondary text:** the standard-width iPhone Home capture truncates “Favorite songs” inside the two-column priority layout. The primary action stays readable. A further typography pass should compare a wrapping subtitle with the card-height and image-only preferences before changing the shared layout.
- **Metadata provenance density:** read-only values intentionally use an embedded-source document and lock, while user overrides have a separate source style. These are provenance symbols, not inconsistent navigation icons. Repetition makes About sections visually busy, and the embedded-value meaning is clearer to VoiceOver than to a sighted first-time user. A single visible source legend or simpler read-only rows merits a separate design decision.
- **Maximum-text empty search field:** the iOS 27 simulator does not show the native field’s placeholder in the unfocused maximum-text capture, despite the field retaining its accessible Search label and accepting input. The page title and scope remain clear. Confirm this on hardware before deciding whether to replace or constrain native search chrome.
- **Root-title scroll observation:** the final iPhone UI run reports SwiftUI’s “Multiple scroll views were found. Picking the first one to compare” warning. Search includes horizontal scope/filter strips as well as its result list. No test failed because of this warning, but root-title collapse should be checked against vertical result scrolling and its observer scoped more narrowly if needed.

The remaining native-field observation needs hardware confirmation. Screen-reader navigation, keyboard use, all window sizes and translated layouts also need device-level review before describing the app as fully HIG-compliant.

## Remaining limits

- Remote search covers one explicitly selected source at a time, not a simultaneous lyric-content search over every configured server.
- Album/artist lyric search depends on text available through the local lyric repository. Server-side lyric APIs do not automatically provide a searchable full-catalog text index. Saved server and LRCLIB attachments now participate without network requests. Collection searches cover loaded songs; further pages become searchable as loaded.
- Server ordering and metadata completeness depend on its API. Sort choices without a reported value remain unavailable, and client ordering describes loaded results rather than an unseen complete catalog.
- General servers may expose a virtual hierarchy. Directory response limits, authentication, codec support and network latency still apply.
- Native Stem controls require the original supported multitrack stream; a server transcode may expose only its master mix. Component playback does not reproduce Native Instruments’ mastering DSP.
- This audit does not establish App Store approval, Apple certification, complete HIG compliance or complete accessibility conformance. It records specific fixes and verifiable behavior.

## Initial verification baseline

- Simulator build for testing: **passed** with the app and UI/unit-test targets.
- Full unit suite: **404 tests passed**, including six combined-source ordering cases, five scope/ranking/playback/cache cases and three offline lyric attachment search cases.
- **11 distinct UI scenarios passed across the audit runs:** Home → Settings/folder/player; saved playlist and bookmark; full player → lyrics → dismissal/rotation; global scoped search and result reasons; album/artist contextual search; dark maximum-text search; device/server source switching and shared collection navigation; iPad transport/shuffle/repeat/lyrics/queue; iPad maximum-text player; iPad sidebar/gallery/Settings/player window; Library grid persistence and playback.
- Localization validation: **974 strings**, all six translated locales passed.
- Source parsing and `git diff --check`: **passed**.

Screen review confirmed consistent collection artwork and semantic symbols, visible source/scope selection, readable filter controls at maximum text, no overlap between the iPad accessible summary and transport row, and 44-point targets for the added player actions. Lazy rendering and background filtering/cancellation were inspected; no claim is made about frame-rate performance for every real-world catalog or server.

Local screenshot evidence is saved under the ignored `build/visual-audit/` directory:

- [Search result explanations](../build/visual-audit/search-reasons.png), [literal lyric excerpts](../build/visual-audit/search-lyrics.png), [recognized metadata filter](../build/visual-audit/search-active-filter.png).
- [Named server search](../build/visual-audit/server-search.png), [shared server album page](../build/visual-audit/server-album.png).
- [iPad landscape gallery](../build/visual-audit/ipad-gallery-landscape.png), [iPad landscape player](../build/visual-audit/ipad-player-landscape.png).
- [Expanded iPad player](../build/visual-audit/ipad-player.png), [maximum-text iPad player](../build/visual-audit/ipad-player-accessibility.png), [large-text search](../build/visual-audit/large-text-search.png).

The UI walkthrough uses deterministic local media and server fixtures. Real-server latency, a physical-device accessibility review and complete language-layout coverage remain separate validation tasks.

The independent-window test was repeated from a fresh simulator install: iPadOS restores the previously opened player scene across relaunches, which can put a later test in the secondary scene. The fresh main-workspace run passed; full-screen captures are used for landscape evidence to avoid app-screenshot coordinate offsets.

## Second-pass validation

- The app and test targets build successfully with Xcode 27.1 and the iOS Simulator SDK.
- The complete unit suite passes: **409 tests, zero failures**. New regressions cover literal filter words, explicit text-plus-filter combinations, Songs versus lyric content, and direct collection names with incomplete embedded tags. A concurrent run had a WebKit audio-receiver timeout; rerunning the complete suite in isolation passed.
- **14 device/scenario combinations passed across the completed and focused repair runs:** nine on iPhone 18 Pro, four on iPad Pro 13-inch (M5), and one on iPad mini (A17 Pro), all running iOS 27. These cover Home → Settings/folder/player, Library grid persistence, saved playlist creation, full player/lyrics/editing, rotation without artwork, global scopes/filter selection/removal, album/artist search and empty states, large-text dark search, device/server routes, tablet transport/queue/lyrics, maximum-text tablet controls, balanced landscape playback, and narrow-window overflow. The final four-case iPhone rerun and focused iPad repair runs have no failures.
- Localization validation passes for **975 interface strings** in all six translated locales. These changes reuse existing translated labels.
- `git diff --check` passes. Existing working-tree edits were preserved.

The desktop UI connector could not access the Xcode simulator application in this environment. Screen navigation is therefore exercised through the project’s XCUITest tapping, typing, scrolling and rotation flows, with full-screen screenshot attachments reviewed separately. This is simulator evidence, not a physical touch or screen-reader review.

Reviewed second-pass evidence:

- [Global search scopes](../build/visual-audit/second-pass/search-scopes.png), [explicit removable filters](../build/visual-audit/second-pass/search-filters.png), [match explanations](../build/visual-audit/second-pass/search-reasons.png), [large-text scope menu](../build/visual-audit/second-pass/search-large-text.png).
- [Album scopes](../build/visual-audit/second-pass/album-scopes.png), [album metadata match reason](../build/visual-audit/second-pass/album-match-reason.png), [artist empty results](../build/visual-audit/second-pass/artist-empty-results.png).
- [iPad landscape player](../build/visual-audit/second-pass/ipad-landscape.png), [narrow iPad title](../build/visual-audit/second-pass/ipad-narrow-player.png), [secondary playback actions](../build/visual-audit/second-pass/ipad-player-options.png), [removed artwork after rotation](../build/visual-audit/second-pass/iphone-without-artwork.png).
- [Home](../build/visual-audit/second-pass/home.png), [Settings](../build/visual-audit/second-pass/settings.png).


## 2026-10-30 consistency follow-up

- Removed the embedded lyrics widget extension and stopped its publisher. Lyrics remain inside the player.
- Settings now separates Lyrics from Library; Storage owns device-library and server configuration.
- Matching albums, artists and recordings share source-independent identities. Shared collection pages combine matching server tracks with device tracks and prefer the device recording when both are present. Queries remain bounded and cancellable.
- Removed the server-only plain-text artist branch in Now Playing. Every artist uses a button leading to the shared collection page, including servers excluded from the Library tab.
- Save, Mix, Shuffle and Play use one adaptive header component. Save/Mix labels stay visible. The Library picker is pinned above a plain list.
- Radio uses server recommendations, a varied candidate pool and tag/artist evidence. Empty matches cannot silently create a one-song playlist. Each suggestion displays its artist, album and matching reasons.
- System artwork has a separate preference in Playback settings. iOS owns expansion and the background blend; disabling system artwork also hides Control Center artwork. Physical Lock Screen presentation remains a device check.

Validation: 413 app unit tests, 18 hosting-helper tests, six iPhone Simulator UI flows across the targeted runs, and all 989 interface strings in six translated locales. Reviewed screenshots of the shared artist/album pages, radio matches, Library and Settings. The server radio fixture produced 47 matches and its Now Playing artist button reached the shared artist page.
