import XCTest

final class RemoteAIMobileUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func makeMockApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestMockMode", "1"]
        app.launchEnvironment["REMOTEAI_UI_TEST_MOCK"] = "1"
        return app
    }

    private func openMore(_ app: XCUIApplication) {
        let more = app.buttons["CLIWorkspaceMore"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
    }

    private func openCLIWorkbench(_ app: XCUIApplication) {
        openMore(app)
        let entry = app.buttons["more-cli-workbench"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        XCTAssertTrue(app.navigationBars["电脑 CLI"].waitForExistence(timeout: 5))
    }

    private func openCLIWorkbenchFromHome(_ app: XCUIApplication) {
        // Exercise the user-facing workbench directly; the More sheet has a
        // separate navigation test and can still be animating during this tap.
        let entry = app.buttons["home-cli-workbench"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        XCTAssertTrue(entry.isHittable)
        entry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["电脑 CLI"].waitForExistence(timeout: 10))
    }

    private func tapDraftKeys(_ text: String, on keyboard: XCUIElement) {
        let shift = keyboard.buttons["shift"]
        XCTAssertTrue(shift.waitForExistence(timeout: 3), "The software keyboard shift key must be available")
        if shift.isSelected {
            shift.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        expectation(for: NSPredicate(format: "isSelected == false"), evaluatedWith: shift)
        waitForExpectations(timeout: 5)
        for character in text {
            let name = character == " " ? "space" : String(character)
            let key = keyboard.keys.matching(NSPredicate(format: "label ==[c] %@", name)).firstMatch
            XCTAssertTrue(key.waitForExistence(timeout: 3), "Keyboard key \(name) must be available")
            key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    func testMachineRuntimeHierarchyOnIPhone() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["My PC"].waitForExistence(timeout: 5))
        XCTAssertGreaterThan(app.staticTexts["My PC"].frame.minY, 50)
        for (runtime, title) in [("web", "Web"), ("codex", "Codex"), ("antigravity", "Antigravity")] {
            let entry = app.buttons["home-runtime-runtime.\(runtime)"]
            XCTAssertTrue(entry.waitForExistence(timeout: 5))
            XCTAssertTrue(entry.isHittable)
            entry.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
            app.navigationBars.buttons["Remote AI"].tap()
        }
        XCTAssertTrue(app.buttons["home-cli-workbench"].isHittable)
        XCTAssertFalse(app.buttons["home-cli-runtime.cloudcode"].exists)
        XCTAssertFalse(app.buttons["home-cli-runtime.codex"].exists)
        openMore(app)
        XCTAssertTrue(app.staticTexts["Web"].exists)
        XCTAssertFalse(app.staticTexts["Codex"].exists)
        let cliEntry = app.buttons["more-cli-workbench"]
        XCTAssertTrue(cliEntry.waitForExistence(timeout: 5))
        cliEntry.tap()
        XCTAssertTrue(app.buttons["cli-workbench-runtime.codex"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["cli-workbench-runtime.cloudcode"].exists)
    }

    func testHomeListsCurrentCLIsAndNeverAutoOpensRememberedChat() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launch()
        let home = app.navigationBars["Remote AI"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["CLIMessageComposer"].exists)
        XCTAssertFalse(app.staticTexts["历史任务 0"].exists)
        XCTAssertTrue(app.buttons["home-cli-workbench"].waitForExistence(timeout: 10))
        let cloud = app.buttons["cli-home-cloud-workbench"]
        XCTAssertTrue(cloud.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["cli-home-legacy-managed-cloud"].exists,
                       "An older mobile-managed session must not masquerade as a Windows Terminal window")
        XCTAssertTrue(app.buttons["cli-home-native-cli"].exists)
        XCTAssertTrue(app.buttons["cli-home-native-claude"].exists)
        XCTAssertTrue(app.buttons["cli-home-native-cli"].label.contains("2 个会话"))
        XCTAssertTrue(cloud.label.contains("Claude Code"))
        XCTAssertTrue(app.buttons["cli-home-native-cli"].label.contains("Codex"))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'PID '")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '阶段：'")).firstMatch.exists)
        cloud.tap()
        XCTAssertFalse(app.textViews["CLIMessageComposer"].exists)
        let cloudSession = app.buttons.containing(.staticText, identifier: "CloudCode 当前任务").firstMatch
        XCTAssertTrue(cloudSession.waitForExistence(timeout: 5))
        cloudSession.tap()
        XCTAssertTrue(app.textViews["CLIMessageComposer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["当前任务进度已同步"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["窗口会话"].tap()
        app.navigationBars.buttons["Remote AI"].tap()
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["CLIMessageComposer"].exists)
        XCTAssertFalse(app.buttons["cli-home-legacy-managed-cloud"].exists)
        XCTAssertTrue(cloud.waitForExistence(timeout: 10))
    }

    func testUnifiedCLIWorkbenchGroupsRelatedSessionsByWindow() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launch()

        let homeEntry = app.buttons["home-cli-workbench"]
        XCTAssertTrue(homeEntry.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "home-cli-workbench").count, 1)
        homeEntry.tap()

        let codexChoice = app.buttons["cli-workbench-runtime.codex"]
        XCTAssertTrue(codexChoice.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["cli-workbench-runtime.cloudcode"].exists)
        codexChoice.tap()

        let window = app.buttons["cli-runtime-window-native-cli"]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.label.contains("2 个会话"))
        XCTAssertFalse(app.staticTexts["原进程关联会话验收"].exists,
                       "Related session rows stay inside their process window")
        window.tap()
        XCTAssertTrue(app.staticTexts["原进程同步验收"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["原进程关联会话验收"].exists)
        XCTAssertFalse(app.textViews["CLIMessageComposer"].exists)

        app.terminate()
        app.launch()
        openMore(app)
        let moreEntry = app.buttons["more-cli-workbench"]
        XCTAssertTrue(moreEntry.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "more-cli-workbench").count, 1)
        moreEntry.tap()
        XCTAssertTrue(app.buttons["cli-workbench-runtime.codex"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["cli-workbench-runtime.cloudcode"].exists)
    }

    func testUnavailableCLIHistoryKeepsComposerDraftInOriginalConversation() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        // The test exercises the draft and the send route, not catalog size.
        app.launchEnvironment["REMOTEAI_UI_CLI_HISTORY_COUNT"] = "1"
        app.launch()
        openCLIWorkbenchFromHome(app)

        let cloudCode = app.buttons["cli-workbench-runtime.cloudcode"]
        XCTAssertTrue(cloudCode.waitForExistence(timeout: 5))
        cloudCode.tap()
        let loadHistory = app.buttons["cli-load-history"]
        XCTAssertTrue(loadHistory.waitForExistence(timeout: 5))
        loadHistory.tap()

        let historyDisclosure = app.buttons["查看历史与待恢复会话"]
        XCTAssertTrue(historyDisclosure.waitForExistence(timeout: 10))
        historyDisclosure.tap()

        let historicalSession = app.buttons["cli-session-row-cloud-history-0"]
        if !historicalSession.isHittable { app.swipeUp() }
        XCTAssertTrue(historicalSession.waitForExistence(timeout: 10), "Expected the read-only Cloud Code history row")
        historicalSession.tap()
        let originalConversation = app.navigationBars["历史任务 0"]
        XCTAssertTrue(originalConversation.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["CLIUnavailableSendRouteNotice"].waitForExistence(timeout: 5))

        let composer = app.textViews["CLIMessageComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        let draft = "keep this draft in the selected history conversation"
        let composerReady = NSPredicate(format: "isHittable == true AND isEnabled == true")
        expectation(for: composerReady, evaluatedWith: composer)
        waitForExpectations(timeout: 10)
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10),
                      "Tapping the history composer must show the software keyboard")
        tapDraftKeys(draft, on: keyboard)
        expectation(for: NSPredicate { _, _ in
            composer.value as? String == draft
        }, evaluatedWith: nil)
        waitForExpectations(timeout: 30)

        let send = app.buttons["CLISendInstruction"]
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let unavailableMessage = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "不会自动新建或切换会话"
        )).firstMatch
        XCTAssertTrue(unavailableMessage.waitForExistence(timeout: 10))
        XCTAssertEqual(composer.value as? String, draft)
        XCTAssertTrue(originalConversation.exists)
        XCTAssertFalse(app.navigationBars["新建 CLI 会话"].exists)
    }

    func testCLIChatLongHistoryKeepsComposerAndNavigationUsable() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launchEnvironment["REMOTEAI_UI_CLI_LONG"] = "1"
        app.launchEnvironment["REMOTEAI_UI_CLI_HISTORY_COUNT"] = "0"
        app.launchEnvironment["REMOTEAI_UI_COMPOSER_TRACE"] = "1"
        app.launch()
        let row = app.buttons["cli-home-cloud-workbench"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let session = app.buttons["cli-session-row-cloud-workbench"]
        XCTAssertTrue(session.waitForExistence(timeout: 5))
        session.tap()
        let composer = app.textViews["CLIMessageComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["CLIVoiceInput"].isHittable)
        XCTAssertFalse(app.staticTexts["进程详细信息"].exists)
        let fullText = app.buttons["查看全文"].firstMatch
        XCTAssertTrue(fullText.waitForExistence(timeout: 5))
        XCTAssertTrue(fullText.isHittable)
        let composerReady = NSPredicate(format: "isHittable == true AND isEnabled == true")
        expectation(for: composerReady, evaluatedWith: composer)
        waitForExpectations(timeout: 10)
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10),
                      "Tapping the composer must show the software keyboard")
        let draft = "draft correction"
        tapDraftKeys(draft, on: keyboard)
        // Keyboard taps wait for the app to become idle. Do not repeatedly
        // query UITextView.value here: synchronous AX snapshots can pin the
        // SwiftUI main run loop while the keyboard events are settling.
        XCTAssertEqual(app.buttons["CLISendInstruction"].label, "加入队列")
        XCTAssertTrue(app.buttons["CLISendInstruction"].isEnabled)
        let dismissKeyboard = app.buttons["CLIDismissKeyboard"]
        XCTAssertTrue(dismissKeyboard.isHittable)
        dismissKeyboard.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.keyboards.firstMatch)
        waitForExpectations(timeout: 5)
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10),
                      "Reopening the composer must show the software keyboard")
        let suffix = " continued"
        tapDraftKeys(suffix, on: keyboard)
        XCTAssertTrue(app.buttons["CLISendInstruction"].isEnabled)
        dismissKeyboard.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: keyboard)
        waitForExpectations(timeout: 5)
        let conversationMenu = app.navigationBars.buttons["会话"]
        XCTAssertTrue(conversationMenu.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.firstMatch.frame.contains(conversationMenu.frame))
        XCTAssertGreaterThan(conversationMenu.frame.width, 0)
        XCTAssertGreaterThan(conversationMenu.frame.height, 0)
        // The iOS 18.5 SwiftUI Menu snapshot nests a button inside a button.
        // XCUIElement.tap() computed {-1, -1} for the visible outer element.
        // Touch its current label bounds and require the real menu to open.
        conversationMenu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let conversationDetails = app.buttons["CLIConversationDetails"]
        XCTAssertTrue(conversationDetails.waitForExistence(timeout: 5))
        // SwiftUI's menu items can also lack a hit point. Use the exposed item's
        // visible bounds, then require the sheet for this session to appear.
        let detailsFrame = conversationDetails.frame
        let appFrame = app.frame
        let detailsCenter = CGPoint(x: detailsFrame.midX, y: detailsFrame.midY)
        XCTAssertFalse(detailsFrame.isEmpty || detailsFrame.isInfinite)
        XCTAssertTrue(detailsCenter.x.isFinite && detailsCenter.y.isFinite)
        XCTAssertTrue(appFrame.contains(detailsFrame), "Conversation Details must be on screen: \(detailsFrame)")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: detailsCenter.x - appFrame.minX, dy: detailsCenter.y - appFrame.minY))
            .tap()
        let detailsBar = app.navigationBars["会话详情"]
        XCTAssertTrue(detailsBar.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["D:\\CLI-Test"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: detailsBar)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(app.navigationBars["CloudCode 当前任务"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, draft + suffix)
        XCTAssertTrue(fullText.isHittable)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "CLI long history after dismissing keyboard and navigation"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.navigationBars.buttons["窗口会话"].tap()
        XCTAssertTrue(session.waitForExistence(timeout: 5))
        app.navigationBars.buttons["Remote AI"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }

    func testCLICreateAndUpstreamButtonsOpenDistinctSheets() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launch()
        openCLIWorkbenchFromHome(app)
        let create = app.buttons["cli-create-session"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "cli-create-session").count, 1)
        create.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["新建 CLI 会话"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["会话名称"].exists)
        XCTAssertTrue(app.textFields["项目完整路径"].exists)
        app.buttons["取消"].tap()
        let runtime = app.buttons["cli-workbench-runtime.codex"]
        XCTAssertTrue(runtime.waitForExistence(timeout: 5))
        runtime.tap()
        XCTAssertFalse(create.exists, "The runtime history page must not offer a second create action")
        let manage = app.buttons["cli-manage-upstreams"]
        XCTAssertTrue(manage.waitForExistence(timeout: 3))
        manage.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["模型 API 中转站"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["会话名称"].exists)
    }

    func testNativeCLISendReplyAndReopenHistoryWithoutDuplicates() throws {
        try verifyNativeCLISend(claude: false)
    }

    func testNativeClaudeSendReplyAndReopenOriginalHistory() throws {
        try verifyNativeCLISend(claude: true)
    }

    func testManagedCodexHistoryUsesTheUnifiedCreateForm() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launchEnvironment["REMOTEAI_UI_CLI_HISTORY_COUNT"] = "0"
        app.launch()

        let history = app.buttons["home-runtime-runtime.codex"]
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        history.tap()
        let managed = app.buttons["runtime-instance-codex.remoteai"]
        XCTAssertTrue(managed.waitForExistence(timeout: 10))
        managed.tap()
        let create = app.buttons["codex-instance-create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()

        XCTAssertTrue(app.navigationBars["新建 CLI 会话"].waitForExistence(timeout: 5))
        let picker = app.descendants(matching: .any)["cli-upstream-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: picker)
        waitForExpectations(timeout: 10)
        let loading = app.descendants(matching: .any)["cli-create-catalog-loading"]
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: loading)
        waitForExpectations(timeout: 10)
        picker.tap()
        XCTAssertTrue(app.descendants(matching: .any)["cli-upstream-option-codex-mock-codex"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["cli-upstream-option-cloudcode-mock-cloudcode"].exists)
    }

    func testNewManagedCodexSessionFirstSendReopensWithoutDuplicates() throws {
        try verifyManagedCLINewConversation(runtimeName: "Codex", desktopKind: "codex")
    }

    func testNewManagedCloudCodeSessionFirstSendReopensWithoutDuplicates() throws {
        try verifyManagedCLINewConversation(runtimeName: "Claude Code", desktopKind: "cloudcode")
    }

    func testCLIComposerOffersPhotoAndFileAttachments() throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launch()
        openCLIWorkbench(app)
        let runtime = app.staticTexts["Codex CLI"]
        XCTAssertTrue(runtime.waitForExistence(timeout: 5))
        runtime.tap()
        let row = app.buttons.containing(.staticText, identifier: "原进程同步验收").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let session = app.buttons.containing(.staticText, identifier: "原进程同步验收").firstMatch
        XCTAssertTrue(session.waitForExistence(timeout: 5))
        session.tap()

        let attachmentMenu = app.buttons["CLIAttachments"]
        XCTAssertTrue(attachmentMenu.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["CLISendInstruction"].isEnabled,
                       "The empty composer stays disabled until text or an attachment is selected")
        // The menu button is already in the visible composer region, but XCTest's
        // AX scroll-to-visible action can fail for a SwiftUI Menu in the bottom bar.
        // Tap its visible center directly so this test exercises the real control.
        attachmentMenu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["从照片选择"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["选择文件"].exists)
    }

    private func verifyManagedCLINewConversation(runtimeName: String, desktopKind: String) throws {
        let title = "RemoteAI new \(desktopKind) smoke"
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launchEnvironment["REMOTEAI_UI_CLI_NEW_SESSION_TITLE"] = title
        app.launchEnvironment["REMOTEAI_UI_CLI_HISTORY_COUNT"] = "0"
        app.launchEnvironment["REMOTEAI_UI_COMPOSER_TRACE"] = "1"
        app.launch()
        openCLIWorkbenchFromHome(app)

        let create = app.buttons["cli-create-session"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["新建 CLI 会话"].waitForExistence(timeout: 5))

        let upstreamPicker = app.descendants(matching: .any)["cli-upstream-picker"]
        XCTAssertTrue(upstreamPicker.waitForExistence(timeout: 10))
        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: upstreamPicker)
        waitForExpectations(timeout: 10)
        let loadingCatalog = app.descendants(matching: .any)["cli-create-catalog-loading"]
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: loadingCatalog)
        waitForExpectations(timeout: 10)
        upstreamPicker.tap()
        let otherKind = desktopKind == "codex" ? "cloudcode" : "codex"
        let upstream = app.descendants(matching: .any)["cli-upstream-option-\(desktopKind)-mock-\(desktopKind)"]
        let otherUpstream = app.descendants(matching: .any)["cli-upstream-option-\(otherKind)-mock-\(otherKind)"]
        XCTAssertTrue(upstream.waitForExistence(timeout: 5))
        XCTAssertTrue(otherUpstream.waitForExistence(timeout: 5), "Both Windows CLI catalogs must be selectable from one form")
        upstream.tap()

        let createSession = app.buttons["创建"]
        XCTAssertTrue(createSession.waitForExistence(timeout: 5))
        expectation(for: enabled, evaluatedWith: createSession)
        waitForExpectations(timeout: 10)
        createSession.tap()

        let composer = app.textViews["CLIMessageComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Creating a managed CLI session must open its conversation")
        let message = "firstsend\(desktopKind)"
        let composerReady = NSPredicate(format: "isHittable == true AND isEnabled == true")
        expectation(for: composerReady, evaluatedWith: composer)
        waitForExpectations(timeout: 10)
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keyboard = app.keyboards.firstMatch
        let keyboardExists = keyboard.waitForExistence(timeout: 10)
        XCTContext.runActivity(named: "Managed CLI composer keyboard diagnostics") { activity in
            let attachment = XCTAttachment(string: "keyboard exists=\(keyboardExists); composer enabled=\(composer.isEnabled); composer hittable=\(composer.isHittable)")
            attachment.name = "Managed CLI composer keyboard availability"
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
        XCTAssertTrue(keyboardExists, "Tapping the composer must enable first-message input")
        let shift = keyboard.buttons["shift"]
        XCTAssertTrue(shift.waitForExistence(timeout: 3), "The software keyboard shift key must be available")
        if shift.isSelected { shift.tap() }
        XCTAssertFalse(shift.isSelected, "The software keyboard must be lowercase before typing the draft")
        for character in message {
            let key = keyboard.keys[String(character).lowercased()]
            XCTAssertTrue(key.waitForExistence(timeout: 3), "Keyboard key \(character) must be available")
            XCTAssertTrue(key.isHittable, "Keyboard key \(character) must be hittable")
            key.tap()
        }
        // Each keyboard tap waits for the app to become idle. Verify the exact
        // draft through its submitted transcript row instead of repeatedly
        // snapshotting the composer while SwiftUI is publishing the last key.
        let send = app.buttons["CLISendInstruction"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let replyText = "Remote AI mock streaming response."
        let sentMessages = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "CLIMessageRow.user", message
        ))
        let replies = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "CLIMessageRow.assistant", replyText
        ))
        let reply = replies.firstMatch
        // Wait for the completed reply within the original combined deadline.
        // The user echo can reach the store before the transcript is laid out;
        // polling it separately adds snapshots while the stream is starting.
        XCTAssertTrue(reply.waitForExistence(timeout: 40), "The first message must receive the mock conversation response")
        XCTAssertEqual(sentMessages.count, 1, "The first message must appear exactly once after sending")
        XCTAssertEqual(replies.count, 1)
        app.navigationBars.buttons["完成"].tap()

        let runtime = app.buttons["cli-workbench-runtime.\(desktopKind)"]
        XCTAssertTrue(runtime.waitForExistence(timeout: 5))
        runtime.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars[runtimeName].waitForExistence(timeout: 5))
        // Verify the requested title on the persisted session rather than querying the prefilled text field.
        let createdRow = app.buttons.containing(.staticText, identifier: title).firstMatch
        XCTAssertTrue(createdRow.waitForExistence(timeout: 10), "The newly created session must appear in its own CLI runtime")
        XCTAssertEqual(app.buttons.containing(.staticText, identifier: title).count, 1)
        createdRow.tap()
        XCTAssertTrue(app.textViews["CLIMessageComposer"].waitForExistence(timeout: 10))
        XCTAssertTrue(reply.waitForExistence(timeout: 10), "Reopening must restore the same sent conversation")
        XCTAssertEqual(sentMessages.count, 1, "Reopening must not send the first message again")
        XCTAssertEqual(replies.count, 1)
    }

    private func verifyNativeCLISend(claude: Bool) throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_CLI"] = "1"
        app.launch()
        openCLIWorkbench(app)
        let runtime = app.staticTexts[claude ? "Claude Code CLI" : "Codex CLI"]
        XCTAssertTrue(runtime.waitForExistence(timeout: 5))
        runtime.tap()
        let sessionTitle = claude ? "Claude 原进程验收" : "原进程同步验收"
        let windowId = claude ? "native-claude" : "native-cli"
        let window = app.buttons["cli-runtime-window-\(windowId)"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        window.tap()
        let row = app.buttons.containing(.staticText, identifier: sessionTitle).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let composer = app.textViews["CLIMessageComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        let backToWindow = app.navigationBars.buttons["窗口会话"]
        XCTAssertTrue(backToWindow.waitForExistence(timeout: 5),
                      "The original process conversation must stay inside its window")
        XCTAssertTrue(app.staticTexts["原 CLI 历史已同步"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["可发送 · 原进程"].exists)
        let composerReady = NSPredicate(format: "isHittable == true AND isEnabled == true")
        expectation(for: composerReady, evaluatedWith: composer)
        waitForExpectations(timeout: 10)
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10),
                      "Tapping the composer must show the software keyboard")
        tapDraftKeys("native sync once", on: keyboard)
        expectation(for: NSPredicate { _, _ in composer.value as? String == "native sync once" }, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(composer.value as? String, "native sync once")
        let send = app.buttons["CLISendInstruction"]
        XCTAssertTrue(send.isEnabled)
        send.tap()
        // Wait for the submitted draft to clear before checking keyboard dismissal.
        let reply = app.staticTexts["原 CLI 回复：native sync once"]
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let currentComposer = app.textViews["CLIMessageComposer"]
        let composerCleared = NSPredicate(format: "value == %@", "")
        expectation(for: composerCleared, evaluatedWith: currentComposer)
        waitForExpectations(timeout: 10)
        let keyboardHidden = NSPredicate(format: "exists == false")
        expectation(for: keyboardHidden, evaluatedWith: app.keyboards.firstMatch)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(currentComposer.exists)
        XCTAssertEqual(currentComposer.value as? String ?? "", "")
        XCTAssertTrue(reply.isHittable)
        XCTAssertEqual(app.staticTexts.matching(identifier: "native sync once").count, 1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "原 CLI 回复：native sync once").count, 1)
        XCTAssertEqual(composer.value as? String ?? "", "")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native CLI send and synchronized reply"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        backToWindow.tap()
        XCTAssertTrue(app.navigationBars["窗口会话"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.buttons[claude ? "Claude Code" : "Codex"].exists,
                      "Remembering the home focus must preserve the runtime behind the window")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "native sync once").count, 1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "原 CLI 回复：native sync once").count, 1)
    }

    func testOpenWebChatByTappingStatusAreaOfExistingChromeTab() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.staticTexts["Web"].tap()
        XCTAssertTrue(app.staticTexts["ChatGPT"].waitForExistence(timeout: 5))
        app.staticTexts["ChatGPT"].tap()
        let row = app.buttons["open-web-tab-12"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        // Tap the status/details region, not only the title, to protect
        // the full-row navigation affordance on a narrow iPhone.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.70)).tap()
        XCTAssertTrue(app.textViews["MessageComposer"].waitForExistence(timeout: 10),
                      "An existing Chrome Chat must open the corresponding mobile conversation")
    }

    func testOpenWebProjectFromExistingChromeTab() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.staticTexts["Web"].tap()
        XCTAssertTrue(app.staticTexts["ChatGPT"].waitForExistence(timeout: 5))
        app.staticTexts["ChatGPT"].tap()
        let projectRow = app.buttons["open-web-tab-13"]
        XCTAssertTrue(projectRow.waitForExistence(timeout: 5))
        projectRow.tap()
        XCTAssertTrue(app.staticTexts["在此 Project 新建对话"].waitForExistence(timeout: 10),
                      "An existing Project tab must open its Project, not create a Chat")
        XCTAssertTrue(app.staticTexts["Project smoke"].waitForExistence(timeout: 10))
    }

    func testOpenCachedWebConversation() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.staticTexts["Web"].tap()
        XCTAssertTrue(app.staticTexts["Photo SaaS"].waitForExistence(timeout: 3))
        app.staticTexts["Photo SaaS"].tap()
        XCTAssertTrue(app.staticTexts["上传性能优化"].waitForExistence(timeout: 3))
        app.staticTexts["上传性能优化"].tap()
        XCTAssertTrue(app.buttons["Attachments"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stop"].exists, "A completed cached conversation must not show Stop")
    }

    func testConversationOpensAtLatestAndOffersReturnToBottomAfterBrowsingHistory() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.staticTexts["Web"].tap()
        XCTAssertTrue(app.staticTexts["Photo SaaS"].waitForExistence(timeout: 3))
        app.staticTexts["Photo SaaS"].tap()
        XCTAssertTrue(app.staticTexts["上传性能优化"].waitForExistence(timeout: 3))
        app.staticTexts["上传性能优化"].tap()

        let latest = app.staticTexts["Mock assistant response 1200. This verifies long-history pagination without rendering everything at once."]
        XCTAssertTrue(latest.waitForExistence(timeout: 5), "Opening a conversation should land on the latest message")
        XCTAssertTrue(latest.isHittable)

        app.swipeDown()
        app.swipeDown()
        let returnToLatest = app.buttons["回到最新消息"]
        XCTAssertTrue(returnToLatest.waitForExistence(timeout: 3), "Browsing older messages should expose a compact return-to-latest control")
        XCTAssertFalse(latest.isHittable, "A deliberate swipe must actually expose older history, not only toggle the button")
        app.swipeUp()
        XCTAssertTrue(returnToLatest.exists, "A subsequent vertical swipe must not resume automatic bottom-follow")
        returnToLatest.tap()
        XCTAssertTrue(latest.waitForExistence(timeout: 3))
        XCTAssertTrue(latest.isHittable)
    }

    func testComposerFloatsAboveKeyboard() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.staticTexts["Web"].tap()
        XCTAssertTrue(app.staticTexts["Photo SaaS"].waitForExistence(timeout: 3))
        app.staticTexts["Photo SaaS"].tap()
        XCTAssertTrue(app.staticTexts["上传性能优化"].waitForExistence(timeout: 3))
        app.staticTexts["上传性能优化"].tap()

        let composer = app.textViews["MessageComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("safe area test")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        XCTAssertLessThanOrEqual(composer.frame.maxY, keyboard.frame.minY + 2)
        XCTAssertTrue(app.buttons["Send"].isHittable)
    }

    func testTappingTranscriptDismissesKeyboardWithoutDiscardingDraft() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.staticTexts["Web"].tap()
        XCTAssertTrue(app.staticTexts["Photo SaaS"].waitForExistence(timeout: 3))
        app.staticTexts["Photo SaaS"].tap()
        // The XCTest tap on a child StaticText occasionally lands during the
        // navigation row's transition and never activates its NavigationLink.
        // Target the actual accessible row proven by the failing xcresult tree.
        let cachedChatRow = app.buttons.containing(.staticText, identifier: "上传性能优化").firstMatch
        XCTAssertTrue(cachedChatRow.waitForExistence(timeout: 5), "The cached chat must expose its navigation row")
        XCTAssertTrue(cachedChatRow.isHittable, "The cached chat row must be tappable")
        cachedChatRow.tap()

        let composer = app.textViews["MessageComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "The navigation row must open the chat before keyboard checks")
        composer.tap()
        composer.typeText("unsent keyboard draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let transcript = app.staticTexts["Mock assistant response 1200. This verifies long-history pagination without rendering everything at once."]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        transcript.tap()
        let dismissed = NSPredicate(format: "exists == false")
        expectation(for: dismissed, evaluatedWith: app.keyboards.firstMatch)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(composer.value as? String, "unsent keyboard draft")
    }

    func testPairingScreenHasManualAndQRPaths() throws {
        let app = makeMockApp()
        app.launch()
        openMore(app)
        app.buttons["Pair Device"].tap()
        XCTAssertTrue(app.navigationBars["Pair Device"].waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(app.textFields.count, 3)
        XCTAssertTrue(app.buttons["Scan QR Code"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Pair"].exists)
    }

    func testLongStreamingTailStaysLiveWhileComposerAndHistoryRemainUsable() throws {
        try verifyStreamingInteraction(chars: 30_000)
    }

    func testLongStreaming50kTailStaysLiveWhileComposerAndHistoryRemainUsable() throws {
        try verifyStreamingInteraction(chars: 50_000)
    }

    private func verifyStreamingInteraction(chars: Int) throws {
        let app = makeMockApp()
        app.launchEnvironment["REMOTEAI_UI_STRESS_CHARS"] = String(chars)
        app.launchEnvironment["REMOTEAI_UI_STRESS_DIRECT"] = "1"
        // Hosted-runner accessibility setup can consume tens of seconds before the
        // composer interaction starts. The shorter 30k fixture can otherwise reach
        // terminal before XCUI samples a second progress label on slow runners.
        // Keep every assertion; lengthen only this deterministic test-only stream.
        let fixtureChunkMilliseconds = chars <= 30_000 ? 250 : 150
        app.launchEnvironment["REMOTEAI_UI_STRESS_CHUNK_MS"] = String(fixtureChunkMilliseconds)
        let streamFixtureLaunchBegan = ProcessInfo.processInfo.systemUptime
        app.launch()
        let progress = app.staticTexts["assistant-stream-progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 10))
        let initial = progress.label
        let changed = NSPredicate { _, _ in progress.exists && progress.label != initial }
        expectation(for: changed, evaluatedWith: nil)
        // XCUI accessibility reads on hosted runners can each take several seconds.
        // Give the progress label enough time to be sampled at least twice while
        // the UI-only stream remains active for the interaction checks below.
        waitForExpectations(timeout: 25)
        let composer = app.textViews["MessageComposer"]
        let typingBegan = ProcessInfo.processInfo.systemUptime
        composer.tap()
        // Send keyboard input to the focused app instead of re-resolving the
        // entire growing SwiftUI transcript through a textView accessibility
        // snapshot for the typeText target on every slow hosted runner.
        // Preserve the exact composer value assertion immediately afterward.
        app.typeText("still responsive")
        XCTAssertEqual(composer.value as? String, "still responsive")
        XCTAssertTrue(progress.exists, "Typing must finish while the stream is still live")
        print("STREAM_UI chars=\(chars) composerInteractionMs=\((ProcessInfo.processInfo.systemUptime - typingBegan) * 1000)")
        let scrollingBegan = ProcessInfo.processInfo.systemUptime
        app.swipeDown()
        app.swipeDown()
        let latest = app.buttons["回到最新消息"]
        XCTAssertTrue(latest.waitForExistence(timeout: 3))
        latest.tap()
        print("STREAM_UI chars=\(chars) historyAndReturnInteractionMs=\((ProcessInfo.processInfo.systemUptime - scrollingBegan) * 1000)")
        let marker = "STRESS_BEGIN_\(chars)"
        // The final message has a unique, stable text identifier. A global
        // staticTexts.containing(label CONTAINS ...) scan can stall XCTest's
        // accessibility snapshot for 30 seconds under a long transcript.
        // The final is emitted only after every delta is appended by MockTransport.
        let final = app.staticTexts["message-content-stress-final-\(chars)-0"]
        // The UI-only fixture emits 100 characters at a deterministic interval.
        // XCTest auto-waits up to 60 seconds for quiescence after a scroll tap.
        // A second element query before the fixture ends re-enters that wait while
        // SwiftUI is correctly publishing live deltas, causing an AX snapshot
        // timeout rather than reporting whether the final answer was rendered.
        // Let this test-only fixture finish without polling accessibility; then
        // keep every final message/body/draft assertion, plus terminal Stop state.
        // The native streaming-cadence test independently checks live responsiveness.
        let expectedFixtureSeconds = (Double(chars) / 100.0) * (Double(fixtureChunkMilliseconds) / 1000.0)
        let streamFixtureSettleSeconds = expectedFixtureSeconds + 25
        let remainingUntilSettle = streamFixtureSettleSeconds - (ProcessInfo.processInfo.systemUptime - streamFixtureLaunchBegan)
        if remainingUntilSettle > 0 {
            Thread.sleep(forTimeInterval: remainingUntilSettle)
        }
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: max(180, expectedFixtureSeconds + 90)),
                      "Final delivery must clear active generation and restore normal sending")
        XCTAssertTrue(app.buttons["Send"].isEnabled, "Final delivery must restore an enabled composer action")
        XCTAssertFalse(app.buttons["Stop"].exists, "Final delivery must clear active generation")
        XCTAssertTrue(final.waitForExistence(timeout: 15),
                      "The actual final message must replace the streaming row")
        XCTAssertTrue(final.label.contains(marker), "The rendered final message must have the expected contents")
        XCTAssertEqual(composer.value as? String, "still responsive", "Final must preserve the unsent draft")
    }
}
