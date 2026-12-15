import Foundation

nonisolated enum ImageExportFileWriter {
    /// The caller keeps security-scoped access to the destination active for this operation.
    static func write(to destinationURL: URL, overwrite: Bool = true, encode: (URL) throws -> Void) throws {
        try Task.checkCancellation()
        let stagingDirectory = try OutputStaging.makeDirectory(for: destinationURL)
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }

        let stagedURL = stagingDirectory.appendingPathComponent(destinationURL.lastPathComponent)
        try encode(stagedURL)
        try install(stagedURL, at: destinationURL, overwrite: overwrite)
    }

    /// Async encoders retain the same staging, cancellation, and replacement guarantees.
    static func write(to destinationURL: URL, overwrite: Bool = true, encode: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let stagingDirectory = try OutputStaging.makeDirectory(for: destinationURL)
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }

        let stagedURL = stagingDirectory.appendingPathComponent(destinationURL.lastPathComponent)
        try await encode(stagedURL)
        try install(stagedURL, at: destinationURL, overwrite: overwrite)
    }

    private static func install(_ stagedURL: URL, at destinationURL: URL, overwrite: Bool) throws {
        guard overwrite else {
            return try OutputStaging.installNewItem(stagedURL, at: destinationURL)
        }
        try Task.checkCancellation()
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(
                destinationURL,
                withItemAt: stagedURL,
                backupItemName: nil,
                options: []
            )
        } else {
            try fileManager.moveItem(at: stagedURL, to: destinationURL)
        }
    }
}
