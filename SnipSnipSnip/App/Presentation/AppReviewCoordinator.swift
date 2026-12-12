import AppKit
import StoreKit

/// Keep only the milestones needed for review eligibility, never the snips or session IDs.
struct AppReviewProgress: Codable {
    private(set) var firstUse: Date
    private(set) var captureCount = 0
    private(set) var captureDays: Set<Date> = []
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

    func isEligible(at date: Date, version: String) -> Bool {
        guard captureCount >= 20, captureDays.count >= 3,
              date.timeIntervalSince(firstUse) >= 7 * 86_400,
              !version.isEmpty, !requestedVersions.contains(version) else { return false }
        guard let lastRequest else { return true }
        return date.timeIntervalSince(lastRequest) >= 120 * 86_400
    }

    mutating func recordRequest(at date: Date, version: String) {
        lastRequest = date
        requestedVersions.insert(version)
    }
}

@MainActor
final class AppReviewCoordinator {
    private static let key = "appReviewProgress"
    private let defaults: UserDefaults
    private let version: String
    private let isIdle: @MainActor () -> Bool
    private var progress: AppReviewProgress
    private var pendingRequest: Task<Void, Never>?

    init(defaults: UserDefaults, history: [DocumentHistoryEntry], now: Date, isIdle: @escaping @MainActor () -> Bool) {
        self.isIdle = isIdle
        self.defaults = defaults
        version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(AppReviewProgress.self, from: data) {
            progress = saved
        } else {
            progress = AppReviewProgress(history: history, now: now)
            save()
        }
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

    func considerRequest(whenIdle: @escaping @MainActor () -> Bool) {
        #if APP_STORE_BUILD
        guard progress.isEligible(at: Date(), version: version),
              let window = NSApp.keyWindow, window.identifier?.rawValue == AppSceneID.mainWindow else { return }
        pendingRequest?.cancel()
        pendingRequest = Task { [weak self, weak window] in
            // Drop this opportunity if the person starts another action during the pause.
            let monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
            ) { [weak self] event in
                self?.pendingRequest?.cancel()
                return event
            }
            defer { if let monitor { NSEvent.removeMonitor(monitor) } }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, let window, NSApp.isActive, window.isKeyWindow,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let presenter = window.contentViewController, self.isIdle(), whenIdle(),
                  self.progress.isEligible(at: Date(), version: self.version) else { return }
            self.progress.recordRequest(at: Date(), version: self.version)
            self.save()
            AppStore.requestReview(in: presenter)
        }
        #endif
    }
}
