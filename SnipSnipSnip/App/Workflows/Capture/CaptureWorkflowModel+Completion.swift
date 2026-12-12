import AppKit
import Foundation

@MainActor
extension CaptureWorkflowModel {
    var windowUIMapEnabled: Bool {
        dependencies.capabilities.isEnabled(.uiMap) && uiMapEnabled
    }

    func currentCaptureRunOptions() -> CaptureRunOptions {
        captureRunOptions(for: activeCaptureContext)
    }

    func captureRunOptions(
        for captureContext: CaptureCompletionContext
    ) -> CaptureRunOptions {
        let base = captureContext.workflowPreset?.options ?? CaptureRunOptions(
            captureDelay: captureDelay,
            includesCursor: screenshotIncludesCursor,
            fullscreenDisplayMode: screenshotFullscreenDisplayMode,
            selectedFullscreenDisplayID: selectedScreenshotFullscreenDisplayID,
            regionPreferences: regionCapturePreferences,
            windowUIMapEnabled: windowUIMapEnabled
        )
        return captureContext.oneShotOptions?.applying(to: base)
            ?? base
    }

    func uiMapCaptureEligibility(for capture: CapturedScreenshot) -> UIMapCaptureEligibility {
        uiMapCaptureEligibility(for: capture, userEnabled: uiMapEnabled)
    }

    func uiMapCaptureEligibility(for capture: CapturedScreenshot, userEnabled: Bool) -> UIMapCaptureEligibility {
        UIMapCaptureEligibility(
            featureFlagEnabled: dependencies.capabilities.isEnabled(.uiMap),
            userEnabled: userEnabled,
            captureKind: capture.kind,
            hasSourceWindowIdentity: capture.sourceWindowIdentity != nil,
            hasAccessibility: dependencies.permissions.permissionStatus.hasAccessibility
        )
    }

    func completeCapture(
        _ capture: CapturedScreenshot,
        request: LastCaptureRequest,
        isPrivateCapture: Bool,
        cursorCaptureGlobalLocation: CGPoint? = nil,
        shouldAttemptUIMapCapture: Bool = true,
        runOptions: CaptureRunOptions? = nil,
        completionContext: CaptureCompletionContext? = nil,
        allowsCapturePreview: Bool = true,
        onInstalled: @escaping () -> Void = {},
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) throws {
        guard let outputSink else {
            throw CaptureWorkflowCompletionError.missingCoordinator
        }

        let captureContext = completionContext ?? activeCaptureContext
        let resolvedRunOptions = runOptions ?? captureRunOptions(for: captureContext)
        let contentDiagnostics = CaptureContentDiagnostics(
            isPrivateCapture: isPrivateCapture
        )
        contentDiagnostics.notice(
            category: "UIMapCapture",
            "[UIMap] CaptureWorkflow capture decision featureFlag=\(dependencies.capabilities.isEnabled(.uiMap)) userEnabled=\(resolvedRunOptions.windowUIMapEnabled) kind='\(capture.kind.rawValue)' hasWindowIdentity=\(capture.sourceWindowIdentity != nil) shouldCapture=\(uiMapCaptureEligibility(for: capture, userEnabled: resolvedRunOptions.windowUIMapEnabled).shouldCapture) hasAccessibility=\(dependencies.permissions.permissionStatus.hasAccessibility) existingUIMap=\(capture.uiMap != nil) sourceName='\(capture.sourceName)'"
        )
        let uiMapEligibility = uiMapCaptureEligibility(for: capture, userEnabled: resolvedRunOptions.windowUIMapEnabled)
        let shouldProcessUIMap = shouldAttemptUIMapCapture
            && capture.uiMap == nil
            && uiMapEligibility.shouldCapture
        let cursorAwareCapture = capture.attachingCursorOverlay(currentCursorOverlay(
            for: capture,
            cursorCaptureGlobalLocation: cursorCaptureGlobalLocation,
            includesCursor: resolvedRunOptions.includesCursor
        ))
        resetPreparedCaptureContext(ifMatching: captureContext)
        let result = CaptureWorkflowResult(
            capture: cursorAwareCapture,
            uiMapSourceCapture: capture,
            request: request,
            runOptions: resolvedRunOptions,
            isPrivateCapture: isPrivateCapture,
            checkpointLabel: "Capture",
            shouldAttemptUIMapCapture: shouldAttemptUIMapCapture,
            shouldProcessUIMap: shouldProcessUIMap,
            uiMapSkipReason: uiMapEligibility.skipReason,
            workflowPreset: captureContext.workflowPreset,
            intent: captureContext.intent,
            completionRole: captureContext.role,
            allowsCapturePreview: allowsCapturePreview && captureContext.allowsCapturePreview,
            automationRequest: captureContext.automationRequest,
            automationInteractionPolicy: captureContext.automationInteractionPolicy
        )
        deliverCapture(result, to: outputSink, completion: completion) {
            AppAccessibility.announce("Capture complete. \(Int(capture.pixelSize.width)) by \(Int(capture.pixelSize.height)) pixels.")
            onInstalled()
        }
    }

    func completeScreenInspectorSnip(_ sample: ScreenInspectorSample) {
        let captureContext =
            screenInspectorCaptureContext ?? .standalone
        guard let outputSink else {
            resetPreparedCaptureContext(ifMatching: captureContext)
            dependencies.lifecycle.presentError("Document workflow is not available.")
            dependencies.lifecycle.requestMainWindowPresentation()
            return
        }

        let isPrivateCapture =
            captureContext.oneShotOptions?.privateCapture
            ?? privateCaptureEnabled
        let capture = CapturedScreenshot(
            image: sample.image,
            kind: .region,
            sourceName: "Screen Inspector",
            sourceRect: sample.sourceRect,
            capturedAt: dependencies.systemServices.clock.now()
        )

        let baseRunOptions = CaptureRunOptions(
            captureDelay: .immediate,
            includesCursor: false,
            fullscreenDisplayMode: screenshotFullscreenDisplayMode,
            selectedFullscreenDisplayID: selectedScreenshotFullscreenDisplayID,
            regionPreferences: regionCapturePreferences,
            windowUIMapEnabled: windowUIMapEnabled
        )
        let runOptions = captureContext.oneShotOptions?
            .applying(to: baseRunOptions) ?? baseRunOptions
        resetPreparedCaptureContext(ifMatching: captureContext)
        let result = CaptureWorkflowResult(
            capture: capture,
            uiMapSourceCapture: capture,
            request: .region(sample.sourceRect),
            runOptions: runOptions,
            isPrivateCapture: isPrivateCapture,
            checkpointLabel: "Screen Inspector",
            shouldAttemptUIMapCapture: false,
            shouldProcessUIMap: false,
            uiMapSkipReason: nil,
            workflowPreset: nil,
            intent: captureContext.intent,
            completionRole: captureContext.role
        )
        deliverCapture(result, to: outputSink) { [self] in
            if captureContext.persistentSurfaceSessionID != nil {
                if let continuation = persistentSurfaceContinuationContext(
                    after: captureContext
                ) {
                    screenInspectorCaptureContext = continuation
                } else {
                    screenInspectorCaptureContext = nil
                    outputSink.handle(.closeScreenInspector)
                }
            }
            AppAccessibility.announce("Screen Inspector capture complete.")
        }
    }

    private func deliverCapture(
        _ result: CaptureWorkflowResult, to sink: any WorkflowOutputSink,
        completion: ((Result<Void, Error>) -> Void)? = nil, onInstalled: @escaping () -> Void
    ) {
        guard let documents else {
            let error = CaptureWorkflowCompletionError.missingCoordinator
            if let completion { completion(.failure(error)) }
            else { dependencies.lifecycle.presentError(error.localizedDescription) }
            return
        }
        documents.prepareForScreenshotInstallation(result) { [self] decision in
            switch decision {
            case .success:
                sink.handle(.captureCompleted(result))
                onInstalled()
            case .failure(let error):
                if completion == nil, !(error is CancellationError) {
                    dependencies.lifecycle.presentError(error.localizedDescription)
                }
            }
            completion?(decision)
        }
    }

    private func currentCursorOverlay(
        for capture: CapturedScreenshot,
        cursorCaptureGlobalLocation: CGPoint? = nil,
        includesCursor: Bool
    ) -> CapturedCursorOverlay? {
        guard includesCursor, capture.kind != .scrolling else {
            return nil
        }

        guard capture.kind != .connectedDevice else {
            return nil
        }

        let cursor = NSCursor.current
        let resolvedCaptureCursorLocation = cursorCaptureGlobalLocation
            ?? CursorCaptureGeometry.captureGlobalPoint(
                fromAppKitGlobalPoint: dependencies.systemServices.mouse.appKitGlobalLocation
            )
        let cursorImage = cursor.image
        var proposedRect = CGRect(origin: .zero, size: cursorImage.size)
        guard let image = cursorImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil),
              let captureCursorLocation = resolvedCaptureCursorLocation,
              let rect = CursorCaptureGeometry.overlayRect(
                  cursorCaptureGlobalLocation: captureCursorLocation,
                  cursorHotSpot: cursor.hotSpot,
                  cursorSize: cursorImage.size,
                  captureSourceRect: capture.sourceRect,
                  capturePixelSize: capture.pixelSize
              ) else {
            return nil
        }

        return CapturedCursorOverlay(image: image, rect: rect)
    }

    func recordCompletedCapture(request: LastCaptureRequest, runOptions: CaptureRunOptions) {
        lastCaptureRequest = request
        lastCaptureRunOptions = runOptions
    }

    func scheduleUIMapCapture(
        for controller: EditorController,
        capture: CapturedScreenshot,
        compositionAssetID: UUID? = nil,
        isPrivateCapture: Bool
    ) {
        let service = uiMapCaptureService
        let controllerID = ObjectIdentifier(controller)
        let contentDiagnostics = CaptureContentDiagnostics(
            isPrivateCapture: isPrivateCapture
        )

        Task { @MainActor [weak self] in
            let uiMap = await Task.detached(priority: .userInitiated) {
                await service.captureUIMap(
                    for: capture,
                    isPrivateCapture: isPrivateCapture
                )
            }.value

            guard let self,
                  let activeController = self.documents?.activeCaptureEditorController,
                  ObjectIdentifier(activeController) == controllerID else {
                return
            }

            if let compositionAssetID {
                activeController.attachUIMap(uiMap, toCompositionAsset: compositionAssetID)
                activeController.finishUIMapProcessing(with: nil)
            } else {
                activeController.finishUIMapProcessing(with: uiMap)
            }

            if let uiMap {
                contentDiagnostics.notice(
                    category: "UIMapCapture",
                    "[UIMap] CaptureWorkflow attached UI Map asynchronously flattenedElements=\(uiMap.elementCount)"
                )
            } else {
                contentDiagnostics.notice(
                    category: "UIMapCapture",
                    "[UIMap] CaptureWorkflow async UI Map service returned nil"
                )
                activeController.showNotice(uiMapCaptureUnavailableNotice(for: capture))
            }
        }
    }

    func noticeSkippedUIMapCapture(
        reason: String?,
        isPrivateCapture: Bool
    ) {
        CaptureContentDiagnostics(isPrivateCapture: isPrivateCapture).notice(
            category: "UIMapCapture",
            "[UIMap] CaptureWorkflow skipped capture: \(reason ?? "screenshot already has UI Map metadata or capture disabled for this workflow")"
        )
    }

    private func uiMapCaptureUnavailableNotice(for capture: CapturedScreenshot) -> String {
        dependencies.permissions.refreshPermissions()

        guard capture.kind == .window else {
            return "UI Map is available for Window captures only."
        }

        guard dependencies.permissions.permissionStatus.hasAccessibility else {
            return "UI Map was not captured. Allow Accessibility access, then capture the window again."
        }

        return "No UI Map metadata was available for this window."
    }
}

enum CaptureWorkflowCompletionError: LocalizedError {
    case missingCoordinator

    var errorDescription: String? {
        switch self {
        case .missingCoordinator:
            "Capture workflow is not connected to the workflow coordinator."
        }
    }
}
