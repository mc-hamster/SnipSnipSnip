import AppKit
import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnipSnip

@MainActor
final class ClipboardHistoryStoreTests: XCTestCase {
    private var enabledPreferences: ClipboardPreferences {
        var preferences = ClipboardPreferences.default
        preferences.isEnabled = true
        return preferences
    }

    private func makeStore(named name: String) -> ClipboardHistoryStore {
        ClipboardHistoryStore(
            baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true),
            keyProvider: TestClipboardEncryptionKeyProvider()
        )
    }

    private func removeStore(named name: String) {
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
    }

    func testDeletionUndoRestoresEncryptedImageAndMetadataAcrossReload() throws {
        let name = "ClipboardHistoryStoreTests.undoImage"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let data = try ImageExporter.pngData(for: makeSolidImage(width: 8, height: 8, color: PixelSample(red: 10, green: 20, blue: 30, alpha: 255)))
        store.recordImageData(data, sourceApp: nil, preferences: .default)
        let item = try XCTUnwrap(store.items.first)
        store.togglePinned(item)
        store.addCollection("Keep", for: item)
        let original = try XCTUnwrap(store.items.first)
        let asset = try XCTUnwrap(store.assetURL(for: original))
        store.delete(original)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.canUndoDeletion)
        XCTAssertTrue(try Data(contentsOf: asset).starts(with: ClipboardHistoryCryptor.envelopeMagic))
        store.deactivateStorage()

        let reloaded = makeStore(named: name)
        XCTAssertEqual(reloaded.undoDeletion(), original.id)
        XCTAssertEqual(reloaded.items.first?.collectionNames, ["Keep"])
        XCTAssertTrue(reloaded.items.first?.isPinned == true)
        XCTAssertEqual(reloaded.dataForPasteboard(for: try XCTUnwrap(reloaded.items.first)), data)
        XCTAssertFalse(reloaded.canUndoDeletion)
    }

    func testDeletionExpiryAndPermanentClearRemoveUndo() throws {
        let name = "ClipboardHistoryStoreTests.undoExpiry"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let now = Date()
        store.recordText("expire", sourceApp: nil, preferences: .default)
        store.delete(try XCTUnwrap(store.items.first), now: now)
        XCTAssertNil(store.undoDeletion(now: now.addingTimeInterval(31)))
        store.recordText("clear", sourceApp: nil, preferences: .default)
        store.delete(try XCTUnwrap(store.items.first))
        store.clearUnpinned()
        XCTAssertFalse(store.canUndoDeletion)
        store.deactivateStorage()
        XCTAssertFalse(makeStore(named: name).canUndoDeletion)
    }

    func testUndoAfterRecopyKeepsNewerEntryAndRestoresPin() throws {
        let name = "ClipboardHistoryStoreTests.undoRecopy"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        store.recordText("same", sourceApp: nil, preferences: .default)
        let item = try XCTUnwrap(store.items.first)
        store.togglePinned(item)
        store.delete(item)
        store.recordText("same", sourceApp: nil, preferences: .default)
        let newID = try XCTUnwrap(store.items.first?.id)
        XCTAssertEqual(store.undoDeletion(), newID)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertTrue(store.items[0].isPinned)
    }

    func testClipboardRecopySurvivesAnIndexWriteFailure() throws {
        let root = try makeTemporaryTestDirectory()
        let store = ClipboardHistoryStore(baseURL: root, keyProvider: TestClipboardEncryptionKeyProvider())
        let bytes = try ImageExporter.pngData(for: makeCoordinateImage(width: 8, height: 8))
        store.recordImageData(bytes, sourceApp: nil, preferences: .default)
        let index = root.appendingPathComponent("clipboard-history.json")
        let savedIndex = root.appendingPathComponent("last-written-index.json")
        try FileManager.default.moveItem(at: index, to: savedIndex)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        try Data([1]).write(to: index.appendingPathComponent("occupied"))
        store.recordImageData(bytes, sourceApp: nil, preferences: .default)
        XCTAssertNotNil(store.storageWriteErrorMessage)
        try FileManager.default.removeItem(at: index)
        try FileManager.default.moveItem(at: savedIndex, to: index)
        let reloaded = ClipboardHistoryStore(baseURL: root, keyProvider: TestClipboardEncryptionKeyProvider())
        let item = try XCTUnwrap(reloaded.items.first)
        XCTAssertEqual(reloaded.dataForPasteboard(for: item), bytes)
        let originalAsset = try XCTUnwrap(reloaded.assetURL(for: item))
        store.retryStorage()
        XCTAssertNil(store.storageWriteErrorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalAsset.path))
        let saved = ClipboardHistoryStore(baseURL: root, keyProvider: TestClipboardEncryptionKeyProvider())
        XCTAssertEqual(saved.dataForPasteboard(for: try XCTUnwrap(saved.items.first)), bytes)
    }

    func testStorageRetryKeepsUnsavedItemsAfterWriteFailure() throws {
        let name = "ClipboardHistoryStoreTests.retryWrite"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        // A regular file prevents creation of the store directory.
        try Data("blocked".utf8).write(to: root)
        store.recordText("keep in memory", sourceApp: nil, preferences: .default)
        XCTAssertNotNil(store.storageWriteErrorMessage)
        XCTAssertEqual(store.items.first?.plainTextValue, "keep in memory")
        try FileManager.default.removeItem(at: root)
        store.retryStorage()
        XCTAssertNil(store.storageWriteErrorMessage)
        XCTAssertEqual(makeStore(named: name).items.first?.plainTextValue, "keep in memory")
    }

    func testDeduplicatesItemsByContentHashAndKeepsNewestTimelinePosition() {
        let storeName = "ClipboardHistoryStoreTests.deduplicates"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let store = makeStore(named: storeName)
        let preferences = ClipboardPreferences.default

        store.recordText(
            "repeat value",
            sourceApp: ClipboardSourceApp(name: "Notes", bundleIdentifier: "com.apple.Notes"),
            preferences: preferences,
            copiedAt: Date(timeIntervalSince1970: 1)
        )
        store.recordText(
            "other value",
            sourceApp: ClipboardSourceApp(name: "Safari", bundleIdentifier: "com.apple.Safari"),
            preferences: preferences,
            copiedAt: Date(timeIntervalSince1970: 2)
        )
        store.recordText(
            "repeat value",
            sourceApp: ClipboardSourceApp(name: "Mail", bundleIdentifier: "com.apple.mail"),
            preferences: preferences,
            copiedAt: Date(timeIntervalSince1970: 3)
        )

        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.items.first?.previewText, "repeat value")
        XCTAssertEqual(store.items.first?.sourceApp?.name, "Mail")
    }

    func testImageRecopyDeduplicatesPixelsAcrossEncodingsAndRepresentations() throws {
        let name = "ClipboardHistoryStoreTests.imageRecopy"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let image = makeCoordinateImage(width: 16, height: 12)
        let firstData = try pngData(image, comment: "First encoding")
        let secondData = try pngData(image, comment: "Different metadata")
        XCTAssertNotEqual(firstData, secondData)
        store.recordImageData(firstData, sourceApp: nil, preferences: .default, copiedAt: Date(timeIntervalSince1970: 1))
        let original = try XCTUnwrap(store.items.first)
        store.togglePinned(original)
        store.addCollection("Review", for: original)
        let snapshots = [PasteboardItemSnapshot(representations: [
            PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.png.rawValue, data: secondData),
            PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.tiff.rawValue, data: try XCTUnwrap(NSBitmapImageRep(cgImage: image).tiffRepresentation))
        ])]
        store.recordImageData(
            secondData, sourceApp: ClipboardSourceApp(name: "Preview", bundleIdentifier: "com.apple.Preview"),
            preferences: .default, copiedAt: Date(timeIntervalSince1970: 3), pasteboardItems: snapshots
        )
        XCTAssertEqual(store.items.count, 1)
        let retained = try XCTUnwrap(store.items.first)
        XCTAssertEqual(retained.id, original.id)
        XCTAssertTrue(retained.isPinned)
        XCTAssertEqual(retained.collectionNames, ["Review"])
        XCTAssertEqual(retained.sourceApp?.name, "Preview")
        XCTAssertEqual(retained.copiedAt, Date(timeIntervalSince1970: 3))
        XCTAssertEqual(store.dataForPasteboard(for: retained), secondData)
        XCTAssertEqual(store.pasteboardItemSnapshots(for: retained), snapshots)

        // Delayed ingestion must not replace the newer payload or source.
        store.recordImageData(firstData, sourceApp: nil, preferences: .default, copiedAt: Date(timeIntervalSince1970: 2))
        let reloaded = makeStore(named: name)
        XCTAssertEqual(reloaded.items, store.items)
        XCTAssertEqual(reloaded.dataForPasteboard(for: retained), secondData)
        XCTAssertEqual(reloaded.pasteboardItemSnapshots(for: retained), snapshots)
    }

    func testImageIdentityKeepsChangedPixelsDimensionsSelectionsAndPDFsSeparate() throws {
        let name = "ClipboardHistoryStoreTests.distinctImages"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let first = try ImageExporter.pngData(for: makeCoordinateImage(width: 8, height: 6))
        let changed = try ImageExporter.pngData(for: makeRGBAImage(width: 8, height: 6) { x, y in
            PixelSample(red: UInt8(x), green: UInt8(y), blue: 200, alpha: 255)
        })
        let resized = try ImageExporter.pngData(for: makeCoordinateImage(width: 6, height: 8))
        for data in [first, changed, resized] {
            store.recordImageData(data, sourceApp: nil, preferences: .default)
        }
        let firstItem = PasteboardItemSnapshot(representations: [
            PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.png.rawValue, data: first)
        ])
        for secondData in [changed, resized] {
            store.recordImageData(first, sourceApp: nil, preferences: .default, pasteboardItems: [
                firstItem,
                PasteboardItemSnapshot(representations: [
                    PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.png.rawValue, data: secondData)
                ])
            ])
        }
        for pdf in ["document A", "document B"] {
            store.recordImageData(first, sourceApp: nil, preferences: .default, pasteboardItems: [
                PasteboardItemSnapshot(representations: [
                    PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.pdf.rawValue, data: Data(pdf.utf8))
                ])
            ])
        }
        store.recordSnip(pngData: first, title: "Editable screenshot", searchableText: "", sessionID: UUID(), preferences: .default)
        XCTAssertEqual(store.items.count, 8)
        XCTAssertEqual(makeStore(named: name).items.count, 8)

        let animationData = NSMutableData()
        let animation = try XCTUnwrap(CGImageDestinationCreateWithData(animationData, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationAddImage(animation, makeCoordinateImage(width: 8, height: 6), nil)
        CGImageDestinationAddImage(animation, makeCoordinateImage(width: 6, height: 8), nil)
        XCTAssertTrue(CGImageDestinationFinalize(animation))
        let animationSnapshots = [PasteboardItemSnapshot(representations: [
            PasteboardRepresentationSnapshot(typeIdentifier: UTType.gif.identifier, data: animationData as Data)
        ])]
        XCTAssertNil(ClipboardImageIdentity.pixelHash(for: first, pasteboardItems: animationSnapshots))
        store.recordImageData(first, sourceApp: nil, preferences: .default, pasteboardItems: animationSnapshots)
        XCTAssertEqual(store.items.count, 9)
    }

    func testImageMigrationPreservesEntriesWithMissingOriginalRepresentations() throws {
        let name = "ClipboardHistoryStoreTests.migrateMissingRepresentation"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let data = try ImageExporter.pngData(for: makeCoordinateImage(width: 8, height: 6))
        store.recordImageData(data, sourceApp: nil, preferences: .default)
        let current = try XCTUnwrap(store.items.first)
        var legacy = current
        legacy.id = UUID()
        legacy.kind = .image(assetName: "legacy.png")
        legacy.contentHash = "legacy-unreadable-pdf"
        legacy.storedPayload = ClipboardStoredPayload(items: [ClipboardStoredPayloadItem(representations: [
            ClipboardStoredRepresentation(typeIdentifier: NSPasteboard.PasteboardType.png.rawValue, value: .inlineData(data)),
            ClipboardStoredRepresentation(typeIdentifier: NSPasteboard.PasteboardType.pdf.rawValue, value: .assetName("missing.pdf"))
        ])])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let cryptor = ClipboardHistoryCryptor(keyProvider: TestClipboardEncryptionKeyProvider())
        try cryptor.encrypt(data).write(to: root.appendingPathComponent("assets/legacy.png"))
        struct LegacyState: Encodable { let items: [ClipboardItem] }
        try cryptor.encrypt(JSONEncoder().encode(LegacyState(items: [current, legacy])))
            .write(to: root.appendingPathComponent("clipboard-history.json"))
        let reloaded = makeStore(named: name)
        XCTAssertEqual(reloaded.items.count, 2)
        XCTAssertEqual(reloaded.items.first(where: { $0.id == legacy.id })?.contentHash, legacy.contentHash)
        XCTAssertEqual(reloaded.dataForPasteboard(for: legacy), data)
    }

    func testLegacyImageDuplicatesConsolidateWithMetadataAndDeletionRecovery() throws {
        let name = "ClipboardHistoryStoreTests.migrateImages"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        let image = makeCoordinateImage(width: 12, height: 8)
        let latestData = try pngData(image, comment: "Latest")
        let oldData = try pngData(image, comment: "Older")
        let snapshots = [PasteboardItemSnapshot(representations: [
            PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.png.rawValue, data: latestData)
        ])]
        store.recordImageData(latestData, sourceApp: nil, preferences: .default, title: "Latest", pasteboardItems: snapshots)
        var latest = try XCTUnwrap(store.items.first)
        latest.contentHash = "legacy-latest"
        latest.collectionNames = ["Review"]
        var older = latest
        older.id = UUID()
        older.kind = .image(assetName: "legacy-copy.png")
        older.storedPayload = nil
        older.contentHash = "legacy-older"
        older.copiedAt = latest.copiedAt.addingTimeInterval(-60)
        older.isPinned = true
        older.collectionNames = ["Shipping", "review"]
        var deleted = older
        deleted.id = UUID()
        deleted.kind = .image(assetName: "deleted-copy.png")
        deleted.contentHash = "legacy-deleted"
        deleted.collectionNames = ["Recovered"]
        let deadline = Date().addingTimeInterval(30)
        struct LegacyState: Encodable {
            var schemaVersion = 2
            let items: [ClipboardItem]
            let pendingDeletions: [ClipboardPendingDeletion]
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let cryptor = ClipboardHistoryCryptor(keyProvider: TestClipboardEncryptionKeyProvider())
        for asset in ["legacy-copy.png", "deleted-copy.png"] {
            try cryptor.encrypt(oldData).write(to: root.appendingPathComponent("assets/" + asset))
        }
        let state = LegacyState(items: [latest, older], pendingDeletions: [ClipboardPendingDeletion(item: deleted, expiresAt: deadline)])
        try cryptor.encrypt(JSONEncoder().encode(state)).write(to: root.appendingPathComponent("clipboard-history.json"))

        let migrated = makeStore(named: name)
        XCTAssertNil(migrated.recoveryMessage)
        XCTAssertEqual(migrated.items.count, 1)
        let retained = try XCTUnwrap(migrated.items.first)
        XCTAssertEqual(retained.id, older.id)
        XCTAssertTrue(retained.isPinned)
        XCTAssertEqual(retained.collectionNames, ["Review", "Shipping"])
        XCTAssertEqual(retained.title, "Latest")
        XCTAssertEqual(retained.copiedAt, latest.copiedAt)
        XCTAssertTrue(retained.matchesSearchQuery("shipping"))
        XCTAssertEqual(migrated.dataForPasteboard(for: retained), latestData)
        XCTAssertEqual(migrated.pasteboardItemSnapshots(for: retained), snapshots)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("assets/legacy-copy.png").path))
        XCTAssertEqual(migrated.pendingDeletions.first?.expiresAt, deadline)
        let reloaded = makeStore(named: name)
        XCTAssertEqual(reloaded.items, migrated.items)
        XCTAssertEqual(reloaded.undoDeletion(), retained.id)
        XCTAssertEqual(reloaded.items.count, 1)
        XCTAssertTrue(reloaded.items[0].collectionNames.contains("Recovered"))
        XCTAssertEqual(reloaded.dataForPasteboard(for: reloaded.items[0]), latestData)
    }

    private func pngData(_ image: CGImage, comment: String) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGComment: comment]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testPrunesUnpinnedItemsByMaximumItemCount() {
        let storeName = "ClipboardHistoryStoreTests.prunesCount"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let store = makeStore(named: storeName)
        let preferences = ClipboardPreferences(
            isEnabled: true,
            maxItemCount: 10,
            maxStorageMB: 25,
            ignoredApps: []
        )

        for index in 0..<14 {
            store.recordText("value \(index)", sourceApp: nil, preferences: preferences, copiedAt: Date(timeIntervalSince1970: TimeInterval(index)))
        }

        XCTAssertEqual(store.items.count, 10)
        XCTAssertEqual(store.items.first?.previewText, "value 13")
        XCTAssertEqual(store.items.last?.previewText, "value 4")
    }

    func testPrunesUnpinnedItemsByMaximumByteSize() {
        let storeName = "ClipboardHistoryStoreTests.prunesSize"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let store = makeStore(named: storeName)
        let preferences = ClipboardPreferences(
            isEnabled: true,
            maxItemCount: 100,
            maxStorageMB: 25,
            ignoredApps: []
        )

        let imageData = Data(repeating: 7, count: 14 * 1_024 * 1_024)
        store.recordImageData(imageData, sourceApp: nil, preferences: preferences, copiedAt: Date(timeIntervalSince1970: 1))
        store.recordImageData(Data(repeating: 9, count: 14 * 1_024 * 1_024), sourceApp: nil, preferences: preferences, copiedAt: Date(timeIntervalSince1970: 2))

        var constrainedPreferences = preferences
        constrainedPreferences.maxStorageMB = 25
        store.prune(using: constrainedPreferences)

        XCTAssertEqual(store.items.count, 1)
        XCTAssertLessThanOrEqual(store.items.reduce(Int64(0)) { $0 + $1.byteSize }, constrainedPreferences.maxStorageBytes)
    }

    func testIgnoredAppsAndSensitiveTypesAreFiltered() {
        let preferences = ClipboardPreferences.default
        let sourceApp = ClipboardSourceApp(name: "Bitwarden", bundleIdentifier: "com.bitwarden.desktop")

        XCTAssertTrue(preferences.ignores(sourceApp))
        XCTAssertTrue(ClipboardPasteboardReader.containsSensitiveOrTransientType(["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]))
        XCTAssertTrue(ClipboardPasteboardReader.containsSensitiveOrTransientType(["org.nspasteboard.TransientType"]))
        XCTAssertFalse(ClipboardPasteboardReader.containsSensitiveOrTransientType(["public.utf8-plain-text"]))
        XCTAssertFalse(ClipboardPasteboardReader.containsSensitiveOrTransientType(["public.utf8-plain-text", ClipboardPasteboardReader.autoGeneratedTypeName]))
    }

    func testAutoGeneratedPasteboardMarkerDoesNotSuppressReadableText() throws {
        let pasteboard = TestPasteboardService()
        pasteboard.setString("normal copied text", forType: .string)
        pasteboard.addType(ClipboardPasteboardReader.autoGeneratedTypeName)

        let snapshot = try XCTUnwrap(ClipboardPasteboardReader.readPasteboard(
            pasteboard,
            sourceApp: nil,
            preferences: .default
        ))

        XCTAssertEqual(snapshot, .text("normal copied text"))
    }

    func testClipboardMonitorRecordsCopiesAfterMonitoringStarts() {
        let storeName = "ClipboardHistoryStoreTests.monitorRecords"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let pasteboard = TestPasteboardService()
        let store = makeStore(named: storeName)
        let monitor = ClipboardMonitor(
            store: store,
            pasteboard: pasteboard,
            workspace: TestWorkspaceService(),
            snapshotResolver: { $0.text.map(ClipboardPasteboardSnapshot.text) }
        )
        let copyRecorded = expectation(description: "The monitor records the copy made after it starts")
        let observation = store.$items.first { $0.first?.previewText == "copy after start" }.sink { _ in
            copyRecorded.fulfill()
        }
        defer {
            monitor.stop()
            observation.cancel()
        }

        monitor.start(preferences: enabledPreferences)
        pasteboard.setString("copy after start", forType: .string)
        wait(for: [copyRecorded], timeout: 5)
        XCTAssertEqual(store.items.first?.previewText, "copy after start")
    }

    func testClipboardMonitorRecordsPendingPasteboardChangeWhenMonitoringStarts() {
        let storeName = "ClipboardHistoryStoreTests.monitorPendingStart"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let pasteboard = TestPasteboardService()
        let store = makeStore(named: storeName)
        let monitor = ClipboardMonitor(
            store: store,
            pasteboard: pasteboard,
            workspace: TestWorkspaceService(),
            snapshotResolver: { $0.text.map(ClipboardPasteboardSnapshot.text) }
        )
        let copyRecorded = expectation(description: "The monitor records the pending copy when it starts")
        let observation = store.$items.first { $0.first?.previewText == "copy before start" }.sink { _ in
            copyRecorded.fulfill()
        }
        defer {
            monitor.stop()
            observation.cancel()
        }

        pasteboard.setString("copy before start", forType: .string)
        monitor.start(preferences: enabledPreferences)
        wait(for: [copyRecorded], timeout: 5)
        XCTAssertEqual(store.items.first?.previewText, "copy before start")
    }

    func testClipboardMonitorKeepsOnlyLatestPendingChangeWhileProcessing() {
        let storeName = "ClipboardHistoryStoreTests.monitorLatestPending"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let pasteboard = TestPasteboardService()
        let store = makeStore(named: storeName)
        let firstStarted = expectation(description: "The first clipboard change starts processing")
        let changesRecorded = expectation(description: "The monitor records two clipboard changes")
        let (firstRelease, releaseFirst) = AsyncStream<Void>.makeStream()
        let observation = store.$items.first { $0.count == 2 }.sink { _ in
            changesRecorded.fulfill()
        }
        let monitor = ClipboardMonitor(
            store: store,
            pasteboard: pasteboard,
            workspace: TestWorkspaceService(),
            snapshotResolver: { content in
                guard let text = content.text else { return nil }
                if text == "first" {
                    firstStarted.fulfill()
                    var release = firstRelease.makeAsyncIterator()
                    _ = await release.next()
                }
                return .text(text)
            }
        )

        let preferences = enabledPreferences
        monitor.start(preferences: preferences)
        defer {
            monitor.stop()
            releaseFirst.finish()
            observation.cancel()
        }

        pasteboard.setString("first", forType: .string)
        monitor.update(preferences: preferences)
        wait(for: [firstStarted], timeout: 5)

        pasteboard.setString("superseded", forType: .string)
        monitor.update(preferences: preferences)
        pasteboard.setString("latest", forType: .string)
        monitor.update(preferences: preferences)

        releaseFirst.finish()
        wait(for: [changesRecorded], timeout: 5)

        XCTAssertEqual(Set(store.items.map(\.previewText)), ["first", "latest"])
    }

    func testClipboardMonitorDiscardsCopiesWhilePausedAndResumesCleanly() async {
        let storeName = "ClipboardHistoryStoreTests.monitorPause"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let pasteboard = TestPasteboardService()
        let store = makeStore(named: storeName)
        let monitor = ClipboardMonitor(store: store, pasteboard: pasteboard, workspace: TestWorkspaceService())
        monitor.start(preferences: enabledPreferences)
        monitor.pause(until: .distantFuture)
        pasteboard.setString("private while paused", forType: .string)
        try? await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(store.items.isEmpty)

        monitor.pause(until: nil)
        pasteboard.setString("record after resume", forType: .string)
        await waitUntil { store.items.first?.previewText == "record after resume" }
        monitor.stop()
        XCTAssertEqual(store.items.count, 1)
    }

    func testDefaultIgnoredAppsIncludeAdditionalPasswordManagers() {
        let preferences = ClipboardPreferences.default
        let managers = [
            ClipboardSourceApp(name: "mSecure", bundleIdentifier: "com.mseven.mSecure"),
            ClipboardSourceApp(name: "Keeper Password Manager", bundleIdentifier: "com.keepersecurity.passwordmanager"),
            ClipboardSourceApp(name: "RoboForm", bundleIdentifier: "com.siber.roboform"),
            ClipboardSourceApp(name: "Enpass", bundleIdentifier: "in.sinew.Enpass-Desktop"),
            ClipboardSourceApp(name: "KeeWeb", bundleIdentifier: "com.antelle.keeweb"),
            ClipboardSourceApp(name: "MacPass", bundleIdentifier: "com.hicknhacksoftware.MacPass"),
            ClipboardSourceApp(name: "Strongbox", bundleIdentifier: "com.strongboxsafe.Strongbox"),
            ClipboardSourceApp(name: "Secrets", bundleIdentifier: "com.outercorner.Secrets"),
            ClipboardSourceApp(name: "Buttercup", bundleIdentifier: "com.buttercup.desktop"),
            ClipboardSourceApp(name: "SafeInCloud", bundleIdentifier: "com.safe-in-cloud.SafeInCloud")
        ]

        for manager in managers {
            XCTAssertTrue(preferences.ignores(manager), "Expected default clipboard privacy filters to ignore \(manager.displayName).")
        }
    }

    func testRemoteClipboardMarkerWinsOverFrontmostFallbackSource() throws {
        let fallback = ClipboardSourceApp(name: "Microsoft Teams", bundleIdentifier: "com.microsoft.teams2")
        let sourceApp = ClipboardPasteboardReader.sourceApp(
            forPasteboardTypeNames: ["public.utf8-plain-text", ClipboardPasteboardReader.remoteClipboardTypeName],
            explicitSourceIdentifier: nil,
            fallbackSourceApp: fallback,
            workspace: TestWorkspaceService()
        )

        XCTAssertEqual(sourceApp?.name, "Universal Clipboard")
        XCTAssertEqual(sourceApp?.bundleIdentifier, ClipboardPasteboardReader.remoteClipboardTypeName)
    }

    func testExplicitPasteboardSourceWinsOverRemoteAndFrontmostSources() throws {
        let fallback = ClipboardSourceApp(name: "Microsoft Teams", bundleIdentifier: "com.microsoft.teams2")
        let sourceApp = ClipboardPasteboardReader.sourceApp(
            forPasteboardTypeNames: [
                "public.utf8-plain-text",
                ClipboardPasteboardReader.remoteClipboardTypeName,
                ClipboardPasteboardReader.sourceTypeName
            ],
            explicitSourceIdentifier: "com.apple.Safari",
            fallbackSourceApp: fallback,
            workspace: TestWorkspaceService()
        )

        XCTAssertEqual(sourceApp?.bundleIdentifier, "com.apple.Safari")
        XCTAssertNotEqual(sourceApp?.name, "Microsoft Teams")
    }

    func testSearchMatchesTextSourceAndType() {
        let storeName = "ClipboardHistoryStoreTests.search"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let store = makeStore(named: storeName)
        store.recordText(
            "https://example.com/snip",
            sourceApp: ClipboardSourceApp(name: "Safari", bundleIdentifier: "com.apple.Safari"),
            preferences: .default
        )

        let item = try! XCTUnwrap(store.items.first)
        XCTAssertTrue(item.matchesSearchQuery("example"))
        XCTAssertTrue(item.matchesSearchQuery("Safari"))
        XCTAssertTrue(item.matchesSearchQuery("Link"))
        XCTAssertFalse(item.matchesSearchQuery("missing"))
    }

    func testPlainTextSanitizationAppliesOnlyToTextLikeItems() {
        let textItem = ClipboardItem(
            id: UUID(),
            kind: .text("Styled text"),
            previewText: "Styled text",
            searchableText: "Styled text",
            sourceApp: nil,
            copiedAt: Date(),
            isPinned: false,
            contentHash: "text",
            byteSize: 11
        )
        let linkItem = ClipboardItem(
            id: UUID(),
            kind: .link("https://example.com"),
            previewText: "Example",
            searchableText: "https://example.com Example",
            sourceApp: nil,
            copiedAt: Date(),
            isPinned: false,
            contentHash: "link",
            byteSize: 19
        )
        let imageItem = ClipboardItem(
            id: UUID(),
            kind: .image(assetName: "image.png"),
            previewText: "Image",
            searchableText: "Image",
            sourceApp: nil,
            copiedAt: Date(),
            isPinned: false,
            contentHash: "image",
            byteSize: 1024
        )

        XCTAssertEqual(textItem.plainTextValue, "Styled text")
        XCTAssertEqual(linkItem.plainTextValue, "https://example.com")
        XCTAssertTrue(textItem.supportsPlainTextSanitization)
        XCTAssertTrue(linkItem.supportsPlainTextSanitization)
        XCTAssertNil(imageItem.plainTextValue)
        XCTAssertFalse(imageItem.supportsPlainTextSanitization)
    }

    func testImageFileURLsAreReadAsImageSnapshotsWithFilenameMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClipboardHistoryStoreTests.imageFileURL", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let imageURL = directory.appendingPathComponent("image000000.jpg")
        let imageData = try XCTUnwrap(Self.jpegData())
        try imageData.write(to: imageURL)

        let snapshot = try XCTUnwrap(ClipboardPasteboardReader.imageFileSnapshot(for: [imageURL]))
        guard case let .imageData(data, title, searchableText) = snapshot else {
            return XCTFail("Expected image data for copied image file URLs.")
        }

        XCTAssertFalse(data.isEmpty)
        XCTAssertEqual(title, "image000000.jpg")
        XCTAssertTrue(searchableText?.contains("image000000.jpg") == true)
    }

    func testWebURLsReadFromPasteboardURLObjectsAreLinksNotFiles() throws {
        let storeName = "ClipboardHistoryStoreTests.webURL"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let webURL = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=abc123"))
        let snapshot = try XCTUnwrap(ClipboardPasteboardReader.webURLSnapshot(for: [webURL], title: "Demo Video"))
        guard case let .link(urlString, title, _) = snapshot else {
            return XCTFail("Expected link data for web URL pasteboard objects.")
        }

        let store = makeStore(named: storeName)
        store.recordLink(
            urlString,
            title: title,
            sourceApp: ClipboardSourceApp(name: "Safari", bundleIdentifier: "com.apple.Safari"),
            preferences: .default
        )

        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.kind.filter, .links)
        XCTAssertEqual(item.title, "Demo Video")
        XCTAssertTrue(item.matchesSearchQuery("youtube.com/watch"))
        XCTAssertTrue(item.matchesSearchQuery("Safari"))
    }

    func testHistoryIndexAndImageAssetsAreEncryptedAndReloadable() throws {
        let storeName = "ClipboardHistoryStoreTests.encryption"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let store = makeStore(named: storeName)
        store.recordText("highly sensitive test value", sourceApp: nil, preferences: .default)
        let imageData = Data(repeating: 42, count: 128)
        store.recordImageData(imageData, sourceApp: nil, preferences: .default)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(storeName, isDirectory: true)
        let indexData = try Data(contentsOf: root.appendingPathComponent("clipboard-history.json"))
        XCTAssertTrue(indexData.starts(with: ClipboardHistoryCryptor.envelopeMagic))
        XCTAssertNil(String(data: indexData, encoding: .utf8)?.range(of: "highly sensitive test value"))

        let assets = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("assets", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(assets.isEmpty)
        XCTAssertTrue(try Data(contentsOf: XCTUnwrap(assets.first)).starts(with: ClipboardHistoryCryptor.envelopeMagic))

        let reloaded = makeStore(named: storeName)
        XCTAssertEqual(reloaded.items.count, 2)
        let imageItem = try XCTUnwrap(reloaded.items.first(where: { $0.kind.filter == .images }))
        XCTAssertEqual(reloaded.dataForPasteboard(for: imageItem), imageData)
    }

    func testDisabledHistoryDefersStoredHistoryAndKeyAccessUntilOptIn() throws {
        let storeName = "ClipboardHistoryStoreTests.deferredKeyAccess"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(storeName, isDirectory: true)
        let writer = ClipboardHistoryStore(baseURL: root, keyProvider: TestClipboardEncryptionKeyProvider())
        writer.recordText("stored before restart", sourceApp: nil, preferences: .default)

        let countingProvider = CountingClipboardEncryptionKeyProvider()
        let disabledStore = ClipboardHistoryStore(
            baseURL: root,
            keyProvider: countingProvider,
            loadStoredHistory: false
        )

        XCTAssertEqual(countingProvider.requestCount, 0)
        XCTAssertTrue(disabledStore.items.isEmpty)

        disabledStore.activateStorage()

        XCTAssertEqual(countingProvider.requestCount, 1)
        XCTAssertEqual(disabledStore.items.first?.previewText, "stored before restart")

        disabledStore.deactivateStorage()
        XCTAssertTrue(disabledStore.items.isEmpty)

        disabledStore.activateStorage()
        XCTAssertEqual(countingProvider.requestCount, 2)
        XCTAssertEqual(disabledStore.items.first?.previewText, "stored before restart")
    }

    func testCorruptIndexIsPreservedAndReported() throws {
        let storeName = "ClipboardHistoryStoreTests.corrupt"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(storeName, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: root.appendingPathComponent("clipboard-history.json"))

        let store = makeStore(named: storeName)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNotNil(store.recoveryMessage)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(files.contains(where: { $0.hasPrefix("clipboard-history-corrupt-") }))
    }

    func testRichRepresentationsAndMultiplePasteboardItemsRoundTrip() throws {
        let storeName = "ClipboardHistoryStoreTests.representations"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let store = makeStore(named: storeName)
        let snapshots = [
            PasteboardItemSnapshot(representations: [
                PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.string.rawValue, data: Data("Styled".utf8)),
                PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.rtf.rawValue, data: Data("{\\rtf1 Styled}".utf8))
            ]),
            PasteboardItemSnapshot(representations: [
                PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.string.rawValue, data: Data("Second".utf8))
            ])
        ]

        store.recordText("Styled", sourceApp: nil, preferences: .default, pasteboardItems: snapshots)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(store.pasteboardItemSnapshots(for: item), snapshots)
    }

    func testRetentionExpiresOnlyUnpinnedItems() throws {
        let storeName = "ClipboardHistoryStoreTests.retention"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let store = makeStore(named: storeName)
        var preferences = ClipboardPreferences.default
        preferences.retentionDays = 7
        let oldDate = Calendar.current.date(byAdding: .day, value: -30, to: Date())!
        store.recordText("old pinned", sourceApp: nil, preferences: .default, copiedAt: oldDate)
        store.togglePinned(try XCTUnwrap(store.items.first))
        store.recordText("old unpinned", sourceApp: nil, preferences: .default, copiedAt: oldDate)
        store.recordText("current", sourceApp: nil, preferences: .default)

        store.prune(using: preferences)
        XCTAssertEqual(Set(store.items.map(\.previewText)), ["old pinned", "current"])
    }

    func testMaximumItemSizeRejectsOversizedPayloadBeforeWritingAssets() throws {
        let storeName = "ClipboardHistoryStoreTests.itemLimit"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let store = makeStore(named: storeName)
        var preferences = ClipboardPreferences.default
        preferences.maxItemSizeMB = 1
        store.recordImageData(Data(repeating: 1, count: 2 * 1_024 * 1_024), sourceApp: nil, preferences: preferences)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testSemanticTextTypesAreIndexed() throws {
        let storeName = "ClipboardHistoryStoreTests.semantic"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let store = makeStore(named: storeName)
        store.recordText(#"{"name":"Snip"}"#, sourceApp: nil, preferences: .default)
        let json = try XCTUnwrap(store.items.first)
        XCTAssertEqual(json.semanticType, .json)
        XCTAssertTrue(json.matchesSearchQuery("JSON"))

        store.recordText("#12ab34", sourceApp: nil, preferences: .default)
        XCTAssertEqual(store.items.first?.semanticType, .color)
    }

    func testAddingExistingCollectionPreservesMembershipAcrossReload() throws {
        let name = "ClipboardHistoryStoreTests.addCollection"
        removeStore(named: name)
        defer { removeStore(named: name) }
        let store = makeStore(named: name)
        store.recordText("release checklist", sourceApp: nil, preferences: .default)
        let originalItem = try XCTUnwrap(store.items.first)
        store.addCollection("Shipping", for: originalItem)
        // Reuse the original value to model a stale row and normalize case/space.
        store.addCollection(" shipping ", for: originalItem)
        XCTAssertEqual(store.items.first?.collectionNames, ["Shipping"])
        let reloaded = makeStore(named: name)
        XCTAssertEqual(reloaded.items.first?.collectionNames, ["Shipping"])
        XCTAssertTrue(reloaded.items.first?.matchesSearchQuery("shipping") == true)
        reloaded.toggleCollection("Shipping", for: try XCTUnwrap(reloaded.items.first))
        XCTAssertEqual(reloaded.items.first?.collectionNames, [])
    }

    func testNamedCollectionsPersistAcrossReloadAndRemainSearchable() throws {
        let storeName = "ClipboardHistoryStoreTests.collections"
        removeStore(named: storeName)
        defer { removeStore(named: storeName) }
        let store = makeStore(named: storeName)
        store.recordText("release checklist", sourceApp: nil, preferences: .default)
        store.toggleCollection("Shipping", for: try XCTUnwrap(store.items.first))

        let reloaded = makeStore(named: storeName)
        let item = try XCTUnwrap(reloaded.items.first)
        XCTAssertEqual(item.collectionNames, ["Shipping"])
        XCTAssertTrue(item.matchesSearchQuery("shipping"))
    }

    func testEmptyExplicitSourceFallsBackToFrontmostApplication() throws {
        let fallback = ClipboardSourceApp(name: "Notes", bundleIdentifier: "com.apple.Notes")
        let source = ClipboardPasteboardReader.sourceApp(
            forPasteboardTypeNames: [ClipboardPasteboardReader.sourceTypeName],
            explicitSourceIdentifier: "  ",
            fallbackSourceApp: fallback,
            workspace: TestWorkspaceService()
        )
        XCTAssertEqual(source, fallback)
    }

    func testFailedTransactionalWriteRestoresPreviousClipboard() throws {
        let pasteboard = TestPasteboardService()
        pasteboard.setString("keep me", forType: .string)
        pasteboard.failNextSnapshotWrite()
        let replacement = [PasteboardItemSnapshot(representations: [
            PasteboardRepresentationSnapshot(typeIdentifier: NSPasteboard.PasteboardType.string.rawValue, data: Data("replacement".utf8))
        ])]

        XCTAssertFalse(ClipboardPasteboardTransaction.commit(
            pasteboard: pasteboard,
            preparedItems: replacement,
            fallbackWrite: { false }
        ))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep me")
    }

    private static func jpegData() -> Data? {
        guard let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: representation)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 2, height: 2).fill()
        NSGraphicsContext.restoreGraphicsState()

        return representation.representation(using: .jpeg, properties: [:])
    }

}

nonisolated struct TestClipboardEncryptionKeyProvider: ClipboardEncryptionKeyProviding {
    func encryptionKey() throws -> SymmetricKey {
        SymmetricKey(data: Data(repeating: 0x5a, count: 32))
    }
}

nonisolated private final class CountingClipboardEncryptionKeyProvider: ClipboardEncryptionKeyProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequestCount = 0

    var requestCount: Int {
        lock.withLock { storedRequestCount }
    }

    func encryptionKey() throws -> SymmetricKey {
        lock.withLock {
            storedRequestCount += 1
        }
        return SymmetricKey(data: Data(repeating: 0x5a, count: 32))
    }
}
