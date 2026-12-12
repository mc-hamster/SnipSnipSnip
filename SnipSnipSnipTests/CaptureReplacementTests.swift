import AppKit
import XCTest
@testable import SnipSnipSnip

@MainActor
final class CaptureReplacementTests: XCTestCase {
    private func model(in root: URL, defaults: UserDefaults) -> AppModel {
        let platform = TestScreenCapturePlatform(content: ScreenContentSnapshot(displays: [
            DisplaySnapshot(displayID: 1, name: "Fixture display", frame: CGRect(x: 0, y: 0, width: 64, height: 48), scale: 1)
        ], windows: [], applications: []))
        let permission = TestCapturePermissionService()
        let service = ScreenCaptureService(permissions: permission, platform: platform, workspace: TestWorkspaceService(),
                                           screens: TestScreenTopologyService(), mouse: TestMouseLocationService(),
                                           windowFocus: TestApplicationWindowFocusService(), clock: TestClock())
        let model = retainForTestLifetime(AppModel(
            defaults: defaults, environment: AppEnvironment(defaults: defaults, permissions: permission),
            recoveryStore: DocumentRecoveryStore(baseURL: root.appendingPathComponent("history")),
            captureService: service, shouldCheckCompatibilityOnLaunch: false, shouldStartArchiveMaintenance: false
        ))
        model.documents.showsCapturePreview = false
        addTeardownBlock { @MainActor in
            // A capture can finish before its background checkpoint and index refresh.
            // Drain both before the earlier teardown removes their temporary directory.
            model.documents.currentRecoverySessionID = nil
            model.documents.discardCurrentDocument()
            model.documents.resetEditorSessionState()
            await model.documents.prepareForArchiveClear()
            await model.archive.archiveMaintenanceRunTask?.value
            await model.documents.pendingRecoveryRefreshTask?.value
        }
        return model
    }

    func testFullscreenShortcutPreservesUnsavedVideo() async throws {
        let root = try makeTemporaryTestDirectory()
        let defaults = makeDefaults(named: root.lastPathComponent)
        let temporaryMedia = try TemporaryVideoMediaManager.recordingOutputURL()
        defer {
            defaults.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: temporaryMedia)
        }
        var recording = try await VideoTestMedia.make(in: root, duration: 1, width: 64, height: 48)
        try FileManager.default.copyItem(at: recording.sourceURL, to: temporaryMedia)
        recording.sourceURL = temporaryMedia
        let model = model(in: root, defaults: defaults)
        let video = VideoEditorController(recording: recording)
        model.documents.installVideoController(video, documentURL: nil, savedSession: nil)
        XCTAssertTrue(model.documents.hasUnsavedChanges)
        model.handleGlobalHotKeyAction(.fullscreen)
        await waitUntil(timeoutNanoseconds: 5_000_000_000) {
            model.documents.isShowingUnsavedChangesPrompt || model.documents.editorController != nil
        }
        XCTAssertTrue(model.documents.isShowingUnsavedChangesPrompt)
        XCTAssertTrue(model.documents.videoEditorController === video)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryMedia.path))
        model.documents.cancelPendingEditorAction()
        await waitUntil { !model.capture.isWorking }
        XCTAssertTrue(model.documents.videoEditorController === video)

        let request = try XCTUnwrap(AutomationCLIParser.parse(["capture", "fullscreen"]).request)
        guard case let .capture(command) = request.command else { return XCTFail("Expected a capture") }
        let refused = await model.capture.captureAutomation(command, request: request)
        XCTAssertEqual(refused.error?.code, .confirmationRequired)
        XCTAssertFalse(model.documents.isShowingUnsavedChangesPrompt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryMedia.path))

        model.handleGlobalHotKeyAction(.fullscreen)
        await waitUntil { model.documents.isShowingUnsavedChangesPrompt }
        model.documents.discardChangesAndContinue()
        await waitUntil { model.documents.editorController != nil }
        XCTAssertNil(model.documents.videoEditorController)
        XCTAssertNotNil(model.documents.editorController)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryMedia.path))
    }

    func testPrivateScreenshotRequiresConfirmationForReplacementButAllowsExplicitAppend() async throws {
        let root = try makeTemporaryTestDirectory()
        let defaults = makeDefaults(named: root.lastPathComponent)
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let model = model(in: root, defaults: defaults)
        let capture = try XCTUnwrap(AutomationCLIParser.parse(["capture", "fullscreen", "--private", "--open-editor"]).request)
        guard case let .capture(command) = capture.command else { return XCTFail("Expected capture command") }
        let first = await model.capture.captureAutomation(command, request: capture)
        XCTAssertNil(first.error)
        let controller = try XCTUnwrap(model.documents.editorController)
        XCTAssertTrue(controller.isPrivateDocument)

        let replacement = try XCTUnwrap(AutomationCLIParser.parse(["repeat-last", "--private", "--open-editor"]).request)
        let refused = await model.capture.repeatLastAutomationCapture(replacement)
        XCTAssertEqual(refused.error?.code, .confirmationRequired)
        XCTAssertTrue(model.documents.editorController === controller)
        XCTAssertFalse(model.documents.isShowingUnsavedChangesPrompt)

        let append = try XCTUnwrap(AutomationCLIParser.parse(["repeat-last", "--destination", "append", "--private", "--open-editor"]).request)
        let appended = await model.capture.repeatLastAutomationCapture(append)
        XCTAssertNil(appended.error)
        XCTAssertTrue(model.documents.editorController === controller)
        XCTAssertEqual(controller.composition?.items.count, 2)
    }

    func testFailedRetentionKeepsPreviousScreenshotAndSuppressesFileOutput() async throws {
        let root = try makeTemporaryTestDirectory()
        let defaults = makeDefaults(named: root.lastPathComponent)
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let model = model(in: root, defaults: defaults)
        let first = try XCTUnwrap(AutomationCLIParser.parse(["capture", "fullscreen", "--open-editor"]).request)
        guard case let .capture(command) = first.command else { return XCTFail("Expected capture command") }
        let firstResult = await model.capture.captureAutomation(command, request: first)
        XCTAssertNil(firstResult.error)
        let controller = try XCTUnwrap(model.documents.editorController)
        _ = await model.documents.recoveryWriteTail?.value
        let blockedID = UUID()
        let sessions = model.documents.recoveryStore.archiveURL.appendingPathComponent("sessions")
        try Data([1]).write(to: sessions.appendingPathComponent(blockedID.uuidString))
        model.documents.currentRecoverySessionID = blockedID
        let destination = root.appendingPathComponent("output.png")
        let next = try XCTUnwrap(AutomationCLIParser.parse(["capture", "fullscreen", "--output", destination.path, "--format", "png"]).request)
        guard case let .capture(nextCommand) = next.command else { return XCTFail("Expected capture command") }
        let failure = await model.capture.captureAutomation(nextCommand, request: next)
        XCTAssertEqual(failure.error?.code, .outputFailed)
        XCTAssertTrue(model.documents.editorController === controller)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    #if APP_STORE_BUILD || DEBUG
    func testUnattendedCaptureDoesNotEarnReviewCredit() async throws {
        let root = try makeTemporaryTestDirectory()
        let defaults = makeDefaults(named: root.lastPathComponent)
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let model = model(in: root, defaults: defaults)
        model.documents.appReview = AppReviewCoordinator(defaults: defaults, history: []) { false }
        let request = try XCTUnwrap(AutomationCLIParser.parse(["capture", "fullscreen"]).request)
        guard case let .capture(command) = request.command else { return XCTFail("Expected a capture") }
        let result = await model.capture.captureAutomation(command, request: request)
        XCTAssertNil(result.error)
        let progress = try JSONDecoder().decode(AppReviewProgress.self, from: XCTUnwrap(defaults.data(forKey: "appReviewProgress")))
        XCTAssertEqual(progress.captureCount, 0, "An unattended CLI capture earned manual review credit")
    }
    #endif

}
