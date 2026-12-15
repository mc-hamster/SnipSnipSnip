#if APP_STORE_BUILD || DEBUG
import AppKit
import XCTest
@testable import SnipSnipSnip

@MainActor
final class AppReviewCoordinatorTests: XCTestCase {
    func testUpgradeWaitsThreeDaysAcrossLaunchesAndPreservesMilestones() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.cleanUp() }
        let grace: TimeInterval = 3 * 86_400
        let upgraded = fixture.coordinator(version: "1.2.4")
        XCTAssertNil(upgraded.considerRequest(after: .export) { true })
        let early = fixture.coordinator(version: "1.2.4", elapsed: grace - 1)
        XCTAssertNil(early.considerRequest(after: .backToCapture) { true })
        let ready = fixture.coordinator(version: "1.2.4", elapsed: grace)
        await ready.considerRequest(after: .backToCapture) { true }?.value
        XCTAssertEqual(fixture.historyReads, 0)
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(fixture.delays, [.seconds(2)])
    }

    func testExportLeavesTimeForRevealAndSkipsAnActiveNotice() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.cleanUp() }
        let model = try model(for: .release, defaults: fixture.defaults)
        let documents = model.documents
        let coordinator = fixture.coordinator()
        documents.appReview = coordinator
        let editor = EditorController(capture: makeCapturedScreenshot(), defaults: fixture.defaults, capabilities: model.capabilities)
        documents.editorController = editor
        documents.considerAppReview(expectedEditor: editor, revision: editor.persistenceRevision)
        editor.showNotice(EditorNotice(message: "Exported", dismissalDelaySeconds: nil))
        await waitUntil { !fixture.delays.isEmpty }
        XCTAssertEqual(fixture.delays, [.seconds(EditorNotice.exportDuration + 2)])
        XCTAssertTrue(fixture.requests.isEmpty)
        await coordinator.considerRequest(after: .export) { true }?.value
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testRestoredProgressWaitsForSuccessfulIdleOpportunityAndPersistsRequest() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.cleanUp() }
        let coordinator = fixture.coordinator()
        XCTAssertEqual(fixture.historyReads, 0, "Existing users' history should only be read during the first migration")

        fixture.idle = false
        XCTAssertNil(coordinator.considerRequest(after: .export) { true })
        fixture.idle = true
        await coordinator.considerRequest(after: .export) { false }?.value
        XCTAssertTrue(fixture.requests.isEmpty)

        let busy = try XCTUnwrap(coordinator.considerRequest(after: .export) { true })
        fixture.idle = false
        await busy.value
        XCTAssertTrue(fixture.requests.isEmpty)

        fixture.idle = true
        let first = try XCTUnwrap(coordinator.considerRequest(after: .export) { true })
        let second = try XCTUnwrap(coordinator.considerRequest(after: .export) { true })
        await first.value
        await second.value
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertTrue(fixture.requests.first === fixture.window.contentViewController)
        XCTAssertNil(fixture.coordinator().considerRequest(after: .export) { true })
    }

    func testLosingMainWindowOrApplicationFocusCancelsWithoutUsingCooldown() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.cleanUp() }
        let coordinator = fixture.coordinator()
        for (name, source): (Notification.Name, AnyObject?) in [
            (NSWindow.didResignKeyNotification, fixture.window),
            (NSApplication.didResignActiveNotification, NSApp)
        ] {
            let request = try XCTUnwrap(coordinator.considerRequest(after: .export) { true })
            NotificationCenter.default.post(name: name, object: source)
            await request.value
            XCTAssertTrue(fixture.requests.isEmpty)
        }
        let switched = try XCTUnwrap(coordinator.considerRequest(after: .export) { true })
        fixture.activeWindow = nil
        await switched.value
        XCTAssertTrue(fixture.requests.isEmpty)
        fixture.activeWindow = fixture.window
        await coordinator.considerRequest(after: .export) { true }?.value
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testManualReviewLinkOnlySuppressesTheAutomaticPromptAfterSuccessfulHandoff() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.cleanUp() }
        let model = try model(for: .release, defaults: fixture.defaults)
        let coordinator = fixture.coordinator()
        model.documents.appReview = coordinator
        var opened: [URL] = []
        model.documents.openAppStoreReviewPage { url in opened.append(url); return false }
        let pending = try XCTUnwrap(coordinator.considerRequest(after: .export) { true })
        model.documents.openAppStoreReviewPage { url in opened.append(url); return true }
        await pending.value
        XCTAssertEqual(opened.count, 2)
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertNil(fixture.coordinator().considerRequest(after: .export) { true })
    }

    func testBuildCompositionOnlyInitializesReviewProgressForTheShippingStoreTarget() throws {
        for target in [BuildTarget.release, .selfRelease, .internalTesting, .externalTesting, .dev] {
            let suite = "AppReviewCoordinatorTests.edition.\(UUID())"
            let defaults = makeDefaults(named: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            let app = try model(for: target, defaults: defaults)
            #if APP_STORE_BUILD
            let expected = target == .release
            #else
            let expected = false
            #endif
            XCTAssertEqual(app.documents.appReview != nil, expected)
            XCTAssertEqual(defaults.data(forKey: "appReviewProgress") != nil, expected)
        }
    }

    func testProHasNoCoordinatorReviewDestinationOrStoredProgress() throws {
        let suite = "AppReviewCoordinatorTests.pro.\(UUID())"
        let defaults = makeDefaults(named: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try model(for: .selfRelease, defaults: defaults)
        XCTAssertNil(model.documents.appReview)
        model.documents.openAppStoreReviewPage { _ in XCTFail("Pro opened a review destination"); return false }
        model.documents.considerAppReview(expectedEditor: nil, revision: nil)
        XCTAssertNil(defaults.data(forKey: "appReviewProgress"))
    }

    func testEditedOrPrivateDocumentDropsAnExportOpportunity() throws {
        let fixture = try ReviewFixture()
        defer { fixture.cleanUp() }
        let model = try model(for: .release, defaults: fixture.defaults)
        let documents = model.documents
        let recorder = OpportunityRecorder()
        documents.appReview = recorder
        let editor = EditorController(capture: makeCapturedScreenshot(), defaults: fixture.defaults, capabilities: model.capabilities)
        documents.editorController = editor
        let revision = editor.persistenceRevision
        documents.considerAppReview(expectedEditor: editor, revision: revision)
        let eligible = try XCTUnwrap(recorder.check)
        XCTAssertTrue(eligible())
        editor.persistenceRevision += 1
        XCTAssertFalse(eligible())
        recorder.check = nil
        documents.considerAppReview(expectedEditor: editor, revision: revision)
        XCTAssertNil(recorder.check)
        let privateEditor = EditorController(capture: makeCapturedScreenshot(), defaults: fixture.defaults,
                                             capabilities: model.capabilities, isPrivateDocument: true)
        documents.editorController = privateEditor
        documents.considerAppReview(expectedEditor: privateEditor, revision: privateEditor.persistenceRevision)
        XCTAssertNil(recorder.check)
    }

    private func model(for target: BuildTarget, defaults: UserDefaults) throws -> AppModel {
        let root = try makeTemporaryTestDirectory()
        return retainForTestLifetime(AppModel(defaults: defaults,
            environment: AppEnvironment(defaults: defaults, buildTarget: target, permissions: TestCapturePermissionService()),
            recoveryStore: DocumentRecoveryStore(baseURL: root), shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false))
    }
}

@MainActor
private final class OpportunityRecorder: AppReviewRequesting {
    var check: (@MainActor () -> Bool)?
    func recordCapture(at date: Date) {}
    func didOpenReviewPage() {}
    func considerRequest(after opportunity: AppReviewOpportunity, whenIdle: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        check = whenIdle
        return nil
    }
}

@MainActor
private final class ReviewFixture {
    let name = "AppReviewCoordinatorTests.\(UUID())"
    let defaults: UserDefaults
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let window: NSWindow
    var activeWindow: NSWindow?
    var historyReads = 0
    var requests: [NSViewController] = []
    var idle = true
    var delays: [Duration] = []

    init() throws {
        defaults = makeDefaults(named: name)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 64, height: 64), styleMask: [.titled], backing: .buffered, defer: true)
        let presenter = NSViewController()
        presenter.view = NSView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        window.contentViewController = presenter
        activeWindow = window
        let start = date.addingTimeInterval(-10 * 86_400)
        var progress = AppReviewProgress(history: [], now: start)
        for index in 0..<20 { progress.recordCapture(at: start.addingTimeInterval(Double(index % 3) * 86_400)) }
        progress.beginVersion("1.2.3", at: start)
        defaults.set(try JSONEncoder().encode(progress), forKey: "appReviewProgress")
    }

    func coordinator(version: String = "1.2.3", elapsed: TimeInterval = 0) -> AppReviewCoordinator {
        AppReviewCoordinator(defaults: defaults, history: readHistory(), clock: TestClock(date: date.addingTimeInterval(elapsed)), version: version,
            currentWindow: { self.activeWindow }, pause: { self.delays.append($0) },
            requestReview: { self.requests.append($0) }, isIdle: { self.idle })
    }

    private func readHistory() -> [DocumentHistoryEntry] {
        historyReads += 1
        return []
    }

    func cleanUp() { defaults.removePersistentDomain(forName: name) }
}
#endif
