import XCTest

@MainActor
final class HongguoQATests: XCTestCase {
    private func darkApp(live: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launchArguments = ["-hasChosenTheme", "YES", "-appearanceMode", "dark", "-theme", "immersive",
                               "-updates.checkOnLaunch", "NO", "-autoNext", "NO"]
        if live { app.launchArguments.insert("--live", at: 0) }
        app.launch()
        return app
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        if !element.exists { XCTAssertTrue(element.waitForExistence(timeout: 10), file: file, line: line) }
        if !element.isHittable {
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        }
        element.tap()
    }

    private func selectChannel(_ button: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        tap(button, file: file, line: line)
        XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 5), file: file, line: line)
    }

    /// A slow simulator can take longer than the four-second auto-hide interval to become idle.
    private func revealLandscapeControlsIfNeeded(_ app: XCUIApplication) {
        let lock = app.buttons["player.touchLock"]
        guard !lock.exists else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).tap()
        XCTAssertTrue(lock.waitForExistence(timeout: 4))
    }

    /// Fresh guest library. Moving a channel must change both the current page and the next launch.
    func testLibraryChannelsAndOrder() {
        let app = darkApp()
        let original = ["overview", "following", "favorites", "history"]
        let reordered = ["following", "overview", "favorites", "history"]
        func checkOrder(_ expected: [String]) {
            let buttons = original.map { app.buttons["library.\($0)"] }
            for button in buttons { XCTAssertTrue(button.waitForExistence(timeout: 5)) }
            let first = app.buttons["library.\(expected[0])"]
            XCTAssertTrue(first.wait(for: \.isSelected, toEqual: true, timeout: 5))
            XCTAssertEqual(buttons.sorted { $0.frame.minX < $1.frame.minX }.map(\.identifier),
                           expected.map { "library.\($0)" })
        }
        func moveFollowing(_ direction: String) {
            tap(app.buttons["library.sort"])
            tap(app.buttons["library.sort.\(direction).following"])
            if direction == "up" { capture("library-sort") }
            tap(app.buttons["library.sort.save"])
            XCTAssertTrue(app.buttons["library.sort"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        }

        // A tab can also be a button on the Duo's vertical rail.
        tap(app.buttons["片单"].firstMatch)
        checkOrder(original)
        XCTAssertTrue(app.staticTexts["片单还是空的"].waitForExistence(timeout: 5))
        let channels = [("following", "还没有追更的剧"), ("favorites", "把喜欢的故事留在这里"),
                        ("history", "从一部好剧开始"), ("overview", "片单还是空的")]
        for (id, title) in channels {
            selectChannel(app.buttons["library.\(id)"])
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5), id)
            capture("library-empty-\(id)")
        }

        moveFollowing("up")
        checkOrder(reordered)
        XCTAssertTrue(app.staticTexts["还没有追更的剧"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        tap(app.buttons["片单"].firstMatch)
        checkOrder(reordered)
        XCTAssertTrue(app.staticTexts["还没有追更的剧"].waitForExistence(timeout: 5))
        capture("library-order-relaunched")
        moveFollowing("down")
        checkOrder(original)
    }

    func testDiscoverChannelSwipes() {
        let app = darkApp(live: true)
        tap(app.buttons["发现"].firstMatch)
        func check(_ id: String, line: UInt = #line) {
            let button = app.buttons["discover.\(id)"]
            XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 5), id, line: line)
        }
        func drag(_ from: CGFloat, _ to: CGFloat, y: CGFloat = 0.62) {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: y))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: y))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        check("short_play")
        drag(0.25, 0.8)
        check("short_play")
        drag(0.8, 0.25)
        check("comic_series")
        drag(0.8, 0.25)
        check("ai_series")
        drag(0.8, 0.25)
        check("ai_series")
        drag(0.25, 0.8)
        check("comic_series")
        drag(0.5, 0.59)
        check("comic_series")
        selectChannel(app.buttons["discover.short_play"])
        let filter = app.buttons["筛选"].firstMatch
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        let filterFrame = filter.frame
        drag(min(0.75, (filterFrame.minX + 210) / app.frame.width), filterFrame.midX / app.frame.width,
             y: filterFrame.midY / app.frame.height)
        check("short_play")
        app.swipeUp()
        if app.frame.width < 640 {
            XCTAssertFalse(filter.isHittable)
        }
        app.swipeDown()
        check("short_play")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        drag(0.86, 0.54)
        check("comic_series")
        drag(0.54, 0.86)
        check("short_play")
    }

    func testDiscoverTitlePositions() {
        let app = darkApp()
        tap(app.buttons["发现"].firstMatch)
        let labels = ["short_play", "comic_series", "ai_series"].map { app.buttons["discover.\($0)"] }
        XCTAssertTrue(labels[0].waitForExistence(timeout: 8))
        let initial = labels.map(\.frame)
        for i in [2, 0, 1, 2] {
            selectChannel(labels[i])
            for (label, bounds) in zip(labels, initial) {
                XCTAssertEqual(label.frame.midX, bounds.midX, accuracy: 1)
                XCTAssertEqual(label.frame.maxY, bounds.maxY, accuracy: 1)
            }
        }
        capture("discover-ai-title")
    }

    // Exercise the input form without requesting a code or using the host clipboard.
    func testInternationalPhoneInput() {
        let app = darkApp()
        tap(app.buttons["我的"].firstMatch)
        tap(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "登录红果账号")).firstMatch)
        let region = app.buttons["account.phoneRegion"]
        let field = app.textFields["account.phoneNumber"]
        let send = app.buttons["获取验证码"]
        func enter(_ number: String, country: String, local: String) {
            tap(field)
            field.typeText(number)
            let formatted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", local), object: field)
            XCTAssertEqual(XCTWaiter.wait(for: [formatted], timeout: 4), .completed)
            XCTAssertEqual(region.value as? String, country)
            XCTAssertTrue(send.isEnabled)
        }
        enter("00447700900123", country: "+44", local: "7700900123")
        tap(app.buttons["清空手机号"])
        enter("0085212345678", country: "+852", local: "12345678")
        tap(region)
        tap(app.buttons["account.region.86"])
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(region.value as? String, "+86")
        XCTAssertFalse(send.isEnabled)
        tap(app.buttons["清空手机号"])
        enter("13800138000", country: "+86", local: "13800138000")
    }

    func testSpeedAppearancePersistence() {
        let app = darkApp()
        func openStyles() {
            tap(app.buttons["我的"].firstMatch)
            tap(app.buttons["my.settings"])
            tap(app.buttons["settings.appearance"])
        }
        func option(_ style: String) -> XCUIElement {
            let button = app.buttons["appearance.speed.\(style)"]
            if !button.isHittable { app.swipeUp() }
            return button
        }
        openStyles()
        for style in ["glass", "ruler", "side"] {
            selectChannel(option(style))
        }
        capture("appearance-speed-styles")
        app.terminate()
        app.launch()
        openStyles()
        XCTAssertTrue(option("side").isSelected)
        selectChannel(option("glass"))
    }

    func testSharedAudioSetting() {
        XCUIDevice.shared.orientation = .portrait
        let app = darkApp()
        func toggleMixing(expectedValue: String) {
            tap(app.buttons["我的"].firstMatch)
            tap(app.buttons["my.settings"])
            tap(app.buttons["settings.playback"])
            let mixing = app.switches["settings.playAlongsideApps"].firstMatch
            XCTAssertTrue(mixing.waitForExistence(timeout: 5))
            if !mixing.isHittable { app.swipeUp() }
            XCTAssertEqual(mixing.value as? String, expectedValue)
            mixing.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
            XCTAssertEqual(app.switches["settings.defaultMuted"].firstMatch.value as? String, "0")
        }
        toggleMixing(expectedValue: "0")
        app.terminate()
        app.launch()
        toggleMixing(expectedValue: "1")
    }

    /// Run in a fresh guest installation. Only the preference should survive a relaunch.
    func testPlaybackSound() {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = darkApp(live: true)
        let feed = app.buttons["immersive.sound"]
        let player = app.buttons["player.sound"]
        let play = app.buttons["immersive_play_0"]
        func toggleDefaultMute() {
            tap(app.buttons["我的"].firstMatch)
            tap(app.buttons["my.settings"])
            tap(app.buttons["settings.playback"])
            let setting = app.switches["settings.defaultMuted"].firstMatch
            XCTAssertTrue(setting.waitForExistence(timeout: 5))
            if !setting.isHittable { app.swipeUp() }
            setting.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
            app.terminate()
            app.launch()
            XCTAssertTrue(play.waitForExistence(timeout: 45))
        }
        XCTAssertTrue(play.waitForExistence(timeout: 45))
        XCTAssertFalse(feed.exists)
        toggleDefaultMute()
        XCTAssertEqual(feed.label, "开启声音")
        capture("feed-muted")
        tap(feed)
        XCTAssertEqual(feed.label, "静音")
        tap(play)
        XCTAssertTrue(player.waitForExistence(timeout: 15))
        XCTAssertEqual(player.label, "静音")
        tap(player)
        XCTAssertEqual(player.label, "开启声音")
        capture("player-muted")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["锁定播放器"].waitForExistence(timeout: 5))
        XCTAssertEqual(player.label, "开启声音")
        tap(player)
        XCTAssertEqual(player.label, "静音")
        capture("player-landscape-audible")
        let speakerPosition = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: player.frame.midX, dy: player.frame.midY))
        tap(app.buttons["锁定播放器"])
        XCTAssertTrue(app.buttons["解锁播放器"].waitForExistence(timeout: 3))
        XCTAssertFalse(player.exists)
        speakerPosition.tap()
        tap(app.buttons["解锁播放器"])
        XCTAssertTrue(player.wait(for: \.isHittable, toEqual: true, timeout: 3))
        XCTAssertEqual(player.label, "静音")
        XCUIDevice.shared.orientation = .portrait
        tap(app.buttons["关闭播放器"])
        XCTAssertTrue(feed.waitForExistence(timeout: 5))
        XCTAssertEqual(feed.label, "静音")
        app.terminate()
        app.launch()
        XCTAssertTrue(feed.waitForExistence(timeout: 45))
        XCTAssertEqual(feed.label, "开启声音")
        toggleDefaultMute()
        XCTAssertFalse(feed.exists)
        tap(play)
        XCTAssertTrue(app.buttons["player.more"].waitForExistence(timeout: 15))
        XCTAssertFalse(player.exists)
    }

    func testPlaybackSpeedSettings() {
        XCUIDevice.shared.orientation = .portrait
        let app = darkApp(live: true)
        tap(app.buttons["我的"].firstMatch)
        tap(app.buttons["my.settings"])
        tap(app.buttons["settings.playback"])
        let preset = app.buttons["settings.speed.1.25×"]
        XCTAssertTrue(app.switches["settings.autoNext"].waitForExistence(timeout: 5))
        if !preset.exists || !preset.isHittable {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.24, dy: 0.65))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.24, dy: 0.3)))
        }
        tap(preset)
        tap(app.buttons["settings.speed.plus"])
        XCTAssertEqual(app.staticTexts["settings.speed.value"].label, "1.26×")
        capture("settings-speed")
        app.terminate()
        app.launch()
        let play = app.buttons["immersive_play_0"]
        XCTAssertTrue(play.waitForExistence(timeout: 45))
        tap(play)
        let speed = app.buttons["player.speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 15))
        XCTAssertEqual(speed.value as? String, "1.26×")
        tap(app.buttons["player.more"])
        let normal = app.buttons["player.more.speed.1×"]
        if !normal.isHittable { app.swipeUp() }
        XCTAssertEqual(app.staticTexts["player.more.speed.value"].label, "1.26×")
        tap(normal)
        tap(app.buttons["关闭更多设置"])
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        XCTAssertEqual(speed.value as? String, "1×")
    }

    func testTabletPortraitLayout() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Run on an iPad simulator") }
        XCUIDevice.shared.orientation = .portrait
        let app = darkApp(live: true)
        let bounds = app.frame
        XCTAssertGreaterThan(bounds.width, 640, "Full-size iPad must not use the iPhone compatibility canvas")
        XCTAssertGreaterThan(bounds.height, bounds.width)
        let detail = app.buttons["immersive_detail_0"]
        XCTAssertTrue(detail.waitForExistence(timeout: 45))
        XCTAssertTrue(app.buttons["home.channel.guess"].isHittable)
        capture("tablet-feed-portrait")
        tap(app.buttons["我的"].firstMatch)
        let account = app.buttons["my.reservationList"]
        let settings = app.buttons["my.settingsRow"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertLessThan(account.frame.maxX, settings.frame.minX)
        capture("tablet-profile-portrait")
        tap(app.buttons["首页"].firstMatch)
        tap(detail)
        let sort = app.buttons["detail.episodes.sort"]
        XCTAssertTrue(sort.waitForExistence(timeout: 25))
        XCTAssertLessThan(app.buttons["detail.poster"].frame.maxX, sort.frame.minX)
        XCTAssertTrue(app.buttons["detail.play"].isHittable)
        capture("tablet-detail-portrait")
    }

    private func checkPortraitPlayerBar(_ app: XCUIApplication) {
        let title = app.buttons["player.dramaTitle"].frame
        let seek = app.sliders["播放进度"].frame
        let episodes = app.buttons["player.episodes"].frame
        let danmaku = app.buttons["player.danmaku"].frame
        let speed = app.buttons["player.speed"].frame
        XCTAssertLessThanOrEqual(title.maxY, seek.minY + 1)
        XCTAssertLessThanOrEqual(seek.maxY, episodes.minY + 1)
        XCTAssertEqual(speed.width, danmaku.width, accuracy: 1)
        XCTAssertEqual(speed.height, danmaku.height, accuracy: 1)
        XCTAssertEqual(speed.midY, danmaku.midY, accuracy: 1)
        XCTAssertEqual(speed.height, 48, accuracy: 1)
        XCTAssertEqual(speed.width, min(64, max(48, (app.frame.width - 32) / 4)), accuracy: 1)
        XCTAssertEqual(danmaku.minX - episodes.maxX, 8, accuracy: 1)
        XCTAssertEqual(speed.minX - danmaku.maxX, 8, accuracy: 1)
        XCTAssertLessThanOrEqual(speed.maxX - episodes.minX, 529)
        XCTAssertEqual((episodes.minX + speed.maxX) / 2, app.frame.midX, accuracy: 1)
    }

    private func checkLandscapePlayerBar(_ app: XCUIApplication) {
        let seek = app.sliders["播放进度"].frame
        XCTAssertLessThan(app.buttons["player.episodes"].frame.maxY, seek.minY)
        let actions = ["下一集", "player.danmaku", "player.danmakuSettings",
                       "player.quality", "player.speed", "player.exitFullScreen"]
        var edge = app.frame.minX
        for name in actions {
            let frame = app.buttons[name].frame
            XCTAssertGreaterThanOrEqual(frame.minY, seek.maxY - 1, name)
            XCTAssertGreaterThanOrEqual(frame.minX, edge - 1, name)
            XCTAssertLessThanOrEqual(frame.maxX, app.frame.maxX + 1, name)
            // The quality menu must not consume the spacer between the two control groups.
            if name == "player.quality" { XCTAssertLessThanOrEqual(frame.width, 121) }
            edge = frame.maxX
        }
    }

    func testPlayerTrailingPanels() {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = darkApp(live: true)
        let play = app.buttons["immersive_play_0"]
        XCTAssertTrue(play.waitForExistence(timeout: 45))
        tap(play)
        let more = app.buttons["player.more"]
        let backdrop = app.buttons["player.drawer.dismiss"]
        func checkRight(_ element: XCUIElement, line: UInt = #line) {
            XCTAssertTrue(element.waitForExistence(timeout: 8), line: line)
            XCTAssertGreaterThan(element.frame.minX, app.frame.width * 0.4, line: line)
            XCTAssertLessThanOrEqual(element.frame.maxX, app.frame.maxX + 1, line: line)
        }
        func tapOutside(_ dismissButton: XCUIElement) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.5)).tap()
            XCTAssertTrue(dismissButton.waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        checkPortraitPlayerBar(app)
        let title = app.buttons["player.dramaTitle"].label
        tap(more)
        if app.frame.width >= 640 {
            checkRight(app.buttons["player.more.sleepTimer"])
            XCTAssertTrue(backdrop.exists)
            capture("tablet-more-portrait")
            tap(app.buttons["player.more.sleepTimer"])
            XCUIDevice.shared.orientation = .landscapeLeft
            checkRight(app.buttons["返回"].firstMatch)
            tapOutside(backdrop)
        } else {
            XCTAssertTrue(app.buttons["关闭更多设置"].waitForExistence(timeout: 5))
            XCTAssertFalse(backdrop.exists)
            tap(app.buttons["关闭更多设置"])
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(app.buttons["player.touchLock"].waitForExistence(timeout: 5))
        }
        tap(more)
        checkRight(app.buttons["player.more.sleepTimer"])
        XCTAssertTrue(backdrop.exists)
        capture("player-more-landscape")
        tap(app.buttons["关闭更多设置"])
        checkLandscapePlayerBar(app)
        tap(app.buttons["player.danmakuSettings"])
        checkRight(app.navigationBars["弹幕设置"])
        tapOutside(backdrop)
        tap(app.buttons["player.episodes"])
        let episode = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "播放第 ")).firstMatch
        checkRight(episode)
        capture("player-episodes-landscape")
        tap(app.buttons["完成"].firstMatch)
        tap(app.buttons["player.dramaTitle"])
        checkRight(app.navigationBars["剧集详情"])
        tapOutside(backdrop)
        XCTAssertEqual(app.buttons["player.dramaTitle"].label, title)
        tap(app.buttons["player.speed"])
        checkRight(app.buttons["player.speed.plus"])
        capture("player-speed-landscape")
        tapOutside(app.buttons["player.speed.dismiss"])
        XCTAssertTrue(app.buttons["player.speed"].isHittable)
    }

    func testSleepTimerSurvivesPlayerUpdates() {
        XCUIDevice.shared.orientation = .portrait
        let app = darkApp(live: true)
        let play = app.buttons["immersive_play_0"]
        XCTAssertTrue(play.waitForExistence(timeout: 45))
        tap(play)
        tap(app.buttons["player.more"])
        let timer = app.buttons["player.more.sleepTimer"]
        tap(timer)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "15 分钟")).firstMatch)
        tap(app.buttons["返回"].firstMatch)
        // Updating AppModel rebuilds PlayerScreen. The sheet and badge must still observe the playing session.
        let autoNext = app.buttons["player.more.autoNext"]
        tap(autoNext)
        tap(autoNext)
        tap(app.buttons["关闭更多设置"])
        let badge = app.buttons["player.sleepTimerBadge"]
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        let initialValue = badge.label
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", initialValue), object: badge)
        wait(for: [changed], timeout: 5)
        tap(badge)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "播完本集关闭")).firstMatch)
        tap(app.buttons["返回"].firstMatch)
        tap(app.buttons["关闭更多设置"])
        XCTAssertTrue(badge.wait(for: \.label, toEqual: "定时关闭，播完本集", timeout: 5))
    }

    func testPlayerSpeedStyles() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        for style in ["glass", "ruler", "side"] {
            app.launchArguments = ["--live", "-theme", "immersive", "-hasChosenTheme", "YES",
                                   "-updates.checkOnLaunch", "NO", "-autoNext", "NO", "-speedPopupStyle", style]
            app.launch()
            let play = app.buttons["immersive_play_0"]
            XCTAssertTrue(play.waitForExistence(timeout: 45))
            tap(play)
            let speed = app.buttons["player.speed"]
            if style == "side" {
                XCUIDevice.shared.orientation = .landscapeLeft
                XCTAssertTrue(app.buttons["player.touchLock"].waitForExistence(timeout: 5))
            }
            tap(speed)
            let step = app.buttons["player.speed.plus"]
            let preset = app.buttons["player.speed.1.5×"]
            XCTAssertTrue(step.waitForExistence(timeout: 5))
            capture("player-\(style)")
            let readout = app.staticTexts["player.speed.value"]
            let before = readout.label
            tap(step)
            XCTAssertNotEqual(readout.label, before)
            tap(app.buttons["player.speed.minus"])
            XCTAssertEqual(readout.label, before)
            let bar = app.descendants(matching: .any)["player.speed.slider"]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            let start = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = bar.coordinate(withNormalizedOffset: style == "side"
                ? CGVector(dx: 0.5, dy: 0.15) : CGVector(dx: 0.8, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: end)
            XCTAssertNotEqual(readout.label, before)
            tap(preset)
            XCTAssertTrue(preset.waitForNonExistence(timeout: 4))
            XCTAssertEqual(speed.value as? String, "1.5×")
            app.terminate()
        }
    }

    /// Use persistent header controls as landmarks even when the catalogue is unavailable.
    func testDiscoverDarkNavigation() {
        let app = darkApp()
        tap(app.buttons["发现"].firstMatch)
        let shortPlay = app.buttons["discover.short_play"]
        XCTAssertTrue(shortPlay.waitForExistence(timeout: 10))
        XCTAssertTrue(shortPlay.isSelected)
        for id in ["comic_series", "ai_series", "short_play"] {
            selectChannel(app.buttons["discover.\(id)"])
            capture("discover-dark-\(id)")
        }

        tap(app.buttons["新剧上新日历"])
        XCTAssertTrue(app.buttons["刷新新剧"].waitForExistence(timeout: 5))
        capture("discover-dark-calendar")
        tap(app.buttons["返回"])

        tap(app.buttons["榜单"])
        XCTAssertTrue(app.staticTexts["红果热播榜单"].waitForExistence(timeout: 5))
        capture("discover-dark-rank")
        tap(app.buttons["返回"])

        tap(app.buttons["搜索短剧"])
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 5))
        capture("discover-dark-search")
        tap(app.buttons["返回"])
        XCTAssertTrue(shortPlay.waitForExistence(timeout: 5))
        XCTAssertTrue(shortPlay.isSelected)
    }

    /// Guest playback on a fresh task simulator. Check both the live player and the saved choice.
    func testPlayerAspectMode() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launchArguments = ["--live", "-theme", "immersive", "-hasChosenTheme", "YES",
                               "-updates.checkOnLaunch", "NO", "-autoNext", "NO"]
        let more = app.buttons["player.more"]
        let fit = app.buttons["player.more.aspect.fit"]
        let zoom = app.buttons["player.more.aspect.zoom"]
        let fill = app.buttons["player.more.aspect.fill"]
        func openPlayer() {
            app.launch()
            let play = app.buttons["immersive_play_0"]
            XCTAssertTrue(play.waitForExistence(timeout: 45))
            play.tap()
            XCTAssertTrue(more.waitForExistence(timeout: 30))
        }
        func openMenu() {
            more.tap()
            XCTAssertTrue(zoom.waitForExistence(timeout: 5))
        }
        func closeMenu() {
            app.buttons["关闭更多设置"].tap()
            XCTAssertTrue(zoom.waitForNonExistence(timeout: 5))
        }
        func openLandscapeMenu() {
            let fullscreen = app.buttons["player.fullScreen"]
            if fullscreen.exists && fullscreen.isHittable { fullscreen.tap() }
            else { XCUIDevice.shared.orientation = .landscapeLeft }
            XCTAssertTrue(app.buttons["player.touchLock"].waitForExistence(timeout: 8))
            openMenu()
        }
        func returnToPortrait() {
            closeMenu()
            revealLandscapeControlsIfNeeded(app)
            tap(app.buttons["player.exitFullScreen"])
            XCUIDevice.shared.orientation = .portrait
            XCTAssertTrue(app.buttons["player.touchLock"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(more.waitForExistence(timeout: 5))
        }
        openPlayer()
        openLandscapeMenu()
        XCTAssertTrue(fit.isSelected)
        zoom.tap()
        XCTAssertTrue(zoom.isSelected)
        XCTAssertFalse(fit.isSelected)
        capture("player-aspect-zoom")
        returnToPortrait()
        openMenu()
        XCTAssertTrue(fit.isSelected)
        XCTAssertFalse(zoom.isSelected)
        fill.tap()
        XCTAssertTrue(fill.isSelected)
        XCTAssertFalse(zoom.isSelected)
        XCTAssertTrue(app.staticTexts["不裁切，画面可能变形"].exists)
        capture("player-aspect-fill")
        closeMenu()
        app.terminate()
        openPlayer()
        openLandscapeMenu()
        XCTAssertTrue(zoom.isSelected)
        fit.tap()
        XCTAssertTrue(fit.isSelected)
        returnToPortrait()
        openMenu()
        XCTAssertTrue(fill.isSelected)
        fit.tap()
        XCTAssertTrue(fit.isSelected)
        XCTAssertFalse(fill.isSelected)
        XCTAssertFalse(zoom.isSelected)
    }

    /// Explicit anonymous real playback; run only on a task simulator.
    func testV5PlaybackAndEpisodeSwitching() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launchArguments = ["-theme", "immersive", "-hasChosenTheme", "YES", "-updates.checkOnLaunch", "NO", "-autoNext", "NO"]
        app.launch()
        if app.buttons["开始发现好故事"].waitForExistence(timeout: 5) { app.buttons["开始发现好故事"].tap() }
        XCTAssertTrue(app.tabBars.buttons["发现"].waitForExistence(timeout: 15))
        app.tabBars.buttons["发现"].tap()
        XCTAssertTrue(app.buttons["搜索短剧"].waitForExistence(timeout: 15))
        app.buttons["搜索短剧"].tap()
        let input = app.textFields["搜索剧名或关键词"]
        XCTAssertTrue(input.waitForExistence(timeout: 10)); input.tap(); input.typeText("无限白粥")
        app.buttons["搜索"].firstMatch.tap()
        let result = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "查看选集")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 40)); result.tap()
        let play = app.buttons["detail.play"]
        XCTAssertTrue(play.waitForExistence(timeout: 30))
        if play.label.contains("第 2 集") {
            let first = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "播放第 1 集")).firstMatch
            if !first.isHittable { app.swipeUp() }
            tap(first)
        } else { play.tap() }
        // This fixture is landscape, so the portrait full-screen action appears after its first frame.
        let fullScreen = app.buttons["player.fullScreen"]
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 60))
        capture("v5-first-episode")
        app.buttons["视频画面"].doubleTap()
        let resume = app.buttons["player.resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5)); resume.tap()
        let episodes = app.buttons["player.episodes"]
        XCTAssertTrue(episodes.waitForExistence(timeout: 10)); episodes.tap()
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "播放第 2 集")).firstMatch)
        let second = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label ENDSWITH %@", "player.dramaTitle", "，第 2 集")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 60))
        capture("v5-second-episode")
        app.buttons["关闭播放器"].tap()
        let updatedPlay = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "detail.play", "播放第 2 集")).firstMatch
        XCTAssertTrue(updatedPlay.waitForExistence(timeout: 10))

        // Search and detail hide the tab bar. A fresh launch also exercises the saved history.
        app.terminate()
        app.launch()
        tap(app.buttons["我的"].firstMatch)
        let continueWatching = app.buttons["my.continueWatching"]
        XCTAssertTrue(continueWatching.waitForExistence(timeout: 5)); continueWatching.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 20))
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 60))
        app.buttons["关闭播放器"].tap()
        XCTAssertTrue(continueWatching.waitForExistence(timeout: 10))
    }

    /// Anonymous live catalogue only, using a task-specific simulator with no personal account.
    func testHomeSectionsDoNotRepeat() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        func ids(_ prefix: String) -> Set<String> {
            Set(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
                .allElementsBoundByIndex.map { String($0.identifier.dropFirst(prefix.count)) })
        }
        for (theme, prefix) in [("warm", "home.featured."), ("cards", "home.ranking.")] {
            app.launchArguments = ["-theme", theme, "-hasChosenTheme", "YES", "-updates.checkOnLaunch", "NO"]
            app.launch()
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch.waitForExistence(timeout: 60))
            let featuredIDs = ids(prefix)
            XCTAssertFalse(featuredIDs.isEmpty)
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.grid.")).firstMatch.waitForExistence(timeout: 15))
            XCTAssertTrue(featuredIDs.intersection(ids("home.grid.")).isEmpty, "Featured recommendations must not repeat in the poster grid")
            capture("home-\(theme)-unique-sections")
            app.terminate()
        }
    }

    /// Use the first displayed time after returning, so restarting at zero cannot eventually pass.
    private func displayedSeconds(_ app: XCUIApplication, card: Int = 0, minimum: Int = 0) -> Int {
        let play = app.buttons["immersive_play_\(card)"]
        let deadline = Date().addingTimeInterval(40)
        repeat {
            if play.exists, let value = play.value as? String,
               let time = Int(value.filter(\.isNumber)), time >= minimum { return time }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        XCTFail("No rendered preview at \(minimum)s")
        return -1
    }

    func testImmersivePreviewNavigation() {
        let app = darkApp(live: true)
        let beforeTab = displayedSeconds(app, minimum: 5)
        tap(app.buttons["发现"].firstMatch)
        XCTAssertTrue(app.buttons["discover.short_play"].waitForExistence(timeout: 10))
        tap(app.buttons["首页"].firstMatch)
        let afterTab = displayedSeconds(app)
        XCTAssertGreaterThanOrEqual(afterTab, beforeTab)
        tap(app.buttons["搜索"].firstMatch)
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 5))
        tap(app.buttons["返回"].firstMatch)
        let afterSearch = displayedSeconds(app)
        XCTAssertGreaterThanOrEqual(afterSearch, afterTab)
        print("Preview seconds before navigation \(beforeTab), after tab \(afterTab), after search \(afterSearch)")
        app.swipeUp()
        let beforeDetail = displayedSeconds(app, card: 1, minimum: 4)
        let detail = app.buttons["immersive_detail_1"]
        let title = detail.label
        tap(detail)
        XCTAssertTrue(app.buttons["detail.play"].waitForExistence(timeout: 15))
        tap(app.buttons["BackButton"].firstMatch)
        let afterDetail = displayedSeconds(app, card: 1)
        XCTAssertEqual(detail.label, title)
        XCTAssertGreaterThanOrEqual(afterDetail, beforeDetail)
        print("Second card preview seconds before details \(beforeDetail), after details \(afterDetail)")
    }

    func testHomeChannelRoundTripRestoresSecondCard() {
        continueAfterFailure = false
        let app = darkApp(live: true)
        XCTAssertTrue(app.buttons["immersive_detail_0"].waitForExistence(timeout: 45))
        let second = app.buttons["immersive_detail_1"]
        // The cold-start cache paints a single card before the first live page.
        XCTAssertTrue(second.waitForExistence(timeout: 45))
        app.swipeUp()
        XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let title = second.label
        XCTAssertFalse(title.isEmpty)
        var seconds = displayedSeconds(app, card: 1, minimum: 4)
        for channel in ["live_action", "comic"] {
            selectChannel(app.buttons["home.channel.\(channel)"])
            XCTAssertTrue(app.buttons["immersive_detail_0"].wait(for: \.isHittable, toEqual: true, timeout: 45))
            selectChannel(app.buttons["home.channel.guess"])
            XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(second.label, title)
            let resumed = displayedSeconds(app, card: 1)
            XCTAssertGreaterThanOrEqual(resumed, seconds)
            print("Preview seconds before \(channel) \(seconds), after returning \(resumed)")
            seconds = resumed
        }
    }

    func testHomeChannelsOpenOnRecommendationAndRespondToTouches() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        let channels = [("live_action", "真人剧"), ("comic", "漫剧"), ("guess", "推荐")]

        for theme in ["immersive", "warm", "cards"] {
            app.launchArguments = ["--live", "-theme", theme, "-hasChosenTheme", "YES", "-updates.checkOnLaunch", "NO"]
            app.launch()
            let recommendation = app.buttons["home.channel.guess"]
            XCTAssertTrue(recommendation.waitForExistence(timeout: 10), theme)
            XCTAssertTrue(recommendation.isSelected, theme)
            if theme == "immersive" {
                XCTAssertTrue(app.buttons["立即播放"].firstMatch.waitForExistence(timeout: 45))
            }

            let buttons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.channel.")).allElementsBoundByIndex
            XCTAssertEqual(buttons.sorted { $0.frame.minX < $1.frame.minX }.map(\.label), channels.map(\.1), theme)
            let centers = buttons.map { $0.frame.midX }
            for (id, label) in channels {
                let button = app.buttons["home.channel.\(id)"]
                XCTAssertTrue(button.isHittable, "\(theme) / \(label)")
                // A tap below the text should select the channel even over an active preview.
                button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .withOffset(CGVector(dx: 0, dy: 18)).tap()
                let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == YES"), object: button)
                XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, "\(theme) / \(label)")
                for (tab, center) in zip(buttons, centers) {
                    XCTAssertEqual(tab.frame.midX, center, accuracy: 1, "\(theme) / \(tab.label) after selecting \(label)")
                }
            }
            app.terminate()
        }
    }

    /// Anonymous playback in a QA simulator. Leave unrelated downloads alone.
    func testDownloadAndOfflinePlayback() throws {
        let app = darkApp(live: true)
        let play = app.buttons["immersive_play_0"]
        XCTAssertTrue(play.waitForExistence(timeout: 45))
        tap(play)
        tap(app.buttons["player.more"])
        XCTAssertTrue(app.buttons["player.dlna"].exists)
        tap(app.buttons["player.download"])
        let enqueue = app.buttons["download.enqueue"]
        XCTAssertTrue(enqueue.waitForExistence(timeout: 5))
        if !enqueue.isEnabled { throw XCTSkip("Episode already in the library") }
        tap(enqueue)
        tap(app.buttons["关闭更多设置"])
        tap(app.buttons["关闭播放器"])
        tap(app.buttons["我的"].firstMatch)
        let entry = app.buttons["my.downloads"]
        if !entry.isHittable { app.swipeUp() }
        tap(entry)
        let movie = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "download.play.")).firstMatch
        XCTAssertTrue(movie.waitForExistence(timeout: 100))
        let savedID = movie.identifier
        app.terminate()
        app.launch()
        tap(app.buttons["我的"].firstMatch)
        if !entry.isHittable { app.swipeUp() }
        tap(entry)
        tap(app.buttons[savedID])
        tap(app.buttons["player.more"])
        XCTAssertFalse(app.buttons["player.download"].exists)
        XCTAssertTrue(app.buttons["player.dlna"].exists)
        tap(app.buttons["关闭更多设置"])
        let progress = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "播放进度")).firstMatch
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value != nil AND value != %@", "0%"), object: progress)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 25), .completed)
    }

    func testSeasonSelectionInPlayer() throws {
        let app = darkApp(live: true)
        tap(app.tabBars.buttons["发现"])
        tap(app.buttons["搜索短剧"])
        let input = app.textFields["搜索剧名或关键词"]
        tap(input)
        input.typeText("谁让这个文盲修仙的")
        tap(app.buttons["搜索"].firstMatch)
        let result = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "查看选集")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 40))
        tap(result)
        let play = app.buttons["detail.play"]
        XCTAssertTrue(play.waitForExistence(timeout: 30))
        tap(play)
        tap(app.buttons["player.episodes"])
        let one = app.buttons["season.1"].firstMatch
        let two = app.buttons["season.2"].firstMatch
        XCTAssertTrue(one.waitForExistence(timeout: 20))
        XCTAssertTrue(two.waitForExistence(timeout: 20))
        let chooseOne = !one.isSelected
        let target = chooseOne ? one : two
        let title = app.buttons["player.dramaTitle"].firstMatch
        let initialTitle = title.label
        tap(target)
        // The detail view underneath the cover also has a season picker.
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == YES AND label != %@", initialTitle), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 30), .completed)
        tap(app.buttons["player.episodes"])
        XCTAssertTrue(target.waitForExistence(timeout: 20))
        XCTAssertTrue(target.isSelected)
    }

    func testDownloadManagerEntry() {
        let app = darkApp()
        tap(app.buttons["我的"].firstMatch)
        let entry = app.buttons["my.downloads"]
        if !entry.isHittable { app.swipeUp() }
        tap(entry)
        XCTAssertTrue(app.navigationBars["下载管理"].waitForExistence(timeout: 8))
    }

    func testReservationEntry() {
        let app = darkApp()
        tap(app.buttons["我的"].firstMatch)
        tap(app.buttons["my.reservationList"])
        XCTAssertTrue(app.switches["本机预约上线提醒"].firstMatch.waitForExistence(timeout: 8))
    }

    func testWatchStatsNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launchArguments = ["--live", "-theme", "warm", "-hasChosenTheme", "YES", "-updates.checkOnLaunch", "NO"]
        app.launch()
        // The Duo cover screen exposes the tab buttons in a vertical rail.
        let myTab = app.buttons["我的"]
        XCTAssertTrue(myTab.waitForExistence(timeout: 15))
        myTab.tap()
        let stats = app.buttons["my.watchStats"]
        XCTAssertTrue(stats.waitForExistence(timeout: 5))
        if !stats.isHittable { app.swipeUp() }
        capture("watch-stats-menu")
        stats.tap()
        XCTAssertTrue(app.staticTexts["watchStats.today"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["watchStats.heatmap"].exists)
        let previous = app.buttons["watchStats.previous"]
        let next = app.buttons["watchStats.next"]
        let date = app.staticTexts["watchStats.date"]
        if !previous.isHittable { app.swipeUp() }
        XCTAssertFalse(next.isEnabled)
        XCTAssertTrue(date.label.hasPrefix("今天"))
        capture("watch-stats-today")
        previous.tap()
        XCTAssertTrue(date.label.hasPrefix("昨天"))
        XCTAssertTrue(next.isEnabled)
        let first = app.buttons["watchStats.cell.0"]
        first.tap()
        XCTAssertFalse(previous.isEnabled)
        app.buttons["watchStats.returnToday"].tap()
        XCTAssertTrue(date.label.hasPrefix("今天"))
        XCTAssertFalse(next.isEnabled)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.staticTexts["watchStats.heatmap"].waitForExistence(timeout: 5))
        capture("watch-stats-rotation")
        XCTAssertTrue(date.label.hasPrefix("今天"))
        XCUIDevice.shared.orientation = .portrait
        app.buttons["BackButton"].tap()
        XCTAssertTrue(stats.waitForExistence(timeout: 5))
        let settings = app.buttons["my.settingsRow"]
        if !settings.isHittable { app.swipeUp() }
        settings.tap()
        let storage = app.buttons["settings.storage"]
        XCTAssertTrue(storage.waitForExistence(timeout: 5))
        if !storage.isHittable { app.swipeUp() }
        storage.tap()
        let clear = app.buttons["storage.clearWatchStats"]
        if !clear.waitForExistence(timeout: 2) { app.swipeUp() }
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        if !clear.isHittable { app.swipeUp() }
        if clear.isEnabled {
            clear.tap()
            XCTAssertTrue(app.alerts["清空观看统计？"].waitForExistence(timeout: 3))
            app.alerts.buttons["取消"].tap()
            XCTAssertTrue(clear.isEnabled)
        }
    }

    func testUpdateSourcesAndVersion() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launch()
        if app.buttons["开始发现好故事"].waitForExistence(timeout: 10) { app.buttons["开始发现好故事"].tap() }
        XCTAssertTrue(app.tabBars.buttons["我的"].waitForExistence(timeout: 10))
        app.tabBars.buttons["我的"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "下载新版本与全能签在线源")).firstMatch.tap()
        XCTAssertTrue(app.buttons["updates.check"].waitForExistence(timeout: 5))
        capture("16a-update-version")
        XCTAssertNotNil(app.debugDescription.range(of: #"\d+\.\d+\.\d+\s*[（(]\d+[）)]"#, options: .regularExpression))
        XCTAssertFalse(app.buttons["updates.export"].exists)
        app.buttons["updates.route"].tap()
        app.buttons["官方 GitHub"].tap()
        for (identifier, title) in [("github", "官方 GitHub"), ("gh-proxy", "gh-proxy"), ("ghfast", "ghfast")] {
            let copy = app.buttons["updates.copy.\(identifier)"]
            if !copy.isHittable { app.swipeUp() }
            XCTAssertTrue(copy.waitForExistence(timeout: 5)); copy.tap()
            XCTAssertTrue(app.alerts["软件源"].waitForExistence(timeout: 3))
            XCTAssertTrue(app.alerts.staticTexts["已复制\(title)软件源地址，可在全能签中手动添加。"].exists)
            app.alerts.buttons["好"].tap()
        }
        capture("16-update-sources")
    }

    func testRealNavigationAndPlayback() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        app.launch()
        if app.buttons["开始发现好故事"].waitForExistence(timeout: 10) {
            capture("01-theme-welcome"); app.buttons["开始发现好故事"].tap()
        }
        XCTAssertTrue(app.tabBars.buttons["首页"].waitForExistence(timeout: 10))
        capture("02-home")
        tap(app.buttons["片单"].firstMatch)
        selectChannel(app.buttons["library.overview"])
        XCTAssertTrue(app.staticTexts["片单还是空的"].waitForExistence(timeout: 5))
        capture("03-library-empty")
        app.tabBars.buttons["我的"].tap(); capture("04-my")
        app.buttons["my.settings"].tap()
        app.staticTexts["主题样式"].tap(); capture("05-theme-settings")
        app.staticTexts["沉浸暗场"].tap()
        app.tabBars.buttons["首页"].tap()
        XCTAssertTrue(app.buttons["立即播放"].firstMatch.waitForExistence(timeout: 35))
        capture("06-immersive-home")
        app.tabBars.buttons["发现"].tap()
        XCTAssertTrue(app.buttons["搜索短剧"].waitForExistence(timeout: 10))
        capture("07-discover")
        tap(app.buttons["筛选"])
        capture("07b-filters"); app.buttons["查看结果"].tap()
        app.buttons["搜索短剧"].tap()
        let input = app.textFields["搜索剧名或关键词"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap(); input.typeText("王妈"); app.buttons["搜索"].firstMatch.tap()
        let result = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "查看选集")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 40))
        capture("08-search-results"); result.tap()
        XCTAssertTrue(app.navigationBars["剧集详情"].waitForExistence(timeout: 10))
        let play = app.buttons["播放第 1 集"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 30))
        capture("09-detail")
        if app.buttons["detail.favorite"].exists { app.buttons["detail.favorite"].tap() }
        play.tap()
        XCTAssertTrue(app.buttons["关闭播放器"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 90))
        capture("10-player-live")
        app.buttons["player.speed"].tap()
        XCTAssertTrue(app.buttons["player.speed.1.5×"].waitForExistence(timeout: 5))
        capture("11-speed-picker")
        app.buttons["player.speed.1.5×"].tap()
        XCTAssertTrue(app.buttons["player.speed"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["player.speed"].value as? String, "1.5×")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.45)).press(forDuration: 0.7)
        XCTAssertEqual(app.buttons["player.speed"].value as? String, "1.5×")
        app.buttons["下一集"].tap()
        let second = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label ENDSWITH %@", "player.dramaTitle", "，第 2 集")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 90))
        capture("12-player-next")
        app.buttons["视频画面"].swipeDown()
        let first = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label ENDSWITH %@", "player.dramaTitle", "，第 1 集")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 90))
        capture("12a-drag-previous")
        app.buttons["player.episodes"].tap()
        let episodeThree = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "播放第 3 集")).firstMatch
        XCTAssertTrue(episodeThree.waitForExistence(timeout: 5))
        capture("12b-episode-picker"); episodeThree.tap()
        let third = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label ENDSWITH %@", "player.dramaTitle", "，第 3 集")).firstMatch
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 90))
        capture("12c-third-episode")
        app.buttons["关闭播放器"].tap()
        tap(app.buttons["片单"].firstMatch)
        selectChannel(app.buttons["library.overview"])
        let resume = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.overview.resume.")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 10))
        selectChannel(app.buttons["library.history"])
        capture("13-library-history")
        app.tabBars.buttons["我的"].tap()
        XCTAssertTrue(app.staticTexts["内容卡片"].waitForExistence(timeout: 5))
        app.staticTexts["内容卡片"].tap(); app.tabBars.buttons["首页"].tap()
        capture("14-cards-home")
        app.terminate(); app.launch()
        tap(app.buttons["片单"].firstMatch)
        selectChannel(app.buttons["library.history"])
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "第 3 集")).firstMatch.waitForExistence(timeout: 10))
        capture("15-library-after-relaunch")
    }

    /// Needs 有间客栈 in the local watch history and a live network.
    func testPlayerTapGestures() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios")
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["--live", "-autoNext", "NO", "-speed", "1.25", "-updates.checkOnLaunch", "NO"]
        app.launch()
        tap(app.buttons["片单"].firstMatch)
        selectChannel(app.buttons["library.history"])
        tap(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "有间客栈")).firstMatch)
        let video = app.buttons["视频画面"]
        func point(_ x: CGFloat, _ y: CGFloat = 0.4) -> XCUICoordinate {
            video.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        }
        let progress = app.sliders["播放进度"]
        let resume = app.buttons["player.resume"]
        let speed = app.buttons["player.speed"]
        XCTAssertTrue(progress.waitForExistence(timeout: 10))
        XCTAssertTrue(progress.wait(for: \.isEnabled, toEqual: true, timeout: 90))
        func percent() -> Double { Double((progress.value as? String ?? "0").filter { $0.isNumber || $0 == "." }) ?? 0 }
        point(0.5).doubleTap()
        XCTAssertTrue(resume.waitForExistence(timeout: 3), "double tap in the middle pauses")
        // No side skips: a double tap on either side also just plays or pauses.
        let start = percent()
        point(0.88).doubleTap()
        XCTAssertTrue(resume.waitForNonExistence(timeout: 5), "double tap on the right resumes")
        point(0.12).doubleTap()
        XCTAssertTrue(resume.waitForExistence(timeout: 5), "double tap on the left pauses")
        XCTAssertLessThan(abs(percent() - start), 3, "side double taps do not jump")
        // A sideways swipe without holding never seeks; holding first and then dragging does.
        point(0.2).press(forDuration: 0.05, thenDragTo: point(0.8)); sleep(1)
        XCTAssertLessThan(abs(percent() - start), 3, "a quick sideways swipe does not seek")
        let forward = start < 50
        point(forward ? 0.2 : 0.8).press(forDuration: 0.8, thenDragTo: point(forward ? 0.6 : 0.4)); sleep(1)
        capture("20-hold-drag-seek")
        XCTAssertGreaterThan((percent() - start) * (forward ? 1 : -1), 5, "hold then drag seeks in the chosen direction")
        XCTAssertTrue(resume.exists)
        // Hidden controls stay in the tree at zero opacity; with them gone the picture's touch area fills the screen.
        point(0.85).tap(); sleep(1)
        capture("22-tap-hides")
        XCTAssertEqual(video.frame.minY, 0, "a tap hides the controls")
        point(0.15).tap(); sleep(1)
        XCTAssertGreaterThan(video.frame.minY, 0, "a second tap shows them")
        tap(resume)
        XCTAssertTrue(resume.waitForNonExistence(timeout: 5))
        for expected in ["2×", "1.25×"] {
            point(0.3, 0.25).press(forDuration: 0.65, thenDragTo: point(0.3, 0.55))
            XCTAssertTrue(speed.waitForExistence(timeout: 5))
            XCTAssertEqual(speed.value as? String, expected)
        }
        app.buttons["player.dramaTitle"].tap()
        XCTAssertTrue(app.navigationBars["剧集详情"].waitForExistence(timeout: 5))
        capture("21-detail-over-player")
        app.buttons["完成"].tap()
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        XCTAssertTrue(resume.waitForNonExistence(timeout: 5), "closing the detail page resumes playback")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        let tree = XCTAttachment(string: XCUIApplication(bundleIdentifier: "com.ooiua.hongguo.ios").debugDescription)
        tree.name = name + "-accessibility"; tree.lifetime = .keepAlways; add(tree)
    }
}

extension HongguoQATests {
    /// The same episode stays open on rotation. Only the space given to the video changes.
    func testEpisodeCommentsRotation() {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = darkApp(live: true)
        let drawer = app.descendants(matching: .any)["episodeComments.drawer"]
        let done = app.buttons["episodeComments.done"]
        func checkLayout(_ video: XCUIElement, side: Bool, line: UInt = #line) {
            XCTAssertTrue(done.waitForExistence(timeout: 8), line: line)
            XCTAssertTrue(video.waitForExistence(timeout: 5), line: line)
            XCTAssertTrue(drawer.waitForExistence(timeout: 5), line: line)
            let picture = video.frame
            let panel = drawer.frame
            if side {
                XCTAssertEqual(picture.maxX, panel.minX, accuracy: 2, line: line)
                XCTAssertEqual(picture.midY, panel.midY, accuracy: 2, line: line)
                XCTAssertGreaterThan(picture.width, panel.width, line: line)
                XCTAssertLessThanOrEqual(panel.width, 401, line: line)
            } else {
                XCTAssertEqual(picture.maxY, panel.minY, accuracy: 2, line: line)
                XCTAssertEqual(picture.width, panel.width, accuracy: 2, line: line)
            }
        }
        let preview = app.buttons["immersive.commentVideo"]
        let comments = app.buttons["immersive_comments_0"]
        XCTAssertTrue(comments.waitForExistence(timeout: 45))
        tap(comments)
        let widePortrait = app.frame.width >= 700
        checkLayout(preview, side: widePortrait)
        XCUIDevice.shared.orientation = .landscapeLeft
        checkLayout(preview, side: true)
        capture("feed-comments-landscape")
        tap(preview)
        XCTAssertTrue(done.waitForNonExistence(timeout: 4))
        tap(comments)
        checkLayout(preview, side: true)
        tap(done)
        XCUIDevice.shared.orientation = .portrait

        tap(app.buttons["immersive_play_0"])
        let player = app.buttons["player.commentVideo"]
        let open = app.buttons["player.episodeComments"]
        XCTAssertTrue(open.waitForExistence(timeout: 45))
        tap(open)
        checkLayout(player, side: widePortrait)
        XCUIDevice.shared.orientation = .landscapeRight
        checkLayout(player, side: true)
        capture("player-comments-landscape")
        tap(player)
        XCTAssertTrue(done.waitForNonExistence(timeout: 4))
        revealLandscapeControlsIfNeeded(app)
        tap(open)
        checkLayout(player, side: true)
        XCUIDevice.shared.orientation = .portrait
        checkLayout(player, side: widePortrait)
        // Hit the center of the visible close button in the newly rotated window.
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 4))
    }
}
