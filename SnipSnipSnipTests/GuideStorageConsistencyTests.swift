import XCTest
@testable import SnipSnipSnip

@MainActor
final class GuideStorageConsistencyTests: XCTestCase {
    private func guideDocument() -> EditableGuideDocument {
        let size = CGSize(width: 64, height: 64)
        let image = makeCoordinateImage(width: 64, height: 64)
        let step = GuideStep(sequence: 1, eventKind: .manual, caption: "Review the fixture",
                             session: GuideStepSession(sourceCoordinateRect: CGRect(origin: .zero, size: size), sourcePixelSize: size))
        var project = GuideProject(source: .displays(.current))
        project.steps = [step]
        return EditableGuideDocument(project: project, stepImages: [step.id: image], previewImage: nil, logoImage: nil, mediaSegmentURLs: [:])
    }

    func testGuideStepImagesPreserveExistingFolderContents() async throws {
        let root = try makeTemporaryTestDirectory()
        let existing = root.appendingPathComponent("Tutorial", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let notes = existing.appendingPathComponent("Notes.txt")
        try Data("Existing hand-written notes".utf8).write(to: notes)
        var document = guideDocument()
        document.project.exportSettings.filenameTemplate = "Tutorial"
        let output = try await GuideExporter.export(document: document, format: .stepImages, directory: root)
        XCTAssertEqual(output.lastPathComponent, "Tutorial 2")
        XCTAssertEqual(try Data(contentsOf: notes), Data("Existing hand-written notes".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).count, 1)
    }

    func testStepImageZIPKeepsEveryExportedFile() async throws {
        let root = try makeTemporaryTestDirectory()
        let images = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: false)
        for name in ["001.png", "002.png"] {
            try ImageExporter.pngData(for: makeCoordinateImage(width: 8, height: 8)).write(to: images.appendingPathComponent(name))
        }
        let zip = root.appendingPathComponent("Steps.zip")
        try await GuideZIPWriter.writeFiles(in: images, to: zip)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-t", zip.path]
        let output = Pipe()
        unzip.standardOutput = output
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        let listing = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(listing.contains("001.png"))
        XCTAssertTrue(listing.contains("002.png"))
    }

    func testFailedGuideRecoveryUpdateLeavesPreviousCheckpointReadable() throws {
        let root = try makeTemporaryTestDirectory()
        var document = guideDocument()
        let url = root.appendingPathComponent("Guide.sssguide")
        try SSSGuideDocumentPackage.saveRecoveryCheckpoint(document: document, to: url)
        _ = try SSSGuideDocumentPackage.load(from: url)
        document.project.steps[0].session.showsCursor.toggle()
        // Simulate a later recording segment becoming unavailable after the last good checkpoint.
        document.project.timeline.segments = [GuideTimelineSegment(asset: "segment.mp4", startedAt: Date(), duration: 1)]
        XCTAssertThrowsError(try SSSGuideDocumentPackage.saveRecoveryCheckpoint(document: document, to: url))
        let previous = try SSSGuideDocumentPackage.load(from: url)
        XCTAssertFalse(previous.project.steps[0].session.showsCursor)
        XCTAssertTrue(previous.project.timeline.segments.isEmpty)
    }

    func testIncompleteNewGuidePreservesAccessToEarlierRecovery() throws {
        let root = try makeTemporaryTestDirectory()
        let store = GuideRecoveryStore(rootURL: root)
        let first = guideDocument()
        try store.save(first)
        XCTAssertEqual(try store.loadNewest()?.project.id, first.project.id)
        var second = guideDocument()
        second.project.timeline.segments = [GuideTimelineSegment(asset: "segment.mp4", startedAt: Date(), duration: 1)]
        XCTAssertThrowsError(try store.save(second))
        XCTAssertEqual(try store.loadNewest()?.project.id, first.project.id)
        // Recover through a partial package left by an older version as well.
        let partial = root.appendingPathComponent("Interrupted.sssguide", isDirectory: true)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false)
        try Data("incomplete".utf8).write(to: partial.appendingPathComponent("document.json"))
        XCTAssertEqual(try store.loadNewest()?.project.id, first.project.id)
    }

    func testSavedGuidePreviewKeepsAppliedCrop() async throws {
        let root = try makeTemporaryTestDirectory()
        var document = guideDocument()
        let id = document.project.steps[0].id
        let image = try XCTUnwrap(document.stepImages[id])
        let snapshot = makeEditorSnapshot(cropRect: CGRect(x: 6, y: 6, width: 32, height: 18))
        document.advancedEdits[id] = makeEditableDocument(
            capture: makeCapturedScreenshot(image: image), session: makeEditorDocumentSession(initialSnapshot: snapshot))
        let expected = try XCTUnwrap(GuideRenderer.renderPreview(
            project: document.project, images: document.stepImages, advancedEdits: document.advancedEdits))
        let saved = try await GuideDocumentWriter().save(document, to: root.appendingPathComponent("Guide.sssguide"), files: SystemFileService())
        XCTAssertEqual(saved.previewImage?.height, expected.height, "The saved preview used the uncropped image")
    }
}
