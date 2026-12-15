import XCTest
@testable import SnipSnipSnip

@MainActor
final class AppModelTests: XCTestCase {
    func testScreenRulerOrientationChangesRemainLocalToEachRuler() {
        let initialPreferences = ScreenRulerPreferences.default
        let firstRuler = ScreenRulerWindowModel(kind: .horizontal, preferences: initialPreferences)
        let secondRuler = ScreenRulerWindowModel(kind: .horizontal, preferences: initialPreferences)

        firstRuler.toggleTickEdge()

        XCTAssertEqual(firstRuler.preferences.horizontalTickEdge, .top)
        XCTAssertEqual(secondRuler.preferences.horizontalTickEdge, .bottom)
        XCTAssertEqual(secondRuler.preferences.horizontalOrigin, .left)
    }

    private func makeEnvironment(
        defaults: UserDefaults,
        permissionStatus: CapturePermissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: true)
    ) -> AppEnvironment {
        AppEnvironment(defaults: defaults, permissions: TestCapturePermissionService(status: permissionStatus))
    }

    private func makeCaptureWorkflowResult(
        sourceName: String,
        intent: CaptureIntent,
        role: CaptureCompletionRole,
        isPrivateCapture: Bool = false
    ) -> CaptureWorkflowResult {
        let capture = makeCapturedScreenshot(
            kind: .fullscreen,
            sourceName: sourceName
        )
        return CaptureWorkflowResult(
            capture: capture,
            uiMapSourceCapture: capture,
            request: .fullscreen,
            runOptions: CaptureRunOptions(),
            isPrivateCapture: isPrivateCapture,
            checkpointLabel: "Capture",
            shouldAttemptUIMapCapture: false,
            shouldProcessUIMap: false,
            uiMapSkipReason: nil,
            workflowPreset: nil,
            intent: intent,
            completionRole: role
        )
    }

    private func makeHistoryEntry(
        title: String = "Snapshot.sss",
        label: String = "Capture",
        changeSummary: String? = nil,
        searchableText: String,
        hasUnsavedChanges: Bool = true,
        sourceDocumentURL: URL? = nil,
        sessionID: UUID = UUID(),
        savedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> DocumentHistoryEntry {
        DocumentHistoryEntry(
            id: UUID(),
            sessionID: sessionID,
            title: title,
            label: label,
            changeSummary: changeSummary,
            savedAt: savedAt,
            packageURL: URL(fileURLWithPath: "/tmp/checkpoint.sss"),
            previewAssetURL: nil,
            sourceDocumentURL: sourceDocumentURL,
            hasUnsavedChanges: hasUnsavedChanges,
            searchableText: searchableText,
            packageSizeBytes: nil,
            deletedAt: nil
        )
    }

    #if APP_STORE_BUILD || DEBUG
    func testAppReviewCreditsExistingCaptureSessionsOnceAcrossAllHistory() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        var history: [DocumentHistoryEntry] = []
        for index in 0..<20 {
            let date = now.addingTimeInterval(-Double(index) * day)
            let session = UUID()
            history.append(makeHistoryEntry(label: "Autosave", searchableText: "", sessionID: session, savedAt: date))
            history.append(makeHistoryEntry(searchableText: "", sessionID: session, savedAt: date))
        }
        var partial = AppReviewProgress(history: Array(history.prefix(38)) + [history[1]], now: now)
        partial.beginVersion("1", at: now.addingTimeInterval(-3 * day))
        XCTAssertEqual(partial.captureCount, 19)
        XCTAssertFalse(partial.isEligible(at: now, version: "1"))
        var progress = AppReviewProgress(history: history, now: now)
        // A pre-upgrade history can satisfy every lifetime milestone on day one.
        progress.beginVersion("1", at: now)
        XCTAssertFalse(progress.isEligible(at: now, version: "1"))
        let eligible = now.addingTimeInterval(3 * day)
        XCTAssertTrue(progress.isEligible(at: eligible, version: "1"))
        progress.recordRequest(at: eligible, version: "1")
        var restored = try JSONDecoder().decode(AppReviewProgress.self, from: JSONEncoder().encode(progress))
        XCTAssertFalse(restored.isEligible(at: eligible.addingTimeInterval(121 * day), version: "1"))
        restored.beginVersion("2", at: eligible)
        XCTAssertFalse(restored.isEligible(at: eligible.addingTimeInterval(120 * day - 1), version: "2"))
        XCTAssertTrue(restored.isEligible(at: eligible.addingTimeInterval(120 * day), version: "2"))
    }

    func testAppReviewNeedsThreeCaptureDaysAndAWeekOfUse() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        var progress = AppReviewProgress(history: [], now: start)
        progress.beginVersion("1", at: start)
        for _ in 0..<20 { progress.recordCapture(at: start) }
        progress.recordCapture(at: start.addingTimeInterval(day))
        XCTAssertFalse(progress.isEligible(at: start.addingTimeInterval(7 * day), version: "1"))
        progress.recordCapture(at: start.addingTimeInterval(2 * day))
        XCTAssertFalse(progress.isEligible(at: start.addingTimeInterval(7 * day - 1), version: "1"))
        XCTAssertTrue(progress.isEligible(at: start.addingTimeInterval(7 * day), version: "1"))
    }

    func testAppReviewMigrationPersistsOnceAndSkipsPrivateCaptures() throws {
        let name = "AppModelTests.appReview.\(UUID())"
        let defaults = makeDefaults(named: name)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(
            defaults: defaults, recoveryStore: DocumentRecoveryStore(baseURL: root),
            captureService: ScreenCaptureService(), shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let history = [makeHistoryEntry(searchableText: "")]
        model.documents.appReview = AppReviewCoordinator(defaults: defaults, history: history) { false }
        model.documents.installCapturedScreenshot(makeCaptureWorkflowResult(
            sourceName: "Private", intent: .newDocument, role: .standalone, isPrivateCapture: true
        ))
        model.documents.installCapturedScreenshot(makeCaptureWorkflowResult(
            sourceName: "Public", intent: .newDocument, role: .standalone
        ))
        model.documents.appReview = AppReviewCoordinator(defaults: defaults, history: history) { false }
        model.documents.appReview?.recordCapture(at: Date())
        let data = try XCTUnwrap(defaults.data(forKey: "appReviewProgress"))
        XCTAssertEqual(try JSONDecoder().decode(AppReviewProgress.self, from: data).captureCount, 3)
    }
    #endif

    func testArchiveMaintenanceCoalescesBurstRequestsIntoOneRun() async {
        let suiteName = "AppModelTests.archiveMaintenanceCoalescing"
        let defaults = makeDefaults(named: suiteName)
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootURL)
        }
        let model = retainForTestLifetime(AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: rootURL),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        ))
        let initialRunCount = model.archive.archiveMaintenanceRunCount

        for _ in 0..<20 {
            model.archive.triggerArchiveMaintenance()
        }

        await waitUntil {
            model.archive.archiveMaintenanceRunCount > initialRunCount
                && model.archive.archiveMaintenanceRunTask == nil
        }

        XCTAssertEqual(
            model.archive.archiveMaintenanceRunCount,
            initialRunCount + 1
        )
    }

    func testPreparedCaptureIntentResetsOnlyForItsOwningModalSession() {
        let suiteName = "AppModelTests.captureIntentModalOwnership"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let generation = UUID()
        let prepared = CaptureIntent.append(
            documentGenerationID: generation,
            afterItemID: UUID()
        )
        let unrelated = CaptureIntent.replace(
            documentGenerationID: generation,
            itemID: UUID()
        )

        model.capture.prepareCaptureIntent(prepared)
        model.capture.resetPreparedCaptureIntent(ifMatching: unrelated)
        XCTAssertEqual(model.capture.activeCaptureIntent, prepared)

        model.capture.resetPreparedCaptureIntent(ifMatching: prepared)
        XCTAssertEqual(model.capture.activeCaptureIntent, .newDocument)
    }

    func testDismissingPermissionSetupCancelsItsPendingCompositionDestination() {
        let suiteName = "AppModelTests.captureIntentPermissionCancellation"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let intent = CaptureIntent.append(
            documentGenerationID: UUID(),
            afterItemID: UUID()
        )
        model.capture.prepareCaptureIntent(intent)
        model.capture.pendingPermissionCommand = PendingCapturePermissionRequest(
            requirements: [.screenRecording],
            command: .region,
            captureIntent: intent
        )

        model.capture.cancelPendingPermissionCommand()

        XCTAssertNil(model.capture.pendingPermissionCommand)
        XCTAssertEqual(model.capture.activeCaptureIntent, .newDocument)
    }

    func testUnsatisfiedPermissionKeepsPendingCompositionDestination() {
        let suiteName = "AppModelTests.captureIntentPermissionRetry"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let intent = CaptureIntent.replace(
            documentGenerationID: UUID(),
            itemID: UUID()
        )
        model.capture.prepareCaptureIntent(intent)
        model.capture.pendingPermissionCommand = PendingCapturePermissionRequest(
            requirements: [.accessibility],
            command: .scrollingCapture,
            captureIntent: intent
        )

        model.capture.retryPendingPermissionCommandIfSatisfied(
            CapturePermissionStatus(
                hasScreenRecording: true,
                hasAccessibility: false
            )
        )
        XCTAssertNotNil(model.capture.pendingPermissionCommand)
        XCTAssertEqual(model.capture.activeCaptureIntent, intent)
    }

    func testPermissionDeferralOwnsRoleAndOptionsWithoutLeakingActiveContext() {
        let suiteName =
            "AppModelTests.captureCompletionContextPermissionDeferral"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            environment: makeEnvironment(
                defaults: defaults,
                permissionStatus: CapturePermissionStatus(
                    hasScreenRecording: false,
                    hasAccessibility: false
                )
            ),
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let intent = CaptureIntent.append(
            documentGenerationID: UUID(),
            afterItemID: UUID()
        )
        let options = CaptureOneShotOptions(
            captureDelay: .fiveSeconds,
            includesCursor: true,
            privateCapture: true,
            windowUIMapEnabled: false
        )
        model.capture.prepareCaptureIntent(
            intent,
            completionRole: .step,
            oneShotOptions: options
        )
        var didRun = false

        model.capture.runActionWhenPermissionsReady(
            [.screenRecording],
            featureName: "Capture",
            pendingCommand: .region
        ) {
            didRun = true
        }

        XCTAssertFalse(didRun)
        XCTAssertEqual(
            model.capture.pendingPermissionCommand?.captureIntent,
            intent
        )
        XCTAssertEqual(
            model.capture.pendingPermissionCommand?.completionRole,
            .step
        )
        XCTAssertEqual(
            model.capture.pendingPermissionCommand?.oneShotOptions,
            options
        )
        XCTAssertEqual(model.capture.activeCaptureContext, .standalone)
    }

    func testPermissionDeferredWindowPickerKeepsOwnedContextAfterInterveningCapture()
    {
        let suiteName =
            "AppModelTests.permissionDeferredWindowContextOwnership"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            environment: makeEnvironment(
                defaults: defaults,
                permissionStatus: CapturePermissionStatus(
                    hasScreenRecording: false,
                    hasAccessibility: false
                )
            ),
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let ownedContext = CaptureCompletionContext(
            intent: .append(
                documentGenerationID: UUID(),
                afterItemID: UUID()
            ),
            role: .collectionItem,
            oneShotOptions: CaptureOneShotOptions(
                captureDelay: .threeSeconds,
                includesCursor: true,
                privateCapture: true,
                windowUIMapEnabled: false
            ),
            persistentSurfaceSessionID: UUID()
        )
        model.capture.activeCaptureContext = ownedContext

        model.capture.runActionWhenPermissionsReady(
            [.screenRecording],
            featureName: "Window Capture",
            pendingCommand: .windowPicker
        ) {}
        XCTAssertEqual(model.capture.activeCaptureContext, .standalone)

        model.capture.retryPendingPermissionCommandIfSatisfied(
            CapturePermissionStatus(
                hasScreenRecording: true,
                hasAccessibility: true
            )
        )
        XCTAssertEqual(
            model.capture.windowPickerCaptureContext,
            ownedContext
        )

        let intervening = CaptureCompletionContext(
            intent: .newDocument,
            role: .standalone
        )
        model.capture.activeCaptureContext = intervening

        XCTAssertEqual(
            model.capture.windowPickerCaptureContext,
            ownedContext
        )
        model.capture.cancelScreenshotWindowPicker()
        XCTAssertNil(model.capture.windowPickerCaptureContext)
        XCTAssertEqual(model.capture.activeCaptureContext, intervening)
    }

    func testPermissionDeferralPreservesEveryCompletionRoleAcrossCommandKinds() {
        let suiteName =
            "AppModelTests.permissionDeferralCompletionRoleMatrix"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            environment: makeEnvironment(
                defaults: defaults,
                permissionStatus: CapturePermissionStatus(
                    hasScreenRecording: false,
                    hasAccessibility: false
                )
            ),
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let options = CaptureOneShotOptions(
            captureDelay: .fiveSeconds,
            includesCursor: true,
            privateCapture: true,
            windowUIMapEnabled: false
        )
        let cases: [
            (
                command: PendingCapturePermissionCommand,
                role: CaptureCompletionRole
            )
        ] = [
            (.currentDisplay, .standalone),
            (.region, .comparisonBefore),
            (.frontmostWindow, .comparisonAfter),
            (.windowPicker, .step),
            (.scrollingCapture, .collectionItem),
            (.currentDisplay, .replacement),
        ]

        for testCase in cases {
            let context = CaptureCompletionContext(
                intent: .append(
                    documentGenerationID: UUID(),
                    afterItemID: UUID()
                ),
                role: testCase.role,
                oneShotOptions: options,
                persistentSurfaceSessionID: UUID()
            )
            model.capture.activeCaptureContext = context
            var didRun = false

            model.capture.runActionWhenPermissionsReady(
                [.screenRecording],
                featureName: "Capture",
                pendingCommand: testCase.command
            ) {
                didRun = true
            }

            XCTAssertFalse(didRun, "Role \(testCase.role) ran before permission.")
            XCTAssertEqual(
                model.capture.pendingPermissionCommand?.captureContext,
                context,
                "Role \(testCase.role) lost its deferred completion context."
            )
            XCTAssertEqual(
                model.capture.activeCaptureContext,
                .standalone,
                "Role \(testCase.role) leaked into the global capture slot."
            )

            model.capture.cancelPendingPermissionCommand()

            XCTAssertNil(model.capture.pendingPermissionCommand)
            XCTAssertEqual(model.capture.activeCaptureContext, .standalone)
        }
    }

    func testPermissionRetryRunsFullscreenWithOwnedComparisonRole()
        async throws
    {
        let suiteName =
            "AppModelTests.permissionRetryCompletionRole"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let captureService = CompletionRoleCaptureService(
            capture: makeCapturedScreenshot(
                kind: .fullscreen,
                sourceName: "Before"
            )
        )
        let model = AppModel(
            defaults: defaults,
            environment: makeEnvironment(defaults: defaults),
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: captureService,
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let options = CaptureOneShotOptions(
            captureDelay: .immediate,
            includesCursor: false,
            privateCapture: true,
            windowUIMapEnabled: false
        )
        let context = CaptureCompletionContext(
            intent: .newDocument,
            role: .comparisonBefore,
            oneShotOptions: options
        )
        model.capture.activeCaptureContext = CaptureCompletionContext(
            intent: .newDocument,
            role: .collectionItem
        )
        model.capture.pendingPermissionCommand =
            PendingCapturePermissionRequest(
                requirements: [.screenRecording],
                command: .currentDisplay,
                captureContext: context
            )

        model.capture.retryPendingPermissionCommandIfSatisfied(
            CapturePermissionStatus(
                hasScreenRecording: true,
                hasAccessibility: true
            )
        )
        await waitUntil {
            model.documents.editorController != nil
                && !model.capture.isWorking
        }

        let controller = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertNil(model.capture.pendingPermissionCommand)
        XCTAssertEqual(captureService.fullscreenCaptureCount, 1)
        XCTAssertEqual(controller.documentPurpose, .comparison)
        XCTAssertEqual(
            controller.workflowStage,
            .awaitingComparisonAfter
        )
        XCTAssertTrue(controller.isPrivateDocument)
        XCTAssertEqual(
            model.capture.lastCaptureRunOptions?.captureDelay,
            .immediate
        )
        XCTAssertFalse(
            model.capture.lastCaptureRunOptions?.includesCursor ?? true
        )
        XCTAssertEqual(model.capture.activeCaptureContext, .standalone)
    }

    func testRecoveryRetryRunsFullscreenWithOwnedStepRole() async throws {
        let suiteName =
            "AppModelTests.recoveryRetryCompletionRole"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let captureService = CompletionRoleCaptureService(
            capture: makeCapturedScreenshot(
                kind: .fullscreen,
                sourceName: "Step 1"
            )
        )
        let model = AppModel(
            defaults: defaults,
            environment: makeEnvironment(defaults: defaults),
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: captureService,
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let context = CaptureCompletionContext(
            intent: .newDocument,
            role: .step,
            oneShotOptions: CaptureOneShotOptions(
                captureDelay: .immediate,
                includesCursor: false,
                privateCapture: false,
                windowUIMapEnabled: false
            )
        )
        model.capture.activeCaptureContext = CaptureCompletionContext(
            intent: .newDocument,
            role: .standalone
        )
        model.capture.pendingRecoveryRequest = .fullscreen
        model.capture.pendingRecoveryCaptureContext = context

        model.capture.performCaptureRecovery(.retryLastCapture)
        await waitUntil {
            model.documents.editorController != nil
                && !model.capture.isWorking
        }

        let controller = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertNil(model.capture.pendingRecoveryRequest)
        XCTAssertNil(model.capture.pendingRecoveryCaptureContext)
        XCTAssertEqual(captureService.fullscreenCaptureCount, 1)
        XCTAssertEqual(controller.documentPurpose, .steps)
        XCTAssertEqual(controller.workflowStage, .collecting)
        XCTAssertEqual(controller.composition?.layout.mode, .steps)
        XCTAssertEqual(model.capture.activeCaptureContext, .standalone)
    }

    func testCancelledAsyncCompletionDoesNotLeakItsRoleIntoTheNextCapture()
        async throws
    {
        let suiteName =
            "AppModelTests.cancelledCompletionRole"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            environment: makeEnvironment(defaults: defaults),
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let initial = model.documents.installCapturedScreenshot(
            makeCaptureWorkflowResult(
                sourceName: "Before",
                intent: .newDocument,
                role: .comparisonBefore
            )
        )
        let comparison = try XCTUnwrap(initial.controller)
        let cancelledContext = CaptureCompletionContext(
            intent: .append(
                documentGenerationID:
                    comparison.documentGenerationID,
                afterItemID: comparison.composition?.items.last?.id
            ),
            role: .comparisonAfter
        )
        model.capture.activeCaptureContext = cancelledContext

        let didComplete = await model.capture.performCapture(
            request: .fullscreen,
            completionContext: cancelledContext
        ) { () async throws -> CapturedScreenshot in
            throw CancellationError()
        }

        XCTAssertFalse(didComplete)
        XCTAssertEqual(comparison.compositionItemCount, 1)
        XCTAssertEqual(comparison.documentPurpose, .comparison)
        XCTAssertEqual(
            comparison.workflowStage,
            .awaitingComparisonAfter
        )
        XCTAssertNil(model.capture.pendingRecoveryRequest)
        XCTAssertNil(model.capture.pendingRecoveryCaptureContext)
        XCTAssertEqual(model.capture.activeCaptureContext, .standalone)

        let standaloneContext = CaptureCompletionContext(
            intent: .newDocument,
            role: .standalone
        )
        let standaloneDidComplete = await model.capture.performCapture(
            request: .fullscreen,
            completionContext: standaloneContext
        ) {
            makeCapturedScreenshot(
                kind: .fullscreen,
                sourceName: "Unrelated Screenshot"
            )
        }

        XCTAssertTrue(standaloneDidComplete)
        let standalone = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertFalse(standalone === comparison)
        XCTAssertEqual(standalone.documentPurpose, .screenshot)
        XCTAssertEqual(standalone.workflowStage, .editing)
        XCTAssertEqual(standalone.compositionItemCount, 1)
    }

    func testStaleCompletionRoleNeverRetargetsTheActiveDocument()
        throws
    {
        let suiteName =
            "AppModelTests.staleCompletionRole"
        let defaults = makeDefaults(named: suiteName)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: directory),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let active = EditorController(
            capture: makeCapturedScreenshot(sourceName: "Active"),
            defaults: defaults,
            capabilities: testCapabilities
        )
        model.documents.installEditorController(
            active,
            documentURL: nil,
            savedSession: nil,
            shouldCreateRecoverySession: false
        )
        let activeSnapshot = active.snapshot
        let staleIntent = CaptureIntent.append(
            documentGenerationID: UUID(),
            afterItemID: nil
        )

        let publicInstallation =
            model.documents.installCapturedScreenshot(
                makeCaptureWorkflowResult(
                    sourceName: "Late Step",
                    intent: staleIntent,
                    role: .step
                )
            )

        XCTAssertEqual(
            publicInstallation.disposition,
            .unattachedRecent
        )
        XCTAssertNil(publicInstallation.controller)
        XCTAssertTrue(model.documents.editorController === active)
        XCTAssertEqual(active.snapshot, activeSnapshot)
        XCTAssertEqual(active.documentPurpose, .screenshot)
        XCTAssertEqual(active.compositionItemCount, 1)

        let privateInstallation =
            model.documents.installCapturedScreenshot(
                makeCaptureWorkflowResult(
                    sourceName: "Late Comparison",
                    intent: staleIntent,
                    role: .comparisonAfter,
                    isPrivateCapture: true
                )
            )

        XCTAssertEqual(privateInstallation.disposition, .newDocument)
        let privateController = try XCTUnwrap(
            privateInstallation.controller
        )
        XCTAssertTrue(
            model.documents.editorController === privateController
        )
        XCTAssertTrue(privateController.isPrivateDocument)
        XCTAssertEqual(
            privateController.documentPurpose,
            .screenshot
        )
        XCTAssertEqual(privateController.workflowStage, .editing)
        XCTAssertEqual(privateController.compositionItemCount, 1)
    }

    func testCaptureCancellationAndDismissedRecoveryClearCompositionDestination() {
        let suiteName = "AppModelTests.captureIntentRecoveryCancellation"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let intent = CaptureIntent.append(
            documentGenerationID: UUID(),
            afterItemID: nil
        )

        model.capture.prepareCaptureIntent(intent)
        model.capture.present(CancellationError(), recovering: .region(.zero))
        XCTAssertEqual(model.capture.activeCaptureIntent, .newDocument)
        XCTAssertNil(model.capture.pendingRecoveryRequest)

        model.capture.prepareCaptureIntent(intent)
        model.capture.pendingRecoveryRequest = .region(.zero)
        model.capture.dismissCaptureRecovery()
        XCTAssertEqual(model.capture.activeCaptureIntent, .newDocument)
        XCTAssertNil(model.capture.pendingRecoveryRequest)
    }

    func testCaptureFailureMovesExactRoleAndOptionsIntoRecoveryOwnership() {
        let suiteName =
            "AppModelTests.captureCompletionContextRecoveryOwnership"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let context = CaptureCompletionContext(
            intent: .append(
                documentGenerationID: UUID(),
                afterItemID: nil
            ),
            role: .comparisonAfter,
            oneShotOptions: CaptureOneShotOptions(
                captureDelay: .threeSeconds,
                includesCursor: false,
                privateCapture: true,
                windowUIMapEnabled: false
            )
        )
        model.capture.activeCaptureContext = context

        model.capture.present(
            ScreenCaptureError.permissionDenied,
            recovering: .fullscreen,
            captureContext: context
        )

        XCTAssertEqual(model.capture.activeCaptureContext, .standalone)
        XCTAssertEqual(model.capture.pendingRecoveryCaptureContext, context)
        guard case .fullscreen? =
            model.capture.pendingRecoveryRequest else {
            return XCTFail("Expected fullscreen recovery request.")
        }

        model.capture.dismissCaptureRecovery()

        XCTAssertNil(model.capture.pendingRecoveryCaptureContext)
        XCTAssertNil(model.capture.pendingRecoveryRequest)
    }

    func testArchiveCompositionSourceShowsLatestDocumentPerSessionNotEveryCheckpoint() {
        let firstSession = UUID()
        let secondSession = UUID()
        let oldest = makeHistoryEntry(
            title: "First — old",
            searchableText: "",
            sessionID: firstSession,
            savedAt: Date(timeIntervalSince1970: 10)
        )
        let newest = makeHistoryEntry(
            title: "First — current",
            searchableText: "",
            sessionID: firstSession,
            savedAt: Date(timeIntervalSince1970: 30)
        )
        let second = makeHistoryEntry(
            title: "Second",
            searchableText: "",
            sessionID: secondSession,
            savedAt: Date(timeIntervalSince1970: 20)
        )

        XCTAssertEqual(
            DocumentHistoryEntrySelection.latestPerSession(
                from: [oldest, newest, second]
            ).map(\.title),
            ["First — current", "Second"]
        )
    }

    private func writeScreenshotPackageManifestVersion(_ version: Int, at packageURL: URL) throws {
        let manifestURL = packageURL.appendingPathComponent(SSSDocumentPackage.manifestFilename)
        let data = try Data(contentsOf: manifestURL)
        var manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        manifest?["formatVersion"] = version
        let updatedData = try JSONSerialization.data(withJSONObject: manifest ?? [:], options: [.prettyPrinted, .sortedKeys])
        try updatedData.write(to: manifestURL, options: .atomic)
    }

    func testScreenshotCaptureRequiresAccessibilityOnlyForWindowUIMapRequests() {
        let suiteName = "AppModelTests.screenshotCaptureUIMapRequirements"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        model.capture.uiMapEnabled = true
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .fullscreen), [.screenRecording])
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .region(.zero)), [.screenRecording])
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .fullscreen), [.screenRecording])
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .scrolling(.zero)), [.screenRecording])
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .connectedDevice(ConnectedAppleDevice(id: "fixture", name: "iPhone", modelName: nil))), [.screenRecording])
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .frontmostWindow), [.screenRecording, .accessibility])
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .window(makeCaptureWindow(id: 1))), [.screenRecording, .accessibility])
        XCTAssertEqual(model.capture.screenshotCaptureFeatureName(for: .window(makeCaptureWindow(id: 1))), "Window Capture with UI Map")

        model.capture.uiMapEnabled = false
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .fullscreen), [.screenRecording])
        XCTAssertEqual(model.capture.screenshotCaptureFeatureName(for: .fullscreen), "Capture")
        XCTAssertEqual(model.capture.screenshotCapturePermissionRequirements(for: .window(makeCaptureWindow(id: 1))), [.screenRecording])
    }

    func testPresetRunOptionsDriveWindowUIMapPermissionRequirements() {
        let suiteName = "AppModelTests.presetRunOptionsUIMapRequirements"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let windowRequest = LastCaptureRequest.window(makeCaptureWindow(id: 1))
        let expectedUIMapRequirements: [CapturePermissionRequirement] = model.capabilities.isEnabled(.uiMap)
            ? [.screenRecording, .accessibility]
            : [.screenRecording]

        model.capture.uiMapEnabled = false
        XCTAssertEqual(
            model.capture.screenshotCapturePermissionRequirements(
                for: windowRequest,
                runOptions: CaptureRunOptions(windowUIMapEnabled: true)
            ),
            expectedUIMapRequirements
        )

        model.capture.uiMapEnabled = true
        XCTAssertEqual(
            model.capture.screenshotCapturePermissionRequirements(
                for: windowRequest,
                runOptions: CaptureRunOptions(windowUIMapEnabled: false)
            ),
            [.screenRecording]
        )
    }

    func testCapturePresetsSaveLastCaptureWithFallbackNameAndPersist() {
        let suiteName = "AppModelTests.capturePresetsPersist"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        var regionPreferences = RegionCapturePreferences()
        regionPreferences.advancedControlsEnabled = true
        let options = CaptureRunOptions(
            captureDelay: .fiveSeconds,
            includesCursor: true,
            fullscreenDisplayMode: .selectedDisplay,
            selectedFullscreenDisplayID: 9,
            regionPreferences: regionPreferences,
            windowUIMapEnabled: true
        )
        model.capture.lastCaptureRequest = .region(CGRect(x: 10, y: 20, width: 300, height: 200))
        model.capture.lastCaptureRunOptions = options

        model.capture.beginSavingLastCaptureAsPreset()
        XCTAssertTrue(model.capture.isShowingCapturePresetNamingSheet)
        model.capture.capturePresetNameDraft = ""
        model.capture.commitCapturePresetName()

        XCTAssertEqual(model.capture.capturePresets.count, 1)
        XCTAssertEqual(model.capture.capturePresets[0].name, "Region 300 x 200")
        XCTAssertEqual(model.capture.capturePresets[0].options, options)

        model.capture.beginSavingLastCaptureAsPreset()
        model.capture.capturePresetNameDraft = "Region 300 x 200"
        model.capture.commitCapturePresetName()

        XCTAssertEqual(model.capture.capturePresets.map(\.name), ["Region 300 x 200", "Region 300 x 200 2"])

        let reloaded = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(reloaded.capture.capturePresets.map(\.name), ["Region 300 x 200", "Region 300 x 200 2"])
        XCTAssertEqual(reloaded.capture.capturePresets.first?.options, options)
    }

    func testResetPreferencesToDefaultsClearsCapturePresets() {
        let suiteName = "AppModelTests.capturePresetsReset"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        model.capture.lastCaptureRequest = .fullscreen
        model.capture.lastCaptureRunOptions = CaptureRunOptions(captureDelay: .threeSeconds)
        model.capture.beginSavingLastCaptureAsPreset()
        model.capture.commitCapturePresetName()

        XCTAssertFalse(model.capture.capturePresets.isEmpty)

        model.resetPreferencesToDefaults()

        XCTAssertTrue(model.capture.capturePresets.isEmpty)
        XCTAssertTrue(AppPreferenceStores(storage: defaults).capture.loadCapturePresets().isEmpty)
    }

    func testEverydayWorkflowPreferencesDefaultPersistAndReset() {
        let suiteName = "AppModelTests.everydayWorkflowPreferences"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(model.screenshotFullscreenDisplayMode, .currentDisplay)
        XCTAssertNil(model.selectedScreenshotFullscreenDisplayID)
        XCTAssertEqual(model.screenshotJPEGQuality, ImageExportOptions.default.jpegQuality)
        XCTAssertTrue(model.editorSingleKeyToolShortcutsEnabled)
        XCTAssertEqual(model.editorStartupToolPreference, .lastUsed)
        XCTAssertFalse(model.regionCapturePreferences.advancedControlsEnabled)

        model.screenshotFullscreenDisplayMode = .selectedDisplay
        model.selectedScreenshotFullscreenDisplayID = 42
        model.screenshotJPEGQuality = 0.66
        model.editorSingleKeyToolShortcutsEnabled = false
        model.editorStartupToolPreference = .tool(.arrow)
        var regionPreferences = model.regionCapturePreferences
        regionPreferences.advancedControlsEnabled = true
        model.regionCapturePreferences = regionPreferences

        let reloaded = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(reloaded.screenshotFullscreenDisplayMode, .selectedDisplay)
        XCTAssertEqual(reloaded.selectedScreenshotFullscreenDisplayID, 42)
        XCTAssertEqual(reloaded.screenshotJPEGQuality, 0.66, accuracy: 0.001)
        XCTAssertFalse(reloaded.editorSingleKeyToolShortcutsEnabled)
        XCTAssertEqual(reloaded.editorStartupToolPreference, .tool(.arrow))
        XCTAssertTrue(reloaded.regionCapturePreferences.advancedControlsEnabled)

        reloaded.resetPreferencesToDefaults()

        XCTAssertEqual(reloaded.screenshotFullscreenDisplayMode, .currentDisplay)
        XCTAssertNil(reloaded.selectedScreenshotFullscreenDisplayID)
        XCTAssertEqual(reloaded.screenshotJPEGQuality, ImageExportOptions.default.jpegQuality)
        XCTAssertTrue(reloaded.editorSingleKeyToolShortcutsEnabled)
        XCTAssertEqual(reloaded.editorStartupToolPreference, .lastUsed)
        XCTAssertFalse(reloaded.regionCapturePreferences.advancedControlsEnabled)
    }

    func testEditorStartupToolPreferenceAppliesConfiguredToolToInstalledController() {
        let suiteName = "AppModelTests.editorStartupToolConfigured"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        model.editorStartupToolPreference = .tool(.text)

        let controller = EditorController(capture: makeCapturedScreenshot(), defaults: defaults)
        model.documents.installEditorController(
            controller,
            documentURL: nil,
            savedSession: nil,
            shouldCreateRecoverySession: false
        )

        XCTAssertEqual(controller.activeTool, .text)
    }

    func testEditorStartupToolPreferenceUsesLastSelectedToolbarTool() {
        let suiteName = "AppModelTests.editorStartupToolLastUsed"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        let firstController = EditorController(capture: makeCapturedScreenshot(), defaults: defaults)
        model.documents.installEditorController(
            firstController,
            documentURL: nil,
            savedSession: nil,
            shouldCreateRecoverySession: false
        )
        firstController.activateToolbarTool(.arrow)

        let secondController = EditorController(capture: makeCapturedScreenshot(), defaults: defaults)
        model.documents.installEditorController(
            secondController,
            documentURL: nil,
            savedSession: nil,
            shouldCreateRecoverySession: false
        )

        XCTAssertEqual(secondController.activeTool, .arrow)
    }

    func testEditableRedactionSaveGateSkipsPromptWithoutRedactions() {
        let suiteName = "AppModelTests.editableRedactionSaveGateNoRedactions"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let controller = EditorController(capture: makeCapturedScreenshot())
        var promptCount = 0
        model.editableRedactionSaveConfirmationHandler = {
            promptCount += 1
            return .cancel
        }

        XCTAssertTrue(model.documents.handleEditableRedactionSaveIfNeeded(for: controller))
        XCTAssertEqual(promptCount, 0)
    }

    func testEditableRedactionSaveGatePromptsOnceWhenEditableSaveIsAllowed() {
        let suiteName = "AppModelTests.editableRedactionSaveGatePromptsOnce"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let redaction = Annotation.makeSolidRedaction(in: CGRect(x: 10, y: 10, width: 40, height: 30))
        let snapshot = makeEditorSnapshot(
            cropRect: CGRect(x: 0, y: 0, width: 64, height: 48),
            annotations: [redaction]
        )
        let controller = EditorController(
            capture: makeCapturedScreenshot(),
            session: makeEditorDocumentSession(initialSnapshot: snapshot, currentSnapshot: snapshot)
        )
        var promptCount = 0
        model.editableRedactionSaveConfirmationHandler = {
            promptCount += 1
            return .saveEditable
        }

        XCTAssertTrue(model.documents.handleEditableRedactionSaveIfNeeded(for: controller))
        XCTAssertTrue(model.documents.handleEditableRedactionSaveIfNeeded(for: controller))
        XCTAssertEqual(promptCount, 1)
    }

    func testEditableRedactionSaveGateCancelsOrExportsWithoutAllowingEditableSave() {
        let suiteName = "AppModelTests.editableRedactionSaveGateCancelExport"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let redaction = Annotation.makeSolidRedaction(in: CGRect(x: 10, y: 10, width: 40, height: 30))
        let snapshot = makeEditorSnapshot(annotations: [redaction])
        let controller = EditorController(
            capture: makeCapturedScreenshot(),
            session: makeEditorDocumentSession(initialSnapshot: snapshot, currentSnapshot: snapshot)
        )
        var decisions: [EditableRedactionSaveDecision] = [.cancel, .exportFlattenedPNG]
        model.editableRedactionSaveConfirmationHandler = {
            decisions.removeFirst()
        }

        XCTAssertFalse(model.documents.handleEditableRedactionSaveIfNeeded(for: controller))
        XCTAssertFalse(model.documents.handleEditableRedactionSaveIfNeeded(for: controller))
        XCTAssertTrue(decisions.isEmpty)
    }

    func testAutosaveStyleEditableDocumentWriteDoesNotPromptForRedactions() async {
        let suiteName = "AppModelTests.autosaveStyleRedactionWrite"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathExtension("sss")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let redaction = Annotation.makeSolidRedaction(in: CGRect(x: 10, y: 10, width: 40, height: 30))
        let snapshot = makeEditorSnapshot(
            cropRect: CGRect(x: 0, y: 0, width: 64, height: 48),
            annotations: [redaction]
        )
        let controller = EditorController(
            capture: makeCapturedScreenshot(),
            session: makeEditorDocumentSession(initialSnapshot: snapshot, currentSnapshot: snapshot)
        )
        var promptCount = 0
        model.editableRedactionSaveConfirmationHandler = {
            promptCount += 1
            return .cancel
        }

        let didSave = await model.documents.saveDocument(controller, to: outputURL)

        XCTAssertTrue(
            didSave,
            model.lifecycle.errorMessage ?? "Save returned false without an error."
        )
        XCTAssertEqual(promptCount, 0)
    }

    func testOversizedCompositionSavesReopensAndCheckpointsWithBoundedPreviews() async throws {
        let suiteName = "AppModelTests.oversizedCompositionBoundedPreviews"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recoveryURL = rootURL.appendingPathComponent(
            "Recovery",
            isDirectory: true
        )
        let outputURL = rootURL.appendingPathComponent(
            "Oversized Composition.sss",
            isDirectory: true
        )
        let store = retainForTestLifetime(
            DocumentRecoveryStore(baseURL: recoveryURL)
        )
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: store,
                captureService: ScreenCaptureService(),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        defer {
            model.documents.resetEditorSessionState()
            try? FileManager.default.removeItem(at: rootURL)
        }

        let controller = EditorController(
            capture: makeCapturedScreenshot(
                image: makeCoordinateImage(width: 320, height: 180),
                sourceName: "Before"
            ),
            defaults: defaults,
            capabilities: testCapabilities
        )
        _ = try controller.appendCaptureToComposition(
            makeCapturedScreenshot(
                image: makeCoordinateImage(width: 320, height: 180),
                sourceName: "After"
            ),
            isPrivate: false
        )
        controller.updateCompositionLayout {
            $0.mode = .freeform
            $0.freeformCanvasSize = CGSize(width: 20_000, height: 1_000)
        }
        controller.setDocumentPurpose(
            .collection,
            layoutMode: .freeform
        )
        controller.setWorkflowStage(.arranging)
        let itemIDs = try XCTUnwrap(controller.composition?.items.map(\.id))
        controller.updateCompositionItem(itemID: itemIDs[0]) {
            $0.freeformFrame = CGRect(
                x: 0,
                y: 0,
                width: 640,
                height: 360
            )
        }
        controller.updateCompositionItem(itemID: itemIDs[1]) {
            $0.freeformFrame = CGRect(
                x: 19_000,
                y: 0,
                width: 640,
                height: 360
            )
        }
        controller.applyPresentationPreset(.lifted)

        let composition = try XCTUnwrap(controller.composition)
        let layout = try CompositionLayoutEngine.layout(
            composition: composition,
            assetDescriptors: controller.compositionAssetRepository.descriptors
        )
        XCTAssertGreaterThan(max(layout.canvasSize.width, layout.canvasSize.height), 16_384)

        controller.compositionAssetRepository.removeDecodedImages()
        controller.compositionAssetRepository.resetDiagnostics()
        model.documents.installEditorController(
            controller,
            documentURL: nil,
            savedSession: nil
        )

        let didSave = await model.documents.saveDocument(controller, to: outputURL)
        let didPrepareForExit = await model.documents.prepareForApplicationExit()
        XCTAssertTrue(didSave)
        XCTAssertTrue(didPrepareForExit)
        XCTAssertEqual(
            controller.compositionAssetRepository.diagnostics
                .fullResolutionDecodeCount,
            0
        )

        let savedPreview = try XCTUnwrap(
            SSSDocumentPackage.loadPreviewImage(from: outputURL)
        )
        XCTAssertLessThanOrEqual(
            max(savedPreview.width, savedPreview.height),
            CompositionDocumentPreviewRenderer.maximumPixelDimension
        )
        let reopened = try SSSDocumentPackage.load(from: outputURL)
        XCTAssertEqual(reopened.sourceFormatVersion, SSSDocumentPackage.formatVersion)
        XCTAssertEqual(
            reopened.session.currentSnapshot.composition?.layout.freeformCanvasSize,
            CGSize(width: 20_000, height: 1_000)
        )
        model.documents.loadDocument(from: outputURL)
        let loadedController = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertTrue(loadedController.hasComposition)
        XCTAssertEqual(loadedController.workspaceMode, .presentation)
        XCTAssertEqual(
            loadedController.presentationInspectorTab,
            .layout
        )

        let checkpoint = try XCTUnwrap(
            store.allHistoryEntries(limit: 10).first
        )
        let checkpointPreview = try XCTUnwrap(
            SSSDocumentPackage.loadPreviewImage(from: checkpoint.packageURL)
        )
        XCTAssertLessThanOrEqual(
            max(checkpointPreview.width, checkpointPreview.height),
            CompositionDocumentPreviewRenderer.maximumPixelDimension
        )
        let restored = try store.restoreDocument(from: checkpoint)
        XCTAssertEqual(
            restored.session.currentSnapshot.composition?.layout
                .freeformCanvasSize,
            CGSize(width: 20_000, height: 1_000)
        )
        model.documents.restoreHistoryEntryImmediately(
            checkpoint,
            clearPendingRecovery: false
        )
        let recoveredController = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertTrue(recoveredController.hasComposition)
        XCTAssertEqual(recoveredController.workspaceMode, .presentation)
        XCTAssertEqual(
            recoveredController.presentationInspectorTab,
            .layout
        )
    }

    func testDormantSingleItemDocumentReopensInEditWorkspace() throws {
        let suiteName =
            "AppModelTests.dormantSingleItemDocumentWorkspace"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let packageURL = rootURL.appendingPathComponent(
            "Single Capture.sss",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )

        let sourceController = EditorController(
            capture: makeCapturedScreenshot(),
            defaults: defaults,
            capabilities: testCapabilities
        )
        XCTAssertFalse(sourceController.hasComposition)
        try SSSDocumentPackage.save(
            document: sourceController.editableDocument,
            previewImage: sourceController.capture.image,
            to: packageURL
        )

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.documents.loadDocument(from: packageURL)

        let loadedController = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertFalse(loadedController.hasComposition)
        XCTAssertEqual(loadedController.workspaceMode, .edit)
        XCTAssertEqual(
            loadedController.presentationInspectorTab,
            .layout
        )
    }

    func testSingleItemPolishStageRestoresOnFileOpenAndRecovery()
        async throws
    {
        let suiteName =
            "AppModelTests.singleItemPolishWorkspaceRestore"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recoveryURL = rootURL.appendingPathComponent(
            "Recovery",
            isDirectory: true
        )
        let packageURL = rootURL.appendingPathComponent(
            "Polished Screenshot.sss",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )

        let sourceController = EditorController(
            capture: makeCapturedScreenshot(),
            defaults: defaults,
            capabilities: testCapabilities
        )
        sourceController.applyPresentationPreset(.lifted)
        sourceController.enterPolish()
        XCTAssertFalse(sourceController.hasComposition)
        try SSSDocumentPackage.save(
            document: sourceController.editableDocument,
            previewImage: sourceController.capture.image,
            to: packageURL
        )

        let store = retainForTestLifetime(
            DocumentRecoveryStore(baseURL: recoveryURL)
        )
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: store,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        defer { model.documents.resetEditorSessionState() }

        model.documents.loadDocument(from: packageURL)

        let opened = try XCTUnwrap(model.documents.editorController)
        XCTAssertFalse(opened.hasComposition)
        XCTAssertEqual(opened.workflowStage, .polishing)
        XCTAssertEqual(opened.workspaceMode, .presentation)
        XCTAssertEqual(opened.presentationInspectorTab, .style)
        XCTAssertEqual(
            opened.snapshot.presentation,
            ScreenshotPresentationPreset.lifted.settings
        )
        XCTAssertEqual(
            opened.currentWorkspaceOutputAppearance,
            .styled
        )

        model.hasUnsavedChanges = true
        model.documents.recordRecoveryCheckpoint(
            for: opened,
            label: "Autosave",
            pendingRecovery: true
        )
        await model.waitForPendingRecoveryWriteTasks()
        let checkpoint = try XCTUnwrap(
            store.latestPendingRecovery()?.latestEntry
        )

        opened.leavePolish()
        opened.setWorkspaceMode(.edit)
        model.documents.restoreHistoryEntryImmediately(
            checkpoint,
            clearPendingRecovery: false
        )

        let recovered = try XCTUnwrap(
            model.documents.editorController
        )
        XCTAssertFalse(recovered.hasComposition)
        XCTAssertEqual(recovered.workflowStage, .polishing)
        XCTAssertEqual(recovered.workspaceMode, .presentation)
        XCTAssertEqual(recovered.presentationInspectorTab, .style)
        XCTAssertEqual(
            recovered.snapshot.presentation,
            ScreenshotPresentationPreset.lifted.settings
        )
        XCTAssertEqual(
            recovered.currentWorkspaceOutputAppearance,
            .styled
        )
    }

    func testUIMapCaptureEligibilityRequiresWindowIdentityAndAccessibility() {
        let suiteName = "AppModelTests.uiMapEligibility"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        model.capture.uiMapEnabled = true
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: true)

        let window = makeCaptureWindow(id: 5)
        let eligibleWindowCapture = makeCapturedScreenshot(
            kind: .window,
            sourceWindowIdentity: CaptureSourceWindowIdentity(window: window)
        )
        XCTAssertTrue(model.capture.uiMapCaptureEligibility(for: eligibleWindowCapture).shouldCapture)

        let windowWithoutIdentity = makeCapturedScreenshot(kind: .window)
        XCTAssertFalse(model.capture.uiMapCaptureEligibility(for: windowWithoutIdentity).shouldCapture)
        XCTAssertEqual(model.capture.uiMapCaptureEligibility(for: windowWithoutIdentity).skipReason, "window capture has no source window identity")

        let regionCapture = makeCapturedScreenshot(kind: .region)
        XCTAssertFalse(model.capture.uiMapCaptureEligibility(for: regionCapture).shouldCapture)
        XCTAssertEqual(model.capture.uiMapCaptureEligibility(for: regionCapture).skipReason, "UI Map is limited to Window captures")

        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: false)
        let missingAccessibilityEligibility = model.capture.uiMapCaptureEligibility(for: eligibleWindowCapture)
        XCTAssertFalse(missingAccessibilityEligibility.shouldCapture)
        XCTAssertTrue(missingAccessibilityEligibility.needsAccessibilityAccess)
    }

    func testWindowRefreshStagesThumbnailUpdateWhenExistingWindowsAreVisible() async {
        let suiteName = "AppModelTests.windowRefreshStagesThumbnailUpdate"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let captureService = WindowRefreshCaptureService()
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                environment: makeEnvironment(defaults: defaults),
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: captureService,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: true)
        model.availableWindows = [
            makeCaptureWindow(
                id: 1,
                thumbnailSize: CGSize(width: 20, height: 20),
                thumbnailColor: PixelSample(red: 20, green: 40, blue: 60, alpha: 255)
            )
        ]
        let startingGeneration = model.windowThumbnailRefreshGeneration

        await model.capture.loadAvailableWindows(requestAccessIfNeeded: false, presentPicker: false, showErrors: false, includeThumbnails: true)

        let immediateRequests = await captureService.includeThumbnailRequests()
        XCTAssertEqual(immediateRequests.first, false)
        XCTAssertEqual(model.windowThumbnailRefreshGeneration, startingGeneration)
        XCTAssertEqual(model.availableWindows.first?.thumbnail?.width, 20)
        XCTAssertEqual(
            model.availableWindows.first?.thumbnail.map { samplePixel(in: $0, topLeftX: 0, topLeftY: 0) },
            PixelSample(red: 20, green: 40, blue: 60, alpha: 255)
        )

        await waitUntil {
            model.windowThumbnailRefreshGeneration == startingGeneration + 1
        }

        let finishedRequests = await captureService.includeThumbnailRequests()
        XCTAssertEqual(finishedRequests, [false, true])
        XCTAssertEqual(model.availableWindows.first?.thumbnail?.width, 20)
        XCTAssertEqual(
            model.availableWindows.first?.thumbnail.map { samplePixel(in: $0, topLeftX: 0, topLeftY: 0) },
            PixelSample(red: 80, green: 120, blue: 180, alpha: 255)
        )
    }

    func testAutoWindowRefreshDoesNotCancelPendingThumbnailUpdate() async {
        let suiteName = "AppModelTests.autoWindowRefreshDoesNotCancelPendingThumbnailUpdate"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let captureService = WindowRefreshCaptureService(thumbnailDelayNanoseconds: 300_000_000)
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                environment: makeEnvironment(defaults: defaults),
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: captureService,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: true)
        model.availableWindows = [makeCaptureWindow(id: 1, thumbnailSize: CGSize(width: 20, height: 20))]

        await model.capture.loadAvailableWindows(requestAccessIfNeeded: false, presentPicker: false, showErrors: false, includeThumbnails: true)
        await waitUntil {
            await captureService.includeThumbnailRequests().count == 2
        }

        model.capture.refreshAvailableWindows(
            includeThumbnails: true,
            allowsCancellingPendingThumbnailRefresh: false
        )

        try? await Task.sleep(nanoseconds: 75_000_000)
        let requestsWhileThumbnailIsPending = await captureService.includeThumbnailRequests()
        XCTAssertEqual(requestsWhileThumbnailIsPending, [false, true])

        await waitUntil {
            model.windowThumbnailRefreshGeneration == 1
        }

        let finishedRequests = await captureService.includeThumbnailRequests()
        XCTAssertEqual(finishedRequests, [false, true])
        XCTAssertEqual(model.availableWindows.first?.thumbnail?.width, 20)
    }

    func testApplicationForegroundRefreshesWindowsWhenAutoRefreshIsDisabled() async {
        let suiteName = "AppModelTests.applicationForegroundRefreshesWindowsWhenAutoRefreshIsDisabled"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let captureService = WindowRefreshCaptureService()
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                environment: makeEnvironment(defaults: defaults),
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: captureService,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: true)
        model.autoRefreshWindowsEnabled = false
        model.availableWindows = [makeCaptureWindow(id: 1, thumbnailSize: CGSize(width: 20, height: 20))]

        model.workflowCoordinator.handleApplicationDidBecomeActive()

        await waitUntil {
            await captureService.includeThumbnailRequests().count == 1
        }

        let requests = await captureService.includeThumbnailRequests()
        XCTAssertEqual(requests.first, false)
    }

    func testScreenRulerPreferencesLoadSanitizedValues() throws {
        let suiteName = "AppModelTests.screenRulerPreferencesLoadSanitizedValues"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = ScreenRulerPreferences(
            opacity: 3,
            tickSpacing: 1,
            majorTickEvery: 100,
            showsHalfMarkers: false,
            showsMouseDistance: false,
            horizontalTickEdge: .top,
            verticalTickEdge: .right,
            horizontalOrigin: .right,
            verticalOrigin: .bottom
        )
        defaults.set(try JSONEncoder().encode(preferences), forKey: AppModelPreferenceKey.screenRulerPreferences)

        let loadedPreferences = AppPreferenceStores(storage: defaults).screenTools.loadRulerPreferences()

        XCTAssertEqual(loadedPreferences.opacity, 1)
        XCTAssertEqual(loadedPreferences.tickSpacing, 4)
        XCTAssertEqual(loadedPreferences.majorTickEvery, 20)
        XCTAssertFalse(loadedPreferences.showsHalfMarkers)
        XCTAssertFalse(loadedPreferences.showsMouseDistance)
        XCTAssertEqual(loadedPreferences.horizontalTickEdge, .top)
        XCTAssertEqual(loadedPreferences.verticalTickEdge, .right)
        XCTAssertEqual(loadedPreferences.horizontalOrigin, .right)
        XCTAssertEqual(loadedPreferences.verticalOrigin, .bottom)
    }

    func testScreenRulerPreferencesLoadDefaultsForOlderPayloads() throws {
        let suiteName = "AppModelTests.screenRulerPreferencesLoadDefaultsForOlderPayloads"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyPayload: [String: Any] = [
            "opacity": 0.74,
            "tickSpacing": 18,
            "majorTickEvery": 4,
            "showsHalfMarkers": true,
            "showsMouseDistance": false
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: legacyPayload), forKey: AppModelPreferenceKey.screenRulerPreferences)

        let loadedPreferences = AppPreferenceStores(storage: defaults).screenTools.loadRulerPreferences()

        XCTAssertEqual(loadedPreferences.opacity, 0.74)
        XCTAssertEqual(loadedPreferences.tickSpacing, 18)
        XCTAssertEqual(loadedPreferences.majorTickEvery, 4)
        XCTAssertTrue(loadedPreferences.showsHalfMarkers)
        XCTAssertFalse(loadedPreferences.showsMouseDistance)
        XCTAssertEqual(loadedPreferences.horizontalTickEdge, .bottom)
        XCTAssertEqual(loadedPreferences.verticalTickEdge, .left)
        XCTAssertEqual(loadedPreferences.horizontalOrigin, .left)
        XCTAssertEqual(loadedPreferences.verticalOrigin, .top)
    }

    func testResetPreferencesRestoresScreenRulerDefaults() {
        let suiteName = "AppModelTests.resetPreferencesRestoresScreenRulerDefaults"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.screenRulerPreferences = ScreenRulerPreferences(
            opacity: 0.42,
            tickSpacing: 24,
            majorTickEvery: 8,
            showsHalfMarkers: false,
            showsMouseDistance: false,
            horizontalTickEdge: .top,
            verticalTickEdge: .right,
            horizontalOrigin: .right,
            verticalOrigin: .bottom
        )

        model.resetPreferencesToDefaults()

        XCTAssertEqual(model.screenRulerPreferences, .default)
    }

    func testScreenInspectorPreferencesPersistAndReload() {
        let suiteName = "AppModelTests.screenInspectorPreferencesPersistAndReload"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.screenInspectorPreferences = ScreenInspectorPreferences(
            zoomLevel: .sixteen,
            showsPixelGrid: false,
            showsCrosshair: false
        )

        let reloadedModel = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(reloadedModel.screenInspectorPreferences.zoomLevel, .sixteen)
        XCTAssertFalse(reloadedModel.screenInspectorPreferences.showsPixelGrid)
        XCTAssertFalse(reloadedModel.screenInspectorPreferences.showsCrosshair)
    }

    func testResetPreferencesRestoresScreenInspectorDefaults() {
        let suiteName = "AppModelTests.resetPreferencesRestoresScreenInspectorDefaults"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.screenInspectorPreferences = ScreenInspectorPreferences(
            zoomLevel: .two,
            showsPixelGrid: true,
            showsCrosshair: true
        )

        model.resetPreferencesToDefaults()

        XCTAssertEqual(model.screenInspectorPreferences, .default)
        XCTAssertFalse(model.screenInspectorPreferences.showsPixelGrid)
        XCTAssertFalse(model.screenInspectorPreferences.showsCrosshair)
    }

    func testExplicitPermissionCheckClearsReadyWhenShareableContentProbeFails() async {
        let suiteName = "AppModelTests.refreshPermissionsClearsReadyWhenShareableContentProbeFails"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalScreenRecordingStatusProvider = ScreenCapturePermissions.screenRecordingStatusProvider
        let originalAccessibilityStatusProvider = ScreenCapturePermissions.accessibilityStatusProvider
        let originalScreenRecordingAccessVerifier = ScreenCapturePermissions.screenRecordingAccessProbe
        defer {
            ScreenCapturePermissions.screenRecordingStatusProvider = originalScreenRecordingStatusProvider
            ScreenCapturePermissions.accessibilityStatusProvider = originalAccessibilityStatusProvider
            ScreenCapturePermissions.screenRecordingAccessProbe = originalScreenRecordingAccessVerifier
        }

        ScreenCapturePermissions.screenRecordingStatusProvider = { true }
        ScreenCapturePermissions.accessibilityStatusProvider = { false }
        ScreenCapturePermissions.screenRecordingAccessProbe = { .permissionDenied }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: ScreenCaptureService(),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: false)

        await model.permissions.refreshPermissionsIncludingScreenRecordingProbe()

        await waitUntil {
            model.permissionStatus == CapturePermissionStatus(hasScreenRecording: false, hasAccessibility: false)
        }

        let releaseCapabilities = BuildTargetCapabilityProvider().snapshot(for: .release)
        XCTAssertFalse(model.permissionStatus.isCaptureReady(for: releaseCapabilities))
        XCTAssertEqual(model.permissionStatus.missingRequirements(for: releaseCapabilities), [.screenRecording])
    }

    func testRequestScreenRecordingAccessWaitsForExplicitSettingsAction() async {
        let suiteName = "AppModelTests.requestScreenRecordingAccessOpensSettings"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalScreenRecordingStatusProvider = ScreenCapturePermissions.screenRecordingStatusProvider
        let originalAccessibilityStatusProvider = ScreenCapturePermissions.accessibilityStatusProvider
        let originalScreenRecordingAccessRequester = ScreenCapturePermissions.screenRecordingAccessRequester
        let originalSystemSettingsOpener = ScreenCapturePermissions.systemSettingsOpener
        defer {
            ScreenCapturePermissions.screenRecordingStatusProvider = originalScreenRecordingStatusProvider
            ScreenCapturePermissions.accessibilityStatusProvider = originalAccessibilityStatusProvider
            ScreenCapturePermissions.screenRecordingAccessRequester = originalScreenRecordingAccessRequester
            ScreenCapturePermissions.systemSettingsOpener = originalSystemSettingsOpener
        }

        let recorder = PermissionRequestRecorder()
        ScreenCapturePermissions.screenRecordingStatusProvider = { false }
        ScreenCapturePermissions.accessibilityStatusProvider = { false }
        ScreenCapturePermissions.screenRecordingAccessRequester = {
            recorder.recordScreenRecordingRequest()
            return false
        }
        ScreenCapturePermissions.systemSettingsOpener = { requirement in
            recorder.recordOpenedSettings(requirement)
        }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: ScreenCaptureService(),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: false, hasAccessibility: false)

        model.permissions.requestPermission(.screenRecording)

        XCTAssertTrue(recorder.didRequestScreenRecordingAccess())
        XCTAssertEqual(model.permissionSetupGuide?.requirement, .screenRecording)

        XCTAssertTrue(recorder.openedSettingsRequirements().isEmpty)
        model.permissions.openPermissionSettings(.screenRecording)

        XCTAssertEqual(recorder.openedSettingsRequirements(), [.screenRecording])
        XCTAssertEqual(model.permissionSetupGuide?.requirement, .screenRecording)
    }

    func testRefreshAvailableWindowsOrRequestAccessRequestsScreenRecordingWhenMissing() async {
        let suiteName = "AppModelTests.refreshAvailableWindowsOrRequestAccessRequestsScreenRecordingWhenMissing"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalScreenRecordingStatusProvider = ScreenCapturePermissions.screenRecordingStatusProvider
        let originalAccessibilityStatusProvider = ScreenCapturePermissions.accessibilityStatusProvider
        let originalScreenRecordingAccessRequester = ScreenCapturePermissions.screenRecordingAccessRequester
        let originalSystemSettingsOpener = ScreenCapturePermissions.systemSettingsOpener
        defer {
            ScreenCapturePermissions.screenRecordingStatusProvider = originalScreenRecordingStatusProvider
            ScreenCapturePermissions.accessibilityStatusProvider = originalAccessibilityStatusProvider
            ScreenCapturePermissions.screenRecordingAccessRequester = originalScreenRecordingAccessRequester
            ScreenCapturePermissions.systemSettingsOpener = originalSystemSettingsOpener
        }

        let recorder = PermissionRequestRecorder()
        ScreenCapturePermissions.screenRecordingStatusProvider = { false }
        ScreenCapturePermissions.accessibilityStatusProvider = { false }
        ScreenCapturePermissions.screenRecordingAccessRequester = {
            recorder.recordScreenRecordingRequest()
            return false
        }
        ScreenCapturePermissions.systemSettingsOpener = { requirement in
            recorder.recordOpenedSettings(requirement)
        }

        let captureService = WindowRefreshCaptureService()
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: captureService,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: false, hasAccessibility: false)

        model.capture.refreshAvailableWindowsOrRequestAccess()

        XCTAssertTrue(recorder.didRequestScreenRecordingAccess())
        let requests = await captureService.includeThumbnailRequests()
        XCTAssertEqual(requests, [])

        XCTAssertTrue(recorder.openedSettingsRequirements().isEmpty)

        XCTAssertEqual(model.permissionSetupGuide?.requirement, .screenRecording)
    }

    func testRefreshAvailableWindowsOrRequestAccessRefreshesWindowsWhenAuthorized() async {
        let suiteName = "AppModelTests.refreshAvailableWindowsOrRequestAccessRefreshesWindowsWhenAuthorized"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalScreenRecordingStatusProvider = ScreenCapturePermissions.screenRecordingStatusProvider
        let originalAccessibilityStatusProvider = ScreenCapturePermissions.accessibilityStatusProvider
        let originalScreenRecordingAccessRequester = ScreenCapturePermissions.screenRecordingAccessRequester
        let originalScreenRecordingAccessVerifier = ScreenCapturePermissions.screenRecordingAccessProbe
        defer {
            ScreenCapturePermissions.screenRecordingStatusProvider = originalScreenRecordingStatusProvider
            ScreenCapturePermissions.accessibilityStatusProvider = originalAccessibilityStatusProvider
            ScreenCapturePermissions.screenRecordingAccessRequester = originalScreenRecordingAccessRequester
            ScreenCapturePermissions.screenRecordingAccessProbe = originalScreenRecordingAccessVerifier
        }

        let recorder = PermissionRequestRecorder()
        ScreenCapturePermissions.screenRecordingStatusProvider = { true }
        ScreenCapturePermissions.accessibilityStatusProvider = { false }
        ScreenCapturePermissions.screenRecordingAccessRequester = {
            recorder.recordScreenRecordingRequest()
            return true
        }
        ScreenCapturePermissions.screenRecordingAccessProbe = { .available }

        let captureService = WindowRefreshCaptureService()
        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: captureService,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: false)

        model.capture.refreshAvailableWindowsOrRequestAccess()

        await waitUntil {
            let requests = await captureService.includeThumbnailRequests()
            return !requests.isEmpty
        }

        let requests = await captureService.includeThumbnailRequests()
        XCTAssertFalse(recorder.didRequestScreenRecordingAccess())
        XCTAssertFalse(requests.isEmpty)
    }

    func testGlobalHotKeyShowsBusyFeedbackWhenCaptureIsWorking() {
        let suiteName = "AppModelTests.globalHotKeyShowsBusyFeedbackWhenCaptureIsWorking"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: ScreenCaptureService(),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.isWorking = true
        model.workingMessage = "Capturing"

        model.handleGlobalHotKeyAction(.fullscreen)

        XCTAssertEqual(model.workingMessage, "Capture already in progress")
    }

    func testPresentPermissionDeniedClearsScreenRecordingAccessImmediately() {
        let suiteName = "AppModelTests.presentPermissionDeniedClearsScreenRecordingAccessImmediately"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalScreenRecordingStatusProvider = ScreenCapturePermissions.screenRecordingStatusProvider
        let originalAccessibilityStatusProvider = ScreenCapturePermissions.accessibilityStatusProvider
        defer {
            ScreenCapturePermissions.screenRecordingStatusProvider = originalScreenRecordingStatusProvider
            ScreenCapturePermissions.accessibilityStatusProvider = originalAccessibilityStatusProvider
        }

        ScreenCapturePermissions.screenRecordingStatusProvider = { true }
        ScreenCapturePermissions.accessibilityStatusProvider = { false }

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: nil),
                captureService: ScreenCaptureService(),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )
        model.permissionStatus = CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: false)

        model.capture.present(ScreenCaptureError.permissionDenied)

        XCTAssertEqual(
            model.permissionStatus,
            CapturePermissionStatus(hasScreenRecording: false, hasAccessibility: false)
        )
        XCTAssertEqual(model.capture.captureRecovery?.title, "Screen Recording Is Needed")
        XCTAssertEqual(model.capture.captureRecovery?.message, ScreenCaptureError.permissionDenied.errorDescription)
    }

    func testEditorCropOutsideOverlayDimmingDescriptionUsesCurrentAlpha() {
        let suiteName = "AppModelTests.editorCropOutsideOverlayDimmingDescription"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        model.documents.updateEditorCropOutsideOverlayAlpha(0.32)

        XCTAssertEqual(model.documents.editorCropOutsideOverlayAlpha, 0.32, accuracy: 0.001)
        XCTAssertEqual(model.documents.editorCropOutsideOverlayDimmingDescription, "32% dimming")
    }

    func testDocumentHistoryEntryHistorySummaryDoesNotExposeSearchableText() {
        let entry = makeHistoryEntry(searchableText: "Display 1\nProfile settings")

        XCTAssertEqual(entry.historySummary, "Capture")
    }

    func testDocumentHistoryEntryHistorySummaryFallsBackToLabel() {
        let entry = makeHistoryEntry(searchableText: "Display 1\nCapture")

        XCTAssertEqual(entry.historySummary, "Capture")
    }

    func testDocumentHistoryEntryKeepsSearchableTextSearchableButHiddenFromLibraryTitles() {
        let entry = makeHistoryEntry(
            title: "Private Window Title",
            searchableText: "recognized account details"
        )

        XCTAssertEqual(entry.libraryDisplayTitle, "Screenshot")
        XCTAssertTrue(entry.matchesSearchQuery("account details"))
        XCTAssertFalse(entry.libraryMenuTitle.contains("Private Window Title"))
        XCTAssertFalse(entry.libraryMenuTitle.contains("recognized account details"))
    }

    func testDocumentHistoryEntryHidesSavedDocumentNameFromLibraryTitle() {
        let entry = makeHistoryEntry(
            title: "Internal Recovery Title",
            searchableText: "recognized text",
            sourceDocumentURL: URL(fileURLWithPath: "/tmp/Release Notes.sss")
        )

        XCTAssertEqual(entry.libraryDisplayTitle, "Screenshot")
        XCTAssertFalse(entry.libraryMenuTitle.contains("Release Notes"))
    }

    func testSaveCheckpointPersistsArrowLabelChangeSummary() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let store = retainForTestLifetime(DocumentRecoveryStore(baseURL: rootURL))
        let capture = makeCapturedScreenshot(sourceName: "Built-in Retina Display")
        let originalSnapshot = makeEditorSnapshot(
            cropRect: CGRect(origin: .zero, size: CGSize(width: capture.image.width, height: capture.image.height))
        )
        let arrow = Annotation.makeArrow(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 80, y: 60)).updatingArrow(label: "API key")
        let updatedSnapshot = makeEditorSnapshot(
            cropRect: originalSnapshot.cropRect,
            annotations: [arrow]
        )
        let session = makeEditorDocumentSession(
            initialSnapshot: originalSnapshot,
            currentSnapshot: updatedSnapshot,
            undoStack: [originalSnapshot]
        )
        let document = makeEditableDocument(capture: capture, session: session)
        let sessionID = try store.createSession(title: "Summary.sss", sourceDocumentURL: nil)

        try store.saveCheckpoint(
            sessionID: sessionID,
            title: "Summary.sss",
            sourceDocumentURL: nil,
            label: "Autosave",
            document: document,
            previewImage: document.capture.image,
            pendingRecovery: true,
            hasUnsavedChanges: true
        )

        let entry = try XCTUnwrap(store.historyEntries(for: sessionID).first)
        XCTAssertEqual(entry.changeSummary, "Arrow label: API key")
        XCTAssertEqual(entry.historySummary, "Arrow label: API key")
    }

    func testResetPreferencesToDefaultsRestoresDefaultCropOutsideDimming() {
        let suiteName = "AppModelTests.resetPreferencesToDefaults"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        model.documents.updateEditorCropOutsideOverlayAlpha(0.72)
        model.screenshotIncludesCursor = true
        XCTAssertEqual(model.documents.editorCropOutsideOverlayAlpha, 0.72, accuracy: 0.001)

        model.resetPreferencesToDefaults()

        XCTAssertEqual(model.documents.editorCropOutsideOverlayAlpha, AppPreferenceDefaults.editorCropOutsideOverlayAlpha, accuracy: 0.001)
        XCTAssertEqual(model.documents.editorCropOutsideOverlayDimmingDescription, "80% dimming")
        XCTAssertEqual(model.documents.editorOutOfCapturePatternSettings, .default)
        XCTAssertFalse(model.screenshotIncludesCursor)
    }

    func testUIMapPinnedOverlayDefaultsPersistAndApplyToNewEditorControllers() throws {
        let suiteName = "AppModelTests.uiMapPinnedOverlayDefaults"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let configuredOptions = UIMapOverlayOptions(
            showsOutline: true,
            outlineColor: .calloutFill,
            showsLabel: true,
            showsIdentifier: true,
            showsRole: false,
            showsCoordinates: true,
            showsDimensions: false,
            showsParentHierarchy: true
        )
        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        model.uiMapPinnedOverlayDefaults = configuredOptions

        let reloaded = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(reloaded.uiMapPinnedOverlayDefaults, configuredOptions)

        try reloaded.capture.completeCapture(
            makeCapturedScreenshot(),
            request: .region(.zero),
            isPrivateCapture: true,
            shouldAttemptUIMapCapture: false
        )

        XCTAssertEqual(reloaded.editorController?.uiMapOverlayOptions, configuredOptions)

        reloaded.resetPreferencesToDefaults()

        XCTAssertEqual(reloaded.uiMapPinnedOverlayDefaults, UIMapOverlayOptions())
    }

    func testFreshInstallRequestsOnboardingPresentationOnce() {
        let suiteName = "AppModelTests.freshInstallOnboarding"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertTrue(model.consumeOnboardingWindowPresentationFlag())
        XCTAssertFalse(model.consumeOnboardingWindowPresentationFlag())
    }

    func testCompleteOnboardingSuppressesFutureInitialPresentation() {
        let suiteName = "AppModelTests.completeOnboarding"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        _ = model.consumeOnboardingWindowPresentationFlag()
        model.completeOnboarding()

        let reloadedModel = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertFalse(reloadedModel.consumeOnboardingWindowPresentationFlag())
    }

    func testLegacyWelcomePreferencesSuppressOnboardingMigration() {
        let suiteName = "AppModelTests.legacyWelcomeMigration"
        let defaults = makeDefaults(named: suiteName)
        defaults.set(true, forKey: AppModelPreferenceKey.hasPresentedWelcomeWindow)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertFalse(model.consumeOnboardingWindowPresentationFlag())
    }

    func testResetPreferencesToDefaultsPreservesCompletedOnboardingVersion() {
        let suiteName = "AppModelTests.resetDefaultsKeepsOnboarding"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        _ = model.consumeOnboardingWindowPresentationFlag()
        model.completeOnboarding()
        model.resetPreferencesToDefaults()

        let reloadedModel = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertFalse(reloadedModel.consumeOnboardingWindowPresentationFlag())
    }

    func testEditorOutOfCapturePatternSettingsPersistAndClamp() {
        let suiteName = "AppModelTests.editorOutOfCapturePatternSettings"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        model.documents.updateEditorOutOfCapturePatternSettings(
            EditorOutOfCapturePatternSettings(
                isEnabled: false,
                spacing: 4,
                lineOpacity: 1.5,
                dotOpacity: 0,
                dotDiameter: 30
            )
        )

        XCTAssertFalse(model.documents.editorOutOfCapturePatternSettings.isEnabled)
        XCTAssertEqual(model.documents.editorOutOfCapturePatternSettings.spacing, 16, accuracy: 0.001)
        XCTAssertEqual(model.documents.editorOutOfCapturePatternSettings.lineOpacity, 0.9, accuracy: 0.001)
        XCTAssertEqual(model.documents.editorOutOfCapturePatternSettings.dotOpacity, 0.05, accuracy: 0.001)
        XCTAssertEqual(model.documents.editorOutOfCapturePatternSettings.dotDiameter, 12, accuracy: 0.001)

        let reloadedModel = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(reloadedModel.editorOutOfCapturePatternSettings, model.editorOutOfCapturePatternSettings)
    }

    func testAutomationPreferencesPersistCustomHotkeys() {
        let suiteName = "AppModelTests.automationPreferencesHotkeys"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        model.automationPreferences = CaptureAutomationPreferences(
            globalHotkeysEnabled: true,
            regionHotkey: .five,
            windowHotkey: .six,
            fullscreenHotkey: .seven,
            frontmostWindowHotkey: .eight,
            repeatLastCaptureHotkey: .t,
            screenInspectorHotkey: .f
        )

        let reloadedModel = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )

        XCTAssertEqual(reloadedModel.automationPreferences.regionHotkey, .five)
        XCTAssertEqual(reloadedModel.automationPreferences.windowHotkey, .six)
        XCTAssertEqual(reloadedModel.automationPreferences.fullscreenHotkey, .seven)
        XCTAssertEqual(reloadedModel.automationPreferences.frontmostWindowHotkey, .eight)
        XCTAssertEqual(reloadedModel.automationPreferences.repeatLastCaptureHotkey, .t)
        XCTAssertEqual(reloadedModel.automationPreferences.screenInspectorHotkey, .f)
    }

    func testInitialCaptureHistoryIndexImageUsesFullCaptureImage() {
        let suiteName = #function
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            defaults: defaults,
            recoveryStore: DocumentRecoveryStore(baseURL: nil),
            captureService: ScreenCaptureService(),
            shouldCheckCompatibilityOnLaunch: false,
            shouldStartArchiveMaintenance: false
        )
        let image = makeCoordinateImage(width: 80, height: 240)
        let capture = CapturedScreenshot(
            image: image,
            kind: .scrolling,
            sourceName: "Scrolling Capture",
            sourceRect: CGRect(x: 10, y: 20, width: 80, height: 60),
            capturedAt: Date()
        )
        let session = EditorDocumentSession(
            initialSnapshot: EditorSnapshot(
                cropRect: CGRect(x: 0, y: 40, width: 80, height: 120),
                annotations: [],
                selectedAnnotationIDs: [],
                nextCalloutNumber: 1
            ),
            currentSnapshot: EditorSnapshot(
                cropRect: CGRect(x: 0, y: 40, width: 80, height: 120),
                annotations: [],
                selectedAnnotationIDs: [],
                nextCalloutNumber: 1
            ),
            undoStack: [],
            redoStack: [],
            toolStyles: Dictionary(uniqueKeysWithValues: EditorTool.allCases.map { ($0, AnnotationStyle.default(for: $0)) })
        )
        let controller = EditorController(capture: capture, session: session)

        let indexedImage = model.documents.initialCaptureHistoryIndexImage(for: controller)

        XCTAssertEqual(indexedImage.width, image.width)
        XCTAssertEqual(indexedImage.height, image.height)
    }

    func testClearingCaptureHistorySearchRestoresRecentEntries() async throws {
        let suiteName = "AppModelTests.clearingCaptureHistorySearchRestoresRecentEntries"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let store = retainForTestLifetime(DocumentRecoveryStore(baseURL: rootURL))
        let document = makeEditableDocument()
        let sessionID = try store.createSession(title: "Searchable.sss", sourceDocumentURL: nil)

        try store.saveCheckpoint(
            sessionID: sessionID,
            title: "Searchable.sss",
            sourceDocumentURL: nil,
            label: "Capture",
            document: document,
            previewImage: document.capture.image,
            pendingRecovery: true,
            hasUnsavedChanges: true
        )

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: store,
                captureService: ScreenCaptureService(),
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )

        XCTAssertEqual(model.allCaptureHistoryEntries.count, 1)

        model.captureSearchQuery = "missing"
        await waitUntil {
            model.allCaptureHistoryEntries.isEmpty
        }

        XCTAssertTrue(model.allCaptureHistoryEntries.isEmpty)

        model.captureSearchQuery = ""

        XCTAssertEqual(model.allCaptureHistoryEntries.count, 1)
        XCTAssertEqual(model.allCaptureHistoryEntries.first?.sessionID, sessionID)
    }

    func testInitTrashesIncompatibleRecoveryEntriesWhenConfirmed() throws {
        let suiteName = "AppModelTests.initTrashesIncompatibleRecoveryEntriesWhenConfirmed"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let store = retainForTestLifetime(DocumentRecoveryStore(baseURL: rootURL))
        let document = makeEditableDocument()
        let sessionID = try store.createSession(title: "Legacy.sss", sourceDocumentURL: nil)

        try store.saveCheckpoint(
            sessionID: sessionID,
            title: "Legacy.sss",
            sourceDocumentURL: nil,
            label: "Capture",
            document: document,
            previewImage: document.capture.image,
            pendingRecovery: true,
            hasUnsavedChanges: true
        )

        let entry = try XCTUnwrap(store.historyEntries(for: sessionID).first)
        try writeScreenshotPackageManifestVersion(5, at: entry.packageURL)

        var trashedURLs: [URL] = []
        let coordinator = IncompatibleDocumentCoordinator(
            confirmationHandler: { _ in true },
            trashHandler: { urls in trashedURLs = urls },
            cancellationNoticeHandler: { _ in XCTFail("Did not expect cancellation notice") },
            terminationHandler: { XCTFail("Did not expect termination") }
        )

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: store,
                captureService: ScreenCaptureService(),
                incompatibleDocumentCoordinator: coordinator,
                shouldCheckCompatibilityOnLaunch: true,
                shouldStartArchiveMaintenance: false
            )
        )

        XCTAssertEqual(trashedURLs, [entry.packageURL])
        XCTAssertTrue(model.allCaptureHistoryEntries.isEmpty)
        XCTAssertNil(model.pendingRecoverySession)
    }

    func testLoadDocumentRejectsIncompatiblePackageWithoutReplacingWorkOrTerminating() throws {
        let suiteName = "AppModelTests.loadDocumentRejectsIncompatiblePackage"
        let defaults = makeDefaults(named: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let packageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("sss")
        defer { try? FileManager.default.removeItem(at: packageURL) }

        let document = makeEditableDocument()
        try SSSDocumentPackage.save(document: document, previewImage: document.capture.image, to: packageURL)
        try writeScreenshotPackageManifestVersion(5, at: packageURL)

        var didTerminate = false
        let coordinator = IncompatibleDocumentCoordinator(
            confirmationHandler: { _ in XCTFail("Opening a selected file must not invoke startup compatibility handling"); return false },
            trashHandler: { _ in XCTFail("An incompatible selected file must be preserved") },
            cancellationNoticeHandler: { _ in },
            terminationHandler: { didTerminate = true }
        )

        let model = retainForTestLifetime(
            AppModel(
                defaults: defaults,
                recoveryStore: DocumentRecoveryStore(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)),
                captureService: ScreenCaptureService(),
                incompatibleDocumentCoordinator: coordinator,
                shouldCheckCompatibilityOnLaunch: false,
                shouldStartArchiveMaintenance: false
            )
        )

        let current = EditorController(capture: makeCapturedScreenshot(),
            defaults: defaults, capabilities: testCapabilities, isPrivateDocument: true)
        current.updateCropRect(CGRect(x: 2, y: 2, width: 20, height: 20))
        model.documents.installEditorController(current, documentURL: nil, savedSession: nil,
            shouldCreateRecoverySession: false)
        let currentSession = current.documentSession

        model.documents.loadDocument(from: packageURL)

        XCTAssertFalse(didTerminate)
        XCTAssertTrue(model.editorController === current)
        XCTAssertEqual(current.documentSession, currentSession)
        XCTAssertFalse(model.documents.isShowingUnsavedChangesPrompt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.path))
        XCTAssertNotNil(model.lifecycle.errorMessage)
    }
}

nonisolated private final class CompletionRoleCaptureService:
    ScreenCaptureServiceType,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let capture: CapturedScreenshot
    private var fullscreenCaptures = 0

    init(capture: CapturedScreenshot) {
        self.capture = capture
    }

    var fullscreenCaptureCount: Int {
        lock.withLock { fullscreenCaptures }
    }

    func listWindows(
        excluding processID: pid_t,
        includeThumbnails: Bool
    ) async throws -> [CaptureWindowSummary] {
        []
    }

    func frontmostWindow(
        excluding processID: pid_t
    ) async throws -> CaptureWindowSummary {
        throw ScreenCaptureError.noWindowsAvailable
    }

    func resolveWindowTarget(
        _ window: CaptureWindowSummary,
        excluding processID: pid_t
    ) async throws -> CaptureWindowSummary {
        window
    }

    func captureCurrentDisplay() async throws -> CapturedScreenshot {
        lock.withLock {
            fullscreenCaptures += 1
        }
        return capture
    }

    func captureDesktopOverlaySnapshot()
        async throws -> DesktopCompositeSnapshot
    {
        throw ScreenCaptureError.noDisplays
    }

    func captureRegion(
        from snapshot: DesktopCompositeSnapshot,
        selection: CGRect
    ) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.invalidRegion
    }

    func captureRegion(
        in selection: CGRect
    ) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.invalidRegion
    }

    func captureRegionDirect(
        in selection: CGRect
    ) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.invalidRegion
    }

    func captureWindow(
        _ window: CaptureWindowSummary
    ) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.windowImageUnavailable
    }
}

nonisolated private final class WindowRefreshCaptureService: ScreenCaptureServiceType, @unchecked Sendable {
    private let recorder = WindowRefreshRequestRecorder()
    private let thumbnailDelayNanoseconds: UInt64

    init(thumbnailDelayNanoseconds: UInt64 = 150_000_000) {
        self.thumbnailDelayNanoseconds = thumbnailDelayNanoseconds
    }

    func includeThumbnailRequests() async -> [Bool] {
        await recorder.requests()
    }

    func listWindows(excluding processID: pid_t, includeThumbnails: Bool) async throws -> [CaptureWindowSummary] {
        await recorder.append(includeThumbnails)

        if includeThumbnails {
            try? await Task.sleep(nanoseconds: thumbnailDelayNanoseconds)
        }

        return [
            makeCaptureWindow(
                id: 1,
                thumbnailSize: includeThumbnails ? CGSize(width: 20, height: 20) : nil,
                thumbnailColor: PixelSample(red: 80, green: 120, blue: 180, alpha: 255)
            )
        ]
    }

    func frontmostWindow(excluding processID: pid_t) async throws -> CaptureWindowSummary {
        makeCaptureWindow(id: 1)
    }

    func resolveWindowTarget(_ window: CaptureWindowSummary, excluding processID: pid_t) async throws -> CaptureWindowSummary {
        window
    }

    func captureCurrentDisplay() async throws -> CapturedScreenshot {
        makeCapturedScreenshot(kind: .fullscreen)
    }

    func captureDesktopOverlaySnapshot() async throws -> DesktopCompositeSnapshot {
        throw ScreenCaptureError.noDisplays
    }

    func captureRegion(from snapshot: DesktopCompositeSnapshot, selection: CGRect) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.invalidRegion
    }

    func captureRegion(in selection: CGRect) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.invalidRegion
    }

    func captureRegionDirect(in selection: CGRect) async throws -> CapturedScreenshot {
        throw ScreenCaptureError.invalidRegion
    }

    func captureWindow(_ window: CaptureWindowSummary) async throws -> CapturedScreenshot {
        makeCapturedScreenshot(
            kind: .window,
            sourceName: window.displayTitle,
            sourceRect: window.frame,
            sourceWindowIdentity: CaptureSourceWindowIdentity(window: window)
        )
    }
}

private actor WindowRefreshRequestRecorder {
    private var values: [Bool] = []

    func append(_ value: Bool) {
        values.append(value)
    }

    func requests() -> [Bool] {
        values
    }
}

private final class PermissionRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requestedScreenRecordingAccess = false
    private var openedSettings: [CapturePermissionRequirement] = []

    func recordScreenRecordingRequest() {
        lock.withLock {
            requestedScreenRecordingAccess = true
        }
    }

    func didRequestScreenRecordingAccess() -> Bool {
        lock.withLock {
            requestedScreenRecordingAccess
        }
    }

    func recordOpenedSettings(_ requirement: CapturePermissionRequirement) {
        lock.withLock {
            openedSettings.append(requirement)
        }
    }

    func openedSettingsRequirements() -> [CapturePermissionRequirement] {
        lock.withLock {
            openedSettings
        }
    }
}
