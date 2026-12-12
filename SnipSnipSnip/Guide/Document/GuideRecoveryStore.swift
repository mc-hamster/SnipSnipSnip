import Foundation

nonisolated final class GuideRecoveryStore: @unchecked Sendable {
    private let lock = NSLock()
    private let files: any FileSystemServicing
    let rootURL: URL

    init(files: any FileSystemServicing = SystemFileService(), rootURL: URL? = nil) {
        self.files = files
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? files.temporaryDirectory
            self.rootURL = support
                .appendingPathComponent(AppNamespace.current.supportDirectoryName, isDirectory: true)
                .appendingPathComponent("Recovery/Guides", isDirectory: true)
        }
    }

    func save(_ document: EditableGuideDocument) throws {
        guard !document.project.isPrivate else { return }
        lock.lock(); defer { lock.unlock() }
        try files.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let url = recoveryURL(for: document.project.id)
        try SSSGuideDocumentPackage.saveRecoveryCheckpoint(document: document, to: url, files: files)
    }

    func newestRecoveryURL() -> URL? {
        lock.lock(); defer { lock.unlock() }
        return committedRecoveryURLs().first
    }

    private func committedRecoveryURLs() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { url -> (url: URL, date: Date)? in
            guard url.pathExtension.lowercased() == "sssguide" else { return nil }
            let manifest = url.appendingPathComponent(SSSGuideDocumentPackage.manifestFilename)
            guard let date = try? manifest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (url, date)
        }.sorted { $0.date > $1.date }.map(\.url)
    }

    func loadNewest() throws -> EditableGuideDocument? {
        lock.lock(); defer { lock.unlock() }
        var firstError: Error?
        for url in committedRecoveryURLs() {
            do { return try SSSGuideDocumentPackage.load(from: url, files: files) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
        return nil
    }

    func remove(projectID: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? files.removeItem(at: recoveryURL(for: projectID))
    }

    private func recoveryURL(for projectID: UUID) -> URL {
        rootURL.appendingPathComponent(projectID.uuidString.lowercased()).appendingPathExtension("sssguide")
    }
}
