import AppIntents
import CoreGraphics
import Foundation
import XCTest
@testable import SnipSnipSnip

final class AutomationContractTests: XCTestCase {
    func testGuideRegionKeepsDocumentedCommandGrammar() {
        let request = AutomationRequest(source: AutomationSource(kind: .commandLine), command: .guide(.start(.region)), interactionPolicy: .never)
        XCTAssertNil(request.validationError, "Interaction policy is enforced at execution after build-capability routing")
        var interactive = request
        interactive.interactionPolicy = .requireUserSelection
        XCTAssertNil(interactive.validationError)
    }

    @MainActor
    func testUnattendedGuideFailsWithoutTriggeringPermissionSetup() async {
        let name = "AutomationContractTests.guidePermission.\(UUID())"
        let defaults = makeDefaults(named: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let permissionService = TestCapturePermissionService(
            statusProvider: { CapturePermissionStatus(hasScreenRecording: false, hasAccessibility: false) },
            requestHandler: { _ in XCTFail("Unattended Guide requested access"); return false },
            settingsHandler: { _ in XCTFail("Unattended Guide opened System Settings") }
        )
        let model = retainForTestLifetime(AppModel(
            defaults: defaults,
            environment: AppEnvironment(defaults: defaults, buildTarget: .selfRelease, permissions: permissionService),
            recoveryStore: DocumentRecoveryStore(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(name)),
            shouldCheckCompatibilityOnLaunch: false, shouldStartArchiveMaintenance: false
        ))
        let request = AutomationRequest(source: AutomationSource(kind: .commandLine), command: .guide(.start(.display)), interactionPolicy: .never)
        let result = await model.guide.guideAutomation(.start(.display), request: request)
        XCTAssertEqual(result.error?.code, .permissionDenied)
        let regionRequest = AutomationRequest(source: AutomationSource(kind: .commandLine), command: .guide(.start(.region)), interactionPolicy: .never)
        let regionResult = await model.guide.guideAutomation(.start(.region), request: regionRequest)
        XCTAssertEqual(regionResult.error?.code, .invalidRequest)
        XCTAssertFalse(model.guide.isShowingQuickStart)
        XCTAssertNil(model.permissions.activePermissionRequest)
        XCTAssertNil(model.permissions.permissionSetupGuide)
    }

    func testInteractiveRegionAndWindowAutomationShareTheSamePointerTarget() throws {
        let display = DisplaySnapshot(displayID: 1, name: "Above", frame: CGRect(x: 0, y: -900, width: 1600, height: 900), overlayFrame: CGRect(x: 0, y: 1080, width: 1600, height: 900), scale: 2)
        let foreground = makeCaptureWindow(id: 2, focusRank: 0, frame: CGRect(x: 100, y: -800, width: 400, height: 300))
        let background = makeCaptureWindow(id: 1, focusRank: 5, frame: display.frame)
        let windows = [background, foreground]
        let point = foreground.frame.center
        for kind in ["region", "window"] {
            let request = try XCTUnwrap(AutomationCLIParser.parse(["capture", kind, "--interactive", "--copy"]).request)
            XCTAssertEqual(request.interactionPolicy, .requireUserSelection)
        }
        let regionTarget = try XCTUnwrap(RegionSelectionWindowHover.resolve(at: point, in: windows, selectionRect: nil, isInteracting: false))
        let windowTarget = try XCTUnwrap(CaptureWindowTargetResolver.resolve(atOverlayScreenPoint: display.captureDisplayTransform.overlayGlobalPoint(fromCaptureGlobalPoint: point), in: windows, displayTransform: display.captureDisplayTransform))
        XCTAssertEqual(regionTarget.window.id, windowTarget.id)
        XCTAssertEqual(windowTarget.id, foreground.id)
    }

    func testExplicitWindowAutomationCanResolveDialogWhileFrontmostKeepsNormalWindow() async throws {
        let document = makeScreenWindowSnapshot(id: 900_001, title: "Document")
        let dialog = makeScreenWindowSnapshot(id: 900_002, title: "Reminders", layer: Int(CGWindowLevelForKey(.modalPanelWindow)))
        let service = ScreenCaptureService(
            permissions: TestCapturePermissionService(status: CapturePermissionStatus(hasScreenRecording: true, hasAccessibility: false)),
            windows: [document, dialog],
            frontmostApplicationProcessIdentifier: document.ownerPID
        )
        let request = try XCTUnwrap(AutomationCLIParser.parse(["capture", "window", "--interactive", "--copy"]).request)
        XCTAssertEqual(request.interactionPolicy, .requireUserSelection)
        let windows = try await service.listWindows(includeThumbnails: false)
        let selected = try XCTUnwrap(windows.first { $0.id == dialog.id })
        // Saved-window presets and repeat resolve through the same service.
        let resolved = try await service.resolveWindowTarget(selected)
        XCTAssertEqual(resolved.id, dialog.id)
        let frontmost = try await service.frontmostWindow()
        XCTAssertEqual(frontmost.id, document.id)
    }

    @MainActor
    func testExplicitAutomationCopyPreservesContractWithoutGlobalAutoCopy() async throws {
        let name = "AutomationContractTests.explicitCopy.\(UUID())"
        let defaults = makeDefaults(named: name)
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "appModel.autoCopyEnabled")
        let pasteboard = TestPasteboardService()
        pasteboard.setString("Existing clipboard", forType: .string)
        let app = retainForTestLifetime(AppModel(
            defaults: defaults,
            environment: makePasteboardTestEnvironment(defaults: defaults, pasteboard: pasteboard),
            recoveryStore: DocumentRecoveryStore(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(name)),
            shouldCheckCompatibilityOnLaunch: false, shouldStartArchiveMaintenance: false
        ))
        try app.capture.completeCapture(makeCapturedScreenshot(), request: .fullscreen,
                                        isPrivateCapture: false, shouldAttemptUIMapCapture: false,
                                        allowsCapturePreview: false)
        let service = AutomationOutputService(port: app.automation, pasteboard: pasteboard)
        let before = pasteboard.changeCount
        let editorResults = try await service.write(.openEditor)
        XCTAssertEqual(editorResults.map(\.kind), [.openedEditor])
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(pasteboard.changeCount, before)
        XCTAssertEqual(pasteboard.string(forType: .string), "Existing clipboard")
        let copyResults = try await service.write(.copyRenderedImage)
        XCTAssertEqual(copyResults.map(\.kind), [.copiedClipboard])
        XCTAssertNotNil(pasteboard.data(forType: .png))
    }

    @MainActor
    func testConflictingCompositionCopyReturnsOutputFailureWithoutChangingClipboard() async throws {
        let name = "AutomationContractTests.conflictingComposition.\(UUID())"
        let defaults = makeDefaults(named: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let pasteboard = TestPasteboardService()
        pasteboard.setString("Existing clipboard", forType: .string)
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let app = retainForTestLifetime(AppModel(
            defaults: defaults,
            environment: makePasteboardTestEnvironment(defaults: defaults, pasteboard: pasteboard),
            recoveryStore: DocumentRecoveryStore(baseURL: rootURL),
            shouldCheckCompatibilityOnLaunch: false, shouldStartArchiveMaintenance: false
        ))
        try app.capture.completeCapture(makeCapturedScreenshot(), request: .fullscreen,
                                        isPrivateCapture: false, shouldAttemptUIMapCapture: false,
                                        allowsCapturePreview: false)
        let controller = try XCTUnwrap(app.documents.editorController)
        var composition = try XCTUnwrap(controller.composition)
        composition.items.append(try XCTUnwrap(composition.items.first))
        composition.isActivated = true
        // Inject an invalid incoming session to exercise the final output
        // boundary independently of command admission and package validation.
        var snapshot = controller.snapshot
        snapshot.composition = composition
        let invalidController = retainForTestLifetime(EditorController(
            capture: controller.capture,
            session: makeEditorDocumentSession(initialSnapshot: snapshot),
            defaults: defaults, capabilities: testCapabilities,
            compositionStoredAssets: controller.compositionAssetRepository.storedAssets()
        ))
        app.documents.editorController = invalidController
        let changeCount = pasteboard.changeCount
        let service = AutomationOutputService(port: app.automation, pasteboard: pasteboard)

        do {
            _ = try await service.write(.copyRenderedImage)
            XCTFail("Conflicting image entries must fail automation output")
        } catch {
            XCTAssertEqual((error as? AutomationExecutionError)?.code, .outputFailed)
        }
        XCTAssertEqual(invalidController.snapshot, snapshot)
        XCTAssertEqual(pasteboard.changeCount, changeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "Existing clipboard")
    }

    func testAutomationValueParserParsesSharedRectangleFormat() {
        XCTAssertEqual(
            AutomationValueParser.rect(" 10, 20, 300, 200 "),
            CGRect(x: 10, y: 20, width: 300, height: 200)
        )
        XCTAssertNil(AutomationValueParser.rect("10,20,300"))
        XCTAssertNil(AutomationValueParser.rect("not-a-rectangle"))
    }

    func testAutomationRequestRoundTripsThroughCodable() throws {
        let requestID = UUID()
        let appendAfterItemID = UUID()
        let outputURL = URL(fileURLWithPath: "/tmp/SnipSnipSnip-AutomationContractTests.html")
        let request = AutomationRequest(
            id: requestID,
            source: AutomationSource(kind: .appIntent, caller: "unit-test"),
            command: .capture(CaptureAutomationCommand(
                target: .region(RegionCaptureSelector(rect: CGRect(x: 10, y: 20, width: 300, height: 200))),
                options: CaptureAutomationOptions(delay: .seconds(3), includesCursor: true, windowUIMap: .disabled)
            )),
            interactionPolicy: .never,
            privacy: AutomationPrivacyOptions(privateCapture: true),
            captureDestination: .append,
            appendAfterCompositionItemID: appendAfterItemID,
            appearance: .styled,
            output: .saveFile(AutomationFileOutput(url: outputURL, format: .html, overwrite: true))
        )

        let data = try AutomationJSON.encoder.encode(request)
        let decoded = try AutomationJSON.decoder.decode(AutomationRequest.self, from: data)

        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded.source.kind, .appIntent)
        XCTAssertEqual(decoded.captureDestination, .append)
        XCTAssertEqual(decoded.appendAfterCompositionItemID, appendAfterItemID)
        XCTAssertNil(decoded.replaceCompositionItemID)
        XCTAssertEqual(decoded.appearance, .styled)
    }

    func testAutomationRequestDecodesNewFieldsWithLegacyDefaults() throws {
        let request = AutomationRequest(
            source: AutomationSource(kind: .commandLine),
            command: .capture(CaptureAutomationCommand(target: .fullscreen(FullscreenCaptureTarget())))
        )
        let encoded = try AutomationJSON.encoder.encode(request)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "captureDestination")
        object.removeValue(forKey: "appendAfterCompositionItemID")
        object.removeValue(forKey: "replaceCompositionItemID")
        object.removeValue(forKey: "appearance")

        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try AutomationJSON.decoder.decode(AutomationRequest.self, from: legacyData)

        XCTAssertEqual(decoded.captureDestination, .new)
        XCTAssertNil(decoded.appendAfterCompositionItemID)
        XCTAssertNil(decoded.replaceCompositionItemID)
        XCTAssertEqual(decoded.appearance, .appDefault)
    }

    func testAutomationResultEnvelopeRoundTripsThroughCodable() throws {
        let requestID = UUID()
        let capabilities = AutomationCapabilities(
            supportsURLScheme: true,
            supportsAppleScript: true,
            supportsCLI: true,
            supportsAppIntents: true,
            supportsCapturePresets: true,
            supportsPrivateCapture: true,
            supportsUIMap: false,
            supportsScrollingCapture: false,
            supportsConnectedDeviceCapture: false,
            supportsCurrentEditorExport: true,
            supportsGuide: false,
            supportsComposition: true
        )
        let preflight = AutomationPermissionPreflight(
            capabilities: capabilities,
            permissions: AutomationPermissionSummary(hasScreenRecording: true, hasAccessibility: false, hasMicrophone: false)
        )
        let success = AutomationResultEnvelope.success(
            requestID: requestID,
            payload: .preflight(preflight),
            outputs: [.init(kind: .none)]
        )

        let successData = try AutomationJSON.encoder.encode(success)
        let decodedSuccess = try AutomationJSON.decoder.decode(AutomationResultEnvelope.self, from: successData)

        XCTAssertEqual(decodedSuccess, success)
        XCTAssertTrue(preflight.isCaptureReady)
        XCTAssertTrue(capabilities.supportsComposition)

        let encodedCapabilities = try AutomationJSON.encoder.encode(capabilities)
        var legacyCapabilitiesObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedCapabilities) as? [String: Any]
        )
        legacyCapabilitiesObject.removeValue(forKey: "supportsComposition")
        let legacyCapabilitiesData = try JSONSerialization.data(withJSONObject: legacyCapabilitiesObject)
        let decodedLegacyCapabilities = try AutomationJSON.decoder.decode(
            AutomationCapabilities.self,
            from: legacyCapabilitiesData
        )
        XCTAssertFalse(decodedLegacyCapabilities.supportsComposition)

        let failure = AutomationResultEnvelope.failure(
            requestID: requestID,
            code: .confirmationRequired,
            message: "Editable .sss output with redactions requires user confirmation.",
            warnings: [AutomationWarning(code: "redaction", message: "Use rendered output for irreversible redactions.")]
        )

        let data = try AutomationJSON.encoder.encode(failure)
        let decoded = try AutomationJSON.decoder.decode(AutomationResultEnvelope.self, from: data)

        XCTAssertEqual(decoded, failure)
    }

    func testCommandValidationRejectsUnsupportedShapes() {
        let source = AutomationSource(kind: .commandLine)

        let missingPreset = AutomationRequest(source: source, command: .runPreset(RunPresetAutomationCommand()))
        XCTAssertEqual(missingPreset.validationError?.code, .invalidRequest)

        let invalidRegion = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(target: .region(RegionCaptureSelector(rect: CGRect(x: 0, y: 0, width: 1, height: 1)))))
        )
        XCTAssertEqual(invalidRegion.validationError?.code, .invalidRequest)

        let interactiveWithoutInteraction = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(target: .interactiveWindow)),
            interactionPolicy: .never
        )
        XCTAssertEqual(interactiveWithoutInteraction.validationError?.code, .invalidRequest)

        let unsupportedDelay = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(
                target: .fullscreen(FullscreenCaptureTarget()),
                options: CaptureAutomationOptions(delay: .seconds(2))
            ))
        )
        XCTAssertEqual(unsupportedDelay.validationError?.code, .invalidRequest)

        let missingReplacementID = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(target: .frontmostWindow)),
            captureDestination: .replace
        )
        XCTAssertEqual(missingReplacementID.validationError?.code, .invalidRequest)

        let irrelevantReplacementID = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(target: .frontmostWindow)),
            captureDestination: .append,
            replaceCompositionItemID: UUID()
        )
        XCTAssertEqual(irrelevantReplacementID.validationError?.code, .invalidRequest)

        let appendAfterItemID = UUID()
        let targetedAppend = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(target: .frontmostWindow)),
            captureDestination: .append,
            appendAfterCompositionItemID: appendAfterItemID
        )
        XCTAssertNil(targetedAppend.validationError)

        for destination in [AutomationCaptureDestination.new, .replace] {
            let irrelevantAppendAfterID = AutomationRequest(
                source: source,
                command: .capture(CaptureAutomationCommand(target: .frontmostWindow)),
                captureDestination: destination,
                appendAfterCompositionItemID: appendAfterItemID,
                replaceCompositionItemID: destination == .replace ? UUID() : nil
            )
            XCTAssertEqual(
                irrelevantAppendAfterID.validationError?.code,
                .invalidRequest
            )
        }

        let invalidComparison = AutomationRequest(
            source: source,
            command: .composition(.setCompareMode(AutomationCompositionCompareCommand(
                mode: .overlay,
                overlayOpacity: 1.1
            ))),
            output: .none
        )
        XCTAssertEqual(invalidComparison.validationError?.code, .invalidRequest)

        let incompleteFreeformSize = AutomationRequest(
            source: source,
            command: .composition(.setLayout(AutomationCompositionLayoutCommand(
                layout: .freeform,
                freeformCanvasWidth: 1200
            ))),
            output: .none
        )
        XCTAssertEqual(incompleteFreeformSize.validationError?.code, .invalidRequest)

        for invalidValue in [Double.nan, Double.infinity, -Double.infinity] {
            let nonFiniteLayout = AutomationRequest(
                source: source,
                command: .composition(.setLayout(
                    AutomationCompositionLayoutCommand(
                        layout: .freeform,
                        freeformCanvasWidth: invalidValue,
                        freeformCanvasHeight: 900
                    )
                )),
                output: .none
            )
            XCTAssertEqual(
                nonFiniteLayout.validationError?.code,
                .invalidRequest
            )
        }

        let oversizedLayout = AutomationRequest(
            source: source,
            command: .composition(.setLayout(
                AutomationCompositionLayoutCommand(
                    layout: .grid,
                    gridColumns: 201
                )
            )),
            output: .none
        )
        XCTAssertEqual(oversizedLayout.validationError?.code, .invalidRequest)

        let missingTemplateSelector = AutomationRequest(
            source: source,
            command: .composition(.applyTemplate(
                AutomationCompositionTemplateCommand()
            )),
            output: .none
        )
        XCTAssertEqual(
            missingTemplateSelector.validationError?.code,
            .invalidRequest
        )
    }

    @MainActor
    func testAppleScriptBridgeAwaitsAuthoritativeServiceResult() async {
        let request = AutomationRequest(
            source: AutomationSource(kind: .appleScript),
            command: .composition(.setLayout(
                AutomationCompositionLayoutCommand(layout: .grid)
            )),
            output: .none
        )
        let expected = AutomationResultEnvelope.success(
            requestID: request.id,
            payload: .composition(AutomationCompositionSummary(
                itemCount: 3,
                layout: .grid
            )),
            outputs: [.init(kind: .updatedComposition)]
        )
        let completionURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AutomationAppleScriptBridge-\(UUID().uuidString).done"
            )
        defer { try? FileManager.default.removeItem(at: completionURL) }
        let service = AwaitingAutomationService(
            result: expected,
            completionURL: completionURL
        )

        let result = await AutomationAppleScriptBridge.result(
            for: request,
            using: service
        )

        XCTAssertTrue(service.didComplete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completionURL.path))
        XCTAssertEqual(result, expected)
    }

    func testCompositionContractCoversLayoutsComparisonsAndExportFormats() {
        XCTAssertEqual(
            Set(AutomationCompositionLayout.allCases.map(\.rawValue)),
            Set(["auto", "compare", "steps", "row", "column", "grid", "freeform"])
        )
        XCTAssertEqual(
            Set(AutomationCompositionCompareMode.allCases.map(\.rawValue)),
            Set(["sideBySide", "overlay", "wipe", "blink", "difference", "changeHighlight"])
        )
        XCTAssertEqual(
            Set(AutomationExportFormat.allCases.map(\.rawValue)),
            Set(["png", "jpeg", "pdf", "sss", "gif", "apng", "mp4", "html"])
        )
        XCTAssertEqual(
            Set(AutomationCompositionStepNumberingStyle.allCases.map(\.rawValue)),
            Set([
                "none",
                "decimal",
                "uppercaseLetters",
                "lowercaseLetters",
                "uppercaseRoman",
                "lowercaseRoman",
            ])
        )
        XCTAssertEqual(
            Set(AutomationCompositionStepConnectorStyle.allCases.map(\.rawValue)),
            Set(["none", "line", "arrow"])
        )
        XCTAssertEqual(
            AutomationErrorCode.staleDestination.rawValue,
            "staleDestination"
        )
    }

    @MainActor
    func testAutomationDoesNotReplaceAnOccupiedNameMissedByPreflight() async throws {
        let root = try makeTemporaryTestDirectory()
        let defaults = makeDefaults(named: root.lastPathComponent)
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let app = retainForTestLifetime(AppModel(
            defaults: defaults, recoveryStore: DocumentRecoveryStore(baseURL: root.appendingPathComponent("Recovery")),
            shouldCheckCompatibilityOnLaunch: false, shouldStartArchiveMaintenance: false
        ))
        let editor = EditorController(capture: makeCapturedScreenshot(), defaults: defaults, capabilities: app.capabilities)
        app.documents.editorController = editor
        let service = AutomationOutputService(port: app.automation,
            destinationPolicy: .init(restrictsUnattendedOutputToDownloads: false, downloadsDirectory: nil))
        for format in [AutomationExportFormat.png, .pdf, .sss] {
            let destination = root.appendingPathComponent("output.\(format.rawValue)")
            let file = AutomationFileOutput(url: destination, format: format)
            let output: AutomationOutput = format == .sss ? .saveEditableDocument(file) : .saveFile(file)
            // A dangling link deterministically passes fileExists yet occupies the final name.
            let missing = root.appendingPathComponent("missing")
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: missing)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            do {
                _ = try await service.write(output)
                XCTFail("Replaced an occupied destination")
            } catch let error as AutomationExecutionError {
                XCTAssertEqual(error.code, .outputFailed)
            }
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path), missing.path)
            XCTAssertNil(app.documents.currentDocumentURL)
            try FileManager.default.removeItem(at: destination)
            let saved = try await service.write(output)
            XCTAssertEqual(saved.first?.url?.path, destination.standardizedFileURL.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
            if format == .sss {
                XCTAssertEqual(app.documents.currentDocumentURL?.path, destination.standardizedFileURL.path)
                _ = try SSSDocumentPackage.load(from: destination)
            }
        }
    }

    func testOutputValidationKeepsEditableRedactionGuardRepresentable() {
        let source = AutomationSource(kind: .commandLine)
        let editableURL = URL(fileURLWithPath: "/tmp/SnipSnipSnip-AutomationContractTests.sss")
        let editableOutput = AutomationOutput.saveEditableDocument(AutomationFileOutput(url: editableURL, format: .sss))
        let request = AutomationRequest(
            source: source,
            command: .capture(CaptureAutomationCommand(target: .fullscreen(FullscreenCaptureTarget()))),
            interactionPolicy: .never,
            output: editableOutput
        )

        XCTAssertNil(request.validationError)

        let error = AutomationError(
            code: .confirmationRequired,
            message: "Editable .sss output with redactions requires user confirmation."
        )
        XCTAssertEqual(error.code.rawValue, "confirmationRequired")
    }

    func testSandboxedAutomationFileDestinationPolicyKeepsUnattendedOutputInDownloads() throws {
        let downloads = URL(fileURLWithPath: "/Users/example/Downloads", isDirectory: true)
        let policy = AutomationFileDestinationPolicy(
            restrictsUnattendedOutputToDownloads: true,
            downloadsDirectory: downloads
        )
        let valid = downloads.appendingPathComponent("Captures/example.png")

        XCTAssertEqual(try policy.validate(valid), valid.standardizedFileURL)

        for invalid in [
            URL(fileURLWithPath: "/Users/example/Desktop/example.png"),
            URL(fileURLWithPath: "/Users/example/Downloads/../Desktop/example.png"),
            downloads,
        ] {
            XCTAssertThrowsError(try policy.validate(invalid)) { error in
                XCTAssertEqual((error as? AutomationExecutionError)?.code, .permissionDenied)
            }
        }

        let unrestricted = AutomationFileDestinationPolicy(
            restrictsUnattendedOutputToDownloads: false,
            downloadsDirectory: nil
        )
        let desktop = URL(fileURLWithPath: "/Users/example/Desktop/example.png")
        XCTAssertEqual(try unrestricted.validate(desktop), desktop.standardizedFileURL)
    }

    func testAppIntentRequestFactoryMapsExistingAutomationCommands() {
        let presetID = UUID()
        let outputURL = URL(fileURLWithPath: "/tmp/SnipSnipSnip-AppIntentTests.png")
        let documentURL = URL(fileURLWithPath: "/tmp/SnipSnipSnip-AppIntentTests.sss")

        let status = AutomationIntentRequestFactory.request(
            caller: "StatusTest",
            command: .status,
            output: .none
        )
        XCTAssertEqual(status.source.kind, .appIntent)
        XCTAssertEqual(status.command, .status)
        XCTAssertEqual(status.output, .none)

        let listPresets = AutomationIntentRequestFactory.request(
            caller: "ListTest",
            command: .listPresets,
            output: .none
        )
        XCTAssertEqual(listPresets.command, .listPresets)

        let presetOutput = AutomationIntentRequestFactory.output(
            destination: .file,
            filePath: documentURL.path,
            format: .sss,
            overwrite: true
        )
        let runPreset = AutomationIntentRequestFactory.request(
            caller: "PresetTest",
            command: .runPreset(RunPresetAutomationCommand(id: presetID)),
            interactionPolicy: .promptIfNeeded,
            privacy: AutomationIntentRequestFactory.privacy(privateCapture: true),
            output: presetOutput
        )
        XCTAssertEqual(runPreset.source.kind, .appIntent)
        XCTAssertEqual(runPreset.privacy.privateCapture, true)
        XCTAssertEqual(runPreset.interactionPolicy, .promptIfNeeded)
        XCTAssertEqual(runPreset.output, .saveEditableDocument(AutomationFileOutput(url: documentURL, format: .sss, overwrite: true)))

        let captureOptions = AutomationIntentRequestFactory.captureOptions(
            delay: .threeSeconds,
            cursor: .include,
            windowUIMap: .enabled
        )
        XCTAssertEqual(captureOptions.delay, .seconds(3))
        XCTAssertEqual(captureOptions.includesCursor, true)
        XCTAssertEqual(captureOptions.windowUIMap, .enabled)

        let fullscreen = AutomationIntentRequestFactory.request(
            caller: "FullscreenTest",
            command: .capture(CaptureAutomationCommand(
                target: .fullscreen(FullscreenCaptureTarget(displayMode: .current)),
                options: captureOptions
            )),
            interactionPolicy: .promptIfNeeded,
            output: .copyRenderedImage
        )
        guard case .capture(let fullscreenCommand) = fullscreen.command,
              case .fullscreen(let fullscreenTarget) = fullscreenCommand.target else {
            return XCTFail("Expected fullscreen capture command.")
        }
        XCTAssertEqual(fullscreenTarget.displayMode, .current)
        XCTAssertEqual(fullscreen.output, .copyRenderedImage)

        let frontmostWindow = AutomationIntentRequestFactory.request(
            caller: "FrontmostTest",
            command: .capture(CaptureAutomationCommand(target: .frontmostWindow, options: captureOptions)),
            interactionPolicy: .promptIfNeeded,
            output: .openEditor
        )
        XCTAssertEqual(frontmostWindow.command, .capture(CaptureAutomationCommand(target: .frontmostWindow, options: captureOptions)))

        let fixedRegion = AutomationIntentRequestFactory.regionTarget(
            interactive: false,
            x: 10,
            y: 20,
            width: 300,
            height: 200
        )
        XCTAssertEqual(fixedRegion.policy, .promptIfNeeded)
        XCTAssertEqual(fixedRegion.target, .region(RegionCaptureSelector(rect: CGRect(x: 10, y: 20, width: 300, height: 200))))

        let interactiveRegion = AutomationIntentRequestFactory.regionTarget(
            interactive: true,
            x: nil,
            y: nil,
            width: nil,
            height: nil
        )
        XCTAssertEqual(interactiveRegion.policy, .requireUserSelection)
        XCTAssertEqual(interactiveRegion.target, .interactiveRegion)

        let window = AutomationIntentRequestFactory.request(
            caller: "WindowTest",
            command: .capture(CaptureAutomationCommand(target: .interactiveWindow, options: captureOptions)),
            interactionPolicy: .requireUserSelection,
            output: .floatReference
        )
        XCTAssertEqual(window.interactionPolicy, .requireUserSelection)
        XCTAssertTrue(window.requiresAppIntentForeground)

        let repeatLast = AutomationIntentRequestFactory.request(
            caller: "RepeatTest",
            command: .repeatLastCapture,
            interactionPolicy: .promptIfNeeded,
            output: .openEditor
        )
        XCTAssertEqual(repeatLast.command, .repeatLastCapture)
        XCTAssertTrue(repeatLast.requiresAppIntentForeground)

        let openDocument = AutomationIntentRequestFactory.request(
            caller: "OpenTest",
            command: .openDocument(OpenDocumentAutomationCommand(url: documentURL)),
            interactionPolicy: .promptIfNeeded,
            output: .openEditor
        )
        XCTAssertEqual(openDocument.command, .openDocument(OpenDocumentAutomationCommand(url: documentURL)))

        let exportCurrent = AutomationIntentRequestFactory.request(
            caller: "ExportTest",
            command: .exportCurrent(ExportCurrentAutomationCommand(format: .png)),
            interactionPolicy: .promptIfNeeded,
            output: AutomationIntentRequestFactory.output(
                destination: .file,
                filePath: outputURL.path,
                format: .png,
                overwrite: true
            )
        )
        XCTAssertEqual(exportCurrent.output, .saveFile(AutomationFileOutput(url: outputURL, format: .png, overwrite: true)))

        XCTAssertEqual(AutomationIntentRequestFactory.fileURL(from: outputURL.path), outputURL)
        XCTAssertEqual(AutomationIntentRequestFactory.fileURL(from: outputURL.absoluteString), outputURL)

        let appendAfterItemID = UUID()
        let appendCapture = AutomationIntentRequestFactory.request(
            caller: "AppendTest",
            command: .capture(CaptureAutomationCommand(target: .frontmostWindow)),
            captureDestination: .append,
            appendAfterCompositionItemID: appendAfterItemID.uuidString,
            appearance: .plain,
            output: .openEditor
        )
        XCTAssertEqual(appendCapture.captureDestination, .append)
        XCTAssertEqual(
            appendCapture.appendAfterCompositionItemID,
            appendAfterItemID
        )
        XCTAssertEqual(appendCapture.appearance, .plain)

        let replaceItemID = UUID()
        let replaceCapture = AutomationIntentRequestFactory.request(
            caller: "ReplaceTest",
            command: .capture(CaptureAutomationCommand(target: .frontmostWindow)),
            captureDestination: .replace,
            replaceCompositionItemID: replaceItemID.uuidString,
            appearance: .styled,
            output: .openEditor
        )
        XCTAssertEqual(replaceCapture.replaceCompositionItemID, replaceItemID)
        XCTAssertNil(replaceCapture.validationError)
    }

    @MainActor
    func testCompositionAppIntentsMapAdvancedSettings() {
        let firstItemID = UUID()
        let secondItemID = UUID()
        let layoutIntent = SetCompositionLayoutIntent()
        layoutIntent.layout = .steps
        layoutIntent.axis = .vertical
        layoutIntent.stepNumbering = .lowercaseRoman
        layoutIntent.stepStartIndex = 3
        layoutIntent.stepShowsCaptions = false
        layoutIntent.stepConnector = .arrow

        XCTAssertEqual(
            layoutIntent.automationRequest().command,
            .composition(.setLayout(AutomationCompositionLayoutCommand(
                layout: .steps,
                axis: .vertical,
                stepNumberingStyle: .lowercaseRoman,
                stepStartIndex: 3,
                stepShowsCaptions: false,
                stepConnectorStyle: .arrow
            )))
        )

        let compareIntent = SetCompositionCompareModeIntent()
        compareIntent.mode = .changeHighlight
        compareIntent.firstItemID = firstItemID.uuidString
        compareIntent.secondItemID = secondItemID.uuidString
        compareIntent.axis = .horizontal
        compareIntent.highlightColor = "#FF2D55"
        compareIntent.highlightThreshold = 0.2
        compareIntent.differenceIntensity = 0.8
        compareIntent.primaryLabel = "Before"
        compareIntent.secondaryLabel = "After"

        XCTAssertEqual(
            compareIntent.automationRequest().command,
            .composition(.setCompareMode(AutomationCompositionCompareCommand(
                mode: .changeHighlight,
                firstItemID: firstItemID,
                secondItemID: secondItemID,
                axis: .horizontal,
                differenceIntensity: 0.8,
                changeHighlightColorHex: "#FF2D55",
                changeHighlightThreshold: 0.2,
                primaryLabel: "Before",
                secondaryLabel: "After"
            )))
        )

        let templateIntent = ApplyCompositionTemplateIntent()
        templateIntent.templateID = "builtin.numbered-steps"
        XCTAssertEqual(
            templateIntent.automationRequest().command,
            .composition(.applyTemplate(
                AutomationCompositionTemplateCommand(
                    id: "builtin.numbered-steps"
                )
            ))
        )

        let appendIntent = AddCaptureToCompositionIntent()
        appendIntent.source = .fullscreen
        appendIntent.display = .current
        appendIntent.appendAfterItemID = firstItemID.uuidString
        let appendRequest = appendIntent.automationRequest()
        XCTAssertEqual(appendRequest.captureDestination, .append)
        XCTAssertEqual(
            appendRequest.appendAfterCompositionItemID,
            firstItemID
        )
        guard case .capture(let appendCapture) = appendRequest.command,
              case .fullscreen(let appendTarget) = appendCapture.target else {
            return XCTFail("Expected dedicated append fullscreen capture.")
        }
        XCTAssertEqual(appendTarget.displayMode, .current)

        let replaceIntent = ReplaceCompositionItemIntent()
        replaceIntent.itemID = secondItemID.uuidString
        replaceIntent.source = .frontmostWindow
        let replaceRequest = replaceIntent.automationRequest()
        XCTAssertEqual(replaceRequest.captureDestination, .replace)
        XCTAssertEqual(replaceRequest.replaceCompositionItemID, secondItemID)
        XCTAssertEqual(
            replaceRequest.command,
            .capture(CaptureAutomationCommand(target: .frontmostWindow))
        )

        let exportIntent = ExportCompositionIntent()
        exportIntent.outputFile = "/tmp/composition.html"
        exportIntent.format = .html
        exportIntent.overwrite = true
        let exportRequest = exportIntent.automationRequest()
        XCTAssertEqual(
            exportRequest.command,
            .exportCurrent(ExportCurrentAutomationCommand(format: .html))
        )
        XCTAssertEqual(
            exportRequest.output,
            .saveFile(AutomationFileOutput(
                url: URL(fileURLWithPath: "/tmp/composition.html"),
                format: .html,
                overwrite: true
            ))
        )
    }

    @MainActor
    func testCaptureFullscreenAppIntentMapsFileOutputToAutomationSaveFile() {
        let intent = CaptureFullscreenIntent()
        let outputURL = URL(fileURLWithPath: "/Users/jmcasler/Downloads/snip.png")
        intent.display = .all
        intent.output = .file
        intent.outputFile = outputURL.path
        intent.format = .png
        intent.overwrite = true
        intent.privateCapture = true
        intent.delay = .immediate
        intent.cursor = .exclude
        intent.captureDestination = .append
        let appendAfterItemID = UUID()
        intent.appendAfterCompositionItemID = appendAfterItemID.uuidString

        let request = intent.automationRequest()

        XCTAssertEqual(request.source.kind, .appIntent)
        XCTAssertEqual(request.output, .saveFile(AutomationFileOutput(url: outputURL, format: .png, overwrite: true)))
        XCTAssertEqual(request.privacy.privateCapture, true)
        XCTAssertEqual(request.captureDestination, .append)
        XCTAssertEqual(request.appendAfterCompositionItemID, appendAfterItemID)
        XCTAssertFalse(request.requiresAppIntentForeground)
        guard case .capture(let command) = request.command,
              case .fullscreen(let target) = command.target else {
            return XCTFail("Expected fullscreen capture command.")
        }
        XCTAssertEqual(target.displayMode, .all)
        XCTAssertEqual(command.options.delay, .immediate)
        XCTAssertEqual(command.options.includesCursor, false)
    }

    func testAppIntentRequestFactoryKeepsValidationFailuresRepresentable() {
        let missingFileOutput = AutomationIntentRequestFactory.output(
            destination: .file,
            filePath: nil,
            format: .png,
            overwrite: false
        )
        let missingFileRequest = AutomationIntentRequestFactory.request(
            caller: "MissingFileTest",
            command: .capture(CaptureAutomationCommand(target: .fullscreen(FullscreenCaptureTarget()))),
            interactionPolicy: .promptIfNeeded,
            output: missingFileOutput
        )
        XCTAssertEqual(missingFileRequest.validationError?.code, .invalidRequest)

        let partialRegion = AutomationIntentRequestFactory.regionTarget(
            interactive: false,
            x: 10,
            y: 20,
            width: nil,
            height: 200
        )
        let partialRegionRequest = AutomationIntentRequestFactory.request(
            caller: "PartialRegionTest",
            command: .capture(CaptureAutomationCommand(target: partialRegion.target)),
            interactionPolicy: partialRegion.policy
        )
        XCTAssertEqual(partialRegionRequest.validationError?.code, .invalidRequest)

        let editableExport = AutomationIntentRequestFactory.request(
            caller: "EditableExportTest",
            command: .exportCurrent(ExportCurrentAutomationCommand(format: .sss)),
            interactionPolicy: .promptIfNeeded,
            output: .saveEditableDocument(AutomationFileOutput(url: URL(fileURLWithPath: "/tmp/current.sss"), format: .sss))
        )
        XCTAssertNil(editableExport.validationError)
    }

    func testCapturePresetEntityQueryUsesAutomationIntentClient() async throws {
        let presetID = UUID()
        let preset = AutomationPresetSummary(
            id: presetID,
            name: "Daily Clip",
            target: "fullscreen",
            targetLabel: "Fullscreen",
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2)
        )
        let client = AutomationIntentClient(
            performRequest: { request in
                .success(requestID: request.id, payload: AutomationPayload.none, outputs: [.init(kind: .none)])
            },
            capabilitiesRequest: { requestID in
                .success(requestID: requestID, payload: AutomationPayload.none, outputs: [.init(kind: .none)])
            },
            listCapturePresetsRequest: { requestID in
                .success(requestID: requestID, payload: .presets([preset]), outputs: [.init(kind: .none)])
            }
        )
        let query = CapturePresetQuery(client: client)

        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(suggested, [
            CapturePresetEntity(id: presetID, name: "Daily Clip", target: "fullscreen", targetLabel: "Screen")
        ])

        let resolved = try await query.entities(for: [presetID])
        XCTAssertEqual(resolved.map(\.id), [presetID])
    }

    func testAppIntentGuideResultUsesGuideCaptureLanguage() {
        let result = AutomationResultEnvelope.success(
            requestID: UUID(),
            payload: .guide(
                AutomationGuideSummary(
                    state: GuideCaptureState.recording.rawValue,
                    stepCount: 1,
                    source: "window",
                    sourceVideoEnabled: false
                )
            )
        )

        XCTAssertEqual(
            AutomationIntentResultFormatter.message(for: result),
            "Guide Capturing with 1 step."
        )
    }

    func testURLRouterParsesEveryV1RouteAndPreservesPasteboardImportRoute() async throws {
        assertRoute("\(AppImportURL.scheme)://v1/status") { XCTAssertEqual($0.command, .status) }
        assertRoute("\(AppImportURL.scheme)://v1/presets/run?id=00000000-0000-0000-0000-000000000001&output=editor") {
            guard case .runPreset(let command) = $0.command else {
                return XCTFail("Expected runPreset command.")
            }
            XCTAssertEqual(command.id?.uuidString, "00000000-0000-0000-0000-000000000001")
            XCTAssertEqual($0.output, .openEditor)
        }
        assertRoute("\(AppImportURL.scheme)://v1/presets/run?name=Daily%20Clip&output=clipboard") {
            guard case .runPreset(let command) = $0.command else {
                return XCTFail("Expected runPreset command.")
            }
            XCTAssertEqual(command.name, "Daily Clip")
            XCTAssertEqual($0.output, .copyRenderedImage)
        }
        assertRoute("\(AppImportURL.scheme)://v1/capture/fullscreen?display=current&output=clipboard") {
            guard case .capture(let command) = $0.command,
                  case .fullscreen(let target) = command.target else {
                return XCTFail("Expected fullscreen capture command.")
            }
            XCTAssertEqual(target.displayMode, .current)
            XCTAssertEqual($0.output, .copyRenderedImage)
        }
        let appendAfterItemID = UUID()
        assertRoute("\(AppImportURL.scheme)://v1/capture/fullscreen?output=editor&destination=append&after=\(appendAfterItemID.uuidString)&appearance=plain") {
            XCTAssertEqual($0.captureDestination, .append)
            XCTAssertEqual(
                $0.appendAfterCompositionItemID,
                appendAfterItemID
            )
            XCTAssertEqual($0.appearance, .plain)
            XCTAssertNil($0.validationError)
        }
        let replacementID = UUID()
        assertRoute("\(AppImportURL.scheme)://v1/capture/frontmost-window?output=editor&destination=replace&replaceItemID=\(replacementID.uuidString)&appearance=styled") {
            guard case .capture(let command) = $0.command else {
                return XCTFail("Expected capture command.")
            }
            XCTAssertEqual(command.target, .frontmostWindow)
            XCTAssertEqual($0.captureDestination, .replace)
            XCTAssertEqual($0.replaceCompositionItemID, replacementID)
            XCTAssertEqual($0.appearance, .styled)
        }
        assertRoute("\(AppImportURL.scheme)://v1/capture/frontmost-window?output=editor&destination=replace&item=\(replacementID.uuidString)") {
            XCTAssertEqual($0.captureDestination, .replace)
            XCTAssertEqual($0.replaceCompositionItemID, replacementID)
            XCTAssertNil($0.validationError)
        }
        assertRoute("\(AppImportURL.scheme)://v1/capture/region?rect=10,20,300,200&output=editor") {
            guard case .capture(let command) = $0.command,
                  case .region(let selector) = command.target else {
                return XCTFail("Expected region capture command.")
            }
            XCTAssertEqual(selector.rect, CGRect(x: 10, y: 20, width: 300, height: 200))
            XCTAssertEqual($0.output, .openEditor)
        }
        assertRoute("\(AppImportURL.scheme)://v1/capture/window?output=clipboard") {
            guard case .capture(let command) = $0.command else {
                return XCTFail("Expected capture command.")
            }
            XCTAssertEqual(command.target, .interactiveWindow)
            XCTAssertEqual($0.interactionPolicy, .requireUserSelection)
        }
        assertRoute("\(AppImportURL.scheme)://v1/repeat-last?output=editor") {
            XCTAssertEqual($0.command, .repeatLastCapture)
        }
        assertRoute("\(AppImportURL.scheme)://v1/composition/layout?layout=steps&axis=vertical&stepNumbering=uppercase-roman&stepStartIndex=3&stepCaptions=false&stepConnector=arrow") {
            XCTAssertEqual(
                $0.command,
                .composition(.setLayout(AutomationCompositionLayoutCommand(
                    layout: .steps,
                    axis: .vertical,
                    stepNumberingStyle: .uppercaseRoman,
                    stepStartIndex: 3,
                    stepShowsCaptions: false,
                    stepConnectorStyle: .arrow
                )))
            )
        }
        assertRoute("\(AppImportURL.scheme)://v1/composition/compare?mode=wipe&firstItemID=00000000-0000-0000-0000-000000000001&secondItemID=00000000-0000-0000-0000-000000000002&wipePosition=0.4") {
            XCTAssertEqual(
                $0.command,
                .composition(.setCompareMode(AutomationCompositionCompareCommand(
                    mode: .wipe,
                    firstItemID: UUID(uuidString: "00000000-0000-0000-0000-000000000001"),
                    secondItemID: UUID(uuidString: "00000000-0000-0000-0000-000000000002"),
                    wipePosition: 0.4
                )))
            )
        }
        assertRoute("\(AppImportURL.scheme)://v1/composition/template?id=builtin.numbered-steps") {
            XCTAssertEqual(
                $0.command,
                .composition(.applyTemplate(
                    AutomationCompositionTemplateCommand(
                        id: "builtin.numbered-steps"
                    )
                ))
            )
        }
        assertRoute("\(AppImportURL.scheme)://v1/export/current?format=html&output=file&outputPath=/tmp/comparison.html&overwrite=true&appearance=styled") {
            XCTAssertEqual($0.command, .exportCurrent(ExportCurrentAutomationCommand(format: .html)))
            XCTAssertEqual(
                $0.output,
                .saveFile(AutomationFileOutput(
                    url: URL(fileURLWithPath: "/tmp/comparison.html"),
                    format: .html,
                    overwrite: true
                ))
            )
            XCTAssertEqual($0.appearance, .styled)
        }
        for unsupportedFileOutputURL in [
            "\(AppImportURL.scheme)://v1/presets/run?name=Daily&output=file&outputPath=/tmp/preset.png&format=png",
            "\(AppImportURL.scheme)://v1/capture/fullscreen?output=file&outputPath=/tmp/fullscreen.png&format=png",
            "\(AppImportURL.scheme)://v1/repeat-last?output=file&outputPath=/tmp/repeat.png&format=png",
        ] {
            XCTAssertNil(
                AutomationURLRouter.request(
                    from: try XCTUnwrap(
                        URL(string: unsupportedFileOutputURL)
                    )
                ),
                "Only /v1/export/current may use URL-scheme file output."
            )
        }
        XCTAssertNil(
            AutomationURLRouter.request(
                from: try XCTUnwrap(URL(
                    string: "\(AppImportURL.scheme)://v1/capture/fullscreen?destination=append&after=not-a-uuid"
                ))
            )
        )
        for malformedURL in [
            "\(AppImportURL.scheme)://v1/capture/fullscreen?display=bogus",
            "\(AppImportURL.scheme)://v1/capture/region?rect=10,20,bad,200",
            "\(AppImportURL.scheme)://v1/capture/fullscreen?output=bogus",
            "\(AppImportURL.scheme)://v1/composition/template",
        ] {
            XCTAssertNil(
                AutomationURLRouter.request(
                    from: try XCTUnwrap(URL(string: malformedURL))
                ),
                malformedURL
            )
        }
        let invalidAfterDestination = try XCTUnwrap(
            AutomationURLRouter.request(
                from: try XCTUnwrap(URL(
                    string: "\(AppImportURL.scheme)://v1/capture/fullscreen?destination=new&after=\(appendAfterItemID.uuidString)"
                ))
            )
        )
        XCTAssertEqual(
            invalidAfterDestination.validationError?.code,
            .invalidRequest
        )

        let pasteboardURL = try XCTUnwrap(URL(string: "\(AppImportURL.scheme)://import-pasteboard?name=com.apple.pasteboard.general&source=Share"))
        let pasteboardName = await MainActor.run {
            AppImportURL.pasteboardImportRequest(from: pasteboardURL)?.pasteboardName
        }
        XCTAssertEqual(pasteboardName, "com.apple.pasteboard.general")
        XCTAssertNil(AutomationURLRouter.request(from: pasteboardURL))
    }

    func testCLIParserAcceptsDocumentedCommandShapes() throws {
        let sampleCommands: [[String]] = [
            ["--json", "status"],
            ["presets", "list"],
            ["presets", "run", "--id", "00000000-0000-0000-0000-000000000001", "--open-editor"],
            ["presets", "run", "--name", "Daily Clip", "--copy"],
            ["presets", "run", "--id", "00000000-0000-0000-0000-000000000001", "--output", "/tmp/capture.png", "--format", "png", "--overwrite"],
            ["capture", "fullscreen", "--display", "current", "--copy"],
            ["capture", "fullscreen", "--output", "/tmp/fullscreen.png", "--format", "png", "--overwrite"],
            ["capture", "frontmost-window", "--open-editor"],
            ["capture", "region", "--rect", "10,20,300,200", "--open-editor"],
            ["capture", "region", "--rect", "10,20,300,200", "--output", "/tmp/region.png", "--format", "png", "--overwrite"],
            ["capture", "region", "--interactive", "--open-editor"],
            ["capture", "window", "--interactive", "--copy"],
            ["guide", "start", "--target", "window"],
            ["guide", "start", "--target", "app", "--private"],
            ["guide", "start", "--target", "region"],
            ["guide", "start", "--target", "display"],
            ["guide", "pause"],
            ["guide", "resume"],
            ["guide", "add-step"],
            ["guide", "stop"],
            ["guide", "export", "--format", "pdf"],
            ["guide", "export", "--format", "gif"],
            ["guide", "export", "--format", "apng"],
            ["guide", "export", "--format", "mp4-full"],
            ["guide", "export", "--format", "mp4-highlights"],
            ["guide", "export", "--format", "mp4-slideshow"],
            ["guide", "export", "--format", "images"],
            ["guide", "export", "--format", "zip"],
            ["repeat-last", "--json", "--open-editor"],
            ["export", "current", "--output", "/tmp/current.png", "--format", "png", "--overwrite"],
            ["capture", "fullscreen", "--private", "--output", "/tmp/private.png", "--format", "png", "--overwrite"],
            ["open", "--file", "/tmp/document.sss", "--output", "/tmp/document.png", "--format", "png", "--overwrite"],
            ["capture", "fullscreen", "--destination", "append", "--after-item-id", "00000000-0000-0000-0000-000000000001", "--appearance", "plain", "--open-editor"],
            ["capture", "frontmost-window", "--destination", "replace", "--replace-item-id", "00000000-0000-0000-0000-000000000001", "--open-editor"],
            ["composition", "layout", "--layout", "steps", "--axis", "vertical"],
            ["composition", "layout", "--layout", "grid", "--grid-columns", "3", "--target-aspect-ratio", "1.777"],
            ["composition", "layout", "--layout", "freeform", "--freeform-width", "1600", "--freeform-height", "900"],
            ["composition", "layout", "--layout", "steps", "--step-numbering", "lowercase-roman", "--step-start-index", "3", "--step-captions", "false", "--step-connector", "arrow"],
            ["composition", "compare", "--mode", "wipe", "--first-item-id", "00000000-0000-0000-0000-000000000001", "--second-item-id", "00000000-0000-0000-0000-000000000002", "--wipe-position", "0.4"],
            ["composition", "compare", "--mode", "change-highlight", "--highlight-color", "#FF2D55", "--highlight-threshold", "0.2"],
            ["composition", "compare", "--mode", "difference", "--difference-intensity", "0.8", "--primary-label", "Before", "--secondary-label", "After"],
            ["composition", "template", "--id", "builtin.numbered-steps"],
            ["composition", "template", "--name", "Numbered Steps"],
            ["export", "current", "--output", "/tmp/comparison.html", "--format", "html", "--appearance", "styled", "--overwrite"]
        ]

        for arguments in sampleCommands {
            let result = AutomationCLIParser.parse(arguments)
            XCTAssertEqual(result.exitCode, 0, arguments.joined(separator: " "))
            XCTAssertNotNil(result.request, arguments.joined(separator: " "))
        }

        for arguments in [
            ["capture", "fullscreen", "--destination", "append", "--after-item-id", "not-a-uuid"],
            ["capture", "fullscreen", "--destination", "append", "--after-item-id"],
            ["capture", "fullscreen", "--destination", "new", "--after-item-id", "00000000-0000-0000-0000-000000000001"],
            ["capture", "fullscreen", "--display", "bogus"],
            ["capture", "fullscreen", "--format", "bogus", "--output", "/tmp/bad"],
            ["composition", "layout", "--layout", "freeform", "--freeform-width", "nan", "--freeform-height", "900"],
            ["composition", "template", "--id"],
        ] {
            let result = AutomationCLIParser.parse(arguments)
            XCTAssertEqual(result.exitCode, 64)
            XCTAssertNil(result.request)
        }
    }

    func testBundledCLIImplementsDocumentedGuideAndCompositionCommands() throws {
        let text = try String(
            contentsOf: repoRoot().appendingPathComponent("SnipSnipSnipCLI/main.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(text.contains("execute command line argumentsJSON"))
        XCTAssertTrue(text.contains("JSONSerialization.data(withJSONObject: arguments)"))
        XCTAssertFalse(text.contains("struct ArgumentCursor"))

        let bridge = try String(
            contentsOf: repoRoot().appendingPathComponent(
                "SnipSnipSnip/Automation/AutomationAppleScriptCommands.swift"
            ),
            encoding: .utf8
        )
        XCTAssertTrue(bridge.contains("suspendExecution()"))
        XCTAssertTrue(bridge.contains("resumeExecution("))
        XCTAssertFalse(bridge.contains("performOrEnqueue"))
    }

    func testBundledCLIMapsOutputFailuresToTheDocumentedExitCode() {
        func failureEnvelope(_ code: String) -> String {
            """
            {"status":"failed","error":{"code":"\(code)"}}
            """
        }

        for code in [
            "unsupportedOutput",
            "outputFailed",
            "unsupportedComparisonOutput",
            "oversizedOutput",
        ] {
            XCTAssertEqual(
                CLIExitCodeMapper.exitCode(
                    for: failureEnvelope(code)
                ),
                74,
                code
            )
        }

        XCTAssertEqual(
            CLIExitCodeMapper.exitCode(
                for: failureEnvelope("invalidRequest")
            ),
            64
        )
        XCTAssertEqual(
            CLIExitCodeMapper.exitCode(
                for: failureEnvelope("unknownFutureFailure")
            ),
            70
        )
        XCTAssertEqual(
            CLIExitCodeMapper.exitCode(for: #"{"status":"succeeded"}"#),
            0
        )
    }

    func testBundledCLIHasSandboxedAccessToTheAppsAutomationCommands() throws {
        let scriptingDefinition = try String(
            contentsOf: repoRoot().appendingPathComponent("SnipSnipSnip/Automation/SnipSnipSnipAutomation.sdef"),
            encoding: .utf8
        )
        let entitlements = try String(
            contentsOf: repoRoot().appendingPathComponent("SnipSnipSnipCLI/SnipSnipSnipCLI.entitlements"),
            encoding: .utf8
        )
        let info = try String(
            contentsOf: repoRoot().appendingPathComponent("SnipSnipSnipCLI/Info.plist"),
            encoding: .utf8
        )

        XCTAssertEqual(
            scriptingDefinition.components(separatedBy: "com.oontz.SnipSnipSnip.automation").count - 1,
            15,
            "Every exposed command must belong to the CLI's narrow scripting access group."
        )
        XCTAssertTrue(entitlements.contains("com.apple.security.scripting-targets"))
        XCTAssertTrue(entitlements.contains("com.oontz.SnipSnipSnip.automation"))
        XCTAssertTrue(info.contains("NSAppleEventsUsageDescription"))
    }

    func testScriptingDictionaryContainsDocumentedCommands() throws {
        let text = try String(
            contentsOf: repoRoot().appendingPathComponent("SnipSnipSnip/Automation/SnipSnipSnipAutomation.sdef"),
            encoding: .utf8
        )
        let commands = [
            "automation status",
            "list capture presets",
            "run capture preset",
            "capture fullscreen",
            "capture frontmost window",
            "capture region",
            "capture window",
            "repeat last capture",
            "open snip document",
            "export current screenshot",
            "set composition layout",
            "set composition compare mode",
            "apply composition template",
            "guide"
        ]

        for command in commands {
            XCTAssertTrue(text.contains("command name=\"\(command)\""), command)
        }
        XCTAssertEqual(
            text.components(separatedBy: "parameter name=\"afterItemID\"").count - 1,
            6,
            "Every capture-producing AppleScript command must expose append insertion targeting."
        )
        XCTAssertEqual(
            text.components(
                separatedBy:
                    "description=\"png, jpeg, pdf, sss, gif, apng, mp4, or html.\""
            ).count - 1,
            8,
            "Every AppleScript command that accepts editable output must advertise the sss format."
        )
        XCTAssertEqual(
            text.components(
                separatedBy:
                    "description=\"POSIX output path for rendered file or .sss package.\""
            ).count - 1,
            8,
            "Editable AppleScript output paths must be described as .sss-capable."
        )
    }

    func testAutomationDocsMentionSampleMaintenanceRequirement() throws {
        let plan = try String(contentsOf: repoRoot().appendingPathComponent("Docs/AutomationServicePlan.md"), encoding: .utf8)
        let readme = try String(contentsOf: repoRoot().appendingPathComponent("Docs/Automation/README.md"), encoding: .utf8)
        let samplesReadme = try String(contentsOf: repoRoot().appendingPathComponent("Docs/Automation/SampleScripts/README.md"), encoding: .utf8)

        for text in [plan, readme, samplesReadme] {
            XCTAssertTrue(text.localizedCaseInsensitiveContains("sample"))
            XCTAssertTrue(text.localizedCaseInsensitiveContains("maintain"))
        }
        XCTAssertTrue(plan.localizedCaseInsensitiveContains("App Intents"))
        XCTAssertTrue(readme.localizedCaseInsensitiveContains("App Intents"))
        XCTAssertTrue(readme.contains("\"supportsAppIntents\": true"))
        XCTAssertTrue(readme.contains("\"supportsComposition\": true"))
    }

    func testAutomationSampleFilenamesKeepProcedureParity() throws {
        let scriptsRoot = repoRoot().appendingPathComponent("Docs/Automation/SampleScripts")
        let cliBasenames = try sampleBasenames(in: scriptsRoot.appendingPathComponent("cli"), extension: "sh")
        let appleScriptBasenames = try sampleBasenames(in: scriptsRoot.appendingPathComponent("applescript"), extension: "applescript")
        let urlBasenames = try sampleBasenames(in: scriptsRoot.appendingPathComponent("url"), extension: "sh")

        XCTAssertEqual(cliBasenames, appleScriptBasenames)
        XCTAssertEqual(urlBasenames, [
            "01-status",
            "03-run-preset-by-id-to-editor",
            "04-run-preset-by-name-to-clipboard",
            "06-capture-fullscreen-to-clipboard",
            "08-capture-frontmost-window-to-editor",
            "09-capture-fixed-region-to-editor",
            "11-capture-interactive-region-to-editor",
            "12-capture-interactive-window-to-clipboard",
            "13-repeat-last-to-editor",
            "17-start-guide-window",
            "18-pause-guide",
            "19-resume-guide",
            "20-add-guide-step",
            "21-stop-guide",
            "22-export-guide-pdf",
            "23-append-fullscreen-to-composition",
            "24-set-composition-layout-steps",
            "25-set-composition-compare-wipe",
            "26-export-current-html",
            "27-replace-frontmost-window-in-composition",
            "28-apply-composition-template"
        ])
        XCTAssertTrue(urlBasenames.isSubset(of: cliBasenames))
    }

    private func assertRoute(
        _ string: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        assertions: (AutomationRequest) -> Void
    ) {
        guard let url = URL(string: string),
              let request = AutomationURLRouter.request(from: url) else {
            return XCTFail("Expected route to parse: \(string)", file: file, line: line)
        }

        assertions(request)
    }

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func sampleBasenames(in directory: URL, extension fileExtension: String) throws -> Set<String> {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        return Set(
            urls
                .filter { $0.pathExtension == fileExtension }
                .map { $0.deletingPathExtension().lastPathComponent }
        )
    }
}

@MainActor
private final class AwaitingAutomationService: AutomationService {
    let result: AutomationResultEnvelope
    let completionURL: URL?
    private(set) var didComplete = false

    init(
        result: AutomationResultEnvelope,
        completionURL: URL? = nil
    ) {
        self.result = result
        self.completionURL = completionURL
    }

    func perform(
        _ request: AutomationRequest
    ) async -> AutomationResultEnvelope {
        await Task.yield()
        if let completionURL {
            try? Data("complete".utf8).write(
                to: completionURL,
                options: .atomic
            )
        }
        didComplete = true
        return result
    }

    func capabilities(
        requestID: UUID
    ) async -> AutomationResultEnvelope {
        result
    }

    func listCapturePresets(
        requestID: UUID
    ) async -> AutomationResultEnvelope {
        result
    }
}
