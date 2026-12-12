import Foundation

nonisolated enum TemporaryVideoMediaManager {
    static let recordingPrefix = "SnipSnipSnip-"
    static let exportAttemptPrefix = "SnipSnipSnip-export-"
    private static let ownedFileExtensions: Set<String> = ["mp4", "mov"]

    static let currentRunID = UUID()

    static func namespaceDirectory(in temporaryDirectory: URL, namespace: AppNamespace = .current) -> URL {
        temporaryDirectory.appendingPathComponent(namespace.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("Video", isDirectory: true)
    }

    private static func runDirectory(files: any FileSystemServicing) -> URL {
        namespaceDirectory(in: files.temporaryDirectory)
            .appendingPathComponent(currentRunID.uuidString, isDirectory: true)
    }

    static func recordingOutputURL(
        files: any FileSystemServicing = SystemFileService(),
        format: VideoExportFormat = .mp4
    ) throws -> URL {
        try allocateURL(prefix: recordingPrefix, format: format, files: files)
    }

    static func exportAttemptURL(
        files: any FileSystemServicing = SystemFileService(),
        format: VideoExportFormat
    ) throws -> URL {
        try allocateURL(prefix: exportAttemptPrefix, format: format, files: files)
    }

    private static func allocateURL(prefix: String, format: VideoExportFormat, files: any FileSystemServicing) throws -> URL {
        let directory = runDirectory(files: files)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(prefix)\(UUID().uuidString)")
            .appendingPathExtension(format.fileExtension)
    }

    static func isOwnedTemporaryMediaURL(
        _ url: URL,
        files: any FileSystemServicing = SystemFileService()
    ) -> Bool {
        let standardizedURL = url.standardizedFileURL
        let temporaryDirectoryURL = runDirectory(files: files).standardizedFileURL

        guard standardizedURL.deletingLastPathComponent() == temporaryDirectoryURL else {
            return false
        }

        return isOwnedTemporaryMediaFileName(standardizedURL.lastPathComponent)
    }

    static func isOwnedTemporaryMediaFileName(_ fileName: String) -> Bool {
        let nsFileName = fileName as NSString
        let pathExtension = nsFileName.pathExtension.lowercased()

        guard ownedFileExtensions.contains(pathExtension) else {
            return false
        }

        let baseName = nsFileName.deletingPathExtension
        for prefix in [exportAttemptPrefix, recordingPrefix] where baseName.hasPrefix(prefix) {
            if UUID(uuidString: String(baseName.dropFirst(prefix.count))) != nil { return true }
        }
        return false
    }
}
