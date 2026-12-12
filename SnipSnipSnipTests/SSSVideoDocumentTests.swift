import AVFoundation
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnipSnip

final class SSSVideoDocumentTests: XCTestCase {
        func testVersion1VideoPackageIsRejected() throws {
                let packageURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension("sssvideo")

                try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: packageURL) }

                let manifest = """
                {
                    "assets" : {
                        "media" : "media.mp4",
                        "posterImage" : "poster.png"
                    },
                    "formatIdentifier" : "\(SSSVideoDocumentPackage.formatIdentifier)",
                    "formatVersion" : 1,
                    "recording" : {
                        "bounds" : {
                            "height" : 360,
                            "width" : 640,
                            "x" : 20,
                            "y" : 30
                        },
                        "duration" : 17,
                        "kind" : "window",
                        "preferences" : {
                            "frameRate" : "fifteen",
                            "fullscreenDisplayMode" : "allDisplays",
                            "quality" : "compact",
                            "recordsMicrophone" : false,
                            "recordsSystemAudio" : true,
                            "selectedFullscreenDisplayID" : null,
                            "showsCursor" : true,
                            "showsMouseClicks" : false
                        },
                        "recordedAt" : "2027-08-15T17:11:22Z",
                        "sourceName" : "Release Notes Window"
                    },
                    "savedAt" : "2027-08-15T17:11:22Z",
                    "session" : {
                        "posterTimeSeconds" : 4,
                        "trimEndSeconds" : 11,
                        "trimStartSeconds" : 2
                    }
                }
                """
                try Data(manifest.utf8).write(to: packageURL.appendingPathComponent("document.json"), options: .atomic)
                try Data().write(to: packageURL.appendingPathComponent("media.mp4"), options: .atomic)

                XCTAssertThrowsError(try SSSVideoDocumentPackage.load(from: packageURL)) { error in
                        guard case SSSVideoDocumentError.unsupportedFormatVersion(1) = error else {
                                return XCTFail("Expected unsupported format version 1, got \(error)")
                        }
                }
        }

    func testVideoPackageLoadsNestedAssetsAndRejectsUnconfinedReferences() throws {
        let root = try makeTemporaryTestDirectory()
        let source = try writeTemporaryMediaFile(at: root.appendingPathComponent("source.mp4"))
        let package = root.appendingPathComponent("Fixture.sssvideo", isDirectory: true)
        let document = EditableVideoDocument(recording: makeRecording(sourceURL: source),
                                             session: VideoEditorSession(trimStartSeconds: 0, trimEndSeconds: 1, posterTimeSeconds: 0))
        try SSSVideoDocumentPackage.save(document: document, posterImage: makeCoordinateImage(width: 8, height: 8), to: package)
        let manifest = package.appendingPathComponent("document.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        let resources = package.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false)
        for name in ["media.mp4", "poster.png"] {
            try FileManager.default.moveItem(at: package.appendingPathComponent(name), to: resources.appendingPathComponent(name))
        }
        let valid = ["media": "resources/media.mp4", "posterImage": "resources/poster.png"]
        func saveAssets(_ assets: [String: String]) throws {
            json["assets"] = assets
            try JSONSerialization.data(withJSONObject: json).write(to: manifest)
        }
        try saveAssets(valid)
        XCTAssertEqual(try SSSVideoDocumentPackage.load(from: package).recording.sourceURL.lastPathComponent, "media.mp4")
        XCTAssertNotNil(try SSSVideoDocumentPackage.loadPosterImage(from: package))
        let link = package.appendingPathComponent("external")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        for key in ["media", "posterImage"] {
            for invalid in ["../source.mp4", "external/source.mp4", ""] {
                var assets = valid
                assets[key] = invalid
                try saveAssets(assets)
                XCTAssertThrowsError(try SSSVideoDocumentPackage.load(from: package))
                if key == "posterImage" { XCTAssertNil(SSSVideoDocumentPackage.previewAssetURL(in: package)) }
            }
        }
    }

    func testVideoEditorSessionNormalizationClampsToDurationAndTrimRange() {
        let session = VideoEditorSession(
            trimStartSeconds: -4,
            trimEndSeconds: 99,
            posterTimeSeconds: 18
        )

        XCTAssertEqual(
            session.normalized(for: 12),
            VideoEditorSession(trimStartSeconds: 0, trimEndSeconds: 12, posterTimeSeconds: 12)
        )

        let invertedSession = VideoEditorSession(
            trimStartSeconds: 8,
            trimEndSeconds: 3,
            posterTimeSeconds: 1
        )

        XCTAssertEqual(
            invertedSession.normalized(for: 20),
            VideoEditorSession(trimStartSeconds: 8, trimEndSeconds: 8, posterTimeSeconds: 8)
        )
    }

    func testVideoRecordingPreferencesRoundTrip() throws {
        let preferences = VideoRecordingPreferences(
            quality: .high,
            frameRate: .sixty,
            fullscreenDisplayMode: .selectedDisplay,
            selectedFullscreenDisplayID: 77,
            recordsSystemAudio: true,
            recordsMicrophone: true,
            showsCursor: false,
            showsMouseClicks: false
        )

        let encoded = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(VideoRecordingPreferences.self, from: encoded)

        XCTAssertEqual(decoded, preferences)
        XCTAssertEqual(preferences.quality.outputScale(for: 2), 2)
        XCTAssertEqual(preferences.frameRate.frameInterval, CMTime(value: 1, timescale: 60))
        XCTAssertEqual(preferences.fullscreenDisplayMode.label, "Selected Display")
    }

    func testVideoExportFormatsMapToExpectedContainers() {
        XCTAssertEqual(VideoExportFormat.mp4.fileExtension, "mp4")
        XCTAssertEqual(VideoExportFormat.mp4.fileType, .mp4)
        XCTAssertEqual(VideoExportFormat.mp4.contentType, .mpeg4Movie)
        XCTAssertEqual(VideoExportFormat.gif.fileExtension, "gif")
        XCTAssertNil(VideoExportFormat.gif.fileType)
        XCTAssertEqual(VideoExportFormat.gif.contentType, .gif)
        XCTAssertEqual(VideoExportFormat.apng.fileExtension, "apng")
        XCTAssertNil(VideoExportFormat.apng.fileType)
    }

    func testVideoExportPreferencesRoundTripAndStickyLabel() throws {
        let preferences = VideoExportPreferences(
            format: .mp4,
            target: .sizeLimit(.under25MB)
        )

        let encoded = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(VideoExportPreferences.self, from: encoded)

        XCTAssertEqual(decoded, preferences)
        XCTAssertEqual(decoded.menuLabel, "MP4 • Under 25 MB")
    }

    func testVideoExportTargetsRespectFormatSupportAndSafetyBudget() {
        let qualityTarget = VideoExportTarget.quality(.balanced)
        let cappedTarget = VideoExportTarget.sizeLimit(.under25MB)

        XCTAssertTrue(qualityTarget.supports(.mp4))
        XCTAssertTrue(qualityTarget.supports(.gif))
        XCTAssertTrue(qualityTarget.supports(.apng))
        XCTAssertTrue(cappedTarget.supports(.mp4))
        XCTAssertFalse(cappedTarget.supports(.gif))
        XCTAssertFalse(cappedTarget.supports(.apng))
        XCTAssertEqual(VideoExportSizeLimit.under25MB.maximumBytes, 25_000_000)
        XCTAssertEqual(VideoExportSizeLimit.under25MB.firstPassTargetBytes, 23_750_000)
        XCTAssertEqual(cappedTarget.menuLabel(format: .mp4), "MP4 • Under 25 MB")
    }

    func testVideoExportCapabilitiesGateUnavailableFormats() {
        XCTAssertTrue(VideoExportSupport.capability(for: .mp4, target: .quality(.balanced)).isSupported)
        XCTAssertTrue(VideoExportSupport.capability(for: .gif, target: .quality(.balanced)).isSupported)
        XCTAssertTrue(VideoExportSupport.capability(for: .apng, target: .quality(.balanced)).isSupported)

        let cappedGIFCapability = VideoExportSupport.capability(for: .gif, target: .sizeLimit(.under25MB))
        XCTAssertFalse(cappedGIFCapability.isSupported)
        XCTAssertEqual(cappedGIFCapability.unsupportedReason, "Under 25 MB export is only available for MP4.")
    }

    func testAnimatedExportPlanCapsFramesAndUsesPresetBudget() {
        let recording = CapturedVideoRecording(
            sourceURL: URL(fileURLWithPath: "/tmp/animated-plan.mp4"),
            kind: .window,
            sourceName: "Demo Window",
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            recordedAt: Date(timeIntervalSince1970: 1_818_181_818),
            duration: 44,
            preferences: VideoRecordingPreferences()
        )
        let document = EditableVideoDocument(
            recording: recording,
            session: VideoEditorSession(trimStartSeconds: 2, trimEndSeconds: 40, posterTimeSeconds: 2)
        )

        let compactPlan = AnimatedVideoExportPlan(document: document, format: .gif, preset: .compact)
        let highPlan = AnimatedVideoExportPlan(document: document, format: .apng, preset: .high)

        XCTAssertEqual(compactPlan.frameRate, 8)
        XCTAssertEqual(compactPlan.frameCount, 304)
        XCTAssertEqual(compactPlan.maximumPixelDimension, 960)
        XCTAssertEqual(highPlan.frameRate, 15)
        XCTAssertEqual(highPlan.frameCount, AnimatedVideoExportPlan.maximumFrameCount)
        XCTAssertEqual(highPlan.maximumPixelDimension, 1600)
        XCTAssertEqual(highPlan.trimStartSeconds, 2)
        XCTAssertEqual(highPlan.trimEndSeconds, 40)
    }

    func testUnsupportedExportRequestNormalizesToMP4Balanced() {
        let request = VideoExportRequest(format: .gif, target: .sizeLimit(.under25MB), updatesDefaults: false)

        XCTAssertEqual(
            request.normalizedForAvailability(),
            VideoExportRequest(format: .mp4, target: .quality(.balanced), updatesDefaults: false)
        )
    }

    @MainActor
    func testRecordingOverlayModelSummarizesStateAndIndicators() {
        let model = RecordingControlOverlayModel(
            title: "Recording Window",
            sourceLabel: "Window",
            preferences: VideoRecordingPreferences(
                quality: .high,
                frameRate: .sixty,
                recordsSystemAudio: true,
                recordsMicrophone: false,
                showsCursor: true,
                showsMouseClicks: true
            ),
            isPaused: false,
            pauseResumeAction: {},
            stopAction: {},
            audioOptionsAction: { _, _ in }
        )

        XCTAssertEqual(model.stateLabel, "Recording")
        XCTAssertEqual(model.sourceSummaryLabel, "Window • 60 fps • High")
        XCTAssertEqual(model.pauseResumeLabel, "Pause")
        XCTAssertEqual(model.recordingOptionsSummaryLabel, "System audio • Mic off • Cursor shown • Clicks shown")

        model.updatePausedState(true)

        XCTAssertEqual(model.stateLabel, "Paused")
        XCTAssertEqual(model.pauseResumeLabel, "Resume")
    }

    @MainActor
    func testRecordingOverlayAudioTogglesUpdateSessionPreferences() async {
        var updates: [(systemAudio: Bool, microphone: Bool)] = []
        let model = RecordingControlOverlayModel(
            title: "Recording Region",
            sourceLabel: "Region",
            preferences: VideoRecordingPreferences(
                recordsSystemAudio: false,
                recordsMicrophone: true
            ),
            isPaused: false,
            pauseResumeAction: {},
            stopAction: {},
            audioOptionsAction: { systemAudio, microphone in
                updates.append((systemAudio, microphone))
            }
        )

        XCTAssertFalse(model.recordsSystemAudio)
        XCTAssertTrue(model.recordsMicrophone)

        model.setRecordsSystemAudio(true)
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(model.recordsSystemAudio)
        XCTAssertTrue(model.recordsMicrophone)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.systemAudio, true)
        XCTAssertEqual(updates.first?.microphone, true)

        model.setRecordsMicrophone(false)
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(model.recordsSystemAudio)
        XCTAssertFalse(model.recordsMicrophone)
        XCTAssertEqual(updates.count, 2)
        XCTAssertEqual(updates.last?.systemAudio, true)
        XCTAssertEqual(updates.last?.microphone, false)
    }

    func testSizeConstrainedPlanStartsFivePercentUnderAndStepsDown() throws {
        let firstPlan = try VideoExporter.sizeConstrainedPlan(
            duration: 30,
            maximumBytes: VideoExportSizeLimit.under25MB.maximumBytes,
            hasAudio: true,
            attemptIndex: 0
        )
        let secondPlan = try VideoExporter.sizeConstrainedPlan(
            duration: 30,
            maximumBytes: VideoExportSizeLimit.under25MB.maximumBytes,
            hasAudio: true,
            attemptIndex: 1
        )

        XCTAssertEqual(firstPlan.targetBytes, 23_750_000)
        XCTAssertEqual(firstPlan.overheadBytes, 500_000)
        XCTAssertEqual(firstPlan.audioBitRate, 128_000)
        XCTAssertEqual(firstPlan.videoBitRate, 6_072_000)
        XCTAssertEqual(secondPlan.targetBytes, 22_750_000)
        XCTAssertLessThan(secondPlan.videoBitRate, firstPlan.videoBitRate)
    }

    func testPreferredSizeConstrainedTargetBytesAimsForNinetyFivePercent() {
        XCTAssertEqual(VideoExporter.preferredSizeConstrainedTargetBytes(maximumBytes: 25_000_000), 23_750_000)
        XCTAssertEqual(VideoExporter.preferredSizeConstrainedTargetBytes(maximumBytes: 100_000_000), 95_000_000)
        XCTAssertEqual(VideoExporter.preferredSizeConstrainedTargetBytes(maximumBytes: 250_000_000), 237_500_000)
    }

    func testPlannedTotalBitRateUsesTrimmedDuration() {
        let targetBytes: Int64 = 22_500_000
        let overheadBytes: Int64 = 500_000
        let thirtySecondBitRate = VideoExporter.plannedTotalBitRate(
            targetBytes: targetBytes,
            overheadBytes: overheadBytes,
            duration: 30
        )
        let sixtySecondBitRate = VideoExporter.plannedTotalBitRate(
            targetBytes: targetBytes,
            overheadBytes: overheadBytes,
            duration: 60
        )

        XCTAssertEqual(thirtySecondBitRate, 5_866_666)
        XCTAssertEqual(sixtySecondBitRate, 2_933_333)
    }

    func testAdaptiveRetryBitrateDropsWhenAttemptOvershootsTarget() {
        let nextBitRate = VideoExporter.nextSizeConstrainedVideoBitRate(
            previousVideoBitRate: 6_000_000,
            actualFileSize: 30_000_000,
            targetFileSize: 22_500_000,
            hasAudio: true
        )

        XCTAssertGreaterThan(nextBitRate, 4_100_000)
        XCTAssertLessThan(nextBitRate, 4_300_000)
        XCTAssertLessThan(nextBitRate, 6_000_000)
    }

    func testSizeConstrainedAttemptRetriesOnSingleByteOvershoot() {
        XCTAssertTrue(VideoExporter.needsAnotherSizeConstrainedAttempt(fileSize: 25_000_001, maximumBytes: 25_000_000))
        XCTAssertFalse(VideoExporter.needsAnotherSizeConstrainedAttempt(fileSize: 25_000_000, maximumBytes: 25_000_000))
    }

    func testEstimatedTrimmedFileSizeScalesWithTrimDuration() {
        XCTAssertEqual(
            VideoExporter.estimatedTrimmedFileSize(
                sourceFileSize: 40_000_000,
                sourceDuration: 80,
                trimmedDuration: 20
            ),
            10_000_000
        )
        XCTAssertEqual(
            VideoExporter.estimatedTrimmedFileSize(
                sourceFileSize: 40_000_000,
                sourceDuration: 80,
                trimmedDuration: 120
            ),
            40_000_000
        )
    }

    func testSizeConstrainedPlanStillFollowsRuntimeTargetWhenSourceAverageIsLower() throws {
        let plan = try VideoExporter.sizeConstrainedPlan(
            duration: 30,
            maximumBytes: VideoExportSizeLimit.under25MB.maximumBytes,
            hasAudio: true,
            attemptIndex: 0,
            sourceAverageBitRate: 2_000_000
        )

        XCTAssertEqual(plan.audioBitRate, 128_000)
        XCTAssertEqual(plan.videoBitRate, 6_072_000)
    }

    func testOwnedTemporaryMediaCleanupKeepsExcludedAndUnrelatedFiles() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dev = TemporaryVideoMediaManager.namespaceDirectory(in: rootURL, namespace: AppNamespace(bundleIdentifier: AppNamespace.developmentBundleIdentifier))
        let shipping = TemporaryVideoMediaManager.namespaceDirectory(in: rootURL, namespace: AppNamespace(bundleIdentifier: "com.oontz.SnipSnipSnip"))
        XCTAssertNotEqual(dev, shipping)
        let otherRun = shipping.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: otherRun, withIntermediateDirectories: true)
        let otherMovie = otherRun.appendingPathComponent("SnipSnipSnip-\(UUID()).mp4")
        try Data([1]).write(to: otherMovie)
        let previousRun = dev.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let activeRun = dev.appendingPathComponent(TemporaryVideoMediaManager.currentRunID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: activeRun, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: previousRun, withIntermediateDirectories: true)
        let activeSegment = activeRun.appendingPathComponent("SnipSnipSnip-\(UUID()).mp4")
        let excludedURL = previousRun.appendingPathComponent("SnipSnipSnip-\(UUID()).mp4")
        let staleRecordingURL = previousRun.appendingPathComponent("SnipSnipSnip-\(UUID()).mp4")
        let staleExportURL = previousRun.appendingPathComponent("SnipSnipSnip-export-\(UUID()).mp4")
        let unrelatedURL = rootURL.appendingPathComponent("keep-me.mp4")

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        for url in [excludedURL, staleRecordingURL, staleExportURL, unrelatedURL, activeSegment] {
            try Data("video".utf8).write(to: url, options: .atomic)
        }

        let deletedBytes = try VideoStorageGuardrails.cleanupOwnedTemporaryMedia(in: dev, excluding: [excludedURL])

        XCTAssertTrue(FileManager.default.fileExists(atPath: otherMovie.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeSegment.path))
        XCTAssertGreaterThan(deletedBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: excludedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleRecordingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleExportURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedURL.path))
    }

    func testRecordingHeadroomIncreasesForLargerAndHigherQualityCaptures() {
        let compact = VideoStorageGuardrails.recommendedRecordingHeadroomBytes(
            width: 1280,
            height: 720,
            preferences: VideoRecordingPreferences(quality: .compact, frameRate: .thirty)
        )
        let high = VideoStorageGuardrails.recommendedRecordingHeadroomBytes(
            width: 3840,
            height: 2160,
            preferences: VideoRecordingPreferences(quality: .high, frameRate: .sixty)
        )

        XCTAssertGreaterThan(high, compact)
        XCTAssertGreaterThanOrEqual(compact, VideoStorageGuardrails.minimumRecordingFreeBytes)
    }

    func testLiveRecordingHeadroomUsesLowerButNonzeroSafetyFloor() {
        let preferences = VideoRecordingPreferences(quality: .compact, frameRate: .fifteen)
        let startHeadroom = VideoStorageGuardrails.recommendedRecordingHeadroomBytes(
            width: 1280,
            height: 720,
            preferences: preferences
        )
        let liveHeadroom = VideoStorageGuardrails.liveRecordingHeadroomBytes(
            width: 1280,
            height: 720,
            preferences: preferences
        )

        XCTAssertLessThan(liveHeadroom, startHeadroom)
        XCTAssertGreaterThanOrEqual(liveHeadroom, VideoStorageGuardrails.minimumLiveRecordingFreeBytes)
    }

    func testPackageRoundTripsRecordingSessionMediaAndPoster() throws {
        let sourceURL = try writeTemporaryMediaFile()
        let packageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("sssvideo")
        let posterImage = makeCoordinateImage(width: 16, height: 12, pattern: .weighted(xMultiplier: 11, yMultiplier: 13, includeBlueSum: true))
        let recording = CapturedVideoRecording(
            sourceURL: sourceURL,
            kind: .window,
            sourceName: "Release Notes Window",
            bounds: CGRect(x: 20, y: 30, width: 640, height: 360),
            recordedAt: Date(timeIntervalSince1970: 1_818_181_818),
            duration: 17,
            preferences: VideoRecordingPreferences(
                quality: .compact,
                frameRate: .fifteen,
                recordsSystemAudio: true,
                recordsMicrophone: false,
                showsCursor: true,
                showsMouseClicks: false
            )
        )
        let session = VideoEditorSession(
            trimStartSeconds: 2,
            trimEndSeconds: 11,
            posterTimeSeconds: 4
        )
        let document = EditableVideoDocument(recording: recording, session: session)

        try SSSVideoDocumentPackage.save(document: document, posterImage: posterImage, to: packageURL)
        let loaded = try SSSVideoDocumentPackage.load(from: packageURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.appendingPathComponent("document.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.appendingPathComponent("media.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.appendingPathComponent("poster.png").path))
        XCTAssertEqual(SSSVideoDocumentPackage.previewAssetURL(in: packageURL), packageURL.appendingPathComponent("poster.png"))

        XCTAssertEqual(loaded.recording.sourceURL, packageURL.appendingPathComponent("media.mp4"))
        XCTAssertEqual(loaded.recording.kind, recording.kind)
        XCTAssertEqual(loaded.recording.sourceName, recording.sourceName)
        XCTAssertEqual(loaded.recording.bounds, recording.bounds)
        XCTAssertEqual(loaded.recording.recordedAt, recording.recordedAt)
        XCTAssertEqual(loaded.recording.duration, recording.duration)
        XCTAssertEqual(loaded.recording.preferences, recording.preferences)
        XCTAssertEqual(loaded.session, session)

        let loadedPoster = try XCTUnwrap(SSSVideoDocumentPackage.loadPosterImage(from: packageURL))
        XCTAssertEqual(loadedPoster.width, posterImage.width)
        XCTAssertEqual(loadedPoster.height, posterImage.height)
        XCTAssertEqual(samplePixel(in: loadedPoster, topLeftX: 3, topLeftY: 4), samplePixel(in: posterImage, topLeftX: 3, topLeftY: 4))

        try? FileManager.default.removeItem(at: packageURL)
        try? FileManager.default.removeItem(at: sourceURL)
    }

    func testRecoveryCheckpointRoundTripsWithoutPosterOrFormatChange() throws {
        let sourceURL = try writeTemporaryMediaFile()
        let packageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("sssvideo")
        let document = EditableVideoDocument(
            recording: makeRecording(sourceURL: sourceURL),
            session: VideoEditorSession(trimStartSeconds: 1, trimEndSeconds: 12, posterTimeSeconds: 3)
        )
        defer {
            try? FileManager.default.removeItem(at: packageURL)
            try? FileManager.default.removeItem(at: sourceURL)
        }

        try SSSVideoDocumentPackage.saveRecoveryCheckpoint(document: document, to: packageURL)
        let replacement = EditableVideoDocument(
            recording: document.recording,
            session: VideoEditorSession(trimStartSeconds: 2, trimEndSeconds: 10, posterTimeSeconds: 4)
        )
        try SSSVideoDocumentPackage.saveRecoveryCheckpoint(document: replacement, to: packageURL)
        let loaded = try SSSVideoDocumentPackage.load(from: packageURL)

        XCTAssertEqual(loaded.session, replacement.session)
        XCTAssertEqual(loaded.recording.sourceName, document.recording.sourceName)
        XCTAssertNil(try SSSVideoDocumentPackage.loadPosterImage(from: packageURL))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: packageURL.appendingPathComponent(SSSVideoDocumentPackage.posterFilename).path
        ))
    }

    @MainActor
    func testRecordingOverlayFinishingDisablesControls() {
        let model = RecordingControlOverlayModel(
            title: "Recording Screen",
            sourceLabel: "Screen",
            preferences: VideoRecordingPreferences(),
            phase: .recording,
            pauseResumeAction: {},
            stopAction: {},
            audioOptionsAction: { _, _ in }
        )

        model.updatePhase(.finishing, commandInFlight: true)

        XCTAssertEqual(model.stateLabel, "Finishing")
        XCTAssertFalse(model.controlsAreEnabled)
    }

    func testRecordingOverlayPlacementUsesAndClampsSecondaryVisibleFrame() {
        let visibleFrame = CGRect(x: -1600, y: 90, width: 900, height: 700)
        let frame = RecordingOverlayPlacement.frame(in: visibleFrame)

        XCTAssertEqual(frame.midX, visibleFrame.midX, accuracy: 0.001)
        XCTAssertLessThanOrEqual(frame.maxY, visibleFrame.maxY)
        XCTAssertGreaterThanOrEqual(frame.minX, visibleFrame.minX)
        XCTAssertGreaterThanOrEqual(frame.minY, visibleFrame.minY)
    }

    @MainActor
    func testDiscardCurrentDocumentDeletesOwnedTemporaryRecordingFile() throws {
        let sourceURL = try writeTemporaryMediaFile(at: TemporaryVideoMediaManager.recordingOutputURL())
        let recoveryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let defaultsSuiteName = "SSSVideoDocumentTests.\(UUID().uuidString)"
        let defaults = makeDefaults(named: defaultsSuiteName)
        let model = AppModel(defaults: defaults, recoveryStore: DocumentRecoveryStore(baseURL: recoveryRoot), shouldCheckCompatibilityOnLaunch: false)
        let controller = VideoEditorController(recording: makeRecording(sourceURL: sourceURL), posterImage: makeCoordinateImage(width: 16, height: 12))

        defer {
            defaults.removePersistentDomain(forName: defaultsSuiteName)
            try? FileManager.default.removeItem(at: recoveryRoot)
        }

        model.documents.installVideoController(controller, documentURL: nil, savedSession: nil)
        model.documents.discardCurrentDocument()

        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertNil(model.videoEditorController)
    }

    @MainActor
    func testSavingTemporaryRecordingSwitchesControllerToPackageMediaAndDeletesTempFile() async throws {
        let sourceURL = try writeTemporaryMediaFile(at: TemporaryVideoMediaManager.recordingOutputURL())
        let packageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("sssvideo")
        let recoveryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let defaultsSuiteName = "SSSVideoDocumentTests.\(UUID().uuidString)"
        let defaults = makeDefaults(named: defaultsSuiteName)
        let model = AppModel(defaults: defaults, recoveryStore: DocumentRecoveryStore(baseURL: recoveryRoot), shouldCheckCompatibilityOnLaunch: false)
        let session = VideoEditorSession(trimStartSeconds: 1, trimEndSeconds: 9, posterTimeSeconds: 4)
        let posterImage = makeCoordinateImage(width: 16, height: 12, pattern: .weighted(xMultiplier: 11, yMultiplier: 13, includeBlueSum: true))
        let controller = VideoEditorController(recording: makeRecording(sourceURL: sourceURL), session: session, posterImage: posterImage)

        defer {
            defaults.removePersistentDomain(forName: defaultsSuiteName)
            try? FileManager.default.removeItem(at: recoveryRoot)
            try? FileManager.default.removeItem(at: packageURL)
            try? FileManager.default.removeItem(at: sourceURL)
        }

        model.documents.installVideoController(controller, documentURL: nil, savedSession: nil)

        let didSave = await model.documents.saveVideoDocument(controller, to: packageURL)

        XCTAssertTrue(didSave, model.errorMessage ?? "Expected video document save to succeed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertEqual(model.currentDocumentURL, packageURL)
        XCTAssertEqual(model.videoEditorController?.recording.sourceURL, packageURL.appendingPathComponent(SSSVideoDocumentPackage.mediaFilename))
        XCTAssertTrue(FileManager.default.fileExists(atPath: packageURL.appendingPathComponent(SSSVideoDocumentPackage.mediaFilename).path))
    }

    @MainActor
    func testTrimHandleUpdatesPreviewBoundaryFrame() throws {
        let sourceURL = try writeTemporaryMediaFile()
        let controller = VideoEditorController(
            recording: makeRecording(sourceURL: sourceURL),
            session: VideoEditorSession(trimStartSeconds: 2, trimEndSeconds: 12, posterTimeSeconds: 4),
            posterImage: makeCoordinateImage(width: 16, height: 12)
        )

        defer {
            try? FileManager.default.removeItem(at: sourceURL)
        }

        controller.scrub(to: 6)
        controller.updateTrimStart(4)

        XCTAssertEqual(controller.session.trimStartSeconds, 4)
        XCTAssertEqual(controller.currentTimeSeconds, 4)

        controller.scrub(to: 5)
        controller.updateTrimEnd(9)

        XCTAssertEqual(controller.session.trimEndSeconds, 9)
        XCTAssertEqual(controller.currentTimeSeconds, 9)
    }

    private func writeTemporaryMediaFile(at destination: URL? = nil) throws -> URL {
        let url = destination
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mp4")
        try Data("test movie bytes".utf8).write(to: url, options: .atomic)
        return url
    }

    private func makeRecording(sourceURL: URL) -> CapturedVideoRecording {
        CapturedVideoRecording(
            sourceURL: sourceURL,
            kind: .window,
            sourceName: "Release Notes Window",
            bounds: CGRect(x: 20, y: 30, width: 640, height: 360),
            recordedAt: Date(timeIntervalSince1970: 1_818_181_818),
            duration: 17,
            preferences: VideoRecordingPreferences(
                quality: .compact,
                frameRate: .fifteen,
                recordsSystemAudio: true,
                recordsMicrophone: false,
                showsCursor: true,
                showsMouseClicks: false
            )
        )
    }
}
