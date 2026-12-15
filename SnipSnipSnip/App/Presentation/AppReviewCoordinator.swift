import AppKit
#if APP_STORE_BUILD
import StoreKit
#endif

@MainActor
enum AppReviewOpportunity {
    case backToCapture, export

    var quietPeriod: Duration {
        .seconds(2 + (self == .export ? EditorNotice.exportDuration : 0))
    }
}

@MainActor
protocol AppReviewRequesting: AnyObject {
    func recordCapture(at date: Date)
    @discardableResult func considerRequest(after opportunity: AppReviewOpportunity, whenIdle: @escaping @MainActor () -> Bool) -> Task<Void, Never>?
    func didOpenReviewPage()
}

extension DocumentWorkflowModel {
    func openAppStoreReviewPage(using open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        guard let review = AppLinks.appStoreReview(for: capabilities), open(review.url) else { return }
        appReview?.didOpenReviewPage()
    }
}

#if APP_STORE_BUILD || DEBUG

/// Keep only the milestones needed for review eligibility, never the snips or session IDs.
struct AppReviewProgress: Codable {
    private(set) var firstUse: Date
    private(set) var captureCount = 0
    private(set) var captureDays: Set<Date> = []
    private struct VersionStart: Codable {
        let version: String
        let date: Date
    }
    // Optional so older progress still decodes without losing capture or request history.
    private var versionStart: VersionStart?
    private var lastRequest: Date?
    private var requestedVersions: Set<String> = []

    init(history: [DocumentHistoryEntry], now: Date, calendar: Calendar = .current) {
        firstUse = now
        // History contains multiple checkpoints per session, newest first.
        var sessions = Set<UUID>()
        for entry in history.reversed() where entry.savedAt <= now && entry.deletedAt == nil {
            firstUse = min(firstUse, entry.savedAt)
            guard entry.label == "Capture" || entry.label == "Screen Inspector",
                  sessions.insert(entry.sessionID).inserted else { continue }
            recordCapture(at: entry.savedAt, calendar: calendar)
        }
    }

    mutating func recordCapture(at date: Date, calendar: Calendar = .current) {
        captureCount = min(20, captureCount + 1)
        if captureDays.count < 3 {
            captureDays.insert(calendar.startOfDay(for: date))
        }
    }

    mutating func beginVersion(_ version: String, at date: Date) {
        guard !version.isEmpty, versionStart?.version != version else { return }
        versionStart = VersionStart(version: version, date: date)
    }

    func isEligible(at date: Date, version: String) -> Bool {
        guard captureCount >= 20, captureDays.count >= 3,
              date.timeIntervalSince(firstUse) >= 7 * 86_400,
              let versionStart, versionStart.version == version,
              date.timeIntervalSince(versionStart.date) >= 3 * 86_400,
              !requestedVersions.contains(version) else { return false }
        guard let lastRequest else { return true }
        return date.timeIntervalSince(lastRequest) >= 120 * 86_400
    }

    mutating func recordRequest(at date: Date, version: String) {
        lastRequest = date
        requestedVersions.insert(version)
    }
}

@MainActor
final class AppReviewCoordinator: AppReviewRequesting {
    private static let key = "appReviewProgress"
    private let defaults: UserDefaults
    private let version: String
    private let clock: any ClockProviding
    private let currentWindow: @MainActor () -> NSWindow?
    private let pause: @MainActor (Duration) async throws -> Void
    private let requestReview: @MainActor (NSViewController) -> Void
    private let isIdle: @MainActor () -> Bool
    private var progress: AppReviewProgress
    private var pendingRequest: Task<Void, Never>?

    init(
        defaults: UserDefaults, history: @autoclosure () -> [DocumentHistoryEntry],
        clock: any ClockProviding = SystemClock(),
        version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        currentWindow: @escaping @MainActor () -> NSWindow? = AppReviewCoordinator.activeMainWindow,
        pause: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        requestReview: @escaping @MainActor (NSViewController) -> Void = AppReviewCoordinator.requestSystemReview,
        isIdle: @escaping @MainActor () -> Bool
    ) {
        self.isIdle = isIdle
        self.defaults = defaults
        self.clock = clock
        self.version = version
        self.currentWindow = currentWindow
        self.pause = pause
        self.requestReview = requestReview
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(AppReviewProgress.self, from: data) {
            progress = saved
        } else {
            progress = AppReviewProgress(history: history(), now: clock.now())
        }
        progress.beginVersion(version, at: clock.now())
        save()
    }

    private static func activeMainWindow() -> NSWindow? {
        guard NSApp.isActive, let window = NSApp.keyWindow, window.isVisible, !window.isMiniaturized,
              window.identifier?.rawValue == AppSceneID.mainWindow, window.attachedSheet == nil,
              NSApp.modalWindow == nil, window.contentViewController != nil,
              !NSApp.windows.contains(where: { $0.isVisible && $0.identifier?.rawValue == AppSceneID.onboardingWindow })
        else { return nil }
        return window
    }

    private static func requestSystemReview(in presenter: NSViewController) {
        #if APP_STORE_BUILD
        AppStore.requestReview(in: presenter)
        #endif
    }

    func recordCapture(at date: Date) {
        guard progress.captureCount < 20 || progress.captureDays.count < 3 else { return }
        progress.recordCapture(at: date)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(progress) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func didOpenReviewPage() {
        pendingRequest?.cancel()
        recordOpportunity(at: clock.now())
    }

    private func recordOpportunity(at date: Date) {
        guard !version.isEmpty else { return }
        progress.recordRequest(at: date, version: version)
        save()
    }

    @discardableResult
    func considerRequest(after opportunity: AppReviewOpportunity, whenIdle: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        pendingRequest?.cancel()
        guard progress.isEligible(at: clock.now(), version: version), isIdle(), let window = currentWindow() else { return nil }
        // Arm the observers before yielding. Each observer cancels only its own opportunity.
        let delay = Task { [pause] in try await pause(opportunity.quietPeriod) }
        let monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel, .magnify, .swipe]
        ) { event in
            delay.cancel()
            return event
        }
        let center = NotificationCenter.default
        let lostKey = center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { _ in delay.cancel() }
        let resigned = center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { _ in delay.cancel() }
        pendingRequest = Task { [weak self, weak window] in
            defer {
                if let monitor { NSEvent.removeMonitor(monitor) }
                center.removeObserver(lostKey)
                center.removeObserver(resigned)
            }
            do {
                try await withTaskCancellationHandler { try await delay.value } onCancel: { delay.cancel() }
            } catch { return }
            guard !Task.isCancelled, !delay.isCancelled, let self, let window, currentWindow() === window,
                  let presenter = window.contentViewController, isIdle(), whenIdle() else { return }
            let date = clock.now()
            guard progress.isEligible(at: date, version: version) else { return }
            recordOpportunity(at: date)
            requestReview(presenter)
        }
        return pendingRequest
    }
}
#endif
