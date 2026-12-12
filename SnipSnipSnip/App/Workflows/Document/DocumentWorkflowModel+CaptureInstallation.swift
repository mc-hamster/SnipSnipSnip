import Foundation

extension DocumentWorkflowModel {
    @discardableResult
    func installCapturedScreenshot(
        _ result: CaptureWorkflowResult
    ) -> CaptureInstallationResult {
        let installation = installScreenshot(result)
        if !result.isPrivateCapture, result.automationInteractionPolicy == nil,
           installation.controller?.isPrivateDocument == false {
            appReview?.recordCapture(at: result.capture.capturedAt)
        }
        return installation
    }

    /// The capture, including any deferred output, waits for a durable checkpoint or the user's decision.
    func prepareForScreenshotInstallation(_ result: CaptureWorkflowResult, completion: @escaping (Result<Void, Error>) -> Void) {
        guard pendingEditorAction == nil, !isShowingUnsavedChangesPrompt else {
            completion(.failure(AutomationExecutionError(code: .busy, message: "Finish the current document confirmation first.")))
            return
        }
        let replacesDocument = result.intent == .newDocument || (result.isPrivateCapture && compositionTarget(for: result.intent) == nil)
        guard replacesDocument else { completion(.success(())); return }
        editorController?.commitPendingTextEdits()
        updateDocumentChangeTracking()
        guard hasUnsavedChanges else { completion(.success(())); return }

        if let controller = editorController, !controller.isPrivateDocument {
            Task { @MainActor in
                guard let retained = await keepScreenshotInRecents(controller),
                      editorController === controller,
                      retained == AutosaveState(controller: controller, documentURL: currentDocumentURL) else {
                    completion(.failure(AutomationExecutionError(code: .outputFailed, message: "The current screenshot could not be kept in Recent Snips.")))
                    return
                }
                completion(.success(()))
            }
            return
        }
        guard result.automationInteractionPolicy != .never else {
            completion(.failure(AutomationExecutionError(code: .confirmationRequired, message: "Save or discard the current document before capturing a new screenshot unattended.")))
            return
        }
        let previousScreenshot = editorController
        let previousVideo = videoEditorController
        let previousGuide = guideEditorController
        pendingEditorAction = { [weak self] in
            guard let self else { completion(.failure(CancellationError())); return }
            self.updateDocumentChangeTracking()
            let sameDocument = self.editorController === previousScreenshot && self.videoEditorController === previousVideo
                && self.guideEditorController === previousGuide
            let empty = self.editorController == nil && self.videoEditorController == nil && self.guideEditorController == nil
            guard (sameDocument || empty), !self.hasUnsavedChanges else {
                completion(.failure(AutomationExecutionError(code: .busy, message: "The current document changed while the capture was pending.")))
                return
            }
            completion(.success(()))
        }
        pendingEditorCancellation = { completion(.failure(CancellationError())) }
        isShowingUnsavedChangesPrompt = true
        requestMainWindowPresentation()
    }

    private func compositionTarget(for intent: CaptureIntent) -> EditorController? {
        let generation: UUID
        let target: UUID?
        switch intent {
        case .newDocument: return nil
        case let .append(id, after): (generation, target) = (id, after)
        case let .replace(id, item): (generation, target) = (id, item)
        }
        guard let controller = editorController, controller.documentGenerationID == generation else { return nil }
        if let target, controller.snapshot.composition?.items.contains(where: { $0.id == target }) != true { return nil }
        return controller
    }

    private func installScreenshot(_ result: CaptureWorkflowResult) -> CaptureInstallationResult {
        switch result.intent {
        case .newDocument:
            return .newDocument(installNewCapturedScreenshot(result))
        case let .append(_, afterItemID):
            guard let controller = compositionTarget(for: result.intent) else {
                return handleStaleCompositionCapture(result)
            }
            return appendCapturedScreenshot(
                result,
                to: controller,
                afterItemID: afterItemID
            )
        case let .replace(_, itemID):
            guard let controller = compositionTarget(for: result.intent) else {
                return handleStaleCompositionCapture(result)
            }
            return replaceCapturedScreenshot(
                result,
                in: controller,
                itemID: itemID
            )
        }
    }

    private func appendCapturedScreenshot(
        _ result: CaptureWorkflowResult,
        to controller: EditorController,
        afterItemID: UUID?
    ) -> CaptureInstallationResult {
        controller.beginCoalescedEditorGesture()
        do {
            let insertion = try controller.appendCaptureToComposition(
                result.capture,
                isPrivate: result.isPrivateCapture,
                afterItemID: afterItemID
            )
            applyCaptureCompletionRole(
                result.completionRole,
                afterAppendingTo: controller
            )
            controller.endCoalescedEditorGesture()
            routeToFocusedContentWorkspace(
                for: result.completionRole,
                in: controller
            )
            finishCompositionCaptureInstallation(
                result,
                in: controller
            )
            return CaptureInstallationResult(
                controller: controller,
                disposition: .appended,
                itemID: insertion.itemID,
                assetID: insertion.assetID
            )
        } catch {
            controller.cancelCoalescedEditorGesture()
            return failedCaptureInstallation(error)
        }
    }

    private func replaceCapturedScreenshot(
        _ result: CaptureWorkflowResult,
        in controller: EditorController,
        itemID: UUID
    ) -> CaptureInstallationResult {
        do {
            let insertion = try controller.replaceCompositionItem(
                itemID: itemID,
                with: result.capture,
                isPrivate: result.isPrivateCapture
            )
            finishCompositionCaptureInstallation(
                result,
                in: controller
            )
            return CaptureInstallationResult(
                controller: controller,
                disposition: .replaced,
                itemID: insertion.itemID,
                assetID: insertion.assetID
            )
        } catch {
            return failedCaptureInstallation(error)
        }
    }

    private func finishCompositionCaptureInstallation(
        _ result: CaptureWorkflowResult,
        in controller: EditorController
    ) {
        if result.shouldProcessUIMap {
            controller.beginUIMapProcessing()
        }
        if result.isPrivateCapture {
            excludeCurrentPrivateDocumentFromRecoveryAndHistory()
        }
        updateDocumentChangeTracking()
    }

    private func installNewCapturedScreenshot(
        _ result: CaptureWorkflowResult,
        completionRole: CaptureCompletionRole? = nil
    ) -> EditorController {
        if let current = editorController,
           !hasUnsavedChanges || lastAutosavedState != AutosaveState(controller: current, documentURL: currentDocumentURL) {
            shelveCurrentDocumentForRecents()
        }
        let workflow = captureWorkflowConfiguration(
            for: completionRole ?? result.completionRole
        )
        let controller = EditorController(
            capture: result.capture,
            capabilities: capabilities,
            uiMapOverlayOptions: uiMapPinnedOverlayDefaults,
            isPrivateDocument: result.isPrivateCapture,
            documentPurpose: workflow.purpose,
            workflowResumeState: workflow.resumeState
        )
        routeToFocusedContentWorkspace(
            for: completionRole ?? result.completionRole,
            in: controller
        )
        if result.shouldProcessUIMap {
            controller.beginUIMapProcessing()
        }
        installEditorController(
            controller,
            documentURL: nil,
            savedSession: nil,
            shouldCreateRecoverySession: !result.isPrivateCapture,
            initialCheckpointLabel:
                result.isPrivateCapture ? nil : result.checkpointLabel
        )
        return controller
    }

    private func handleStaleCompositionCapture(
        _ result: CaptureWorkflowResult
    ) -> CaptureInstallationResult {
        if result.isPrivateCapture {
            let controller = installNewCapturedScreenshot(
                result,
                completionRole: .standalone
            )
            controller.showNotice(
                "The original composition changed, so the private capture opened in a separate editor."
            )
            return .newDocument(controller)
        }

        do {
            let detachedController = EditorController(
                capture: result.capture,
                capabilities: capabilities,
                uiMapOverlayOptions: uiMapPinnedOverlayDefaults,
                documentPurpose: .screenshot,
                workflowResumeState: ScreenshotWorkflowResumeState(
                    stage: .editing
                )
            )
            let preview = try detachedController.exportedImage(
                appearance: .plain
            )
            let sessionID = try recoveryStore.createSession(
                title: result.capture.sourceName,
                sourceDocumentURL: nil
            )
            try recoveryStore.saveCheckpoint(
                sessionID: sessionID,
                title: result.capture.sourceName,
                sourceDocumentURL: nil,
                label: "Recent Snip",
                document: detachedController.editableDocument,
                previewImage: preview,
                pendingRecovery: true,
                hasUnsavedChanges: true,
                includeUIMapSearchText: windowUIMapEnabled
            )
            refreshRecoveryPresentationState()
            editorController?.showNotice(
                "The composition changed before capture finished. The capture was kept in Recent Snips."
            )
            return CaptureInstallationResult(
                controller: nil,
                disposition: .unattachedRecent,
                itemID: nil,
                assetID: nil
            )
        } catch {
            return failedCaptureInstallation(error)
        }
    }

    private func failedCaptureInstallation(
        _ error: Error
    ) -> CaptureInstallationResult {
        present(error)
        return CaptureInstallationResult(
            controller: nil,
            disposition: .discarded,
            itemID: nil,
            assetID: nil
        )
    }

    func captureWorkflowConfiguration(
        for role: CaptureCompletionRole
    ) -> (
        purpose: ScreenshotDocumentPurpose,
        resumeState: ScreenshotWorkflowResumeState
    ) {
        switch role {
        case .comparisonBefore:
            return (
                .comparison,
                ScreenshotWorkflowResumeState(
                    stage: .awaitingComparisonAfter
                )
            )
        case .step:
            return (
                .steps,
                ScreenshotWorkflowResumeState(stage: .collecting)
            )
        case .collectionItem:
            return (
                .collection,
                ScreenshotWorkflowResumeState(stage: .collecting)
            )
        case .standalone, .comparisonAfter, .replacement:
            return (
                .screenshot,
                ScreenshotWorkflowResumeState(stage: .editing)
            )
        }
    }

    func applyCaptureCompletionRole(
        _ role: CaptureCompletionRole,
        afterAppendingTo controller: EditorController
    ) {
        switch role {
        case .comparisonBefore:
            controller.setDocumentPurpose(
                .comparison,
                layoutMode: .compare
            )
            controller.setWorkflowStage(.awaitingComparisonAfter)
        case .comparisonAfter:
            controller.setDocumentPurpose(
                .comparison,
                layoutMode: .compare
            )
            controller.setWorkflowStage(.reviewingComparison)
        case .step:
            controller.setDocumentPurpose(.steps, layoutMode: .steps)
            controller.setWorkflowStage(.collecting)
        case .collectionItem:
            controller.setDocumentPurpose(
                .collection,
                layoutMode: .auto
            )
            controller.setWorkflowStage(.arranging)
        case .standalone:
            applyInheritedPurposeAfterAppend(to: controller)
        case .replacement:
            break
        }
    }

    /// Stage navigation is resume state, not document content. Route successful
    /// creation and append operations to the goal's focused workspace without
    /// creating undo history or a dirty document transition.
    func routeToFocusedContentWorkspace(
        for role: CaptureCompletionRole,
        in controller: EditorController
    ) {
        switch role {
        case .standalone:
            if controller.documentPurpose == .screenshot {
                controller.setWorkspaceMode(.edit)
            } else {
                controller.presentationInspectorTab = .layout
                controller.setWorkspaceMode(.presentation)
            }
        case .comparisonBefore:
            controller.setWorkspaceMode(.edit)
        case .comparisonAfter, .step, .collectionItem:
            controller.presentationInspectorTab = .layout
            controller.setWorkspaceMode(.presentation)
        case .replacement:
            break
        }
    }

    /// Technical append callers, including v1 automation, inherit an existing
    /// focused workflow. A one-image Screenshot has no multi-item intent to
    /// inherit, so its first non-interactive append deterministically promotes
    /// it to a Collection with Auto layout.
    private func applyInheritedPurposeAfterAppend(
        to controller: EditorController
    ) {
        switch controller.documentPurpose {
        case .screenshot:
            controller.setDocumentPurpose(
                .collection,
                layoutMode: .auto
            )
            controller.setWorkflowStage(.arranging)
        case .comparison:
            if controller.includedCompositionItemCount >= 2,
               controller.workflowStage == .awaitingComparisonAfter {
                controller.setWorkflowStage(.reviewingComparison)
            }
        case .steps:
            controller.setWorkflowStage(.collecting)
        case .collection:
            if controller.workflowStage != .collecting {
                controller.setWorkflowStage(.arranging)
            }
        }
    }
}
