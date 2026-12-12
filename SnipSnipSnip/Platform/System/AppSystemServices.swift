import AppKit
import Foundation

protocol FileSystemServicing: Sendable {
    nonisolated var temporaryDirectory: URL { get }
    nonisolated func fileExists(atPath path: String) -> Bool
    nonisolated func directoryExists(at url: URL) -> Bool
    nonisolated func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool) throws
    nonisolated func removeItem(at url: URL) throws
    nonisolated func copyItem(at sourceURL: URL, to destinationURL: URL) throws
    nonisolated func reuseImmutableFile(at sourceURL: URL, to destinationURL: URL) throws
    nonisolated func moveItem(at sourceURL: URL, to destinationURL: URL) throws
    nonisolated func replaceItemAt(_ originalURL: URL, withItemAt newItemURL: URL) throws
    /// Returns the logical byte length without materializing the file.
    ///
    /// Package readers use this as a trust-boundary preflight before calling
    /// `readData(from:)`, so an untrusted sparse or oversized asset cannot be
    /// copied into memory first.
    nonisolated func fileSize(at url: URL) throws -> UInt64
    nonisolated func readData(from url: URL) throws -> Data
    /// Reads at most `maximumBytes`, failing if the file contains more data.
    /// Unlike a separate size check, the live implementation also bounds the
    /// actual read if the file changes between preflight and consumption.
    nonisolated func readData(from url: URL, maximumBytes: Int) throws -> Data
    nonisolated func writeData(_ data: Data, to url: URL, options: Data.WritingOptions) throws
}

extension FileSystemServicing {
    nonisolated func reuseImmutableFile(at sourceURL: URL, to destinationURL: URL) throws {
        try copyItem(at: sourceURL, to: destinationURL)
    }
}

protocol WorkspaceServicing: Sendable {
    nonisolated var frontmostApplicationProcessIdentifier: pid_t? { get }
    nonisolated var frontmostApplication: WorkspaceRunningApplicationSnapshot? { get }
    nonisolated var runningApplications: [WorkspaceRunningApplicationSnapshot] { get }
    nonisolated func applicationURL(forBundleIdentifier bundleIdentifier: String) -> URL?
    nonisolated func open(_ url: URL)
    @MainActor @discardableResult func activateApplication(processIdentifier: pid_t) -> Bool
    nonisolated func activateFileViewerSelecting(_ urls: [URL])
}

nonisolated struct WorkspaceRunningApplicationSnapshot: Sendable, Equatable {
    let processIdentifier: pid_t
    let activationPolicy: NSApplication.ActivationPolicy
    let bundleIdentifier: String?
    let localizedName: String?
    let bundleURL: URL?
}

nonisolated struct PasteboardRepresentationSnapshot: Equatable, Sendable {
    let typeIdentifier: String
    let data: Data
}

nonisolated struct PasteboardItemSnapshot: Equatable, Sendable {
    let representations: [PasteboardRepresentationSnapshot]
}

protocol ScreenTopologyProviding: Sendable {
    nonisolated var screens: [ScreenDisplaySnapshot] { get }
    nonisolated var mainScreen: ScreenDisplaySnapshot? { get }
    nonisolated func screen(containing point: CGPoint) -> ScreenDisplaySnapshot?
    nonisolated func screen(withDisplayID displayID: CGDirectDisplayID) -> ScreenDisplaySnapshot?
}

protocol MouseLocationProviding: Sendable {
    nonisolated var appKitGlobalLocation: CGPoint { get }
}

protocol ApplicationWindowFocusProviding: Sendable {
    nonisolated func preferredDisplayID() async -> CGDirectDisplayID?
}

protocol BundleIdentityProviding: Sendable {
    nonisolated var bundleIdentifier: String? { get }
    nonisolated var bundlePath: String { get }
}

protocol PasteboardServicing: Sendable {
    @MainActor var programmaticAccessPolicy: ClipboardAccessPolicy { get }
    @MainActor var changeCount: Int { get }
    @MainActor var typeNames: [String] { get }
    @MainActor @discardableResult func clearContents() -> Bool
    @MainActor func fileAndWebURLs() -> [URL]
    @MainActor func data(forType type: NSPasteboard.PasteboardType) -> Data?
    @MainActor func string(forType type: NSPasteboard.PasteboardType) -> String?
    @MainActor func itemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot]
    @MainActor func backgroundItemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot]
    @MainActor func rollbackItemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot]
    @MainActor @discardableResult func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool
    @MainActor @discardableResult func setData(_ data: Data, forType type: NSPasteboard.PasteboardType) -> Bool
    @MainActor @discardableResult func writeFileURLs(_ urls: [URL]) -> Bool
    @MainActor @discardableResult func writeItemSnapshots(_ items: [PasteboardItemSnapshot]) -> Bool
}

extension PasteboardServicing {
    @MainActor var programmaticAccessPolicy: ClipboardAccessPolicy { .allowed }
    @MainActor func backgroundItemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot] {
        guard programmaticAccessPolicy.allowsBackgroundRead else { return [] }
        return itemSnapshots(acceptedTypeIdentifiers: acceptedTypeIdentifiers)
    }
    @MainActor func rollbackItemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot] {
        guard programmaticAccessPolicy == .allowed else { return [] }
        let snapshots = itemSnapshots(acceptedTypeIdentifiers: acceptedTypeIdentifiers)
        return programmaticAccessPolicy == .allowed ? snapshots : []
    }
}

/// Recheck access between representations because a read can change macOS's policy.
@MainActor
enum PasteboardSnapshotReader {
    static func read<Item>(
        items: () -> [Item],
        types: (Item) -> [String],
        data: (Item, String) -> Data?,
        acceptedTypeIdentifiers: Set<String>,
        allowsRead: () -> Bool
    ) -> [PasteboardItemSnapshot] {
        guard allowsRead() else { return [] }
        var snapshots: [PasteboardItemSnapshot] = []
        for item in items() {
            var representations: [PasteboardRepresentationSnapshot] = []
            for type in types(item) where acceptedTypeIdentifiers.contains(type) {
                guard allowsRead() else { return [] }
                // Zero-byte representations include concealed/transient markers.
                // A rollback must preserve them with the original content.
                if let value = data(item, type) {
                    representations.append(PasteboardRepresentationSnapshot(typeIdentifier: type, data: value))
                }
            }
            if !representations.isEmpty {
                snapshots.append(PasteboardItemSnapshot(representations: representations))
            }
        }
        return allowsRead() ? snapshots : []
    }
}

protocol ClockProviding: Sendable {
    nonisolated func now() -> Date
}

protocol IDGenerating: Sendable {
    nonisolated func uuid() -> UUID
}

protocol Scheduling: Sendable {
    nonisolated func sleep(nanoseconds: UInt64) async throws
}

nonisolated struct ScreenDisplaySnapshot: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let name: String
    let frame: CGRect
    let visibleFrame: CGRect
    let backingScaleFactor: CGFloat
}

struct AppSystemServices: Sendable {
    let files: any FileSystemServicing
    let workspace: any WorkspaceServicing
    let screens: any ScreenTopologyProviding
    let mouse: any MouseLocationProviding
    let windowFocus: any ApplicationWindowFocusProviding
    let bundle: any BundleIdentityProviding
    let pasteboard: any PasteboardServicing
    let clock: any ClockProviding
    let ids: any IDGenerating
    let scheduler: any Scheduling
    let permissions: any CapturePermissionServicing
    let accessibility: any AccessibilityPlatform
    let screenCapturePlatform: any ScreenCapturePlatform
    let screenRecordingPlatform: any ScreenRecordingPlatform
    let connectedDevicePlatform: any ConnectedDevicePlatform

    static func live(permissions: any CapturePermissionServicing) -> AppSystemServices {
#if APP_STORE_BUILD
        let accessibilityPlatform: any AccessibilityPlatform = UnavailableAccessibilityPlatform()
#else
        let accessibilityPlatform: any AccessibilityPlatform = LiveAccessibilityPlatform()
#endif
        return AppSystemServices(
            files: SystemFileService(),
            workspace: SystemWorkspaceService(),
            screens: SystemScreenTopologyService(),
            mouse: SystemMouseLocationService(),
            windowFocus: SystemApplicationWindowFocusService(),
            bundle: SystemBundleIdentityService(),
            pasteboard: SystemPasteboardService(),
            clock: SystemClock(),
            ids: SystemIDGenerator(),
            scheduler: SystemScheduler(),
            permissions: permissions,
            accessibility: accessibilityPlatform,
            screenCapturePlatform: LiveScreenCapturePlatform(),
            screenRecordingPlatform: LiveScreenRecordingPlatform(),
            connectedDevicePlatform: LiveConnectedDevicePlatform()
        )
    }
}

struct SystemFileService: FileSystemServicing, @unchecked Sendable {
    nonisolated(unsafe) private let fileManager: FileManager

    nonisolated init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    nonisolated var temporaryDirectory: URL {
        fileManager.temporaryDirectory
    }

    nonisolated func fileExists(atPath path: String) -> Bool {
        fileManager.fileExists(atPath: path)
    }

    nonisolated func directoryExists(at url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    nonisolated func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: createIntermediates)
    }

    nonisolated func removeItem(at url: URL) throws {
        try fileManager.removeItem(at: url)
    }

    nonisolated func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try fileManager.copyItem(at: sourceURL, to: destinationURL)
    }

    nonisolated func reuseImmutableFile(at sourceURL: URL, to destinationURL: URL) throws {
        do {
            try fileManager.linkItem(at: sourceURL, to: destinationURL)
        } catch {
            try fileManager.copyItem(at: sourceURL, to: destinationURL)
        }
    }

    nonisolated func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try fileManager.moveItem(at: sourceURL, to: destinationURL)
    }

    nonisolated func replaceItemAt(_ originalURL: URL, withItemAt newItemURL: URL) throws {
        _ = try fileManager.replaceItemAt(originalURL, withItemAt: newItemURL)
    }

    nonisolated func fileSize(at url: URL) throws -> UInt64 {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let number = attributes[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return number.uint64Value
    }

    nonisolated func readData(from url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    nonisolated func readData(from url: URL, maximumBytes: Int) throws -> Data {
        guard maximumBytes >= 0 else {
            throw CocoaError(.fileReadTooLarge)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }
        let requestedCount = maximumBytes == Int.max ? Int.max : maximumBytes + 1
        var data = Data()
        data.reserveCapacity(min(requestedCount, 4 * 1_024 * 1_024))
        while data.count < requestedCount {
            let chunkSize = min(1 * 1_024 * 1_024, requestedCount - data.count)
            guard let chunk = try handle.read(upToCount: chunkSize),
                  !chunk.isEmpty else {
                break
            }
            data.append(chunk)
        }
        guard data.count <= maximumBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        return data
    }

    nonisolated func writeData(_ data: Data, to url: URL, options: Data.WritingOptions = []) throws {
        try data.write(to: url, options: options)
    }
}

struct SystemWorkspaceService: WorkspaceServicing {
    nonisolated var frontmostApplicationProcessIdentifier: pid_t? {
        frontmostApplication?.processIdentifier
    }

    nonisolated var frontmostApplication: WorkspaceRunningApplicationSnapshot? {
        NSWorkspace.shared.frontmostApplication.map(Self.snapshot)
    }

    nonisolated var runningApplications: [WorkspaceRunningApplicationSnapshot] {
        NSWorkspace.shared.runningApplications.map(Self.snapshot)
    }

    nonisolated func applicationURL(forBundleIdentifier bundleIdentifier: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    nonisolated func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    @MainActor
    @discardableResult
    func activateApplication(processIdentifier: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: processIdentifier)?.activate(options: []) ?? false
    }

    nonisolated func activateFileViewerSelecting(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    nonisolated private static func snapshot(_ application: NSRunningApplication) -> WorkspaceRunningApplicationSnapshot {
        WorkspaceRunningApplicationSnapshot(
            processIdentifier: application.processIdentifier,
            activationPolicy: application.activationPolicy,
            bundleIdentifier: application.bundleIdentifier,
            localizedName: application.localizedName,
            bundleURL: application.bundleURL
        )
    }
}

struct SystemScreenTopologyService: ScreenTopologyProviding {
    nonisolated var screens: [ScreenDisplaySnapshot] {
        NSScreen.screens.map(ScreenDisplaySnapshot.init(screen:))
    }

    nonisolated var mainScreen: ScreenDisplaySnapshot? {
        NSScreen.main.map(ScreenDisplaySnapshot.init(screen:))
    }

    nonisolated func screen(containing point: CGPoint) -> ScreenDisplaySnapshot? {
        screens.first { $0.frame.contains(point) }
    }

    nonisolated func screen(withDisplayID displayID: CGDirectDisplayID) -> ScreenDisplaySnapshot? {
        screens.first { $0.displayID == displayID }
    }
}

struct SystemMouseLocationService: MouseLocationProviding {
    nonisolated var appKitGlobalLocation: CGPoint {
        NSEvent.mouseLocation
    }
}

struct SystemApplicationWindowFocusService: ApplicationWindowFocusProviding {
    nonisolated func preferredDisplayID() async -> CGDirectDisplayID? {
        await MainActor.run {
            NSApp.keyWindow?.screen?.gscDisplayID
                ?? NSApp.mainWindow?.screen?.gscDisplayID
                ?? NSApp.windows.first { $0.isVisible && !$0.isMiniaturized }?.screen?.gscDisplayID
        }
    }
}

struct NullApplicationWindowFocusService: ApplicationWindowFocusProviding {
    nonisolated func preferredDisplayID() async -> CGDirectDisplayID? { nil }
}

struct SystemBundleIdentityService: BundleIdentityProviding {
    nonisolated var bundleIdentifier: String? {
        Bundle.main.bundleIdentifier
    }

    nonisolated var bundlePath: String {
        Bundle.main.bundlePath
    }
}

struct SystemPasteboardService: PasteboardServicing {
    @MainActor var programmaticAccessPolicy: ClipboardAccessPolicy {
        ClipboardAccessPolicy(NSPasteboard.general.accessBehavior)
    }
    @MainActor
    var changeCount: Int {
        NSPasteboard.general.changeCount
    }

    @MainActor
    var typeNames: [String] {
        NSPasteboard.general.types?.map(\.rawValue) ?? []
    }

    @MainActor
    @discardableResult
    func clearContents() -> Bool {
        NSPasteboard.general.clearContents()
        return true
    }

    @MainActor
    func fileAndWebURLs() -> [URL] {
        (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
    }

    @MainActor
    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        NSPasteboard.general.data(forType: type)
    }

    @MainActor
    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        NSPasteboard.general.string(forType: type)
    }

    @MainActor
    func itemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot] {
        readItemSnapshots(acceptedTypeIdentifiers: acceptedTypeIdentifiers, allowsRead: { true })
    }

    @MainActor
    func backgroundItemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot] {
        readItemSnapshots(acceptedTypeIdentifiers: acceptedTypeIdentifiers) { programmaticAccessPolicy.allowsBackgroundRead }
    }

    @MainActor
    func rollbackItemSnapshots(acceptedTypeIdentifiers: Set<String>) -> [PasteboardItemSnapshot] {
        // Copy is a write, not a Paste action. An optional backup must never ask
        // for access to unrelated content that happens to be on the clipboard.
        readItemSnapshots(acceptedTypeIdentifiers: acceptedTypeIdentifiers) { programmaticAccessPolicy == .allowed }
    }

    @MainActor
    private func readItemSnapshots(acceptedTypeIdentifiers: Set<String>, allowsRead: () -> Bool) -> [PasteboardItemSnapshot] {
        PasteboardSnapshotReader.read(
            items: { NSPasteboard.general.pasteboardItems ?? [] },
            types: { $0.types.map(\.rawValue) },
            data: { $0.data(forType: NSPasteboard.PasteboardType($1)) },
            acceptedTypeIdentifiers: acceptedTypeIdentifiers,
            allowsRead: allowsRead
        )
    }

    @MainActor
    @discardableResult
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool {
        NSPasteboard.general.setString(string, forType: type)
    }

    @MainActor
    @discardableResult
    func setData(_ data: Data, forType type: NSPasteboard.PasteboardType) -> Bool {
        NSPasteboard.general.setData(data, forType: type)
    }

    @MainActor
    @discardableResult
    func writeFileURLs(_ urls: [URL]) -> Bool {
        NSPasteboard.general.writeObjects(urls as [NSURL])
    }

    @MainActor
    @discardableResult
    func writeItemSnapshots(_ items: [PasteboardItemSnapshot]) -> Bool {
        guard !items.isEmpty else { return false }
        let pasteboardItems = items.compactMap { snapshot -> NSPasteboardItem? in
            guard !snapshot.representations.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for representation in snapshot.representations {
                let type = NSPasteboard.PasteboardType(representation.typeIdentifier)
                guard item.setData(representation.data, forType: type) else { return nil }
            }
            return item
        }
        guard pasteboardItems.count == items.count else { return false }
        return NSPasteboard.general.writeObjects(pasteboardItems)
    }
}

struct SystemClock: ClockProviding {
    nonisolated func now() -> Date {
        Date()
    }
}

struct SystemIDGenerator: IDGenerating {
    nonisolated func uuid() -> UUID {
        UUID()
    }
}

struct SystemScheduler: Scheduling {
    nonisolated func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

private extension ScreenDisplaySnapshot {
    nonisolated init(screen: NSScreen) {
        self.init(
            displayID: screen.gscDisplayID ?? 0,
            name: screen.localizedName.isEmpty ? "Display" : screen.localizedName,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            backingScaleFactor: screen.backingScaleFactor
        )
    }
}
