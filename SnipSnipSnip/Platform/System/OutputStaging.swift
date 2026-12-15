import Darwin
import Foundation

/// Files and editable packages must be staged on the destination volume for an atomic rename.
nonisolated enum OutputStaging {
    static func makeDirectory(for destination: URL) throws -> URL {
        // A save-panel grant may cover only the selected file, not arbitrary siblings.
        try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination, create: true
        )
    }

    static func installNewItem(_ staged: URL, at destination: URL) throws {
        try Task.checkCancellation()
        // An existence check followed by move/replace can clobber a concurrent writer.
        // Fail closed on volumes that don't support exclusive rename.
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw CocoaError(.fileWriteFileExists) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
