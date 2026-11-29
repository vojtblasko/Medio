import XCTest
import UIKit

@MainActor
final class MedioUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func wait(_ element: XCUIElement, timeout: TimeInterval = 5.0, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), file: file, line: line)
    }

    private func goBack(_ app: XCUIApplication, to previousTitle: String) {
        // UIKit's private BackButton identifier is absent on some iOS versions.
        // Scope the public previous-screen label to navigation bars to avoid tabs.
        let button = app.navigationBars.buttons.matching(
            NSPredicate(format: "identifier == %@ OR label == %@", "BackButton", previousTitle)
        ).firstMatch
        if button.exists { button.tap() }
        else {
            let close = app.buttons["sheet_close"]
            wait(close)
            XCTAssertTrue(close.isHittable)
            close.tap()
        }
    }

    private func tapVisibleButton(_ app: XCUIApplication, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let matches = app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label))
        guard let button = matches.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
            XCTFail("No visible button: \(label)", file: file, line: line)
            return
        }
        button.tap()
    }

    private func makeApp(reset: Bool = true, arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-medioUITestMode"] + (reset ? ["-medioUITestReset"] : []) + arguments
        app.launchEnvironment["UITEST_DISABLE_ANIMATIONS"] = "1"
        return app
    }

    private func scrollPlayer(_ app: XCUIApplication, up: Bool) {
        if !up && !app.buttons["player_add_control"].exists {
            let cover = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
            let handle = app.descendants(matching: .any)["now_playing_dismiss_handle"].firstMatch
            if cover.exists && handle.exists && cover.frame.minY > handle.frame.maxY + 8 { return }
        }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: up ? 0.75 : 0.2))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: up ? 0.2 : 0.75))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    func testVisualAuditSearchScopesExplainAndLimitResults() {
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioInitialTab", "search", "-AppleLanguages", "(en)"])
        app.launch()
        let search = app.searchFields.firstMatch
        wait(search, timeout: 15)
        wait(app.buttons["search_scope_all"])
        captureRemoteScreen("Audit — search catalog and visible scopes")
        search.tap(); search.typeText("moon")
        wait(app.buttons["Moonlight"])
        app.buttons["search_scope_albums"].tap()
        wait(app.staticTexts["Includes matching songs"].firstMatch)
        captureRemoteScreen("Audit — search match reasons")
        app.buttons["search_scope_artists"].tap()
        wait(app.buttons["Moon Atlas"])
        XCTAssertFalse(app.buttons["search_play_results"].exists)
        XCTAssertFalse(app.buttons["Moonlight"].exists)
        app.buttons["search_scope_lyrics"].tap()
        wait(app.buttons["First Light"])
        XCTAssertFalse(app.buttons["Moon Atlas"].exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "We follow the moon")).firstMatch.exists)
        captureRemoteScreen("Audit — lyric-only matches with excerpts")
        app.buttons["First Light"].tap()
        wait(app.buttons["Now Playing"])
        app.buttons["search_scope_songs"].tap()
        XCTAssertFalse(app.buttons["First Light"].exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "We follow the moon")).firstMatch.exists)
        let clear = app.searchFields.firstMatch.buttons["Clear text"]
        if clear.exists { clear.tap() }
        search.tap(); search.typeText("slow")
        wait(app.staticTexts["No Results"])
        XCTAssertFalse(app.buttons["search_remove_filter_slow"].exists)
        app.buttons["search_metadata_filters"].tap()
        app.buttons["search_filter_slow"].tap()
        wait(app.buttons["search_remove_filter_slow"])
        captureRemoteScreen("Audit — explicitly selected removable metadata filter")
        app.buttons["search_remove_filter_slow"].tap()
        XCTAssertFalse(app.buttons["search_remove_filter_slow"].exists)
    }

    func testVisualAuditAlbumAndArtistContextualSearch() {
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioInitialTab", "library", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["Night Drive"], timeout: 15); app.buttons["Night Drive"].tap()
        wait(app.buttons["Album Options"])
        wait(app.buttons["search_scope_songs"])
        XCTAssertFalse(app.buttons["search_scope_artists"].exists)
        XCTAssertFalse(app.buttons["search_scope_albums"].exists)
        captureRemoteScreen("Audit — album identity and contextual filters")
        let lyricsScope = app.buttons["search_scope_lyrics"]
        wait(lyricsScope); lyricsScope.tap()
        let search = app.textFields["album_collection_search"]
        wait(search); search.tap(); search.typeText("moon\n")
        let result = app.buttons["First Light"]
        for _ in 0..<5 where !result.isHittable { app.swipeUp() }
        wait(result)
        captureRemoteScreen("Audit — album lyric search")
        let songsScope = app.buttons["search_scope_songs"]
        wait(songsScope); songsScope.tap()
        app.buttons["collection_clear_search"].tap()
        search.tap(); search.typeText("Electronic\n")
        let genreReason = app.staticTexts["Genre: Electronic"].firstMatch
        for _ in 0..<5 where !genreReason.isHittable { app.swipeUp() }
        wait(genreReason)
        captureRemoteScreen("Audit — album explains metadata-only song matches")
        goBack(app, to: "Library")
        app.segmentedControls["library_category_picker"].buttons["Artists"].tap()
        wait(app.buttons["Mara Ellis"]); app.buttons["Mara Ellis"].tap()
        wait(app.buttons["Artist Options"])
        XCTAssertTrue(app.buttons["search_scope_albums"].exists)
        XCTAssertFalse(app.buttons["search_scope_artists"].exists)
        app.buttons["search_scope_albums"].tap()
        wait(app.buttons["Night Drive"])
        XCTAssertFalse(app.buttons["Moonlight"].exists)
        captureRemoteScreen("Audit — artist discography scope")
        let artistSearch = app.textFields["artist_collection_search"]
        wait(artistSearch); artistSearch.tap(); artistSearch.typeText("no-such-album\n")
        wait(app.staticTexts["No Results"])
        captureRemoteScreen("Audit — artist album scope explains an empty result")
    }

    func testVisualAuditTabletPlaybackActions() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Tablet layout") }
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioStartFirstPlayable", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["mini_player_play_pause"], timeout: 15)
        let previous = app.buttons["mini_player_previous"], next = app.buttons["mini_player_next"]
        wait(previous); wait(next); wait(app.buttons["mini_player_queue"])
        for button in [previous, next, app.buttons["mini_player_play_pause"], app.buttons["mini_player_queue"]] {
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        }
        captureRemoteScreen("Audit — iPad expanded player and home")
        let shuffle = app.buttons["mini_player_shuffle"], repeatButton = app.buttons["mini_player_repeat"]
        if shuffle.exists {
            shuffle.tap()
            let shuffled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "On"), object: shuffle)
            XCTAssertEqual(XCTWaiter.wait(for: [shuffled], timeout: 5), .completed)
            shuffle.tap()
            repeatButton.tap()
            let repeating = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Repeat One"), object: repeatButton)
            XCTAssertEqual(XCTWaiter.wait(for: [repeating], timeout: 5), .completed)
            repeatButton.tap(); repeatButton.tap()
            app.buttons["mini_player_lyrics"].tap()
            wait(app.buttons["lyrics_close"])
            captureRemoteScreen("Audit — iPad lyrics opened from expanded player")
            app.buttons["lyrics_close"].tap()
        }
        next.tap()
        app.buttons["mini_player_queue"].tap()
        wait(app.navigationBars["Queue"])
        captureRemoteScreen("Audit — iPad queue navigation")
    }

    func testVisualAuditTabletLandscapePlayerBalancesArtworkAndControls() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Tablet layout") }
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-AppleLanguages", "(en)"])
        app.launch()
        let artwork = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(artwork, timeout: 15)
        let play = app.buttons["now_playing_playPause"]
        wait(play)
        XCTAssertTrue(play.isHittable)
        XCTAssertGreaterThan(artwork.frame.width, 340)
        XCTAssertGreaterThan(artwork.frame.minY, 100, "Landscape content should use the viewport instead of hugging the toolbar")
        XCTAssertLessThan(artwork.frame.maxY, app.frame.maxY - 24)
        captureRemoteScreen("Audit — balanced iPad landscape player")
    }

    func testVisualAuditNarrowTabletPlayerRetainsSecondaryActions() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Tablet layout") }
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioStartFirstPlayable", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["ipad_queue_toggle"], timeout: 15)
        app.buttons["ipad_queue_toggle"].tap()
        wait(app.descendants(matching: .any)["ipad_queue_column"].firstMatch)
        let options = app.buttons["mini_player_options"]
        guard options.waitForExistence(timeout: 5) else { throw XCTSkip("Requires a narrower iPad such as iPad mini") }
        XCTAssertGreaterThanOrEqual(options.frame.width, 44)
        let summary = app.buttons["mini_player_glass"]
        XCTAssertTrue(summary.isHittable)
        XCTAssertGreaterThanOrEqual(summary.frame.width, 150)
        XCTAssertLessThanOrEqual(summary.frame.maxX, app.buttons["mini_player_play_pause"].frame.minX + 2)
        XCTAssertLessThan(options.frame.maxX, app.descendants(matching: .any)["ipad_queue_column"].firstMatch.frame.minX)
        captureRemoteScreen("Audit — narrow iPad player retains a readable song title")
        options.tap()
        wait(app.buttons["Shuffle Off"])
        wait(app.buttons["Repeat Off"])
        wait(app.buttons["Lyrics"])
        captureRemoteScreen("Audit — narrow iPad player keeps secondary controls in More")
        app.buttons["Lyrics"].tap()
        wait(app.buttons["lyrics_close"])
    }

    func testVisualAuditTabletAccessiblePlayerKeepsActionsSeparate() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Tablet layout") }
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioStartFirstPlayable", "-medio.appearance", "dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL", "-AppleLanguages", "(en)"])
        app.launch()
        let summary = app.buttons["mini_player_glass"], play = app.buttons["mini_player_play_pause"]
        wait(summary, timeout: 15); wait(play)
        XCTAssertLessThanOrEqual(summary.frame.maxY, play.frame.minY + 2)
        for id in ["mini_player_previous", "mini_player_next", "mini_player_lyrics", "mini_player_queue"] {
            let button = app.buttons[id]; wait(button)
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
        }
        captureRemoteScreen("Audit — iPad largest text player with two action rows")
    }

    func testVisualAuditDarkSearchAndAccessibleScopes() {
        let app = makeApp(arguments: ["-medioUITestVisualAudit", "-medioInitialTab", "search", "-AppleLanguages", "(en)", "-medio.appearance", "dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        app.launch()
        wait(app.buttons["search_scope_menu"], timeout: 15)
        XCTAssertGreaterThanOrEqual(app.buttons["search_scope_menu"].frame.height, 44)
        captureRemoteScreen("Audit — largest text search scopes")
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("moon")
        wait(app.buttons["Moonlight"])
        captureRemoteScreen("Audit — largest text matching results")
    }

    func testVisualAuditServerSearchKeepsExplicitSourceAndCollectionRoutes() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let setup = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        setup.launch(); addExternalFixtureServer(setup, deviceEnabled: true, includeInLibrary: true); setup.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "search"] + fixture)
        app.launch()
        wait(app.buttons["search_source_device"], timeout: 15)
        wait(app.buttons["search_scope_all"])
        let server = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search_source_server_")).firstMatch
        wait(server); server.tap()
        wait(app.buttons["search_scope_albums"])
        XCTAssertFalse(app.buttons["search_scope_lyrics"].exists)
        app.buttons["search_scope_albums"].tap()
        let album = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_album/")).firstMatch
        wait(album, timeout: 15)
        captureRemoteScreen("Audit — server search with explicit source and album scope")
        album.tap()
        wait(app.buttons["Album Options"], timeout: 15)
        XCTAssertTrue(app.buttons["search_scope_lyrics"].exists)
        captureRemoteScreen("Audit — server search opens shared album page")
        goBack(app, to: "Search")
        app.buttons["search_scope_artists"].tap()
        let artist = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_artist/")).firstMatch
        wait(artist, timeout: 15); artist.tap()
        wait(app.buttons["Artist Options"], timeout: 15)
    }

    func testSingleSheetPlayerHasSeparateLyricsAndMiniProgress() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestMixAudio", "-medioUITestLongTitle", "-medioUITestLyrics", "-medioUITestArtwork", "-medio.player.showAlbumYear", "YES", "-medio.miniPlayer.showAlbumYear", "YES", "-medio.lyrics.translation.mode", "under", "-AppleLanguages", "(en)"])
        app.launch()
        let close = app.buttons["now_playing_close"]
        wait(close, timeout: 15)
        let handle = app.descendants(matching: .any)["now_playing_dismiss_handle"].firstMatch
        wait(handle)
        XCTAssertEqual(close.frame.midY, handle.frame.midY, accuracy: 2)
        let short = app.buttons["now_playing_shortLyrics"], large = app.buttons["now_playing_lyricsPreview"]
        wait(short); wait(large)
        XCTAssertLessThanOrEqual(short.frame.height, 44)
        XCTAssertGreaterThanOrEqual(large.frame.height, 100)
        XCTAssertTrue(app.buttons["now_playing_favorite"].isEnabled)
        app.sliders["now_playing_seek"].adjust(toNormalizedSliderPosition: 0.08)
        let lyricVisible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != nil AND value != ''"), object: short)
        XCTAssertEqual(XCTWaiter.wait(for: [lyricVisible], timeout: 5), .completed)
        captureRemoteScreen("Player — one sheet, thin lyric and lyrics control")
        let lyricsClose = app.buttons["lyrics_close"]
        short.tap()
        wait(lyricsClose)
        lyricsClose.tap()
        XCTAssertTrue(lyricsClose.waitForNonExistence(timeout: 5))
        let scroll = app.scrollViews["now_playing_scroll"]
        // XCTest can mark the preview hittable while its center is in the system gesture area.
        for _ in 0..<6 {
            if scroll.frame.insetBy(dx: 0, dy: 44).contains(large.frame), large.isHittable { break }
            scrollPlayer(app, up: true)
        }
        XCTAssertTrue(scroll.frame.insetBy(dx: 0, dy: 44).contains(large.frame) && large.isHittable)
        large.tap()
        wait(lyricsClose)
        lyricsClose.tap()
        XCTAssertTrue(lyricsClose.waitForNonExistence(timeout: 5))
        let art = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(art)
        scrollPlayer(app, up: false)
        let initialY = art.frame.minY
        scrollPlayer(app, up: true)
        captureRemoteScreen("Player — after lyrics return scroll")
        let coverScrolled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in art.frame.minY < initialY - 20 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [coverScrolled], timeout: 5), .completed, "Extra controls scroll below a full-size cover")
        scrollPlayer(app, up: false)
        art.press(forDuration: 0.7)
        wait(app.buttons["player_add_control"])
        captureRemoteScreen("Player — long press enters control editing")
        app.buttons["Done"].tap()
        let seek = app.sliders["now_playing_seek"]
        wait(seek); seek.adjust(toNormalizedSliderPosition: 0.5)
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 10), .completed)
        wait(app.descendants(matching: .any)["now_playing_artwork"].firstMatch)
        wait(app.buttons["now_playing_playPause"])
        captureRemoteScreen("Player — landscape lyrics under cover")
        XCUIDevice.shared.orientation = .portrait
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.height > app.frame.width }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 10), .completed)
        wait(app.buttons["now_playing_playPause"])
        close.tap()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        let mini = app.buttons["mini_player_glass"]
        let miniVisible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: mini)
        XCTAssertEqual(XCTWaiter.wait(for: [miniVisible], timeout: 5), .completed)
        let miniProgress = app.descendants(matching: .any)["mini_player_progress"].firstMatch
        let miniSeekApplied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard miniProgress.exists, let value = miniProgress.value as? String else { return false }
            let digits = value.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            return (Int(digits) ?? 0) >= 45
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [miniSeekApplied], timeout: 5), .completed, "Seeking halfway must update the native mini player progress")
        captureRemoteScreen("Mini player — playback progress")
    }

    func testLargeCoverScrollingWithLongPressDisabled() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestMixAudio", "-medioUITestLongTitle", "-medioUITestLyrics", "-medioUITestArtwork", "-medio.player.showAlbumYear", "YES", "-medio.player.longPressEdit", "NO", "-AppleLanguages", "(en)"])
        app.launch()
        let cover = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(cover, timeout: 15)
        let initialY = cover.frame.minY
        app.scrollViews["now_playing_scroll"].swipeUp(velocity: .slow)
        captureRemoteScreen("Player — scroll with editing disabled")
        XCTAssertLessThan(cover.frame.minY, initialY - 20)
    }

    func testFavoritesIconDefaultsToLikeAndHeartPersists() {
        let arguments = ["-medioInitialRoute", "settings", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: arguments); app.launch()
        wait(app.buttons["settings_category_playback"], timeout: 15); app.buttons["settings_category_playback"].tap()
        let picker = app.buttons["settings_favorites_icon"]
        wait(picker)
        XCTAssertTrue(picker.label.contains("Like") || picker.value as? String == "Like")
        picker.tap(); app.buttons["Heart"].tap(); app.terminate()
        let restored = makeApp(reset: false, arguments: arguments); restored.launch()
        wait(restored.buttons["settings_category_playback"], timeout: 15); restored.buttons["settings_category_playback"].tap()
        let saved = restored.buttons["settings_favorites_icon"]; wait(saved)
        XCTAssertTrue(saved.label.contains("Heart") || saved.value as? String == "Heart")
        captureRemoteScreen("Settings — favorites icon preference")
    }

    func testVocalSliderDragKeepsNowPlayingOpen() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        app.buttons["now_playing_options"].tap()
        app.buttons["Customize Player"].tap()
        app.buttons["Remove Cover Art"].tap()
        app.buttons["Remove Song & Artist"].tap()
        for _ in 0..<10 where !app.buttons["player_add_control"].isHittable { scrollPlayer(app, up: true) }
        app.buttons["player_add_control"].tap()
        wait(app.navigationBars["Add a Control"])
        for _ in 0..<3 where !app.buttons["add_player_vocals"].exists { scrollPlayer(app, up: true) }
        wait(app.buttons["add_player_vocals"])
        app.buttons["add_player_vocals"].tap()
        app.buttons["Done"].tap()
        let vocals = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Vocals")).firstMatch
        wait(vocals)
        XCTAssertTrue(vocals.isHittable)
        app.buttons["Prepare This Song"].tap()
        wait(app.navigationBars["Vocals & Music"])
        app.buttons["Done"].tap()
        wait(app.buttons["now_playing_close"])
        app.buttons["now_playing_close"].tap()
    }

    func testModularPlayerEditingAndPersistence() {
        let arguments = ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestArtwork"]
        let app = makeApp(arguments: arguments)
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        let initial = XCTAttachment(screenshot: app.screenshot()); initial.name = "Modular player"; initial.lifetime = .keepAlways; add(initial)
        app.buttons["now_playing_options"].tap()
        app.buttons["Customize Player"].tap()
        wait(app.buttons["Remove Cover Art"])
        XCTAssertFalse(app.buttons["Remove Playback Position"].exists)
        XCTAssertFalse(app.buttons["Remove Play / Pause"].exists)
        XCTAssertFalse(app.buttons["Resize Cover Art"].exists)
        let play = app.buttons["now_playing_playPause"]
        for _ in 0..<4 where !play.isHittable || play.frame.midY > app.frame.height * 0.7 { scrollPlayer(app, up: true) }
        XCTAssertEqual(play.frame.midX, app.frame.midX, accuracy: 3, "Play can sit at the centre of the transport row")
        let previous = app.buttons["now_playing_previous"]
        let initialX = previous.frame.midX
        let next = app.buttons["now_playing_next"]
        let nextX = next.frame.midX
        previous.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.8, thenDragTo: next.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertEqual(previous.frame.midX, nextX, accuracy: 2, "Dropped controls swap positions")
        XCTAssertEqual(next.frame.midX, initialX, accuracy: 2)
        for _ in 0..<4 where !app.buttons["Remove Song & Artist"].isHittable { scrollPlayer(app, up: false) }
        app.buttons["Remove Song & Artist"].tap()
        for _ in 0..<10 where !app.buttons["player_add_control"].isHittable { scrollPlayer(app, up: true) }
        app.buttons["player_add_control"].tap()
        wait(app.navigationBars["Add a Control"])
        let gallery = XCTAttachment(screenshot: app.screenshot()); gallery.name = "Native glass control gallery"; gallery.lifetime = .keepAlways; add(gallery)
        for _ in 0..<5 where !app.buttons["add_player_skipForward"].isHittable { scrollPlayer(app, up: true) }
        wait(app.buttons["add_player_skipForward"])
        app.buttons["add_player_skipForward"].tap()
        wait(app.buttons["now_playing_options"])
        let edited = XCTAttachment(screenshot: app.screenshot()); edited.name = "Editing player controls"; edited.lifetime = .keepAlways; add(edited)
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["Remove Cover Art"].exists)
        wait(app.buttons["now_playing_skipForward"])
        app.buttons["now_playing_playPause"].tap()
        app.terminate()
        let restored = makeApp(reset: false, arguments: arguments)
        restored.launch()
        wait(restored.buttons["now_playing_skipForward"], timeout: 15)
        XCTAssertFalse(restored.descendants(matching: .any)["now_playing_title"].firstMatch.exists)
        wait(restored.buttons["now_playing_playPause"])
        restored.buttons["now_playing_close"].tap()
    }

    func testFreePlayerGridResizeAndBackgroundSave() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying"])
        app.launch(); wait(app.buttons["now_playing_options"], timeout: 15)
        app.buttons["now_playing_options"].tap()
        XCTAssertFalse(app.buttons["now_playing_menu_add"].exists)
        app.buttons["Customize Player"].tap()
        let seekResize = app.buttons["Resize Playback Position"]
        for _ in 0..<8 where !seekResize.isHittable || seekResize.frame.maxY > app.frame.height * 0.8 { scrollPlayer(app, up: true) }
        seekResize.tap(); app.buttons["2 Wide"].tap()
        XCTAssertTrue(seekResize.isHittable)
        // The seek control now occupies the left half of its row.
        let emptyCell = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.width * 0.75, dy: seekResize.frame.midY - app.frame.minY))
        emptyCell.tap()
        let done = app.buttons["Done"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: done)], timeout: 5),
                       .completed, "Tapping empty background saves and leaves edit mode")
        app.buttons["now_playing_options"].tap(); app.buttons["Customize Player"].tap()
        for _ in 0..<10 where !app.buttons["player_reset_layout"].isHittable { scrollPlayer(app, up: true) }
        XCTAssertTrue(app.buttons["player_add_control"].isHittable)
        app.buttons["player_reset_layout"].tap()
        let volumeResize = app.buttons["Resize Volume"]
        for _ in 0..<8 where !volumeResize.isHittable || volumeResize.frame.maxY > app.frame.height * 0.8 { scrollPlayer(app, up: true) }
        volumeResize.tap(); app.buttons["Vertical (1 × 2)"].tap()
        let removePreview = app.buttons["Remove Live Lyrics"]
        for _ in 0..<5 where !removePreview.isHittable { scrollPlayer(app, up: false) }
        wait(removePreview); removePreview.tap()
        let queue = app.buttons["now_playing_queue"]
        for _ in 0..<6 where !queue.isHittable { scrollPlayer(app, up: false) }
        let before = queue.frame
        let target = queue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: before.height + 12))
        queue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: target)
        XCTAssertGreaterThan(queue.frame.midY, before.midY + 40, "A control can move into an empty grid cell")
        let snapshot = XCTAttachment(screenshot: app.screenshot()); snapshot.name = "Free player grid with resize controls"; snapshot.lifetime = .keepAlways; add(snapshot)
    }

    func testLibraryGridViewPersistsAndPlaysSongs() {
        let app = makeApp(arguments: ["-medioInitialTab", "library", "-medioUITestArtwork"])
        app.launch()
        wait(app.buttons["Library Options"], timeout: 15)
        app.buttons["Library Options"].tap()
        app.buttons["Icons"].tap()
        wait(app.descendants(matching: .any)["library_grid"].firstMatch)
        app.segmentedControls.buttons["Artists"].tap()
        wait(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Example Artist")).firstMatch)
        let artists = XCTAttachment(screenshot: app.screenshot()); artists.name = "Library artist grid"; artists.lifetime = .keepAlways; add(artists)
        app.segmentedControls.buttons["Songs"].tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song One")).firstMatch
        wait(song); song.tap()
        wait(app.buttons["Now Playing"])
        app.terminate()
        let restored = makeApp(reset: false, arguments: ["-medioInitialTab", "library"])
        restored.launch()
        wait(restored.descendants(matching: .any)["library_grid"].firstMatch, timeout: 15)
        restored.buttons["Library Options"].tap()
        restored.buttons["List"].tap()
        XCTAssertFalse(restored.descendants(matching: .any)["library_grid"].firstMatch.exists)
    }

    func testSavedPlaylistCreationAndBookmark() {
        let app = makeApp(arguments: ["-medioUITestArtwork"])
        app.launch()
        wait(app.buttons["Home Options"], timeout: 15)
        XCTAssertFalse(app.buttons["Create"].exists)
        app.buttons["Home Options"].tap()
        app.buttons["New Playlist"].tap()
        let name = app.textFields["Playlist Name"]
        wait(name)
        name.tap()
        name.typeText("Evening Mix")
        app.buttons["Create Playlist"].tap()
        wait(app.buttons["Bookmark"])
        app.buttons["Bookmark"].tap()
        wait(app.buttons["Remove from Saved"])
        app.buttons["Add Songs"].tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song One")).firstMatch
        wait(song)
        song.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song Two")).firstMatch.tap()
        app.navigationBars.buttons["Add"].tap()
        wait(app.staticTexts["playlist_duration"])
        XCTAssertTrue(app.staticTexts["playlist_duration"].label.contains("6:10"))
        wait(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song One")).firstMatch)
        let playlist = XCTAttachment(screenshot: app.screenshot())
        playlist.name = "Playlist with bookmark"; playlist.lifetime = .keepAlways; add(playlist)
        app.terminate()
        let saved = makeApp(reset: false, arguments: ["-medioInitialTab", "saved"])
        saved.launch()
        wait(saved.buttons["Evening Mix"], timeout: 15)
        wait(saved.navigationBars.staticTexts["Saved"])
        let gallery = XCTAttachment(screenshot: saved.screenshot())
        gallery.name = "Saved gallery"; gallery.lifetime = .keepAlways; add(gallery)
        saved.tabBars.buttons["Home"].tap()
        wait(saved.buttons["Home Options"])
        XCTAssertFalse(saved.buttons["home_saved"].exists)
    }

    func testRecappedOpensShareablePoster() {
        let app = makeApp(arguments: ["-medioInitialRoute", "settings"])
        app.launch()
        wait(app.buttons["settings_category_recapped"], timeout: 15)
        app.buttons["settings_category_recapped"].tap()
        wait(app.buttons["Generate Medio ReCapped Now"])
        app.buttons["Generate Medio ReCapped Now"].tap()
        wait(app.buttons["Share"], timeout: 15)
        XCTAssertTrue(app.images["Your Medio ReCapped listening poster"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Recapped preview"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.buttons["Done"].tap()
    }

    func testIPadWorkspaceAndPlayerWindow() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = makeApp(arguments: ["-medioStartFirstPlayable"])
        app.launch()
        let queueToggle = app.buttons["ipad_queue_toggle"]
        let windowFrame = app.windows.firstMatch.frame
        guard min(windowFrame.width, windowFrame.height) >= 700 else {
            throw XCTSkip("Requires a regular-width iPad window")
        }
        wait(queueToggle, timeout: 15)
        queueToggle.tap()
        wait(app.descendants(matching: .any)["ipad_queue_column"].firstMatch)
        app.buttons["Edit"].firstMatch.tap()
        wait(app.buttons["Done"].firstMatch)
        app.buttons["Done"].firstMatch.tap()
        let workspace = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        workspace.name = "iPad library and queue"; workspace.lifetime = .keepAlways; add(workspace)
        app.collectionViews["ipad_sidebar"].buttons["Library"].firstMatch.tap()
        app.buttons["Library Options"].tap()
        app.buttons["Icons"].tap()
        wait(app.descendants(matching: .any)["library_grid"].firstMatch)
        let gallery = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        gallery.name = "iPad album gallery"; gallery.lifetime = .keepAlways; add(gallery)
        app.segmentedControls.buttons["Songs"].tap()
        wait(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song One")).firstMatch)
        app.collectionViews["ipad_sidebar"].buttons["Settings"].firstMatch.tap()
        wait(app.buttons["settings_category_general"])
        let settings = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        settings.name = "iPad settings cards"; settings.lifetime = .keepAlways; add(settings)
        app.buttons["sheet_close"].tap()
        app.buttons["Now Playing"].firstMatch.tap()
        wait(app.buttons["now_playing_close"])
        let player = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        player.name = "iPad modular player"; player.lifetime = .keepAlways; add(player)
        app.buttons["now_playing_close"].tap()
        XCUIDevice.shared.orientation = .portrait
        wait(queueToggle)
        XCTAssertTrue(app.buttons["Now Playing"].firstMatch.isHittable)
        let window = app.buttons["open_player_window"].firstMatch
        wait(window)
        window.tap()
        wait(app.descendants(matching: .any)["compact_player_window"].firstMatch, timeout: 15)
        let compact = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        compact.name = "Independent player window"; compact.lifetime = .keepAlways; add(compact)
    }

    func testEncryptionSetupRemainsOpenDuringPlayback() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "settings"])
        app.launch()
        let sharing = app.buttons["settings_category_sharing"]
        wait(sharing, timeout: 15)
        sharing.tap()
        let encryption = app.switches["sharing_encryption_enabled"]
        wait(encryption)
        XCTAssertEqual(encryption.value as? String, "0")
        enableSwitch(encryption)
        let setup = app.buttons["sharing_encryption_setup"]
        for _ in 0..<6 where !setup.exists || !setup.isHittable { app.swipeUp() }
        wait(setup)
        setup.tap()
        wait(app.navigationBars["Encrypted Sharing"])
        // Exercise the page across playback updates and scrolling, which dismissed
        // the old Section-owned presentation.
        app.swipeUp()
        app.swipeDown()
        XCTAssertTrue(app.navigationBars["Encrypted Sharing"].exists)
        XCTAssertFalse(app.tabBars.buttons["Home"].isHittable)
        goBack(app, to: "Local Audio Sharing")
        goBack(app, to: "Settings")
        wait(app.navigationBars["Settings"])
    }

    func testUnpinnedFavoritesRemainAccessibleInHomeFiles() {
        let app = makeApp()
        app.launch()
        wait(app.buttons["Song One"])
        app.buttons["Song One"].tap()
        app.buttons["Now Playing"].tap()
        wait(app.buttons["Add Favorite"])
        app.buttons["Add Favorite"].tap()
        wait(app.buttons["Remove Favorite"])
        app.buttons["now_playing_close"].tap()
        app.buttons["Home Options"].tap()
        app.buttons["Settings"].tap()
        app.buttons["settings_category_home"].tap()
        let priority = app.switches["settings_priority_favorites"]
        for _ in 0..<10 where !priority.exists || !priority.isHittable { app.swipeUp() }
        wait(priority)
        priority.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(priority.value as? String, "0")
        goBack(app, to: "Settings")
        app.buttons["sheet_close"].tap()
        wait(app.buttons["Favorites"])
        app.buttons["Favorites"].tap()
        wait(app.navigationBars["Favorites"])
        wait(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song One")).firstMatch)
        XCTAssertTrue(app.tabBars.buttons["Library"].isHittable)
    }

    func testHomePanelsAndFolderFlow() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Home Options"])
        wait(app.buttons["Example Folder"])
        captureRemoteScreen("Audit — home files and priority folders")

        app.buttons["Home Options"].tap()
        wait(app.buttons["Settings"])
        app.buttons["Settings"].tap()
        wait(app.buttons["settings_category_privacy"])
        captureRemoteScreen("Audit — settings category hierarchy")
        app.buttons["settings_category_privacy"].tap()
        let internetAccess = app.switches["settings_internet_access"]
        for _ in 0..<5 where !internetAccess.exists || !internetAccess.isHittable { app.swipeUp() }
        wait(internetAccess)
        goBack(app, to: "Settings")
        wait(app.buttons["sheet_close"])
        app.buttons["sheet_close"].tap()
        wait(app.buttons["Example Folder"])

        app.buttons["Example Folder"].tap()
        wait(app.buttons["Folder Options"])
        XCTAssertTrue(app.tabBars.buttons["Library"].isHittable)
        goBack(app, to: "Home")

        app.buttons["Song One"].tap()
        wait(app.buttons["Now Playing"])
        app.buttons["Now Playing"].tap()
        wait(app.buttons["now_playing_close"])
        app.buttons["now_playing_close"].tap()
        wait(app.buttons["Home Options"])
    }

    func testPlaybackQueueAndNowPlayingFromHome() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Song One"])

        app.buttons["Song One"].tap()
        wait(app.buttons["Now Playing"])
        app.buttons["Now Playing"].tap()
        wait(app.buttons["now_playing_options"])

        app.buttons["now_playing_options"].tap()
        app.buttons["now_playing_menu_queue"].tap()
        wait(app.navigationBars["Queue"])
        wait(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Song One")).firstMatch)
        goBack(app, to: "Back")
        wait(app.buttons["now_playing_close"])
        app.buttons["now_playing_close"].tap()
    }

    func testPriorityConfigurationAndArtworkPages() {
        let app = makeApp(arguments: ["-medioUITestArtwork"])
        app.launch()
        let card = app.buttons["Choose priority folder 2"]
        wait(card); card.tap()
        wait(app.navigationBars["Priority Folder"])
        let background = app.switches["Background"]
        let folder = app.switches["Folder"]
        XCTAssertEqual(background.value as? String, "0")
        XCTAssertEqual(folder.value as? String, "1")
        XCTAssertFalse(app.buttons["Choose Image"].isEnabled)
        background.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(background.value as? String, "1")
        XCTAssertTrue(app.buttons["Choose Image"].isEnabled)
        app.buttons["Choose Image"].tap()
        wait(app.buttons["Choose from Photos"])
        app.navigationBars["Priority Folder"].tap()
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Priority configuration"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["sheet_close"].tap()
        app.tabBars.buttons["Library"].tap()
        wait(app.buttons["Example Album"]); app.buttons["Example Album"].tap()
        wait(app.buttons["Album Options"])
        let albumHeader = app.descendants(matching: .any)["album_header"].firstMatch
        wait(albumHeader.staticTexts["Example Album"])
        let play = app.buttons["Play"].firstMatch
        for _ in 0..<3 where !play.isHittable { app.swipeUp() }
        wait(play)
        XCTAssertTrue(play.isEnabled)
        let album = XCTAttachment(screenshot: app.screenshot()); album.name = "Album artwork header"; album.lifetime = .keepAlways; add(album)
        play.tap()
        wait(app.buttons["Now Playing"])
        app.swipeUp()
        let player = XCTAttachment(screenshot: app.screenshot()); player.name = "Collapsed native player"; player.lifetime = .keepAlways; add(player)
        goBack(app, to: "Library")
        let artists = app.segmentedControls["library_category_picker"].buttons["Artists"]
        wait(artists)
        artists.tap()
        let artistEntry = app.buttons["Example Artist"]
        wait(artistEntry)
        artistEntry.tap()
        wait(app.buttons["Artist Options"])
        let artistHeader = app.descendants(matching: .any)["artist_header"].firstMatch
        wait(artistHeader.staticTexts["Example Artist"])
        let artist = XCTAttachment(screenshot: app.screenshot()); artist.name = "Artist artwork header"; artist.lifetime = .keepAlways; add(artist)
    }

    func testLibraryTabAlbumAndArtistPanels() {
        let app = makeApp(arguments: ["-medioUITestArtwork"])
        app.launch()

        // Switch to Library tab and open album/artist sheets.
        wait(app.tabBars.buttons["Library"])
        app.tabBars.buttons["Library"].tap()

        wait(app.buttons["Example Album"])
        app.buttons["Example Album"].tap()
        wait(app.buttons["Album Options"])
        XCTAssertTrue(app.tabBars.buttons["Home"].isHittable)
        // The tab bar reduces the initial viewport; scroll past the full-size cover.
        for _ in 0..<5 where !app.buttons["Song Two"].isHittable { app.swipeUp() }
        tapVisibleButton(app, "Song Two")

        wait(app.buttons["Now Playing"])
        tapVisibleButton(app, "Now Playing")
        wait(app.buttons["now_playing_close"])
        app.buttons["now_playing_close"].tap()

        goBack(app, to: "Library")
        app.segmentedControls["library_category_picker"].buttons["Artists"].tap()
        wait(app.buttons["Example Artist"])
        app.buttons["Example Artist"].tap()
        wait(app.buttons["Artist Options"])
        XCTAssertTrue(app.buttons["Play"].firstMatch.staticTexts["Play"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Artist play button and unified fade"; screenshot.lifetime = .keepAlways; add(screenshot)
        goBack(app, to: "Library")
    }

    func testMenuRemainsClickableDuringPlaybackAndDetailScreensHideTabs() {
        let app = makeApp()
        app.launch()
        wait(app.buttons["Song One"])
        app.buttons["Song One"].tap()
        let options = app.buttons["Home Options"]
        wait(options)
        XCTAssertEqual(options.frame.width, options.frame.height, accuracy: 2)
        XCTAssertGreaterThanOrEqual(options.frame.width, 44)
        let circle = XCTAttachment(screenshot: app.screenshot())
        circle.name = "Circular Home options during playback"
        circle.lifetime = .keepAlways
        add(circle)
        options.tap()
        let icons = app.buttons["Icons"]
        wait(icons)
        // Hold the menu open across several playback progress publications.
        let stillOpen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: icons)
        XCTAssertEqual(XCTWaiter.wait(for: [stillOpen], timeout: 2), .completed)
        icons.press(forDuration: 1.2)
        wait(app.buttons["file_item_Example Folder"])
        let grid = XCTAttachment(screenshot: app.screenshot())
        grid.name = "Uniform icon grid and white progress"; grid.lifetime = .keepAlways; add(grid)
        options.tap()
        app.buttons["Settings"].tap()
        wait(app.navigationBars["Settings"])
        XCTAssertFalse(app.tabBars.buttons["Home"].exists && app.tabBars.buttons["Home"].isHittable)
        app.buttons["sheet_close"].tap()
        app.buttons["Now Playing"].tap()
        wait(app.buttons["now_playing_options"])
        XCTAssertFalse(app.tabBars.buttons["Home"].exists && app.tabBars.buttons["Home"].isHittable)
        app.buttons["now_playing_options"].tap()
        app.buttons["now_playing_menu_queue"].tap()
        wait(app.navigationBars["Queue"])
        XCTAssertFalse(app.tabBars.buttons["Home"].exists && app.tabBars.buttons["Home"].isHittable)
        goBack(app, to: "Back")
        app.buttons["now_playing_close"].tap()
        XCTAssertTrue(app.tabBars.buttons["Home"].isHittable)
    }

    func testHomeAndLibraryOptionMenus() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Home Options"])
        app.buttons["Home Options"].tap()
        for title in ["Select", "New Folder", "Import Files", "Icons", "List", "Desktop Style", "View Options"] {
            wait(app.buttons[title])
        }
        for title in ["Name", "Kind", "Date Modified", "Release Date", "Size"] {
            wait(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch)
        }

        app.buttons["View Options"].tap()
        wait(app.navigationBars["View Options"])
        wait(app.sliders["browser_icon_size"])
        app.buttons["Done"].tap()

        app.buttons["Home Options"].tap()
        app.buttons["Icons"].tap()
        wait(app.tabBars.buttons["Library"])
        app.tabBars.buttons["Library"].tap()
        wait(app.buttons["Library Options"])
        app.buttons["Library Options"].tap()
        for title in ["Select", "New Folder", "Import Files"] {
            wait(app.buttons[title])
        }
        XCTAssertFalse(app.buttons["Icons"].exists)
        XCTAssertFalse(app.buttons["List"].exists)
        for title in ["Name", "Kind", "Date Modified", "Release Date", "Size"] {
            wait(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch)
        }
    }

    func testHomeIconLongPressCanSelectOneTile() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Home Options"])
        app.buttons["Home Options"].tap()
        wait(app.buttons["Icons"])
        app.buttons["Icons"].tap()

        let tile = app.buttons["file_item_Example Folder"]
        wait(tile)
        tile.press(forDuration: 1)

        wait(app.buttons["Select"])
        app.buttons["Select"].tap()
        wait(app.buttons["Done"])
    }

    func testPriorityCardsStayAlignedAcrossHomeViewStyles() {
        let app = makeApp(arguments: [
            "-medioUITestEmptyPrioritySlots",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ])
        app.launch()

        for style in ["List", "Icons", "Desktop Style"] {
            wait(app.buttons["Home Options"])
            if style != "List" {
                app.buttons["Home Options"].tap()
                wait(app.buttons[style])
                app.buttons[style].tap()
            }

            let cards = (1...4).map { app.buttons["Choose priority folder \($0)"] }
            cards.forEach { wait($0) }
            let frames = cards.map(\.frame)
            XCTAssertEqual(frames[0].minY, frames[1].minY, accuracy: 1, style)
            XCTAssertEqual(frames[2].minY, frames[3].minY, accuracy: 1, style)
            XCTAssertEqual(frames[0].minX, frames[2].minX, accuracy: 1, style)
            XCTAssertEqual(frames[1].minX, frames[3].minX, accuracy: 1, style)
            XCTAssertEqual(frames[2].minY - frames[0].maxY, 12, accuracy: 1, style)
            for frame in frames {
                XCTAssertEqual(frame.height, frames[0].height, accuracy: 1, style)
                XCTAssertEqual(frame.width, frames[0].width, accuracy: 1, style)
            }

            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Priority cards - \(style)"
            screenshot.lifetime = .keepAlways
            add(screenshot)

            cards[2].press(forDuration: 1)
            wait(app.buttons["Choose Folder"])
            app.buttons["Choose Folder"].tap()
            wait(app.navigationBars["Priority Folder"])
            app.buttons["sheet_close"].tap()
        }

        // A slot whose saved image disappeared must also behave like a normal folder slot.
        app.buttons["Choose priority folder 1"].tap()
        wait(app.navigationBars["Priority Folder"])
        app.buttons["Folder, Choose Folder"].tap()
        wait(app.navigationBars["Choose Folder"])
        let folder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "priority_folder_choice_", "Example Folder")).firstMatch
        wait(folder)
        folder.tap()
        goBack(app, to: "Priority Folder")
        wait(app.buttons["sheet_close"])
        app.buttons["sheet_close"].tap()
        wait(app.buttons["Home Options"])
        XCTAssertFalse(app.buttons["Choose priority folder 1"].exists)
    }

    func testPriorityImageCardKeepsFolderDimensionsInEveryViewStyle() {
        let app = makeApp(arguments: ["-medioUITestPriorityImage"])
        app.launch()
        for style in ["List", "Icons", "Desktop Style"] {
            wait(app.buttons["Home Options"])
            app.buttons["Home Options"].tap()
            app.buttons[style].tap()
            let imageCard = app.buttons["Choose priority folder 2"]
            let folderCard = app.buttons["Choose priority folder 3"]
            wait(imageCard); wait(folderCard)
            XCTAssertEqual(imageCard.frame.width, folderCard.frame.width, accuracy: 1, style)
            XCTAssertEqual(imageCard.frame.height, folderCard.frame.height, accuracy: 1, style)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Image and folder cards - \(style)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    func testPriorityImageCropMatchesCardAndSavesWithoutGrowing() {
        let app = makeApp(arguments: [
            "-medioUITestPriorityImage", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ])
        app.launch()
        let card = app.buttons["Choose priority folder 2"]
        wait(card)
        let originalFrame = card.frame
        card.press(forDuration: 1)
        wait(app.buttons["Priority Background"])
        app.buttons["Priority Background"].tap()
        wait(app.navigationBars["Priority Folder"])
        app.buttons["Change Image"].tap()
        app.buttons["Choose from Files"].tap()
        let fixture = NSPredicate(format: "label BEGINSWITH %@", "Priority Test Image")
        // Files can open at the local device level even with a starting directory.
        let startingItem = app.cells.matching(NSPredicate(
            format: "identifier == %@ OR label BEGINSWITH %@", "Medio, Container", "Priority Test Image"
        )).firstMatch
        wait(startingItem, timeout: 15)
        if startingItem.identifier == "Medio, Container" {
            startingItem.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        }
        let file = app.cells.matching(fixture).firstMatch
        wait(file, timeout: 15)
        // In the Files icon view, the image thumbnail is the selection target.
        file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        let pickerDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: file)
        XCTAssertEqual(XCTWaiter.wait(for: [pickerDismissed], timeout: 10), .completed, "Selecting the image must dismiss the Files picker")
        wait(app.navigationBars["Crop Cover"])
        let dim = app.switches["crop_dim_background"]
        wait(dim)
        let expectedDimValue = (dim.value as? String) == "1" ? "0" : "1"
        setSwitch(dim, on: expectedDimValue == "1")
        let crop = app.images["cover_crop_viewport"]
        wait(crop)
        XCTAssertEqual(crop.frame.width / crop.frame.height, originalFrame.width / originalFrame.height, accuracy: 0.03)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Priority image rectangular crop"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Use Image"].tap()
        wait(app.buttons["Change Image"])
        XCTAssertEqual(app.switches["priority_dim_background"].value as? String, expectedDimValue)
        XCTAssertEqual(app.switches["Folder"].value as? String, "1")
        app.buttons["sheet_close"].tap()
        wait(card)
        XCTAssertEqual(card.frame.width, originalFrame.width, accuracy: 1)
        XCTAssertEqual(card.frame.height, originalFrame.height, accuracy: 1)
    }

    func testNativeSortDirectionChangesOnReselection() {
        let app = makeApp()
        app.launch()
        app.buttons["Home Options"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Name")).firstMatch.tap()
        app.buttons["Home Options"].tap()
        wait(app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", Ascending")).firstMatch)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native sort menu - Ascending"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Name")).firstMatch.tap()
        app.buttons["Home Options"].tap()
        wait(app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", Descending")).firstMatch)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Kind")).firstMatch.tap()
        app.buttons["Home Options"].tap()
        wait(app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", Ascending")).firstMatch)
    }

    func testQueueShowsRepeatSongAndQueueModes() {
        let app = makeApp()
        app.launch()
        app.buttons["Song One"].tap()
        app.buttons["Now Playing"].tap()
        wait(app.buttons["now_playing_repeat"])
        app.buttons["now_playing_repeat"].tap()
        app.buttons["now_playing_options"].tap()
        app.buttons["now_playing_menu_queue"].tap()
        wait(app.navigationBars["Queue"])
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "queue_item_", "Song One")).firstMatch.value as? String, "Loop song")
        XCTAssertFalse(app.otherElements["queue_repeat_all"].exists)
        goBack(app, to: "Back")
        app.buttons["now_playing_repeat"].tap()
        app.buttons["now_playing_options"].tap()
        app.buttons["now_playing_menu_queue"].tap()
        wait(app.staticTexts["Loop queue"])
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Queue with repeat indicator"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testMusicCategorizationEditorShowsUserSource() {
        let app = makeApp()
        app.launch()
        app.buttons["Home Options"].tap()
        app.buttons["Icons"].tap()
        let song = app.buttons["file_item_Song One"]
        wait(song)
        song.press(forDuration: 1)
        wait(app.buttons["About Music"])
        XCTAssertTrue(app.buttons["Create Radio Station"].exists)
        app.buttons["About Music"].tap()
        wait(app.navigationBars["About Music"])
        let open = app.buttons["classification_open"]
        for _ in 0..<5 where !open.isHittable { app.swipeUp() }
        open.tap()
        wait(app.navigationBars["Categories & Tags"])
        let edit = app.buttons["classification_edit"]
        for _ in 0..<12 where !edit.isHittable { app.swipeUp() }
        wait(edit)
        edit.tap()
        let genre = app.textFields["classification_edit_genre"]
        wait(genre)
        genre.tap()
        genre.typeText("Night Rock")
        app.buttons["Save"].tap()
        wait(app.navigationBars["Categories & Tags"])
        let savedValue = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "You: Night Rock")).firstMatch
        for _ in 0..<5 where !savedValue.isHittable { app.swipeDown() }
        XCTAssertTrue(savedValue.exists)
        XCTAssertFalse(app.staticTexts["Latest Results"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "category-source-values"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Done"].tap()
        wait(app.navigationBars["About Music"])
        for _ in 0..<5 where !open.isHittable { app.swipeUp() }
        open.tap()
        wait(app.navigationBars["Categories & Tags"])
        XCTAssertTrue(savedValue.waitForExistence(timeout: 5))
    }

    func testSearchKeyboardKeepsGlassMiniPlayer() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable"])
        app.launch()
        let glass = app.descendants(matching: .any)["mini_player_glass"].firstMatch
        wait(glass)
        let search = app.searchFields["Search"]
        wait(search)
        search.tap()
        search.typeText("Song")
        XCTAssertTrue(glass.exists)
        XCTAssertFalse(app.descendants(matching: .any)["mini_player_compact"].firstMatch.exists)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "search-keeps-glass-player"; image.lifetime = .keepAlways; add(image)
    }

    func testAboutGenrePencilEditsOnlyGenre() {
        let app = makeApp()
        app.launch()
        let song = app.buttons["Song One"].firstMatch
        wait(song)
        song.press(forDuration: 1)
        app.buttons["About Music"].tap()
        let edit = app.buttons["Edit Genres"]
        for _ in 0..<5 where !edit.isHittable { app.swipeUp() }
        wait(edit); edit.tap()
        wait(app.textFields["classification_edit_genre"])
        XCTAssertEqual(app.textFields.count, 1)
        XCTAssertFalse(app.textFields["classification_edit_bpm"].exists)
        let genre = app.textFields["classification_edit_genre"]
        genre.tap(); genre.typeText("Personal Genre")
        app.buttons["Save"].tap()
        let value = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "You: Personal Genre")).firstMatch
        wait(value)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "about-music-highlighted-category"; image.lifetime = .keepAlways; add(image)
    }

    func testSettingsSearchOpensMatchingCategory() {
        let app = makeApp(arguments: ["-medioInitialRoute", "settings"])
        app.launch()
        wait(app.navigationBars["Settings"])
        let search = app.searchFields["Search Settings"]
        wait(search)
        search.tap()
        search.typeText("MusicBrainz")
        let result = app.buttons["settings_category_privacy"]
        wait(result)
        XCTAssertFalse(app.buttons["settings_category_home"].exists)
        result.tap()
        wait(app.switches["settings_internet_access"])
        XCTAssertTrue(app.switches["settings_online_artists"].exists)
    }

    func testAnalyzeAllMediaInternetOptionFollowsGlobalPermission() {
        let app = makeApp(arguments: ["-medioInitialRoute", "settings", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["settings_category_library"])
        app.buttons["settings_category_library"].tap()
        let internetAnalysis = app.switches["settings_analysis_internet"]
        wait(internetAnalysis)
        XCTAssertFalse(internetAnalysis.isEnabled)
        XCTAssertTrue(app.switches["settings_analysis_device"].isEnabled)
        XCTAssertTrue(app.buttons["settings_analyze_all"].isEnabled)
        captureRemoteScreen("Analyze all media — internet disabled")
        goBack(app, to: "Settings")
        app.buttons["settings_category_privacy"].tap()
        let internet = app.switches["settings_internet_access"]
        for _ in 0..<5 where !internet.isHittable { app.swipeUp() }
        wait(internet)
        XCTAssertEqual(internet.value as? String, "0")
        enableSwitch(internet)
        goBack(app, to: "Settings")
        app.buttons["settings_category_library"].tap()
        wait(internetAnalysis)
        XCTAssertTrue(internetAnalysis.isEnabled)
        enableSwitch(internetAnalysis)
        captureRemoteScreen("Analyze all media — both sources available")
    }

    func testNewPlaybackOnlineAndFavoritesSettingsAreAccessible() {
        let app = makeApp()
        app.launch()
        app.buttons["Home Options"].tap()
        app.buttons["Settings"].tap()
        wait(app.navigationBars["Settings"])
        app.buttons["settings_category_playback"].tap()
        let songs = app.buttons["settings_indicator_songs"]
        wait(songs)
        XCTAssertEqual(songs.value as? String, "Selected")
        songs.tap()
        XCTAssertEqual(songs.value as? String, "Not selected")
        XCTAssertEqual(app.buttons["settings_indicator_albums"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["settings_indicator_artists"].value as? String, "Selected")
        goBack(app, to: "Settings")
        app.buttons["settings_category_privacy"].tap()
        let internet = app.switches["settings_internet_access"]
        if !internet.isHittable { app.swipeUp() }
        wait(internet)
        XCTAssertEqual(internet.value as? String, "0")
        internet.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(internet.value as? String, "1")
        XCTAssertTrue(app.switches["settings_online_artists"].exists)
        XCTAssertTrue(app.switches["settings_online_categories"].exists)
        goBack(app, to: "Settings")
        app.buttons["settings_category_home"].tap()
        let priority = app.switches["settings_priority_favorites"]
        for _ in 0..<5 where !priority.exists || !priority.isHittable { app.swipeUp() }
        wait(priority)
        XCTAssertFalse(app.switches["settings_home_favorites"].exists)
        priority.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(priority.value as? String, "0")
    }

    func testPriorityImagePickersPresentAboveTheOpenPanel() {
        let app = makeApp()
        app.launch()
        let card = app.buttons["Choose priority folder 2"]
        wait(card)
        card.press(forDuration: 1)
        wait(app.buttons["Priority Background"])
        app.buttons["Priority Background"].tap()
        let panel = app.navigationBars["Priority Folder"]
        wait(panel)
        let background = app.switches["Background"]
        wait(background)
        let chooseImage = app.buttons["Choose Image"]
        XCTAssertFalse(chooseImage.isEnabled)
        enableSwitch(background)

        for source in ["Choose from Files", "Choose from Photos"] {
            chooseImage.tap()
            wait(app.buttons[source])
            app.buttons[source].tap()
            let cancel = app.buttons["Cancel"].firstMatch
            wait(cancel)
            XCTAssertTrue(cancel.isHittable)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Priority image picker - \(source)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            cancel.tap()
            wait(panel)
            let returned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: chooseImage)
            XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 5), .completed)
            XCTAssertFalse(app.alerts["Priority Image"].exists)
        }
    }

    func testHomeDesktopStyleLongPressCanSelectOneTile() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Home Options"])
        app.buttons["Home Options"].tap()
        wait(app.buttons["Desktop Style"])
        app.buttons["Desktop Style"].tap()

        let tile = app.buttons["file_item_Example Folder"]
        wait(tile)
        tile.press(forDuration: 1)

        wait(app.buttons["Select"])
        app.buttons["Select"].tap()
        wait(app.buttons["Done"])
    }

    func testHomeDesktopStyleFreePositionPersistsAfterRelaunch() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Home Options"])
        app.buttons["Home Options"].tap()
        wait(app.buttons["Desktop Style"])
        app.buttons["Desktop Style"].tap()

        let tile = app.buttons["file_item_Example Folder"]
        wait(tile)

        let originalFrame = tile.frame
        let destinationY = originalFrame.midY > app.frame.midY ? 0.38 : 0.68
        let destination = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: destinationY))
        tile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: destination)

        let movedTile = app.buttons["file_item_Example Folder"]
        let moved = NSPredicate { _, _ in
            hypot(
                movedTile.frame.midX - originalFrame.midX,
                movedTile.frame.midY - originalFrame.midY
            ) > 80
        }
        expectation(for: moved, evaluatedWith: movedTile)
        waitForExpectations(timeout: 5)
        let movedFrame = movedTile.frame

        app.terminate()
        let relaunchedApp = makeApp(reset: false)
        relaunchedApp.launch()
        let relaunchedTile = relaunchedApp.buttons["file_item_Example Folder"]
        wait(relaunchedTile)
        let restored = NSPredicate { _, _ in
            abs(relaunchedTile.frame.midX - movedFrame.midX) <= 4
                && abs(relaunchedTile.frame.midY - movedFrame.midY) <= 4
        }
        expectation(for: restored, evaluatedWith: relaunchedTile)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(relaunchedTile.frame.midX, movedFrame.midX, accuracy: 4)
        XCTAssertEqual(relaunchedTile.frame.midY, movedFrame.midY, accuracy: 4)
    }

    func testFolderCreateValidationAndNowPlayingNavigation() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Example Folder"])
        app.buttons["Example Folder"].tap()
        wait(app.buttons["Folder Options"])
        app.buttons["Folder Options"].tap()
        wait(app.buttons["New Folder"])
        app.buttons["New Folder"].tap()

        wait(app.buttons["Create"])
        app.buttons["Create"].tap()
        wait(app.staticTexts["Folder name cannot be empty."])
        goBack(app, to: "Example Folder")
        wait(app.buttons["Folder Options"])
        goBack(app, to: "Home")

        app.buttons["Example Video"].tap()
        wait(app.buttons["Now Playing"])
        app.buttons["Now Playing"].tap()
        wait(app.buttons["now_playing_close"])
        app.buttons["now_playing_close"].tap()
        wait(app.buttons["Home Options"])
    }

    func testCreateFolderRetainsTypedName() {
        let app = makeApp()
        app.launch()

        wait(app.buttons["Home Options"])
        app.buttons["Home Options"].tap()
        wait(app.buttons["New Folder"])
        app.buttons["New Folder"].tap()

        let folderName = app.textFields["Folder name"]
        wait(folderName)
        folderName.tap()
        folderName.typeText("Device Keyboard Test")

        XCTAssertEqual(folderName.value as? String, "Device Keyboard Test")
    }

    func testLaunchPerformanceBaseline() {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = makeApp()
            app.launch()
            app.terminate()
        }
    }

    func testHomeScrollingClockAndMemoryBaseline() {
        let app = makeApp()
        app.launch()
        wait(app.buttons["Home Options"])

        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()]) {
            app.swipeUp(velocity: .fast)
            app.swipeDown(velocity: .fast)
        }
    }

    func testRootChromeAlignsCollapsesAndRestoresSearch() {
        let app = makeApp(arguments: ["-medioUITestLongLibrary"])
        app.launch()

        let navigationBar = app.navigationBars["Home"]
        let title = navigationBar.staticTexts["Home"]
        let options = app.buttons["Home Options"]
        let search = app.searchFields["Search"]
        wait(navigationBar)
        wait(title)
        wait(options)
        wait(search)

        XCTAssertLessThanOrEqual(abs(title.frame.midY - options.frame.midY), 12)
        XCTAssertLessThan(title.frame.minX, app.frame.midX)
        let expandedTitleHeight = title.frame.height
        XCTAssertTrue(search.isHittable)

        app.swipeUp(velocity: .fast)
        let collapsed = NSPredicate { _, _ in
            title.frame.height < expandedTitleHeight - 8 && !search.isHittable
        }
        expectation(for: collapsed, evaluatedWith: title)
        waitForExpectations(timeout: 5)

        app.swipeDown(velocity: .fast)
        let restored = NSPredicate { _, _ in
            title.frame.height >= expandedTitleHeight - 2 && search.isHittable
        }
        expectation(for: restored, evaluatedWith: title)
        waitForExpectations(timeout: 5)
    }

}

extension MedioUITests {
    func testDefaultLanguagesTranslateHomeMenusAndSettings() {
        let languages = [
            ("en", "en_US", "Home", "Home Options", "Settings", "Ascending", "Name"),
            ("cs", "cs_CZ", "Domů", "Možnosti úvodní stránky", "Nastavení", "Vzestupně", "Název"),
            ("de", "de_DE", "Start", "Startoptionen", "Einstellungen", "Aufsteigend", "Name"),
            ("fr", "fr_FR", "Accueil", "Options de l’accueil", "Réglages", "Croissant", "Nom"),
            ("fr-CA", "fr_CA", "Accueil", "Options de l’accueil", "Réglages", "Croissant", "Nom"),
            ("bg", "bg_BG", "Начало", "Опции за началната страница", "Настройки", "Възходящо", "Име"),
            ("sk", "sk_SK", "Domov", "Možnosti úvodnej stránky", "Nastavenia", "Vzostupne", "Názov")
        ]
        for (language, locale, home, options, settings, ascending, name) in languages {
            let app = makeApp(arguments: ["-AppleLanguages", "(\(language))", "-AppleLocale", locale])
            app.launch()
            wait(app.tabBars.buttons[home])
            wait(app.navigationBars[home])
            XCTAssertFalse(language != "en" && app.navigationBars["Home"].exists)
            wait(app.buttons[options])
            app.buttons[options].tap()
            wait(app.buttons[settings])
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch.tap()
            app.buttons[options].tap()
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", ascending)).firstMatch.exists)
            let menu = XCTAttachment(screenshot: app.screenshot())
            menu.name = "\(language)-native-menu"; menu.lifetime = .keepAlways; add(menu)
            app.buttons[settings].tap()
            app.buttons["settings_category_sharing"].tap()
            wait(app.switches["settings_audio_sharing"])
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "\(language)-settings"; screenshot.lifetime = .keepAlways; add(screenshot)
            app.terminate()
        }
    }

    func testLyricsCanCloseAndNowPlayingDismissesWithSwipe() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestLyrics", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["now_playing_close"])
        let lyrics = app.buttons["now_playing_lyrics"]
        for _ in 0..<3 where !lyrics.isHittable { app.swipeUp() }
        wait(lyrics)
        lyrics.tap()
        let close = app.buttons["lyrics_close"]
        wait(close)
        XCTAssertTrue(close.isHittable)
        let openingLine = app.staticTexts["A long opening lyric that wraps naturally across the screen"].firstMatch
        wait(openingLine)
        XCTAssertTrue(openingLine.isHittable)
        XCTAssertGreaterThan(openingLine.frame.minY, close.frame.maxY)
        XCTAssertLessThan(openingLine.frame.minY, app.frame.midY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "fullscreen-lyrics"; screenshot.lifetime = .keepAlways; add(screenshot)
        // Tapping the current lyric hides chrome immediately; dragging restores it.
        openingLine.tap()
        let tapHidesChrome = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [tapHidesChrome], timeout: 2), .completed)
        app.swipeUp()
        wait(close)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 6), .completed)
        app.swipeDown()
        wait(close)
        app.buttons["Search Lyrics"].tap()
        let search = app.textFields["Search Lyrics"]
        wait(search)
        XCTAssertGreaterThan(search.frame.width, app.frame.width * 0.5)
        XCTAssertGreaterThan(search.frame.minX, close.frame.maxX)
        search.typeText("quiet")
        let searchScreenshot = XCTAttachment(screenshot: app.screenshot())
        searchScreenshot.name = "fullscreen-lyrics-search"; searchScreenshot.lifetime = .keepAlways; add(searchScreenshot)
        XCTAssertTrue(close.isHittable)
        close.tap()
        wait(app.buttons["now_playing_close"])
        // Center-screen drags may start on a player control, which owns its touch.
        let handle = app.descendants(matching: .any)["now_playing_dismiss_handle"].firstMatch
        wait(handle)
        XCTAssertTrue(handle.isHittable)
        let dragStart = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        dragStart.press(forDuration: 0.05, thenDragTo: dragStart.withOffset(CGVector(dx: 0, dy: 180)))
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["now_playing_close"])
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    }

    func testNowPlayingLargeCoverKeepsControlsReachable() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-AppleLanguages", "(en)"])
        app.launch()
        let repeatButton = app.buttons["now_playing_repeat"]
        wait(repeatButton)
        let cover = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(cover)
        XCTAssertGreaterThanOrEqual(cover.frame.width, app.frame.width - 64)
        for _ in 0..<3 where !repeatButton.isHittable { scrollPlayer(app, up: true) }
        XCTAssertTrue(repeatButton.isHittable)
        XCTAssertLessThan(repeatButton.frame.maxY, app.frame.height - 20)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "now-playing-lower-controls"; attachment.lifetime = .keepAlways; add(attachment)
    }
}

extension MedioUITests {
    func testPortraitCoverFillsPlayerWidthWithShortLyricsDisabled() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestMixAudio", "-medioUITestArtwork", "-medio.player.lyricsPreviewEnabled", "NO", "-AppleLanguages", "(en)"])
        app.launch()
        let cover = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(cover, timeout: 15)
        XCTAssertGreaterThanOrEqual(cover.frame.width, app.frame.width - 64)
        XCTAssertEqual(cover.frame.height, cover.frame.width, accuracy: 2)
        XCTAssertFalse(app.buttons["now_playing_shortLyrics"].exists)
        let play = app.buttons["now_playing_playPause"]
        for _ in 0..<3 where !play.isHittable { scrollPlayer(app, up: true) }
        XCTAssertTrue(play.isHittable)
    }

    func testPlayerLongPressCanBeDisabledAndMenuStillEdits() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medio.player.longPressEdit", "NO", "-medio.player.swipeTracks", "NO"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        let artwork = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(artwork)
        artwork.press(forDuration: 0.8)
        XCTAssertFalse(app.buttons["Remove Cover Art"].exists)
        app.buttons["now_playing_options"].tap()
        wait(app.buttons["Edit"])
        app.buttons["Edit"].tap()
        wait(app.buttons["Remove Cover Art"])
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["Remove Cover Art"].exists)
        XCTAssertTrue(app.staticTexts["Example Video"].exists)
        artwork.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(forDuration: 0.1, thenDragTo: artwork.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
        XCTAssertTrue(app.staticTexts["Example Video"].exists, "Disabled swipes must keep the current song")
    }
    func testPlayerSwipeChangesSongs() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medio.player.swipeTracks", "YES"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        wait(app.staticTexts["Example Video"])
        let artwork = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        let y = artwork.frame.minY - 18
        let right = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.9, dy: y))
        let left = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.1, dy: y))
        right.press(forDuration: 0.05, thenDragTo: left)
        wait(app.staticTexts["Song One"])
        left.press(forDuration: 0.05, thenDragTo: right)
        wait(app.staticTexts["Example Video"])
    }
}

extension MedioUITests {
    func testBackgroundLongPressEditsByDefault() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.14)).press(forDuration: 0.8)
        wait(app.buttons["Remove Cover Art"])
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["Remove Cover Art"].exists)
    }
}

extension MedioUITests {
    func testIdlePreparationSettingIsInPerformanceAndPersists() {
        let arguments = ["-medioInitialRoute", "settings"]
        let app = makeApp(arguments: arguments)
        app.launch()
        wait(app.buttons["settings_category_performance"], timeout: 15)
        app.buttons["settings_category_performance"].tap()
        let toggle = app.switches["Prepare Vocals & Music While Idle"]
        wait(toggle)
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        app.terminate()
        let restored = makeApp(reset: false, arguments: arguments)
        restored.launch()
        wait(restored.buttons["settings_category_performance"], timeout: 15)
        restored.buttons["settings_category_performance"].tap()
        wait(restored.switches["Prepare Vocals & Music While Idle"])
        XCTAssertEqual(restored.switches["Prepare Vocals & Music While Idle"].value as? String, "0")
    }
}

extension MedioUITests {
    func testPlayerMetadataSettingsPersistAndShowAlbum() {
        let app = makeApp(arguments: ["-medioInitialRoute", "settings"])
        app.launch()
        wait(app.buttons["settings_category_playback"], timeout: 15)
        app.buttons["settings_category_playback"].tap()
        let full = app.switches["Show Album & Release Year in Now Playing"]
        wait(full)
        enableSwitch(full)
        let mini = app.switches["Show Album & Release Year in Mini Player"]
        for _ in 0..<4 where !mini.isHittable { app.swipeUp() }
        wait(mini)
        enableSwitch(mini)
        app.terminate()
        let restored = makeApp(reset: false, arguments: ["-medioUITestMixAudio", "-medioUITestStartPaused", "-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying"])
        restored.launch()
        wait(restored.buttons["now_playing_options"], timeout: 15)
        let album = restored.staticTexts["now_playing_album"]
        for _ in 0..<4 where !album.isHittable { scrollPlayer(restored, up: true) }
        wait(album)
        XCTAssertTrue(album.isHittable)
        XCTAssertEqual(album.label, "Example Album")
        restored.buttons["now_playing_close"].tap()
        if #available(iOS 26.0, *) {
            let miniPlayer = restored.buttons["mini_player_glass"]
            wait(miniPlayer)
            let albumDisplayed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "Example Album"), object: miniPlayer)
            XCTAssertEqual(XCTWaiter.wait(for: [albumDisplayed], timeout: 5), .completed)
        } else {
            wait(restored.staticTexts["Example Album"])
        }
    }
}


extension MedioUITests {
    func testPlayerButtonsAndDisabledLyricsNeverSwipeSongs() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medio.player.swipeTracks", "YES"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        wait(app.staticTexts["Example Video"])
        for _ in 0..<5 where !app.buttons["now_playing_playPause"].isHittable { scrollPlayer(app, up: true) }
        let play = app.buttons["now_playing_playPause"]
        wait(play)
        play.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).press(forDuration: 0.05,
            thenDragTo: play.coordinate(withNormalizedOffset: CGVector(dx: -0.8, dy: 0.5)))
        XCTAssertTrue(app.staticTexts["Example Video"].exists)
        for _ in 0..<5 where !app.buttons["now_playing_lyrics"].isHittable { scrollPlayer(app, up: true) }
        let lyrics = app.buttons["now_playing_lyrics"]
        wait(lyrics)
        XCTAssertFalse(lyrics.isEnabled)
        lyrics.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05,
            thenDragTo: lyrics.coordinate(withNormalizedOffset: CGVector(dx: 3, dy: 0.5)))
        XCTAssertTrue(app.staticTexts["Example Video"].exists, "A disabled control must still block song navigation")
        XCTAssertTrue(app.buttons["now_playing_close"].exists)
    }
    func testLiveLyricsControlCanBeAdded() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestLyrics", "-medioUITestArtwork"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        app.buttons["now_playing_options"].tap()
        app.buttons["Customize Player"].tap()
        app.buttons["Remove Cover Art"].tap()
        let removePreview = app.buttons["Remove Live Lyrics"]
        for _ in 0..<6 where !removePreview.isHittable { scrollPlayer(app, up: true) }
        wait(removePreview)
        removePreview.tap()
        for _ in 0..<8 where !app.buttons["player_add_control"].isHittable { scrollPlayer(app, up: true) }
        app.buttons["player_add_control"].tap()
        wait(app.navigationBars["Add a Control"])
        let search = app.searchFields["player_controls_search"]
        wait(search); search.tap(); search.typeText("Live Lyrics")
        wait(app.buttons["add_player_lyricsPreview"])
        app.buttons["add_player_lyricsPreview"].tap()
        app.buttons["Done"].tap()
        for _ in 0..<6 where !app.buttons["now_playing_lyricsPreview"].isHittable { scrollPlayer(app, up: true) }
        wait(app.buttons["now_playing_lyricsPreview"])
        XCTAssertTrue(app.buttons["now_playing_lyricsPreview"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Live lyrics player control"; shot.lifetime = .keepAlways; add(shot)
    }
}


extension MedioUITests {
    func testWidgetTranslationAndHapticSettings() {
        let app = makeApp(arguments: ["-medioInitialRoute", "settings"])
        app.launch()
        wait(app.buttons["settings_category_playback"], timeout: 15)
        app.buttons["settings_category_playback"].tap()
        for _ in 0..<7 where !app.buttons["settings_widget_transport"].exists || !app.buttons["settings_widget_transport"].isHittable { app.swipeUp() }
        wait(app.buttons["settings_widget_transport"]); app.buttons["settings_widget_transport"].tap()
        app.buttons["Back / Forward 15 Seconds"].tap()
        goBack(app, to: "Settings")
        app.buttons["settings_category_lyrics"].tap()
        for _ in 0..<5 where !app.buttons["lyrics_translation_mode"].exists || !app.buttons["lyrics_translation_mode"].isHittable { app.swipeUp() }
        wait(app.buttons["lyrics_translation_mode"]); app.buttons["lyrics_translation_mode"].tap()
        app.buttons["Translation Under Original"].tap()
        goBack(app, to: "Settings")
        app.buttons["settings_category_playback"].tap()
        for _ in 0..<4 where !app.switches["Haptic Feedback"].exists || !app.switches["Haptic Feedback"].isHittable { app.swipeUp() }
        wait(app.switches["Haptic Feedback"])
        XCTAssertEqual(app.switches["Haptic Feedback"].value as? String, "1")
        app.switches["Haptic Feedback"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["Haptic Feedback"].value as? String, "0")
    }
}


extension MedioUITests {
    func testLikesAppearFirstInSavedAndLowPowerSettingExists() {
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        for _ in 0..<6 where !app.buttons["now_playing_favorite"].isHittable { scrollPlayer(app, up: true) }
        app.buttons["now_playing_favorite"].tap()
        app.buttons["now_playing_close"].tap()
        app.tabBars.buttons["Saved"].tap()
        wait(app.buttons["saved_likes"])
        app.buttons["saved_likes"].tap()
        wait(app.navigationBars["Favorites"])
        app.terminate()
        let settings = makeApp(reset: false, arguments: ["-medioInitialRoute", "settings"])
        settings.launch()
        wait(settings.buttons["settings_category_performance"], timeout: 15)
        settings.buttons["settings_category_performance"].tap()
        wait(settings.switches["Low Power Mode: Media Only"])
        XCTAssertEqual(settings.switches["Low Power Mode: Media Only"].value as? String, "1")
    }
    func testLibraryLoadingCoversTheScreenOnConstrainedDevices() {
        let app = makeApp(arguments: ["-medioUITestEmptyLibrary", "-medioUITestSlowLibrary", "-medioUITestLegacyLoading", "-medioUITestScanProgress", "-AppleLanguages", "(en)"])
        app.launch()
        let screen = app.descendants(matching: .any)["library_updating_screen"].firstMatch
        wait(screen, timeout: 10)
        XCTAssertGreaterThan(screen.frame.height, app.frame.height * 0.8)
        let percentage = app.staticTexts["library_scan_percent"]
        wait(percentage)
        let advances = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "25"), object: percentage)
        XCTAssertEqual(XCTWaiter.wait(for: [advances], timeout: 8), .completed)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "scanned 25 of 100")).firstMatch.exists)
        captureRemoteScreen("Library — full-screen percentage and scan phase")
        wait(app.buttons["home_empty_import"], timeout: 20)
        XCTAssertFalse(screen.exists)
    }

    func testInitialLibraryScanShowsLoadingBeforeAnEmptyLibrary() {
        let app = makeApp(arguments: [
            "-medioUITestEmptyLibrary", "-medioUITestSlowLibrary",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ])
        app.launch()

        let loading = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR identifier == %@", "library_loading_status", "library_loading_notice")).firstMatch
        wait(loading, timeout: 10)
        XCTAssertFalse(app.descendants(matching: .any)["library_empty_state"].firstMatch.exists,
                       "A pending first scan must not report that the library is empty")
        XCTAssertFalse(app.buttons["home_empty_import"].exists)
        let loadingShot = XCTAttachment(screenshot: app.screenshot())
        loadingShot.name = "initial-library-loading"
        loadingShot.lifetime = .keepAlways
        add(loadingShot)

        let empty = app.descendants(matching: .any)["library_empty_state"].firstMatch
        wait(empty, timeout: 20)
        XCTAssertFalse(loading.exists)
        XCTAssertTrue(app.staticTexts["No Files Yet"].exists)
        XCTAssertTrue(app.buttons["home_empty_import"].isHittable)
    }

    func testEmptyLibraryImportButtonStaysCenteredAtStandardAndLargestText() {
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityXXXL"] {
            let app = makeApp(arguments: [
                "-medioUITestEmptyLibrary", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                "-UIPreferredContentSizeCategoryName", size
            ])
            app.launch()
            let empty = app.descendants(matching: .any)["library_empty_state"].firstMatch
            for _ in 0..<8 where !empty.exists { app.swipeUp() }
            wait(empty, timeout: 15)
            let button = app.buttons["home_empty_import"]
            wait(button)
            for _ in 0..<4 where !button.isHittable { app.swipeUp() }
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertEqual(button.frame.midX, empty.frame.midX, accuracy: 3,
                           "The import action must stay centered within the empty state")

            XCTAssertEqual(button.label, "Import from Files")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "empty-library-import-\(size)"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    func testFailedInitialLibraryScanOffersRetryAndNeverShowsEmpty() {
        let app = makeApp(arguments: [
            "-medioUITestLibraryFailure", "-medioUITestSlowLibrary",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ])
        app.launch()
        let error = app.descendants(matching: .any)["library_error_state"].firstMatch
        wait(error, timeout: 20)
        let errorElements = app.descendants(matching: .any)
        wait(errorElements.matching(NSPredicate(format: "label CONTAINS %@", "Couldn’t Load Library")).firstMatch)
        wait(errorElements.matching(NSPredicate(format: "label CONTAINS %@", "Some library files could not be read. Try updating the library again.")).firstMatch)
        XCTAssertFalse(app.descendants(matching: .any)["library_empty_state"].firstMatch.exists)
        XCTAssertFalse(app.buttons["home_empty_import"].exists)
        let retry = app.buttons["Try Again"]
        XCTAssertTrue(retry.isHittable)
        let failureShot = XCTAttachment(screenshot: app.screenshot())
        failureShot.name = "initial-library-failure-with-retry"
        failureShot.lifetime = .keepAlways
        add(failureShot)

        retry.tap()
        let loading = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR identifier == %@", "library_loading_status", "library_loading_notice")).firstMatch
        wait(loading, timeout: 8)
        XCTAssertFalse(error.exists, "Retry must begin a fresh scan")
        XCTAssertFalse(app.descendants(matching: .any)["library_empty_state"].firstMatch.exists)
        // The deliberately failing source stays unavailable. A second error
        // proves that retry completed instead of leaving a stuck spinner.
        wait(error, timeout: 20)
        XCTAssertTrue(retry.isHittable)
        XCTAssertFalse(loading.exists)
    }

    func testLargestTextPlayerUsesNativeSeekSliderWithoutOverlappingControls() {
        let app = makeApp(arguments: [
            "-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying",
            "-medioUITestWhitePlayerBackground", "-medioUITestLyrics",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ])
        app.launch()
        wait(app.buttons["now_playing_close"], timeout: 15)
        wait(app.descendants(matching: .any)["now_playing_accessible_layout"].firstMatch)

        let title = app.descendants(matching: .any)["now_playing_title"].firstMatch
        let slider = app.sliders["now_playing_seek"]
        let controls: [(String, XCUIElement)] = [
            ("title", title), ("seek", slider),
            ("previous", app.buttons["now_playing_previous"]),
            ("playPause", app.buttons["now_playing_playPause"]),
            ("next", app.buttons["now_playing_next"]),
            ("shuffle", app.buttons["now_playing_shuffle"]),
            ("repeat", app.buttons["now_playing_repeat"]),
            ("favorite", app.buttons["now_playing_favorite"]),
            ("queue", app.buttons["now_playing_queue"])
        ]

        for targetName in ["title", "seek", "playPause", "repeat", "queue"] {
            let target = controls.first { $0.0 == targetName }!.1
            for _ in 0..<10 where !target.isHittable { scrollPlayer(app, up: true) }
            wait(target)
            XCTAssertTrue(target.isHittable, "\(targetName) must remain reachable at the largest text size")

            let visible = controls.filter { $0.1.exists && $0.1.isHittable }
            for index in visible.indices {
                let (name, element) = visible[index]
                XCTAssertGreaterThanOrEqual(element.frame.minX, app.frame.minX)
                XCTAssertLessThanOrEqual(element.frame.maxX, app.frame.maxX)
                if name != "title" { XCTAssertGreaterThanOrEqual(element.frame.height, 44 - 0.001) }
                for otherIndex in visible.indices where otherIndex > index {
                    let (otherName, other) = visible[otherIndex]
                    let overlap = element.frame.intersection(other.frame)
                    XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1,
                                  "\(name) overlaps \(otherName) at the largest text size")
                }
            }

            if targetName == "seek" {
                XCTAssertTrue(slider.isEnabled)
                XCTAssertEqual(slider.label, "Playback Position")
                XCTAssertTrue((slider.value as? String)?.contains(" of ") == true,
                              "VoiceOver should receive elapsed and total time")
                slider.adjust(toNormalizedSliderPosition: 0.5)
                XCTAssertTrue(app.buttons["now_playing_close"].exists,
                              "Adjusting playback must not dismiss the player")
            }

            if ["title", "seek", "repeat"].contains(targetName) {
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "white-custom-player-largest-text-\(targetName)"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
    }

    func testLargestTextHomeKeepsPriorityLabelsAndNavigationReadable() {
        let app = makeApp(arguments: [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ])
        app.launch()
        let favorites = app.buttons["Favorites"].firstMatch
        let next = app.buttons["Choose priority folder 2"]
        wait(favorites, timeout: 15)
        wait(next)
        XCTAssertGreaterThan(favorites.frame.width, app.frame.width * 0.8)
        XCTAssertGreaterThan(next.frame.width, app.frame.width * 0.8)
        XCTAssertLessThanOrEqual(favorites.frame.maxY, next.frame.minY)
        XCTAssertFalse(app.descendants(matching: .any)["ipad_sidebar"].firstMatch.exists,
                       "Large text needs full-width navigation instead of fragmented sidebar labels")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "largest-text-home-navigation"
        shot.lifetime = .keepAlways
        add(shot)
        let search = app.searchFields["Search"].firstMatch
        if !search.waitForExistence(timeout: 1) {
            let searchButton = app.navigationBars.buttons["Search"].firstMatch
            wait(searchButton)
            searchButton.tap()
        }
        wait(search)
        search.tap()
        search.typeText("Song One")
        wait(app.buttons["file_item_Song One"])
        let result = XCTAttachment(screenshot: app.screenshot())
        result.name = "largest-text-home-search"
        result.lifetime = .keepAlways
        add(result)
    }

}

extension MedioUITests {
    private func tapTrailingSwitch(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            .withOffset(CGVector(dx: -24, dy: 0)).tap()
    }

    private func enableSwitch(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        setSwitch(element, on: true, file: file, line: line)
    }

    private func setSwitch(_ element: XCUIElement, on: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let desiredValue = NSPredicate(format: "value == %@", on ? "1" : "0")
        guard !desiredValue.evaluate(with: element) else { return }
        element.tap()
        let tapped = XCTNSPredicateExpectation(predicate: desiredValue, object: element)
        guard XCTWaiter.wait(for: [tapped], timeout: 2) != .completed else { return }
        if !desiredValue.evaluate(with: element) {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        }
        let changed = XCTNSPredicateExpectation(predicate: desiredValue, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed,
                       "Expected \(element.identifier) to turn \(on ? "on" : "off")", file: file, line: line)
    }

    func testLiveLyricsRemainUsableInLandscape() {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = makeApp(arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "lyrics", "-medioUITestLyrics", "-medio.lyrics.keepPlaybackControls", "YES", "-AppleLanguages", "(en)"])
        app.launch()
        if !app.buttons["lyrics_close"].waitForExistence(timeout: 1) { app.swipeUp() }
        wait(app.buttons["lyrics_close"], timeout: 15)
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(app.descendants(matching: .any)["lyrics_landscape_layout"].firstMatch)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        let close = app.buttons["lyrics_close"]
        let play = app.buttons["lyrics_play_pause"]
        wait(play)
        XCTAssertTrue(play.isHittable)
        XCTAssertGreaterThanOrEqual(play.frame.height, 44)
        // Playback controls remain available when the lyric header auto-hides.
        // Exercising one also reveals the close button before taking the capture.
        play.tap()
        let revealed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 5), .completed)
        let translate = app.buttons["lyrics_translate"]
        XCTAssertTrue(translate.isHittable)
        XCTAssertTrue(translate.label.contains("Translate"))
        translate.tap()
        wait(app.switches["settings_lyrics_translate_button"])
        app.buttons["Done"].tap()
        play.tap()
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 5), .completed)
        XCTAssertGreaterThanOrEqual(play.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(play.frame.maxX, app.frame.maxX)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Landscape live lyrics"; shot.lifetime = .keepAlways; add(shot)
        close.tap()
        wait(app.buttons["now_playing_close"])
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        // iPad can return to a narrow native sheet while the device remains landscape.
        if UIDevice.current.userInterfaceIdiom == .phone {
            wait(app.buttons["now_playing_playPause"])
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
        } else {
            wait(app.buttons["now_playing_artwork"])
        }
        XCTAssertTrue(app.buttons["now_playing_close"].isHittable)
        let player = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        player.name = "Landscape player"; player.lifetime = .keepAlways; add(player)
    }

    func testLyricsPreviewAndAnimatedArtworkPreferencesPersist() {
        let arguments = ["-medioInitialRoute", "settings", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: arguments)
        app.launch()
        for (category, identifiers) in [("lyrics", ["settings_lyrics_preview", "settings_lyrics_translate_button"]), ("playback", ["settings_animated_artwork"])] {
            wait(app.buttons["settings_category_" + category], timeout: 15)
            app.buttons["settings_category_" + category].tap()
            for identifier in identifiers {
                let toggle = app.switches[identifier]
                for _ in 0..<8 where !toggle.isHittable { app.swipeUp() }
                wait(toggle); XCTAssertEqual(toggle.value as? String, "1"); tapTrailingSwitch(toggle)
                XCTAssertEqual(toggle.value as? String, "0")
            }
            goBack(app, to: "Settings")
        }
        app.terminate()
        let restored = makeApp(reset: false, arguments: arguments)
        restored.launch()
        for (category, identifiers) in [("lyrics", ["settings_lyrics_preview", "settings_lyrics_translate_button"]), ("playback", ["settings_animated_artwork"])] {
            wait(restored.buttons["settings_category_" + category], timeout: 15)
            restored.buttons["settings_category_" + category].tap()
            for identifier in identifiers {
                let toggle = restored.switches[identifier]
                for _ in 0..<8 where !toggle.isHittable { restored.swipeUp() }
                wait(toggle); XCTAssertEqual(toggle.value as? String, "0")
            }
            goBack(restored, to: "Settings")
        }
        restored.terminate()
        let player = makeApp(reset: false, arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "nowplaying", "-medioUITestLyrics", "-AppleLanguages", "(en)"])
        player.launch()
        wait(player.buttons["now_playing_options"], timeout: 15)
        XCTAssertFalse(player.buttons["now_playing_shortLyrics"].exists)
        XCTAssertTrue(player.buttons["now_playing_lyricsPreview"].exists)
        player.buttons["now_playing_options"].tap()
        player.buttons["Customize Player"].tap()
        let savedPreview = player.buttons["Remove Live Lyrics"]
        for _ in 0..<8 where !savedPreview.isHittable { scrollPlayer(player, up: true) }
        wait(savedPreview)
        player.terminate()
        let lyrics = makeApp(reset: false, arguments: ["-medioStartFirstPlayable", "-medioInitialRoute", "lyrics", "-medioUITestLyrics", "-AppleLanguages", "(en)"])
        lyrics.launch()
        wait(lyrics.buttons["lyrics_close"], timeout: 15)
        XCTAssertFalse(lyrics.buttons["lyrics_translate"].exists)
    }

    func testAlbumAutoMixAllowsEditingAndRestoresCustomTransition() {
        let arguments = ["-medioInitialTab", "library", "-medioUITestMixAudio", "-medioUITestArtwork", "-medio.appearance", "dark", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: arguments)
        app.launch()
        wait(app.buttons["Example Album"], timeout: 15)
        app.buttons["Example Album"].tap()
        let mix = app.buttons["collection_automix"]
        wait(mix)
        XCTAssertTrue(mix.isEnabled)
        mix.tap()
        let enabled = app.switches["automix_enabled"]
        wait(enabled)
        XCTAssertEqual(enabled.value as? String, "0")
        tapTrailingSwitch(enabled)
        XCTAssertEqual(enabled.value as? String, "1")
        let playMix = app.buttons["automix_play"]
        playMix.tap()
        let mixPlaying = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pause"), object: playMix)
        XCTAssertEqual(XCTWaiter.wait(for: [mixPlaying], timeout: 5), .completed)
        playMix.tap()
        let mixPaused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Play Mix"), object: playMix)
        XCTAssertEqual(XCTWaiter.wait(for: [mixPaused], timeout: 5), .completed)
        playMix.tap()
        captureRemoteScreen("Mix — tracks and transitions")
        let transition = app.buttons["automix_transition_0"]
        for _ in 0..<6 where !transition.isHittable { app.swipeUp() }
        wait(transition)
        transition.tap()
        wait(app.descendants(matching: .any)["automix_waveforms"].firstMatch, timeout: 15)
        captureRemoteScreen("Mix transition — real audio waveforms")
        let preview = app.buttons["automix_preview"]
        wait(preview); preview.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Stop Preview"), object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)
        preview.tap()
        let custom = app.switches["automix_custom_transition"]
        for _ in 0..<5 where !custom.isHittable { app.swipeUp() }
        wait(custom)
        tapTrailingSwitch(custom)
        XCTAssertEqual(custom.value as? String, "1")
        let duration = app.sliders["automix_duration"]
        for _ in 0..<5 where !duration.isHittable { app.swipeUp() }
        wait(duration)
        duration.adjust(toNormalizedSliderPosition: 0.4)
        let savedDuration = duration.value as? String
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "AutoMix transition editor"; screenshot.lifetime = .keepAlways; add(screenshot)
        let save = app.buttons["automix_save_transition"]; wait(save); save.tap()
        app.terminate()
        let restored = makeApp(reset: false, arguments: arguments)
        restored.launch()
        wait(restored.buttons["Example Album"], timeout: 15)
        restored.buttons["Example Album"].tap()
        wait(restored.buttons["collection_automix"])
        restored.buttons["collection_automix"].tap()
        wait(restored.switches["automix_enabled"])
        XCTAssertEqual(restored.switches["automix_enabled"].value as? String, "1")
        let saved = restored.buttons["automix_transition_0"]
        for _ in 0..<6 where !saved.isHittable { restored.swipeUp() }
        saved.tap()
        wait(restored.switches["automix_custom_transition"])
        XCTAssertEqual(restored.switches["automix_custom_transition"].value as? String, "1")
        let restoredDuration = restored.sliders["automix_duration"]
        for _ in 0..<5 where !restoredDuration.isHittable { restored.swipeUp() }
        XCTAssertEqual(restoredDuration.value as? String, savedDuration)
    }
    private func addExternalFixtureServer(_ app: XCUIApplication, deviceEnabled: Bool, includeInLibrary: Bool = false) {
        wait(app.buttons["settings_category_general"], timeout: 15)
        for _ in 0..<6 where !app.buttons["settings_category_storage"].isHittable { app.swipeUp() }
        wait(app.buttons["settings_category_storage"], timeout: 15)
        app.buttons["settings_category_storage"].tap()
        wait(app.buttons["settings_external_servers"])
        app.buttons["settings_external_servers"].tap()
        wait(app.switches["sources_device_enabled"])
        if !deviceEnabled { tapTrailingSwitch(app.switches["sources_device_enabled"]) }
        app.buttons["sources_add_server"].tap()
        wait(app.textFields["server_nickname"])
        if app.buttons["server_enable_internet"].exists { app.buttons["server_enable_internet"].tap() }
        app.textFields["server_nickname"].tap(); app.textFields["server_nickname"].typeText("Home Server")
        app.textFields["server_address"].tap(); app.textFields["server_address"].typeText("https://medio-test.invalid")
        app.buttons["server_authentication"].tap()
        app.buttons["No Login"].tap()
        let test = app.buttons["server_test_connection"]
        for _ in 0..<4 where !test.isHittable { app.swipeUp() }
        test.tap()
        wait(app.staticTexts["Connection Verified"], timeout: 10)
        if includeInLibrary {
            let include = app.switches["server_show_in_library"]
            for _ in 0..<6 where !include.isHittable { app.swipeUp() }
            tapTrailingSwitch(include)
        }
        app.buttons["server_save"].tap()
        wait(app.buttons["sources_add_server"])
    }

    private func captureRemoteScreen(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
    }

    func testExternalServerNicknameAndLibraryVisibilityPersist() {
        let arguments = ["-medioInitialRoute", "settings", "-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: arguments); app.launch()
        addExternalFixtureServer(app, deviceEnabled: true)
        app.terminate()
        let home = makeApp(reset: false, arguments: ["-medioInitialTab", "home", "-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"])
        home.launch(); wait(home.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "source_server_")).firstMatch, timeout: 15)
        XCTAssertFalse(home.descendants(matching: .any)["source_directories"].exists)
        XCTAssertTrue(home.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "source_server_")).firstMatch.exists)
        captureRemoteScreen("Home — files and server entry")
        home.terminate()
        let personal = makeApp(reset: false, arguments: ["-medioInitialTab", "library", "-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"])
        personal.launch(); wait(personal.buttons["Example Album"], timeout: 15)
        XCTAssertFalse(personal.descendants(matching: .any)["source_directories"].exists)
        personal.terminate()
        let settings = makeApp(reset: false, arguments: arguments); settings.launch()
        wait(settings.buttons["settings_category_storage"], timeout: 15)
        settings.buttons["settings_category_storage"].tap(); settings.buttons["settings_external_servers"].tap()
        wait(settings.buttons["sources_add_server"])
        settings.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "edit_server_")).firstMatch.tap()
        let include = settings.switches["server_show_in_library"]
        for _ in 0..<6 where !include.isHittable { settings.swipeUp() }
        tapTrailingSwitch(include); settings.buttons["server_save"].tap(); settings.terminate()
        let library = makeApp(reset: false, arguments: ["-medioInitialTab", "library", "-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"])
        library.launch(); wait(library.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "unified_item_")).matching(NSPredicate(format: "identifier CONTAINS %@", "/albums/")).firstMatch, timeout: 15)
        XCTAssertFalse(library.descendants(matching: .any)["source_directories"].exists)
        captureRemoteScreen("Library — combined server albums")
        let search = library.searchFields.firstMatch
        for _ in 0..<4 where !search.isHittable { library.swipeDown() }
        search.tap(); search.typeText("Example")
        wait(library.buttons["unified_item_local/album/Example Album"], timeout: 15)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "Library — device album in combined search"; shot.lifetime = .keepAlways; add(shot)
    }

    func testExternalCatalogLoadsContinuouslyWithoutPageControls() {
        let fixture = ["-medioUITestRemoteCatalog", "-medioUITestRemotePaginatedSongs", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        app.launch(); addExternalFixtureServer(app, deviceEnabled: false, includeInLibrary: true); app.terminate()
        let browser = makeApp(reset: false, arguments: ["-medioInitialTab", "library"] + fixture)
        browser.launch()
        let picker = browser.segmentedControls["library_category_picker"]
        wait(picker, timeout: 15); picker.buttons["Songs"].tap()
        let first = browser.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", "/songs/song-0")).firstMatch
        wait(first, timeout: 15)
        XCTAssertFalse(browser.buttons["unified_page_jump"].exists)
        XCTAssertFalse(browser.buttons["remote_next_page"].exists)
        let next = browser.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", "/songs/paging-next-0")).firstMatch
        let list = browser.descendants(matching: .any)["unified_music_library"].firstMatch
        wait(list)
        for _ in 0..<5 where !next.isHittable { list.swipeUp() }
        XCTAssertTrue(next.waitForExistence(timeout: 10), "Scrolling should append another batch without a page transition")
        XCTAssertTrue(next.isHittable)
        captureRemoteScreen("Library — continuous server songs")
    }

    func testRemoteDownloadShowsProgressSpeedAndRemoval() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: true); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "home"] + fixture)
        app.launch()
        let server = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "source_server_")).firstMatch
        wait(server, timeout: 15); server.tap()
        let folder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_directory/")).firstMatch
        wait(folder, timeout: 15); folder.tap()
        let song = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_song/")).firstMatch
        wait(song, timeout: 15); song.press(forDuration: 0.8)
        app.buttons["Download"].tap()
        let progress = app.descendants(matching: .any)["remote_download_progress"].firstMatch
        wait(progress, timeout: 5)
        XCTAssertTrue(progress.label.contains("%"))
        XCTAssertTrue(progress.label.contains("/s"))
        captureRemoteScreen("Download — file background, percentage and speed")
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: progress)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 20), .completed)
        song.press(forDuration: 0.8)
        wait(app.buttons["Remove Download"])
        captureRemoteScreen("Download — completed file offers removal")
        app.buttons["Remove Download"].tap()
        song.press(forDuration: 0.8)
        wait(app.buttons["Download"])
        XCTAssertFalse(app.buttons["Remove Download"].exists)
    }

    func testExternalServerUsesHomeDirectoryLayoutsAndNestedPlayback() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: true); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "home"] + fixture)
        app.launch()
        let server = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "source_server_")).firstMatch
        wait(server, timeout: 15); server.tap()
        let folder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_directory/")).firstMatch
        wait(folder, timeout: 15)
        XCTAssertFalse(app.buttons["remote_item_folder/1"].exists, "The sole root music folder is transparent")
        XCTAssertFalse(app.descendants(matching: .any)["remote_catalog_kind"].exists)
        XCTAssertFalse(app.buttons["remote_next_page"].exists)
        captureRemoteScreen("Server — directory contents directly")
        app.buttons["remote_source_options"].tap()
        captureRemoteScreen("Server — actions before view and sort options")
        app.buttons["About Server"].tap()
        wait(app.navigationBars["About Server"])
        wait(app.staticTexts["First Connected"])
        captureRemoteScreen("Server — connection history and metadata")
        app.buttons["sheet_close"].tap()
        wait(folder)
        app.buttons["remote_source_options"].tap(); app.buttons["Icons"].tap()
        wait(folder); captureRemoteScreen("Server — shared Icons view")
        folder.tap()
        let song = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_song/")).firstMatch
        wait(song, timeout: 15)
        captureRemoteScreen("Server — music inside a folder")
        song.tap(); wait(app.buttons["mini_player_glass"])
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(song); captureRemoteScreen("Server directory — landscape")
        XCUIDevice.shared.orientation = .portrait
        // UIKit rotation continues briefly after accessibility reports portrait.
        let rotationSettled = expectation(description: "Portrait rotation settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { rotationSettled.fulfill() }
        wait(for: [rotationSettled], timeout: 2)
        goBack(app, to: "Home Server")
        wait(app.navigationBars["Home Server"])
        app.buttons["remote_source_options"].tap(); app.buttons["List"].tap()
        wait(folder)
        let search = app.searchFields.firstMatch
        for _ in 0..<4 where !search.isHittable { app.swipeDown() }
        search.tap(); search.typeText("no-matches")
        wait(app.descendants(matching: .any)["remote_empty"].firstMatch, timeout: 15)
        captureRemoteScreen("Server directory — empty search")
    }

    func testLibraryUpdateCoversWholeScreenAndRestoresBrowsing() {
        let app = makeApp(arguments: [
            "-medioInitialTab", "library", "-medioUITestSlowLibrary", "-medioUITestCachedLibraryRefresh",
            "-medioUITestLegacyLoading", "-AppleLanguages", "(en)"
        ])
        app.launch()
        let updating = app.descendants(matching: .any)["library_updating_screen"].firstMatch
        wait(updating, timeout: 10)
        let refreshHeading = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Updating Library"), object: updating)
        XCTAssertEqual(XCTWaiter.wait(for: [refreshHeading], timeout: 8), .completed)
        XCTAssertFalse(app.tabBars.buttons["Home"].isHittable)
        captureRemoteScreen("Library — full-screen updating state")
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: updating)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 20), .completed)
        wait(app.segmentedControls["library_category_picker"])
        XCTAssertTrue(app.tabBars.buttons["Home"].isHittable)
    }

    func testDisconnectedServerDoesNotCoverDeviceLibraryWithErrorBanner() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: true, includeInLibrary: true); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "library", "-medioUITestRemoteOffline"] + fixture)
        app.launch()
        let picker = app.segmentedControls["library_category_picker"]
        wait(picker, timeout: 20); picker.buttons["Songs"].tap()
        let device = app.buttons["Song One"]
        wait(device, timeout: 20)
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "unified_library_error_")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Cannot reach this server. Check the address, network and server status, then retry."].exists)
        device.tap()
        wait(app.buttons["Now Playing"])
        captureRemoteScreen("Library — device playback with a disconnected server")
    }

    func testServerManualAnalysisPersistsAndCreatesRadio() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: true, includeInLibrary: true); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "library"] + fixture)
        app.launch()
        let picker = app.segmentedControls["library_category_picker"]
        wait(picker, timeout: 15); picker.buttons["Songs"].tap()
        let song = app.buttons.matching(NSPredicate(format: "identifier CONTAINS %@", "/songs/song-0")).firstMatch
        wait(song, timeout: 15); song.press(forDuration: 1)
        app.buttons["About Media"].tap()
        let open = app.buttons["classification_open"]
        for _ in 0..<8 where !open.isHittable { app.swipeUp() }
        wait(open); open.tap()
        let analyze = app.buttons["classification_analyze"]
        for _ in 0..<8 where !analyze.isHittable { app.swipeUp() }
        wait(analyze); analyze.tap()
        let status = app.staticTexts["classification_status"]
        for _ in 0..<8 where !status.isHittable { app.swipeUp() }
        captureRemoteScreen("Server analysis — result status after processing")
        wait(status, timeout: 30)
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Analysis ready"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 30), .completed)
        XCTAssertFalse(status.label.contains("2003334207"))
        let energy = app.descendants(matching: .any)["classification_energy"].firstMatch
        for _ in 0..<8 where !energy.isHittable { app.swipeDown() }
        wait(energy)
        captureRemoteScreen("Server analysis — on-device measurements from authenticated audio")
        app.navigationBars.buttons["Done"].tap()
        for _ in 0..<8 where !open.isHittable { app.swipeUp() }
        open.tap()
        wait(energy, timeout: 15)
        let radio = app.buttons["classification_radio"]
        for _ in 0..<8 where !radio.isHittable { app.swipeUp() }
        wait(radio); radio.tap()
        let keep = app.buttons["Keep Radio Playlist"]
        wait(keep, timeout: 30)
        XCTAssertTrue(keep.isEnabled)
        captureRemoteScreen("Server analysis — saved estimates support radio creation")
        keep.tap()
        wait(app.navigationBars["Blue Hour Radio"])
        let duration = app.staticTexts["playlist_duration"]
        wait(duration)
        let count = Int(duration.label.split(separator: " ").first ?? "0") ?? 0
        XCTAssertGreaterThan(count, 1, "The saved station must contain matching songs as well as its seed")
        captureRemoteScreen("Server analysis — created radio playlist")
    }

    func testServerRadioAndNowPlayingArtistLink() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: true, includeInLibrary: true); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "library"] + fixture)
        app.launch()
        let picker = app.segmentedControls["library_category_picker"]
        wait(picker, timeout: 15); picker.buttons["Songs"].tap()
        let song = app.buttons.matching(NSPredicate(format: "identifier CONTAINS %@", "/songs/song-0")).firstMatch
        wait(song, timeout: 15); captureRemoteScreen("Library — combined songs with pinned categories"); song.press(forDuration: 1)
        app.buttons["Create Radio Station"].tap()
        let keep = app.buttons["Keep Radio Playlist"]
        wait(keep, timeout: 20)
        let hasMatches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: keep)
        XCTAssertEqual(XCTWaiter.wait(for: [hasMatches], timeout: 20), .completed, "Server radio must have more than its seed")
        captureRemoteScreen("Server radio — multiple matches with reasons")
        app.buttons["Done"].tap()
        wait(song); song.tap()
        let mini = app.buttons["mini_player_glass"]
        wait(mini); mini.tap()
        let link = app.buttons["now_playing_artist_Mara Ellis"]
        wait(link, timeout: 15)
        for _ in 0..<4 where !link.isHittable { scrollPlayer(app, up: true) }
        link.tap()
        wait(app.descendants(matching: .any)["artist_header"].firstMatch, timeout: 15)
        let artistSong = app.buttons["Blue Hour"]
        for _ in 0..<6 where !artistSong.exists { app.swipeUp() }
        wait(artistSong, timeout: 15)
        captureRemoteScreen("Now Playing artist — shared artist page with server music")
    }

    func testSettingsSeparateStorageLyricsAndSystemArtwork() {
        let args = ["-medioInitialRoute", "settings", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: args); app.launch()
        wait(app.buttons["settings_category_storage"], timeout: 15)
        app.buttons["settings_category_storage"].tap()
        wait(app.buttons["settings_external_servers"])
        captureRemoteScreen("Storage — device library and servers")
        app.terminate()
        let lyrics = makeApp(reset: false, arguments: args); lyrics.launch()
        wait(lyrics.buttons["settings_category_lyrics"]); lyrics.buttons["settings_category_lyrics"].tap()
        wait(lyrics.switches["settings_lyrics_preview"])
        XCTAssertFalse(lyrics.switches["settings_home_screen_lyrics"].exists)
        captureRemoteScreen("Lyrics — dedicated settings without widget")
        lyrics.terminate()
        let player = makeApp(reset: false, arguments: args); player.launch()
        wait(player.buttons["settings_category_playback"]); player.buttons["settings_category_playback"].tap()
        let artwork = player.switches["settings_lock_screen_artwork"]
        for _ in 0..<12 where !artwork.isHittable { player.swipeUp() }
        wait(artwork); XCTAssertEqual(artwork.value as? String, "1"); tapTrailingSwitch(artwork)
        XCTAssertEqual(artwork.value as? String, "0")
    }

    func testServerAlbumsAndArtistsUseDeviceCollectionPages() {
        let fixture = ["-medioUITestRemoteCatalog", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: true, includeInLibrary: true); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "library"] + fixture)
        app.launch()
        let picker = app.segmentedControls["library_category_picker"]
        wait(picker, timeout: 15)
        let album = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier CONTAINS %@", "unified_item_", "/albums/")).firstMatch
        wait(album, timeout: 15); album.tap()
        wait(app.descendants(matching: .any)["album_header"].firstMatch, timeout: 15)
        wait(app.buttons.matching(NSPredicate(format: "label IN %@", ["Blue Hour", "Coastline", "Afterglow", "Signals", "Night Air", "The Long Way"])).firstMatch, timeout: 15)
        XCTAssertFalse(app.descendants(matching: .any)["external_server_browser"].exists)
        captureRemoteScreen("Server album — shared device album page")
        goBack(app, to: "Library")
        picker.buttons["Artists"].tap()
        let artist = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier CONTAINS %@", "unified_item_", "/artists/")).firstMatch
        wait(artist, timeout: 15); artist.tap()
        wait(app.descendants(matching: .any)["artist_header"].firstMatch, timeout: 15)
        wait(app.buttons["Artist Options"])
        captureRemoteScreen("Server artist — shared device artist page")
        let artistAlbum = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "artist_album_")).firstMatch
        for _ in 0..<8 where !artistAlbum.isHittable { app.swipeUp() }
        wait(artistAlbum); artistAlbum.tap()
        wait(app.descendants(matching: .any)["album_header"].firstMatch, timeout: 15)
        wait(app.buttons.matching(NSPredicate(format: "label IN %@", ["Blue Hour", "Coastline", "Afterglow", "Signals", "Night Air", "The Long Way"])).firstMatch, timeout: 15)
    }

    func testServerHomeSupportsLegacyCatalogAndServerLyrics() {
        let fixture = ["-medioUITestRemoteCatalog", "-medioUITestRemoteLegacy", "-medioUITestRemoteLyrics", "-medioUITestRemotePaths", "-AppleLanguages", "(en)"]
        let settings = makeApp(arguments: ["-medioInitialRoute", "settings"] + fixture)
        settings.launch(); addExternalFixtureServer(settings, deviceEnabled: false); settings.terminate()
        let app = makeApp(reset: false, arguments: ["-medioInitialTab", "home"] + fixture)
        app.launch()
        let server = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "source_server_")).firstMatch
        wait(server, timeout: 15); server.tap()
        let music = app.buttons["remote_item_path/Music"]
        wait(music, timeout: 15)
        wait(app.buttons["remote_item_path/Spotdl"], timeout: 15)
        captureRemoteScreen("Server root — original Music and Spotdl directories")
        music.tap()
        let song = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "remote_item_song/")).firstMatch
        wait(song, timeout: 15); song.tap()
        wait(app.buttons["mini_player_glass"]); app.buttons["mini_player_glass"].tap()
        let lyrics = app.buttons["now_playing_lyrics"]
        wait(lyrics, timeout: 15)
        let available = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: lyrics)
        XCTAssertEqual(XCTWaiter.wait(for: [available], timeout: 15), .completed)
        for _ in 0..<3 where !lyrics.isHittable { app.scrollViews["now_playing_scroll"].swipeUp() }
        lyrics.tap(); wait(app.buttons["lyrics_close"])
        wait(app.staticTexts["Lyrics from the server fixture"].firstMatch, timeout: 15)
        captureRemoteScreen("Server lyrics — assigned without LRCLIB")
    }

    func testNowPlayingTrackSupportsTappingAndDraggingAwayFromTheInvisibleThumb() {
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestStartPaused", "-medioUITestMixAudio", "-medioUITestRealPlayback", "-AppleLanguages", "(en)"])
        app.launch()
        let slider = app.sliders["now_playing_seek"]
        wait(slider, timeout: 15)
        for _ in 0..<3 where !slider.isHittable { app.scrollViews["now_playing_scroll"].swipeUp() }
        let elapsed = app.staticTexts["now_playing_elapsed"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: slider)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, "Paused audio must publish its duration and enable seeking")
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).tap()
        captureRemoteScreen("Seek — immediately after track tap")
        let forward = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let parts = elapsed.label.split(separator: ":").compactMap { Int($0) }
            return parts.count == 2 && (13...17).contains(parts[0] * 60 + parts[1])
        }, object: elapsed)
        XCTAssertEqual(XCTWaiter.wait(for: [forward], timeout: 5), .completed)
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).press(forDuration: 0.05,
            thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)))
        let backward = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let parts = elapsed.label.split(separator: ":").compactMap { Int($0) }
            return parts.count == 2 && (3...7).contains(parts[0] * 60 + parts[1])
        }, object: elapsed)
        XCTAssertEqual(XCTWaiter.wait(for: [backward], timeout: 5), .completed)
    }

    func testLiquidArtworkBackgroundActuallyChangesWhilePlaying() throws {
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestLiquidBackground", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        let first = XCUIScreen.main.screenshot().image
        let advanced = expectation(description: "Animation advances")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { advanced.fulfill() }
        wait(for: [advanced], timeout: 3)
        let second = XCUIScreen.main.screenshot().image
        func backgroundStrip(_ image: UIImage) throws -> Data {
            let cg = try XCTUnwrap(image.cgImage)
            // Sample only the exposed background, away from artwork, text and the clock.
            let rect = CGRect(x: 2, y: CGFloat(cg.height / 3), width: 6, height: CGFloat(cg.height / 3))
            let cropped = try XCTUnwrap(cg.cropping(to: rect))
            return try XCTUnwrap(cropped.dataProvider?.data) as Data
        }
        XCTAssertNotEqual(try backgroundStrip(first), try backgroundStrip(second), "Liquid artwork must render moving color fields")
        for (name, image) in [("Liquid background — first frame", first), ("Liquid background — after two seconds", second)] {
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
    }

    func testFullScreenLyricsPlaybackControlsAreOptionalAndPersist() {
        let args = ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestLyrics", "-medioUITestStartPaused", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: args); app.launch()
        let lyrics = app.buttons["now_playing_lyrics"]
        wait(lyrics, timeout: 15)
        for _ in 0..<3 where !lyrics.isHittable { app.scrollViews["now_playing_scroll"].swipeUp() }
        lyrics.tap(); wait(app.buttons["lyrics_close"])
        XCTAssertFalse(app.buttons["lyrics_options"].exists)
        XCTAssertFalse(app.buttons["lyrics_play_pause"].exists)
        captureRemoteScreen("Full-screen lyrics — clean toolbar without options menu")
        app.terminate()

        let settings = makeApp(reset: false, arguments: ["-medioInitialRoute", "settings", "-AppleLanguages", "(en)"])
        settings.launch()
        wait(settings.buttons["settings_category_lyrics"], timeout: 15)
        settings.buttons["settings_category_lyrics"].tap()
        let toggle = settings.switches["settings_lyrics_keep_controls"]
        for _ in 0..<8 where !toggle.isHittable { settings.swipeUp() }
        wait(toggle); tapTrailingSwitch(toggle)
        XCTAssertEqual(toggle.value as? String, "1")
        settings.terminate()

        let restored = makeApp(reset: false, arguments: args); restored.launch()
        wait(restored.buttons["now_playing_lyrics"], timeout: 15)
        restored.buttons["now_playing_lyrics"].tap()
        wait(restored.buttons["lyrics_play_pause"])
        XCTAssertFalse(restored.buttons["lyrics_options"].exists)
        captureRemoteScreen("Full-screen lyrics — playback controls enabled in Settings")
    }

    func testNativeStemFileUsesMusicPlayerAndEmbeddedStemControls() throws {
        let fixture = try XCTUnwrap(Bundle(for: MedioUITests.self).url(forResource: "native-five.stem", withExtension: "mp4", subdirectory: "VideoFixtures"))
        let encoded = try Data(contentsOf: fixture).base64EncodedString()
        let app = makeApp(arguments: ["-medioUITestStems", "-medioUITestStartPaused", "-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-AppleLanguages", "(en)"])
        for (index, offset) in stride(from: 0, to: encoded.count, by: 32_768).enumerated() {
            let start = encoded.index(encoded.startIndex, offsetBy: offset)
            let end = encoded.index(start, offsetBy: min(32_768, encoded.count - offset))
            app.launchEnvironment["MEDIO_UITEST_STEMS_\(index)"] = String(encoded[start..<end])
        }
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        wait(app.staticTexts["Native Stem Fixture"], timeout: 15)
        app.buttons["now_playing_options"].tap()
        XCTAssertTrue(app.buttons["About Song"].exists)
        XCTAssertFalse(app.buttons["About Movie"].exists)
        app.buttons["Stems"].tap()
        let mode = app.segmentedControls["native_stems_mode"]
        wait(mode, timeout: 15)
        XCTAssertTrue(mode.buttons["Original Mix"].isSelected)
        let level = app.sliders["native_stem_level_0"]
        wait(level); level.adjust(toNormalizedSliderPosition: 0.25)
        XCTAssertTrue(mode.buttons["Stems"].isSelected)
        wait(app.staticTexts["Drums"])
        captureRemoteScreen("Native Stems — embedded tracks and mix controls")
        app.buttons["Done"].tap()
        let seek = app.sliders["now_playing_seek"]
        for _ in 0..<3 where !seek.isHittable { app.scrollViews["now_playing_scroll"].swipeUp() }
        seek.adjust(toNormalizedSliderPosition: 0.5)
        app.buttons["now_playing_options"].tap(); app.buttons["Stems"].tap()
        wait(mode, timeout: 10)
        XCTAssertTrue(mode.buttons["Stems"].isSelected, "Seeking keeps the selected component mix")
        mode.buttons["Original Mix"].tap()
        XCTAssertTrue(mode.buttons["Original Mix"].isSelected)
    }

    func testPlayerClosesBySwipingDownOnCover() {
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestMixAudio", "-medioUITestArtwork", "-AppleLanguages", "(en)"])
        app.launch()
        let cover = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        wait(cover, timeout: 15)
        let start = cover.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 220)))
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["now_playing_close"])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        wait(app.buttons["mini_player_glass"])
    }

    func testMKVFullscreenHasVideoAndGlassPlaybackControls() throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fullscreen", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestRealPlayback", "-medioUITestKeepVideoControls", "-AppleLanguages", "(en)"])
        app.launchEnvironment["MEDIO_UI_VIDEO_FIXTURE"] = try Data(contentsOf: source).base64EncodedString()
        app.launch()
        wait(app.buttons["Close Fullscreen Video"], timeout: 20)
        XCTAssertEqual(app.buttons.matching(identifier: "Close Fullscreen Video").count, 1)
        wait(app.descendants(matching: .any)["direct_fullscreen_video"].firstMatch)
        wait(app.buttons["movie_speed"])
        wait(app.buttons["movie_audio_tracks"])
        wait(app.buttons["movie_subtitle_tracks"])
        XCTAssertFalse(app.buttons["Video Size"].exists)
        captureRemoteScreen("MKV — fullscreen glass controls")
        app.buttons["movie_speed"].tap()
        let speed = app.buttons.matching(NSPredicate(format: "label == '1.5×' OR label == '1,5×'")).firstMatch
        wait(speed); speed.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let settled = expectation(description: "Landscape video")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        let surface = app.descendants(matching: .any)["direct_fullscreen_video"].firstMatch
        XCTAssertGreaterThan(surface.frame.width, surface.frame.height)
        XCTAssertEqual(app.buttons["movie_speed"].value as? String, "1.5", "Rotation must retain the selected playback speed")
        captureRemoteScreen("MKV — landscape video")
        app.buttons["Close Fullscreen Video"].tap()
        wait(app.buttons["now_playing_close"])
    }

    func testMKVTappingVideoRecoversControlsAndSwipeDownCloses() throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fullscreen", withExtension: "mkv", subdirectory: "VideoFixtures"))
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestRealPlayback", "-medioUITestKeepVideoControls", "-AppleLanguages", "(en)"])
        app.launchEnvironment["MEDIO_UI_VIDEO_FIXTURE"] = try Data(contentsOf: source).base64EncodedString()
        app.launch()
        wait(app.buttons["Close Fullscreen Video"], timeout: 20)
        let video = app.descendants(matching: .any)["movie_video_gesture_surface"].firstMatch
        let tap = video.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.38))
        tap.tap()
        XCTAssertTrue(app.buttons["Close Fullscreen Video"].waitForNonExistence(timeout: 3))
        tap.tap()
        wait(app.buttons["Close Fullscreen Video"])
        let start = video.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.25))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 220)))
        wait(app.buttons["now_playing_close"])
    }

    func testNativeMovieSwipeDownCloses() throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fullscreen", withExtension: "mp4", subdirectory: "VideoFixtures"))
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestRealPlayback", "-AppleLanguages", "(en)"])
        app.launchEnvironment["MEDIO_UI_VIDEO_FIXTURE"] = try Data(contentsOf: source).base64EncodedString()
        app.launchEnvironment["MEDIO_UI_VIDEO_EXTENSION"] = "mp4"
        app.launch()
        let player = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.35))
        let close = app.buttons.matching(NSPredicate(format: "label == 'Close' OR label == 'Done' OR label == 'Close Fullscreen Video'")).firstMatch
        if !close.exists { player.tap() }
        wait(close, timeout: 20)
        player.press(forDuration: 0.05, thenDragTo: player.withOffset(CGVector(dx: 0, dy: 220)))
        wait(app.buttons["now_playing_close"])
    }

    func testNativeVideoHasOneWorkingCloseButton() throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fullscreen", withExtension: "mp4", subdirectory: "VideoFixtures"))
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestStartPaused", "-medioUITestRealPlayback", "-AppleLanguages", "(en)"])
        app.launchEnvironment["MEDIO_UI_VIDEO_FIXTURE"] = try Data(contentsOf: source).base64EncodedString()
        app.launchEnvironment["MEDIO_UI_VIDEO_EXTENSION"] = "mp4"
        app.launch()
        let closes = app.buttons.matching(NSPredicate(format: "label == 'Close' OR label == 'Done' OR label == 'Close Fullscreen Video'"))
        let close = closes.firstMatch
        if !close.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap() }
        wait(close, timeout: 20)
        XCTAssertEqual(closes.count, 1)
        captureRemoteScreen("Native movie — single Close button")
        close.tap()
        let playerClose = app.buttons["now_playing_close"]
        let playerVisible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: playerClose)
        XCTAssertEqual(XCTWaiter.wait(for: [playerVisible], timeout: 5), .completed)
    }

    func testShortVideoMovieOverrideUsesSubtitlesAndPersists() {
        let arguments = ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: arguments); app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        app.buttons["now_playing_options"].tap(); app.buttons["About Video"].tap()
        let movie = app.switches["Is Movie"]
        for _ in 0..<12 where !movie.isHittable { app.swipeUp() }
        wait(movie)
        if movie.frame.midY > 600 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)).press(forDuration: 0.05,
                thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
        }
        tapTrailingSwitch(movie)
        XCTAssertEqual(movie.value as? String, "1")
        let search = app.buttons["file_search_subtitles"]
        for _ in 0..<5 where !search.isHittable { app.swipeUp() }
        wait(search)
        XCTAssertFalse(app.buttons["file_search_lrclib"].exists)
        captureRemoteScreen("Short video — movie override and subtitles")
        search.tap()
        wait(app.buttons["subtitle_import_file"])
        XCTAssertFalse(app.secureTextFields["OpenSubtitles API Key"].exists)
        XCTAssertFalse(app.buttons["Find Subtitle Languages"].exists)
        if app.buttons["Enable Internet Access"].exists { app.buttons["Enable Internet Access"].tap() }
        XCTAssertFalse(app.webViews["subtitle_website"].exists)
        app.buttons["subtitle_send_search"].tap()
        wait(app.webViews["subtitle_website"], timeout: 15)
        let websiteSettled = expectation(description: "Subtitle website begins rendering")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { websiteSettled.fulfill() }
        wait(for: [websiteSettled], timeout: 4)
        captureRemoteScreen("Movie subtitles — public SubDL website without API setup")
        app.terminate()
        let restored = makeApp(reset: false, arguments: ["-medioInitialRoute", "home", "-AppleLanguages", "(en)"]); restored.launch()
        let video = restored.buttons["Example Video"]
        wait(video, timeout: 15); video.press(forDuration: 1)
        wait(restored.buttons["About Movie"])

    }

    func testLRCLIBSearchPreviewAttachAndOfflineLyrics() {
        let arguments = ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestLRCLIB", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: arguments); app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        app.buttons["now_playing_options"].tap()
        app.buttons["About Video"].tap()
        let search = app.buttons["file_search_lrclib"]
        for _ in 0..<12 where !search.isHittable { app.swipeUp() }
        wait(search); search.tap()
        wait(app.buttons["lrclib_enable_internet"])
        app.buttons["lrclib_enable_internet"].tap()
        let result = app.buttons["lrclib_result_991"]; wait(result, timeout: 10); result.tap()
        let attach = app.buttons["lrclib_attach"]; wait(attach)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: attach)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        let preview = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); preview.name = "LRCLIB lyric preview"; preview.lifetime = .keepAlways; add(preview)
        attach.tap(); wait(app.descendants(matching: .any)["lrclib_attached"].firstMatch, timeout: 10)
        app.terminate()
        let restored = makeApp(reset: false, arguments: arguments); restored.launch()
        wait(restored.buttons["now_playing_lyrics"], timeout: 15)
        let available = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: restored.buttons["now_playing_lyrics"])
        XCTAssertEqual(XCTWaiter.wait(for: [available], timeout: 10), .completed)
    }
    func testAutomaticLRCLIBPreferenceShowsPreservationPromiseAndPersists() {
        let args = ["-medioInitialRoute", "settings", "-medioUITestLRCLIB", "-AppleLanguages", "(en)"]
        let app = makeApp(arguments: args); app.launch()
        wait(app.buttons["settings_category_privacy"], timeout: 15); app.buttons["settings_category_privacy"].tap()
        let master = app.switches["settings_internet_access"]; wait(master); tapTrailingSwitch(master)
        let automatic = app.switches["settings_automatic_lrclib"]; wait(automatic)
        XCTAssertTrue(automatic.label.contains("won’t override"))
        XCTAssertEqual(automatic.value as? String, "0")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "LRCLIB automatic attachment setting"; shot.lifetime = .keepAlways; add(shot)
        tapTrailingSwitch(automatic); XCTAssertEqual(automatic.value as? String, "1")
        app.terminate()
        let restored = makeApp(reset: false, arguments: args); restored.launch()
        wait(restored.buttons["settings_category_privacy"], timeout: 15); restored.buttons["settings_category_privacy"].tap()
        wait(restored.switches["settings_automatic_lrclib"])
        XCTAssertEqual(restored.switches["settings_automatic_lrclib"].value as? String, "1")
    }

    func testRemovedPlayerArtworkStaysRemovedAcrossRotation() {
        let app = makeApp(arguments: ["-medioInitialRoute", "nowplaying", "-medioStartFirstPlayable", "-medioUITestMixAudio", "-medioUITestArtwork", "-AppleLanguages", "(en)"])
        app.launch()
        wait(app.buttons["now_playing_options"], timeout: 15)
        app.buttons["now_playing_options"].tap()
        app.buttons["Customize Player"].tap()
        let remove = app.buttons["Remove Cover Art"]
        wait(remove)
        remove.tap()
        app.buttons["Done"].tap()

        let artwork = app.descendants(matching: .any)["now_playing_artwork"].firstMatch
        XCTAssertFalse(artwork.exists)
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(app.descendants(matching: .any)["now_playing_scroll"].firstMatch)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertFalse(artwork.exists, "Rotation must honor the saved removal of Cover Art")
        let play = app.buttons["now_playing_playPause"]
        wait(play)
        XCTAssertTrue(play.isHittable)
        XCTAssertEqual(play.frame.midX, app.frame.midX, accuracy: 4, "Controls stay centered without an empty artwork column")
        let seek = app.sliders["now_playing_seek"]
        wait(seek)
        XCTAssertGreaterThanOrEqual(seek.frame.width, min(450, app.frame.width * 0.6))
        captureRemoteScreen("Player — removed artwork stays absent in landscape")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertFalse(artwork.exists)
        wait(app.buttons["now_playing_playPause"])
        XCTAssertLessThan(app.frame.width, app.frame.height)
    }

}
