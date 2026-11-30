import AppKit
import CoreGraphics
import XCTest

@MainActor
final class MenuBarStatusUITests: XCTestCase {
    private var testApp: XCUIApplication?
    private var chromeWithTestWindow: XCUIApplication?
    private var chromeTestWindowTitle: String?

    override func tearDown() async throws {
        await MainActor.run {
            if let chrome = chromeWithTestWindow, let title = chromeTestWindowTitle {
                chrome.typeKey(.escape, modifierFlags: [])
                chrome.activate()
                let windowMenu = chrome.menuBars.menuBarItems["Window"]
                windowMenu.click()
                let testWindow = windowMenu.menus.firstMatch.menuItems.matching(
                    NSPredicate(format: "title CONTAINS %@", title)
                ).firstMatch
                if testWindow.exists {
                    testWindow.click()
                    chrome.menuBars.menuBarItems["View"].click()
                    let exitFullScreen = chrome.menuItems["Exit Full Screen"].firstMatch
                    if exitFullScreen.exists {
                        exitFullScreen.click()
                    } else {
                        chrome.typeKey(.escape, modifierFlags: [])
                    }
                    let ownedWindow = chrome.windows.matching(
                        NSPredicate(format: "title CONTAINS %@", title)
                    ).firstMatch
                    // Resolve the window's own controls, with Close first, rather
                    // than the tab or toolbar buttons nested in its content view.
                    let closeButton = ownedWindow.children(matching: .button).firstMatch
                    XCTAssertTrue(closeButton.waitForExistence(timeout: 5))
                    if closeButton.exists {
                        closeButton.click()
                        XCTAssertTrue(ownedWindow.waitForNonExistence(timeout: 5))
                    }
                } else {
                    chrome.typeKey(.escape, modifierFlags: [])
                }
            } else if let testApp, testApp.state != .notRunning {
                testApp.typeKey(.escape, modifierFlags: [])
            }
            testApp?.terminate()
            testApp = nil
            chromeWithTestWindow = nil
            chromeTestWindowTitle = nil
        }
    }

    func testMenuBarCaptureMenuOpensOverFullScreenChrome() throws {
        try verifyMenuOverFullScreenChrome(closeMainWindow: false)
    }

    func testMenuBarCaptureMenuOpensOverFullScreenChromeWithMainWindowClosed() throws {
        try verifyMenuOverFullScreenChrome(closeMainWindow: true)
    }

    func testMenuBarCommandOpensMainWindowFromFullScreenChrome() throws {
        try verifyMenuOverFullScreenChrome(closeMainWindow: false, selectsOpenMainWindow: true)
    }

    private func verifyMenuOverFullScreenChrome(
        closeMainWindow: Bool,
        selectsOpenMainWindow: Bool = false
    ) throws {
        guard #available(macOS 27, *) else {
            throw XCTSkip("MenuBarAgent status-item accessibility requires macOS 27.")
        }

        let chrome = XCUIApplication(bundleIdentifier: "com.google.Chrome")
        guard chrome.state != .notRunning else {
            throw XCTSkip("Open Chrome before running the full-screen menu regression.")
        }
        continueAfterFailure = true
        let app = makeApp()
        app.launch()
        if closeMainWindow {
            app.windows.firstMatch.buttons[XCUIIdentifierCloseWindow].click()
        }

        chrome.activate()
        chrome.typeKey("n", modifierFlags: .command)
        chromeWithTestWindow = chrome
        let testWindowTitle = "SSS Menu \(UUID().uuidString.prefix(8))"
        chromeTestWindowTitle = testWindowTitle
        chrome.typeKey("l", modifierFlags: .command)
        chrome.typeText("data:text/html,<title>\(testWindowTitle)</title>\n")
        let chromeWindow = chrome.windows.matching(
            NSPredicate(format: "title CONTAINS %@", testWindowTitle)
        ).firstMatch
        XCTAssertTrue(chromeWindow.waitForExistence(timeout: 5))
        guard chromeWindow.exists else { return }
        chrome.menuBars.menuBarItems["View"].click()
        let enterFullScreen = chrome.menuItems["Enter Full Screen"].firstMatch
        if enterFullScreen.exists {
            enterFullScreen.click()
        } else {
            XCTAssertTrue(chrome.menuItems["Exit Full Screen"].firstMatch.exists)
            chrome.typeKey(.escape, modifierFlags: [])
        }

        chrome.menuBars.menuBarItems["View"].click()
        XCTAssertTrue(chrome.menuItems["Exit Full Screen"].firstMatch.waitForExistence(timeout: 5))
        chrome.typeKey(.escape, modifierFlags: [])

        let menuBar = XCUIApplication(bundleIdentifier: "com.apple.MenuBarAgent")
        let statusItem = menuBar.buttons["SnipSnipSnip Dev"].firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        for attempt in 1...(selectsOpenMainWindow ? 1 : 2) {
            let originalPolicy = try XCTUnwrap(applicationPolicy)
            clickStatusItem(statusItem, through: chromeWindow)

            let openApplication = app.menuItems["Open SnipSnipSnip Dev"].firstMatch
            XCTAssertTrue(openApplication.waitForExistence(timeout: 5))
            XCTAssertTrue(hasVisibleStatusMenu())
            XCTAssertEqual(applicationPolicy, originalPolicy == .regular ? .accessory : originalPolicy)
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "Capture menu over full-screen Chrome, opening \(attempt)"
            screenshot.lifetime = .keepAlways
            add(screenshot)

            // Inactive menu items can report isHittable=false on macOS 27.
            // Window-server visibility above checks the actual displayed menu.
            if selectsOpenMainWindow {
                chrome.typeKey(.downArrow, modifierFlags: [])
                chrome.typeKey(.return, modifierFlags: [])
                XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
                XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
            } else {
                chrome.typeKey(.escape, modifierFlags: [])
                XCTAssertFalse(hasVisibleStatusMenu())
                XCTAssertEqual(applicationPolicy, originalPolicy)
            }
        }
        if !selectsOpenMainWindow {
            chrome.menuBars.menuBarItems["View"].click()
            XCTAssertTrue(chrome.menuItems["Exit Full Screen"].firstMatch.waitForExistence(timeout: 5))
            chrome.typeKey(.escape, modifierFlags: [])
        }
    }

    private var applicationPolicy: NSApplication.ActivationPolicy? {
        NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.oontz.SnipSnipSnip.Dev"
        ).first?.activationPolicy
    }

    private func clickStatusItem(_ statusItem: XCUIElement, through hostWindow: XCUIElement) {
        func point() -> XCUICoordinate {
            let statusFrame = statusItem.frame
            let hostFrame = hostWindow.frame
            XCTAssertTrue(hostFrame.minX.isFinite && hostFrame.minY.isFinite)
            return hostWindow.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: statusFrame.midX - hostFrame.minX,
                dy: statusFrame.midY - hostFrame.minY
            ))
        }
        point().hover()
        // Revealing the menu bar can move Chrome's toolbar and window frame.
        Thread.sleep(forTimeInterval: 0.5)
        point().click()
    }

    private func hasVisibleStatusMenu() -> Bool {
        let pids = Set(NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.oontz.SnipSnipSnip.Dev"
        ).map(\.processIdentifier))
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  pids.contains(pid) else { return false }
            return window[kCGWindowLayer as String] as? Int == NSWindow.Level.popUpMenu.rawValue
        }
    }

    func testMenuBarFixtureOpensTheProductionCaptureMenu() throws {
        guard #available(macOS 27, *) else {
            throw XCTSkip("MenuBarAgent status-item accessibility requires macOS 27.")
        }

        continueAfterFailure = true
        let app = makeApp()
        app.launch()

        let menuBar = XCUIApplication(bundleIdentifier: "com.apple.MenuBarAgent")
        let statusItem = menuBar.buttons["SnipSnipSnip Dev"].firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        clickStatusItem(statusItem, through: app.windows.firstMatch)

        let openApplication = app.menuItems["Open SnipSnipSnip Dev"].firstMatch
        XCTAssertTrue(openApplication.waitForExistence(timeout: 5))
        XCTAssertTrue(hasVisibleStatusMenu())
        app.typeKey(.escape, modifierFlags: [])
    }

    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--snipsnipsnip-composition-ui-testing",
            "--snipsnipsnip-menu-bar-ui-testing",
        ]
        app.launchEnvironment["SNIPSNIPSNIP_UI_TEST_RUN_ID"] = UUID().uuidString
        testApp = app
        return app
    }
}
