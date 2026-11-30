import AppKit
import XCTest
@testable import SnipSnipSnip

@MainActor
final class MenuBarMenuPresenterTests: XCTestCase {
    func testStatusButtonPreparesMenuAfterReturningTheOriginalClick() async throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        let menu = NSMenu()
        item.menu = menu
        var events: [String] = []
        let presenter = MenuBarMenuPresenter(statusItem: item, menu: menu) {
            events.append("prepare")
            menu.addItem(withTitle: "Capture Region", action: nil, keyEquivalent: "")
        } presentMenu: { shownMenu, anchor in
            events.append("present")
            XCTAssertTrue(shownMenu === menu)
            XCTAssertTrue(anchor === button)
            XCTAssertEqual(shownMenu.items.map(\.title), ["Capture Region"])
            XCTAssertTrue(button.isHighlighted)
        }
        defer { withExtendedLifetime(presenter) {} }

        XCTAssertNil(item.menu, "An attached menu bypasses the preparation action.")
        sendClick(to: button)
        XCTAssertTrue(events.isEmpty)
        await drainPresentationQueue()

        XCTAssertEqual(events, ["prepare", "present"])
        XCTAssertNil(item.menu)
        XCTAssertFalse(button.isHighlighted)
    }

    func testPendingAndReentrantClicksDoNotReplaceTheTrackingMenu() async throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        let menu = NSMenu()
        var preparationCount = 0
        var presentationCount = 0
        let presenter = MenuBarMenuPresenter(statusItem: item, menu: menu) {
            preparationCount += 1
            menu.removeAllItems()
            menu.addItem(withTitle: "Refresh \(preparationCount)", action: nil, keyEquivalent: "")
        } presentMenu: { shownMenu, anchor in
            presentationCount += 1
            let originalItem = shownMenu.items.first
            self.sendClick(to: anchor)
            XCTAssertTrue(shownMenu.items.first === originalItem)
        }
        defer { withExtendedLifetime(presenter) {} }

        sendClick(to: button)
        sendClick(to: button)
        await drainPresentationQueue()
        XCTAssertEqual(presentationCount, 1)

        sendClick(to: button)
        await drainPresentationQueue()
        XCTAssertEqual(preparationCount, 2)
        XCTAssertEqual(presentationCount, 2)
        XCTAssertEqual(menu.items.map(\.title), ["Refresh 2"])
        XCTAssertFalse(button.isHighlighted)
    }

    func testBackgroundMenuRestoresRegularModeOnDismissal() async throws {
        let mode = ApplicationMode(policy: .regular, active: false)
        try await verifyMode(mode, duringPresentation: .accessory)
        XCTAssertEqual(mode.policy, .regular)
        XCTAssertEqual(mode.requests, [.accessory, .regular])
    }

    func testForegroundAndExistingAccessoryMenusKeepTheirMode() async throws {
        let modes = [
            ApplicationMode(policy: .regular, active: true),
            ApplicationMode(policy: .accessory, active: false),
        ]
        for mode in modes {
            try await verifyMode(mode, duringPresentation: mode.policy)
            XCTAssertTrue(mode.requests.isEmpty)
        }
    }

    func testRejectedModeChangeDoesNotRestoreAModeWeDidNotChange() async throws {
        let mode = ApplicationMode(policy: .regular, active: false)
        mode.allowsChanges = false
        try await verifyMode(mode, duringPresentation: .regular)
        XCTAssertEqual(mode.requests, [.accessory])
    }

    private func verifyMode(
        _ mode: ApplicationMode,
        duringPresentation expectedPolicy: NSApplication.ActivationPolicy
    ) async throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        let presenter = MenuBarMenuPresenter(
            statusItem: item,
            menu: NSMenu(),
            prepareMenu: {},
            presentMenu: { _, _ in XCTAssertEqual(mode.policy, expectedPolicy) },
            application: mode.environment
        )
        defer { withExtendedLifetime(presenter) {} }
        sendClick(to: button)
        await drainPresentationQueue()
        XCTAssertNil(item.menu)
        XCTAssertFalse(button.isHighlighted)
    }

    private func sendClick(to button: NSStatusBarButton) {
        guard let action = button.action else { return XCTFail("Missing status-button action") }
        XCTAssertTrue(NSApp.sendAction(action, to: button.target, from: button))
    }

    private func drainPresentationQueue() async {
        let drained = expectation(description: "Deferred menu presentation returned")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }
}

@MainActor
private final class ApplicationMode {
    var policy: NSApplication.ActivationPolicy
    let active: Bool
    var allowsChanges = true
    var requests: [NSApplication.ActivationPolicy] = []

    init(policy: NSApplication.ActivationPolicy, active: Bool) {
        self.policy = policy
        self.active = active
    }

    var environment: MenuBarMenuPresenter.ApplicationEnvironment {
        .init(
            activationPolicy: { self.policy },
            isActive: { self.active },
            setActivationPolicy: {
                self.requests.append($0)
                guard self.allowsChanges else { return false }
                self.policy = $0
                return true
            }
        )
    }
}
