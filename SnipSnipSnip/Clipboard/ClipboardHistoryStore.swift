import AppKit
import Combine
import CryptoKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class ClipboardHistoryStore: ObservableObject {
    private struct StoredState: Codable {
        var schemaVersion: Int?
        var items: [ClipboardItem]
        var pendingDeletions: [ClipboardPendingDeletion]?

        init(schemaVersion: Int? = 2, items: [ClipboardItem], pendingDeletions: [ClipboardPendingDeletion] = []) {
            self.schemaVersion = schemaVersion
            self.items = items
            self.pendingDeletions = pendingDeletions
        }
    }

    private let fileManager: FileManager
    private let rootURL: URL
    private let assetsURL: URL
    private let indexURL: URL
    private let cryptor: ClipboardHistoryCryptor
    private let imageCache = NSCache<NSString, NSImage>()
    @Published private(set) var isStorageAvailable: Bool
    private var hasLoadedStoredHistory: Bool

    @Published private(set) var items: [ClipboardItem]
    @Published private(set) var recoveryMessage: String?
    @Published private(set) var storageWriteErrorMessage: String?
    @Published private(set) var pendingDeletions: [ClipboardPendingDeletion] = []
    private var pendingAssetRemovals = Set<String>()
    private var deletionExpiryTask: Task<Void, Never>?

    var canUndoDeletion: Bool { pendingDeletions.contains { $0.expiresAt > Date() } }

    deinit { deletionExpiryTask?.cancel() }

    init(
        fileManager: FileManager = .default,
        baseURL: URL? = nil,
        keyProvider: any ClipboardEncryptionKeyProviding = SystemClipboardEncryptionKeyProvider(),
        loadStoredHistory: Bool = true
    ) {
        self.fileManager = fileManager
        cryptor = ClipboardHistoryCryptor(keyProvider: keyProvider)

        let resolvedRootURL = baseURL ?? Self.defaultHistoryURL(fileManager: fileManager)
        rootURL = resolvedRootURL
        assetsURL = resolvedRootURL.appendingPathComponent("assets", isDirectory: true)
        indexURL = resolvedRootURL.appendingPathComponent("clipboard-history.json")

        recoveryMessage = nil
        isStorageAvailable = false
        hasLoadedStoredHistory = false
        items = []

        if loadStoredHistory {
            activateStorage()
        }
    }

    func activateStorage() {
        guard !hasLoadedStoredHistory else {
            return
        }

        hasLoadedStoredHistory = true
        isStorageAvailable = true
        recoveryMessage = nil

        guard fileManager.fileExists(atPath: indexURL.path) else { return }
        let storedData: Data
        do {
            storedData = try Data(contentsOf: indexURL)
        } catch {
            isStorageAvailable = false
            recoveryMessage = "Clipboard History could not be read. Existing history was left untouched. Check storage access, then try again."
            return
        }

        do {
            let decrypted = try cryptor.decryptIfNeeded(storedData)
            let state = try JSONDecoder().decode(StoredState.self, from: decrypted.data)
            items = state.items.sorted(by: Self.timelineSort)
            pendingDeletions = state.pendingDeletions ?? []
            let imageMigration = migrateImageIdentities()
            expireDeletedItems()
            scheduleDeletionExpiry()
            migrateAssetsToEncryption()
            if !decrypted.wasEncrypted || imageMigration.changed {
                pendingAssetRemovals.formUnion(imageMigration.obsoleteAssets)
                persist()
            }
        } catch {
            items = []
            if error is ClipboardEncryptionError {
                isStorageAvailable = false
                recoveryMessage = "Encrypted Clipboard History is temporarily unavailable because its Keychain key could not be opened. Existing history was left untouched."
            } else {
                recoveryMessage = "Clipboard History found a damaged index and started a fresh history. The damaged file was preserved for recovery."
                let recoveryURL = rootURL.appendingPathComponent("clipboard-history-corrupt-\(UUID().uuidString).data")
                try? fileManager.copyItem(at: indexURL, to: recoveryURL)
            }
        }
    }

    func deactivateStorage() {
        deletionExpiryTask?.cancel()
        pendingDeletions = []
        items = []
        imageCache.removeAllObjects()
        recoveryMessage = nil
        storageWriteErrorMessage = nil
        isStorageAvailable = false
        hasLoadedStoredHistory = false
    }

    func retryStorage() {
        if !isStorageAvailable {
            hasLoadedStoredHistory = false
            activateStorage()
        } else {
            persist()
            if storageWriteErrorMessage == nil { recoveryMessage = nil }
        }
    }

    static func defaultHistoryURL(fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return applicationSupport
            .appendingPathComponent(AppNamespace.current.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("Clipboard", isDirectory: true)
    }

    func recordText(
        _ text: String,
        sourceApp: ClipboardSourceApp?,
        preferences: ClipboardPreferences,
        copiedAt: Date = Date(),
        pasteboardItems: [PasteboardItemSnapshot] = []
    ) {
        guard isStorageAvailable else { return }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            return
        }

        let isLink = URL(string: trimmedText).map { ["http", "https", "mailto"].contains($0.scheme?.localizedLowercase ?? "") } ?? false
        if isLink {
            recordLink(
                trimmedText,
                sourceApp: sourceApp,
                preferences: preferences,
                copiedAt: copiedAt,
                pasteboardItems: pasteboardItems
            )
            return
        }

        let payloadByteSize = Self.payloadByteSize(pasteboardItems)
        guard Int64(text.utf8.count) + payloadByteSize <= preferences.sanitized().maxItemSizeBytes else { return }

        let kind: ClipboardItemKind = .text(text)
        let preview = Self.previewText(for: text)
        let payloadResult = try? storedPayload(from: pasteboardItems)
        let byteSize = Int64(text.data(using: .utf8)?.count ?? 0) + (payloadResult?.byteSize ?? 0)
        var item = ClipboardItem(
            id: UUID(),
            kind: kind,
            previewText: preview,
            searchableText: text,
            sourceApp: sourceApp,
            copiedAt: copiedAt,
            isPinned: false,
            contentHash: Self.contentHash(
                prefix: kind.typeLabel,
                data: Data(text.utf8),
                pasteboardItems: pasteboardItems
            ),
            byteSize: byteSize,
            storedPayload: payloadResult?.payload,
            semanticType: Self.semanticType(for: text)
        )

        item.normalizedSearchText = Self.normalizedSearchText(for: item)

        upsert(item, preferences: preferences)
    }

    func recordLink(
        _ urlString: String,
        title: String? = nil,
        searchableText: String? = nil,
        sourceApp: ClipboardSourceApp?,
        preferences: ClipboardPreferences,
        copiedAt: Date = Date(),
        pasteboardItems: [PasteboardItemSnapshot] = []
    ) {
        guard isStorageAvailable else { return }
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            return
        }

        let normalizedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = normalizedTitle?.isEmpty == false ? normalizedTitle! : trimmedURL
        let resolvedSearchableText = searchableText ?? [preview, trimmedURL]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let payloadByteSize = Self.payloadByteSize(pasteboardItems)
        guard Int64(resolvedSearchableText.utf8.count) + payloadByteSize <= preferences.sanitized().maxItemSizeBytes else { return }
        let payloadResult = try? storedPayload(from: pasteboardItems)
        let byteSize = Int64(resolvedSearchableText.data(using: .utf8)?.count ?? 0) + (payloadResult?.byteSize ?? 0)
        let kind: ClipboardItemKind = .link(trimmedURL)
        var item = ClipboardItem(
            id: UUID(),
            kind: kind,
            previewText: Self.previewText(for: preview),
            searchableText: resolvedSearchableText,
            sourceApp: sourceApp,
            copiedAt: copiedAt,
            isPinned: false,
            contentHash: Self.contentHash(
                prefix: kind.typeLabel,
                data: Data(trimmedURL.utf8),
                pasteboardItems: pasteboardItems
            ),
            byteSize: byteSize,
            storedPayload: payloadResult?.payload
        )

        item.normalizedSearchText = Self.normalizedSearchText(for: item)

        upsert(item, preferences: preferences)
    }

    func recordFileURLs(
        _ urls: [URL],
        sourceApp: ClipboardSourceApp?,
        preferences: ClipboardPreferences,
        copiedAt: Date = Date(),
        pasteboardItems: [PasteboardItemSnapshot] = []
    ) {
        guard isStorageAvailable else { return }
        let paths = urls.filter(\.isFileURL).map(\.path).filter { !$0.isEmpty }
        guard !paths.isEmpty else {
            return
        }

        let preview = paths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
        let searchableText = paths.joined(separator: " ")
        guard Int64(searchableText.utf8.count) + Self.payloadByteSize(pasteboardItems) <= preferences.sanitized().maxItemSizeBytes else { return }
        let payloadResult = try? storedPayload(from: pasteboardItems)
        let payloadSize = payloadResult?.byteSize ?? 0
        var item = ClipboardItem(
            id: UUID(),
            kind: .fileURLs(paths),
            previewText: preview,
            searchableText: searchableText,
            sourceApp: sourceApp,
            copiedAt: copiedAt,
            isPinned: false,
            contentHash: Self.contentHash(
                prefix: "Files",
                data: Data(searchableText.utf8),
                pasteboardItems: pasteboardItems
            ),
            byteSize: Int64(searchableText.data(using: .utf8)?.count ?? 0) + payloadSize,
            storedPayload: payloadResult?.payload
        )

        item.normalizedSearchText = Self.normalizedSearchText(for: item)

        upsert(item, preferences: preferences)
    }

    func recordImageData(
        _ data: Data,
        sourceApp: ClipboardSourceApp?,
        preferences: ClipboardPreferences,
        copiedAt: Date = Date(),
        title: String = "Image",
        searchableText: String? = nil,
        pasteboardItems: [PasteboardItemSnapshot] = []
    ) {
        guard isStorageAvailable else { return }
        guard Int64(data.count) + Self.payloadByteSize(pasteboardItems, excludingMatching: data) <= preferences.sanitized().maxItemSizeBytes else { return }
        let hash = Self.imageContentHash(data: data, pasteboardItems: pasteboardItems)
        let assetName = "\(UUID().uuidString).png"
        let previewText = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Image" : title
        let resolvedSearchableText = searchableText ?? previewText

        do {
            try ensureDirectories()
            try writeEncryptedAsset(data, named: assetName)
            let payloadResult = try storedPayload(
                from: pasteboardItems,
                reusingAssetName: assetName,
                forData: data
            )
            var item = ClipboardItem(
                id: UUID(),
                kind: .image(assetName: assetName),
                previewText: previewText,
                searchableText: resolvedSearchableText,
                sourceApp: sourceApp,
                copiedAt: copiedAt,
                isPinned: false,
                contentHash: hash,
                byteSize: Int64(data.count) + payloadResult.byteSize,
                storedPayload: payloadResult.payload
            )
            item.normalizedSearchText = Self.normalizedSearchText(for: item)
            upsert(item, preferences: preferences)
        } catch {
            try? fileManager.removeItem(at: assetsURL.appendingPathComponent(assetName))
        }
    }

    func recordSnip(
        pngData: Data,
        title: String,
        searchableText: String,
        sessionID: UUID?,
        preferences: ClipboardPreferences,
        copiedAt: Date = Date()
    ) {
        guard isStorageAvailable else { return }
        guard Int64(pngData.count) <= preferences.sanitized().maxItemSizeBytes else { return }
        let hash = Self.contentHash(prefix: "Snip", data: pngData)
        let assetName = "\(UUID().uuidString).png"

        do {
            try ensureDirectories()
            try writeEncryptedAsset(pngData, named: assetName)
            var item = ClipboardItem(
                id: UUID(),
                kind: .snip(assetName: assetName, sessionID: sessionID, title: title),
                previewText: title,
                searchableText: searchableText,
                sourceApp: ClipboardSourceApp(name: AppBranding.displayName, bundleIdentifier: Bundle.main.bundleIdentifier),
                copiedAt: copiedAt,
                isPinned: false,
                contentHash: hash,
                byteSize: Int64(pngData.count)
            )
            item.normalizedSearchText = Self.normalizedSearchText(for: item)
            upsert(item, preferences: preferences)
        } catch {
            try? fileManager.removeItem(at: assetsURL.appendingPathComponent(assetName))
        }
    }

    func assetURL(for item: ClipboardItem) -> URL? {
        switch item.kind {
        case let .image(assetName), let .snip(assetName, _, _):
            return assetsURL.appendingPathComponent(assetName)
        case .text, .link, .fileURLs:
            return nil
        }
    }

    func image(for item: ClipboardItem) -> NSImage? {
        let cacheKey = item.id.uuidString as NSString
        if let cached = imageCache.object(forKey: cacheKey) {
            return cached
        }
        guard let assetURL = assetURL(for: item) else {
            return nil
        }

        guard let storedData = try? Data(contentsOf: assetURL),
              let decrypted = try? cryptor.decryptIfNeeded(storedData).data else {
            return nil
        }
        guard let image = NSImage(data: decrypted) else { return nil }
        let maxDimension: CGFloat = 512
        let scale = min(1, maxDimension / max(image.size.width, image.size.height))
        let thumbnailSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let thumbnail = NSImage(size: thumbnailSize)
        thumbnail.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: thumbnailSize))
        thumbnail.unlockFocus()
        imageCache.setObject(thumbnail, forKey: cacheKey)
        return thumbnail
    }

    func dataForPasteboard(for item: ClipboardItem) -> Data? {
        guard let assetURL = assetURL(for: item) else {
            return nil
        }

        guard let storedData = try? Data(contentsOf: assetURL) else { return nil }
        return try? cryptor.decryptIfNeeded(storedData).data
    }

    func pasteboardItemSnapshots(for item: ClipboardItem) -> [PasteboardItemSnapshot]? {
        guard let payload = item.storedPayload else { return nil }
        let snapshots = payload.items.compactMap { storedItem -> PasteboardItemSnapshot? in
            let representations = storedItem.representations.compactMap { representation -> PasteboardRepresentationSnapshot? in
                let data: Data?
                switch representation.value {
                case let .inlineData(inlineData):
                    data = inlineData
                case let .assetName(assetName):
                    let url = assetsURL.appendingPathComponent(assetName)
                    guard let storedData = try? Data(contentsOf: url) else { return nil }
                    data = try? cryptor.decryptIfNeeded(storedData).data
                }
                guard let data, !data.isEmpty else { return nil }
                return PasteboardRepresentationSnapshot(typeIdentifier: representation.typeIdentifier, data: data)
            }
            return representations.isEmpty ? nil : PasteboardItemSnapshot(representations: representations)
        }
        return snapshots.count == payload.items.count ? snapshots : nil
    }

    func togglePinned(_ item: ClipboardItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            return
        }

        items[index].isPinned.toggle()
        items.sort(by: Self.timelineSort)
        persist()
    }

    func addCollection(_ collectionName: String, for item: ClipboardItem) {
        let normalizedName = collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let currentItem = items.first(where: { $0.id == item.id }),
              !currentItem.collectionNames.contains(where: {
                  $0.localizedCaseInsensitiveCompare(normalizedName) == .orderedSame
              }) else { return }
        toggleCollection(normalizedName, for: currentItem)
    }

    func toggleCollection(_ collectionName: String, for item: ClipboardItem) {
        let normalizedName = collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty,
              normalizedName.count <= 60,
              let index = items.firstIndex(where: { $0.id == item.id }) else {
            return
        }
        if let collectionIndex = items[index].collectionNames.firstIndex(where: {
            $0.localizedCaseInsensitiveCompare(normalizedName) == .orderedSame
        }) {
            items[index].collectionNames.remove(at: collectionIndex)
        } else {
            items[index].collectionNames.append(normalizedName)
            items[index].collectionNames.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        items[index].normalizedSearchText = Self.normalizedSearchText(for: items[index])
        persist()
    }

    func delete(_ item: ClipboardItem, now: Date = Date()) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            return
        }

        expireDeletedItems(now: now)
        pendingDeletions.append(ClipboardPendingDeletion(item: items[index], expiresAt: now.addingTimeInterval(30)))
        items.remove(at: index)
        persist()
        scheduleDeletionExpiry()
    }

    @discardableResult
    func undoDeletion(now: Date = Date()) -> UUID? {
        expireDeletedItems(now: now)
        guard let deletion = pendingDeletions.popLast() else { return nil }
        // If the same content was copied again, keep its newer assets and identity.
        if let index = items.firstIndex(where: { $0.contentHash == deletion.item.contentHash }) {
            items[index].isPinned = items[index].isPinned || deletion.item.isPinned
            for name in deletion.item.collectionNames where !items[index].collectionNames.contains(name) {
                items[index].collectionNames.append(name)
            }
            items[index].normalizedSearchText = Self.normalizedSearchText(for: items[index])
            queueAssetRemoval(for: deletion.item)
            let id = items[index].id
            items.sort(by: Self.timelineSort)
            persist()
            scheduleDeletionExpiry()
            return id
        }
        items.append(deletion.item)
        items.sort(by: Self.timelineSort)
        persist()
        scheduleDeletionExpiry()
        return deletion.item.id
    }

    func expireDeletedItems(now: Date = Date()) {
        let expired = pendingDeletions.filter { $0.expiresAt <= now }
        guard !expired.isEmpty else { return }
        expired.forEach {
            queueAssetRemoval(for: $0.item)
            imageCache.removeObject(forKey: $0.item.id.uuidString as NSString)
        }
        pendingDeletions.removeAll { $0.expiresAt <= now }
        persist()
    }

    private func scheduleDeletionExpiry() {
        deletionExpiryTask?.cancel()
        guard let deadline = pendingDeletions.map(\.expiresAt).min() else { return }
        deletionExpiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard let self else { return }
            expireDeletedItems()
            scheduleDeletionExpiry()
        }
    }

    func clearUnpinned() {
        pendingDeletions.filter { !$0.item.isPinned }.forEach { queueAssetRemoval(for: $0.item) }
        pendingDeletions.removeAll { !$0.item.isPinned }
        scheduleDeletionExpiry()
        let removedItems = items.filter { !$0.isPinned }
        removedItems.forEach(queueAssetRemoval)
        removedItems.forEach { imageCache.removeObject(forKey: $0.id.uuidString as NSString) }
        items.removeAll { !$0.isPinned }
        persist()
    }

    func clearAll() {
        pendingDeletions.forEach { queueAssetRemoval(for: $0.item) }
        pendingDeletions = []
        scheduleDeletionExpiry()
        items.forEach(queueAssetRemoval)
        imageCache.removeAllObjects()
        items.removeAll()
        persist()
    }

    func prune(using preferences: ClipboardPreferences) {
        pruneItems(using: preferences.sanitized())
        persist()
    }

    private func upsert(_ item: ClipboardItem, preferences: ClipboardPreferences) {
        var insertedItem = item

        if let existingIndex = items.firstIndex(where: { $0.contentHash == item.contentHash }) {
            if items[existingIndex].copiedAt > item.copiedAt {
                // These fresh assets were never added to an index.
                for name in Self.assetNames(for: item) {
                    try? fileManager.removeItem(at: assetsURL.appendingPathComponent(name))
                }
                return
            }
            insertedItem.id = items[existingIndex].id
            insertedItem.isPinned = items[existingIndex].isPinned
            insertedItem.collectionNames = items[existingIndex].collectionNames
            queueAssetRemoval(for: items[existingIndex])
            imageCache.removeObject(forKey: items[existingIndex].id.uuidString as NSString)
            items.remove(at: existingIndex)
        }

        items.insert(insertedItem, at: 0)
        items.sort(by: Self.timelineSort)
        pruneItems(using: preferences.sanitized())
        persist()
    }

    private func pruneItems(using preferences: ClipboardPreferences) {
        if preferences.retentionDays > 0,
           let cutoff = Calendar.current.date(byAdding: .day, value: -preferences.retentionDays, to: Date()) {
            let expiredItems = items.filter { !$0.isPinned && $0.copiedAt < cutoff }
            expiredItems.forEach(queueAssetRemoval)
            expiredItems.forEach { imageCache.removeObject(forKey: $0.id.uuidString as NSString) }
            items.removeAll { !$0.isPinned && $0.copiedAt < cutoff }
        }

        while items.count > preferences.maxItemCount,
              let removalIndex = items.lastIndex(where: { !$0.isPinned }) {
            queueAssetRemoval(for: items[removalIndex])
            imageCache.removeObject(forKey: items[removalIndex].id.uuidString as NSString)
            items.remove(at: removalIndex)
        }

        var totalSize = items.reduce(Int64(0)) { $0 + max($1.byteSize, 0) }
        while totalSize > preferences.maxStorageBytes,
              let removalIndex = items.lastIndex(where: { !$0.isPinned }) {
            totalSize = max(0, totalSize - max(items[removalIndex].byteSize, 0))
            queueAssetRemoval(for: items[removalIndex])
            imageCache.removeObject(forKey: items[removalIndex].id.uuidString as NSString)
            items.remove(at: removalIndex)
        }
    }

    private func persist() {
        guard isStorageAvailable else { return }
        do {
            try ensureDirectories()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(StoredState(items: items, pendingDeletions: pendingDeletions))
            let encryptedData = try cryptor.encrypt(data)
            try writeDataWithBestAvailableFileProtection(
                encryptedData,
                to: indexURL
            )
            removeUnreferencedAssetsAfterCommit()
            storageWriteErrorMessage = nil
        } catch {
            storageWriteErrorMessage = "Recent Clipboard History changes could not be saved. Keep the app open, check available disk space and storage access, then try again."
        }
    }

    private func ensureDirectories() throws {
        try fileManager.createDirectory(at: assetsURL, withIntermediateDirectories: true)
        var protectedRootURL = rootURL
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? protectedRootURL.setResourceValues(resourceValues)
        let spotlightExclusionURL = rootURL.appendingPathComponent(".metadata_never_index")
        if !fileManager.fileExists(atPath: spotlightExclusionURL.path) {
            try writeDataWithBestAvailableFileProtection(
                Data(),
                to: spotlightExclusionURL
            )
        }
    }

    private func queueAssetRemoval(for item: ClipboardItem) {
        pendingAssetRemovals.formUnion(Self.assetNames(for: item))
    }

    private func removeUnreferencedAssetsAfterCommit() {
        guard !pendingAssetRemovals.isEmpty else { return }
        let retained = Set((items + pendingDeletions.map(\.item)).flatMap(Self.assetNames))
        pendingAssetRemovals.subtract(retained)
        for name in pendingAssetRemovals {
            let url = assetsURL.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: url.path) || (try? fileManager.removeItem(at: url)) != nil {
                pendingAssetRemovals.remove(name)
            }
        }
    }

    private static func assetNames(for item: ClipboardItem) -> Set<String> {
        var assetNames = Set<String>()
        switch item.kind {
        case let .image(assetName), let .snip(assetName, _, _):
            assetNames.insert(assetName)
        default:
            break
        }
        item.storedPayload?.items.forEach { storedItem in
            storedItem.representations.forEach { representation in
                if case let .assetName(assetName) = representation.value {
                    assetNames.insert(assetName)
                }
            }
        }
        return assetNames
    }

    private func migrateImageIdentities() -> (changed: Bool, obsoleteAssets: Set<String>) {
        var changed = false
        func migrated(_ item: ClipboardItem) -> ClipboardItem {
            guard case .image = item.kind,
                  !item.contentHash.hasPrefix("image-v1:"),
                  let data = dataForPasteboard(for: item) else { return item }
            let snapshots: [PasteboardItemSnapshot]
            if let payload = item.storedPayload {
                // Do not collapse entries whose original selection is unreadable.
                guard let storedSnapshots = pasteboardItemSnapshots(for: item),
                      zip(storedSnapshots, payload.items).allSatisfy({
                          $0.representations.count == $1.representations.count
                      }) else { return item }
                snapshots = storedSnapshots
            } else {
                snapshots = []
            }
            var result = item
            result.contentHash = Self.imageContentHash(data: data, pasteboardItems: snapshots)
            changed = true
            return result
        }

        let previousAssets = Set(items.flatMap(Self.assetNames))
        var consolidated: [ClipboardItem] = []
        var imageIndices: [String: Int] = [:]
        for original in items {
            let item = migrated(original)
            guard case .image = item.kind, item.contentHash.hasPrefix("image-v1:") else {
                consolidated.append(item)
                continue
            }
            guard let index = imageIndices[item.contentHash] else {
                imageIndices[item.contentHash] = consolidated.count
                consolidated.append(item)
                continue
            }
            let existing = consolidated[index]
            var retained = existing.copiedAt >= item.copiedAt ? existing : item
            retained.id = existing.id
            retained.isPinned = existing.isPinned || item.isPinned
            for name in existing.collectionNames + item.collectionNames where !retained.collectionNames.contains(where: {
                $0.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) {
                retained.collectionNames.append(name)
            }
            retained.collectionNames.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            retained.normalizedSearchText = Self.normalizedSearchText(for: retained)
            consolidated[index] = retained
            changed = true
        }
        items = consolidated.sorted(by: Self.timelineSort)
        pendingDeletions = pendingDeletions.map {
            ClipboardPendingDeletion(item: migrated($0.item), expiresAt: $0.expiresAt)
        }
        return (changed, previousAssets.subtracting(Set(items.flatMap(Self.assetNames))))
    }

    private func writeEncryptedAsset(_ data: Data, named assetName: String) throws {
        let encryptedData = try cryptor.encrypt(data)
        try writeDataWithBestAvailableFileProtection(
            encryptedData,
            to: assetsURL.appendingPathComponent(assetName)
        )
    }

    private func writeDataWithBestAvailableFileProtection(
        _ data: Data,
        to url: URL
    ) throws {
        do {
            try data.write(
                to: url,
                options: [.atomic, .completeFileProtection]
            )
        } catch {
            // File protection can be unavailable to unsigned hosts or on some
            // macOS volumes. Clipboard payloads remain AES-GCM encrypted.
            try data.write(to: url, options: .atomic)
        }
    }

    private func migrateAssetsToEncryption() {
        let names = Set((items + pendingDeletions.map(\.item)).flatMap { item -> [String] in
            var names: [String] = []
            if let assetURL = assetURL(for: item) {
                names.append(assetURL.lastPathComponent)
            }
            item.storedPayload?.items.forEach { storedItem in
                storedItem.representations.forEach { representation in
                    if case let .assetName(assetName) = representation.value {
                        names.append(assetName)
                    }
                }
            }
            return names
        })

        for name in names {
            let url = assetsURL.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  !data.starts(with: ClipboardHistoryCryptor.envelopeMagic),
                  let encrypted = try? cryptor.encrypt(data) else {
                continue
            }
            try? writeDataWithBestAvailableFileProtection(encrypted, to: url)
        }
    }

    private func storedPayload(
        from snapshots: [PasteboardItemSnapshot],
        reusingAssetName: String? = nil,
        forData reusedData: Data? = nil
    ) throws -> (payload: ClipboardStoredPayload?, byteSize: Int64) {
        guard !snapshots.isEmpty else { return (nil, 0) }
        var writtenAssetNames: [String] = []
        var storedByteSize: Int64 = 0

        do {
            let items = try snapshots.map { snapshot in
                let representations = try snapshot.representations.map { representation in
                    let value: ClipboardStoredRepresentationValue
                    if let reusingAssetName, let reusedData, representation.data == reusedData {
                        value = .assetName(reusingAssetName)
                    } else if representation.data.count <= 64 * 1_024 {
                        value = .inlineData(representation.data)
                        storedByteSize += Int64(representation.data.count)
                    } else {
                        let assetName = "\(UUID().uuidString).clipdata"
                        try writeEncryptedAsset(representation.data, named: assetName)
                        writtenAssetNames.append(assetName)
                        storedByteSize += Int64(representation.data.count)
                        value = .assetName(assetName)
                    }
                    return ClipboardStoredRepresentation(
                        typeIdentifier: representation.typeIdentifier,
                        value: value
                    )
                }
                return ClipboardStoredPayloadItem(representations: representations)
            }
            return (ClipboardStoredPayload(items: items), storedByteSize)
        } catch {
            writtenAssetNames.forEach { try? fileManager.removeItem(at: assetsURL.appendingPathComponent($0)) }
            throw error
        }
    }

    private static func payloadByteSize(
        _ snapshots: [PasteboardItemSnapshot],
        excludingMatching excludedData: Data? = nil
    ) -> Int64 {
        snapshots.reduce(0) { partial, item in
            partial + item.representations.reduce(0) { subtotal, representation in
                subtotal + (representation.data == excludedData ? 0 : Int64(representation.data.count))
            }
        }
    }

    private static func normalizedSearchText(for item: ClipboardItem) -> String {
        [
            item.title,
            item.previewText,
            item.searchableText,
            item.sourceApp?.name,
            item.sourceApp?.bundleIdentifier,
            item.kind.typeLabel,
            item.semanticType?.label,
            item.collectionNames.joined(separator: " ")
        ]
        .compactMap { $0 }
        .joined(separator: " ")
        .localizedLowercase
    }

    private static func timelineSort(_ lhs: ClipboardItem, _ rhs: ClipboardItem) -> Bool {
        if lhs.isPinned != rhs.isPinned {
            return lhs.isPinned && !rhs.isPinned
        }

        return lhs.copiedAt > rhs.copiedAt
    }

    static func previewText(for text: String) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard collapsed.count > 160 else {
            return collapsed
        }

        return String(collapsed.prefix(157)) + "..."
    }

    static func contentHash(prefix: String, data: Data) -> String {
        let digest = SHA256.hash(data: Data(prefix.utf8) + data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func imageContentHash(data: Data, pasteboardItems: [PasteboardItemSnapshot]) -> String {
        "image-v1:" + (ClipboardImageIdentity.pixelHash(for: data, pasteboardItems: pasteboardItems)
            ?? contentHash(prefix: "Image", data: data, pasteboardItems: pasteboardItems))
    }

    private static func contentHash(
        prefix: String,
        data: Data,
        pasteboardItems: [PasteboardItemSnapshot]
    ) -> String {
        guard !pasteboardItems.isEmpty else { return contentHash(prefix: prefix, data: data) }
        var hasher = SHA256()
        hasher.update(data: Data(prefix.utf8))
        hasher.update(data: data)
        for item in pasteboardItems {
            hasher.update(data: Data([0]))
            for representation in item.representations.sorted(by: { $0.typeIdentifier < $1.typeIdentifier }) {
                hasher.update(data: Data(representation.typeIdentifier.utf8))
                hasher.update(data: representation.data)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func semanticType(for text: String) -> ClipboardSemanticType? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
            (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
           let data = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return .json
        }

        let colorPattern = #"^#(?:[0-9A-Fa-f]{3,4}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$"#
        if trimmed.range(of: colorPattern, options: .regularExpression) != nil {
            return .color
        }

        let emailPattern = #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#
        if trimmed.range(of: emailPattern, options: .regularExpression) != nil {
            return .email
        }

        let phonePattern = #"^\+?[0-9][0-9 ()\-.]{6,}[0-9]$"#
        if trimmed.range(of: phonePattern, options: .regularExpression) != nil {
            return .phoneNumber
        }

        let codeSignals = ["func ", "class ", "struct ", "const ", "let ", "var ", "import ", "=>", "</", "#!/"]
        if trimmed.contains("\n"), codeSignals.contains(where: trimmed.contains) {
            return .code
        }
        return nil
    }
}
