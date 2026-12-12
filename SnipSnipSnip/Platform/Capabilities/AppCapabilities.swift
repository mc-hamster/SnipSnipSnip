import Foundation

nonisolated enum AppCapability: String, CaseIterable, Hashable, Sendable {
    case regionCapture
    case windowCapture
    case frontmostWindowCapture
    case fullscreenCapture
    case repeatCapture
    case timerCapture
    case scrollingCapture
    case automaticScrollingCapture
    case connectedDeviceCapture
    case editor
    case presentation
    case composition
    case clipboardHistory
    case automation
    case privateCapture
    case uiMap
    case accessibilityAutomation
    case screenRecording
    case videoShortcutCapture
    case guideCapture
    case screenRuler
    case screenInspector
    case archive
    case recovery
    case export
    case proUpdateCheck
    case appStoreReviews
}

nonisolated struct AppCapabilitySnapshot: Equatable, Sendable {
    let buildTarget: BuildTarget
    private let enabledCapabilities: Set<AppCapability>

    init(buildTarget: BuildTarget, enabledCapabilities: Set<AppCapability>) {
        self.buildTarget = buildTarget
        self.enabledCapabilities = enabledCapabilities
    }

    func isEnabled(_ capability: AppCapability) -> Bool {
        enabledCapabilities.contains(capability)
    }

    func contains(_ capability: AppCapability) -> Bool {
        isEnabled(capability)
    }
}

nonisolated protocol AppCapabilityProvider {
    func snapshot(for target: BuildTarget) -> AppCapabilitySnapshot
}

nonisolated struct BuildTargetCapabilityProvider: AppCapabilityProvider {
    init() {}

    func snapshot(for target: BuildTarget = .current) -> AppCapabilitySnapshot {
        var enabled = Self.alwaysEnabledCapabilities

        // Debug can exercise the edition matrix in tests. The Pro release cannot enable reviews.
#if APP_STORE_BUILD || DEBUG
        if target == .release { enabled.insert(.appStoreReviews) }
#endif

        if isBuildGatedFeatureEnabled(.scrollingCapture, for: target) {
            enabled.insert(.automaticScrollingCapture)
        }

        if isBuildGatedFeatureEnabled(.accessibilityAutomation, for: target) {
            enabled.insert(.accessibilityAutomation)
        }
        if isBuildGatedFeatureEnabled(.videoShortcutCapture, for: target) {
            enabled.insert(.videoShortcutCapture)
        }

        if isBuildGatedFeatureEnabled(.connectedDeviceCapture, for: target) {
            enabled.insert(.connectedDeviceCapture)
        }

        if isBuildGatedFeatureEnabled(.uiMap, for: target) {
            enabled.insert(.uiMap)
        }

        if isBuildGatedFeatureEnabled(.guideCapture, for: target) {
            enabled.insert(.guideCapture)
        }

        if isBuildGatedFeatureEnabled(.proUpdateCheck, for: target) {
            enabled.insert(.proUpdateCheck)
        }

        return AppCapabilitySnapshot(buildTarget: target, enabledCapabilities: enabled)
    }

    func currentSnapshot() -> AppCapabilitySnapshot {
        snapshot(for: .current)
    }

    private static let alwaysEnabledCapabilities: Set<AppCapability> = [
        .regionCapture,
        .windowCapture,
        .frontmostWindowCapture,
        .fullscreenCapture,
        .repeatCapture,
        .timerCapture,
        .scrollingCapture,
        .editor,
        .presentation,
        .composition,
        .clipboardHistory,
        .automation,
        .privateCapture,
        .screenRecording,
        .screenRuler,
        .screenInspector,
        .archive,
        .recovery,
        .export,
    ]

    private func isBuildGatedFeatureEnabled(_ feature: FeatureToggle, for target: BuildTarget) -> Bool {
#if APP_STORE_BUILD
        false
#else
        BuildTargetFeatureMatrix.isEnabled(feature, for: target)
#endif
    }
}
